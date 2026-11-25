using System.Text.Json;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// What the memo of the scan entries of a manifest promises: a text that was read is not read again;
/// two texts are never mixed up; an answer that depends on the load of the machine is not kept; what is kept is bounded, and the
/// least recently used goes first; many threads can use it at once; and what it hands out cannot be changed by a caller. Every test makes
/// a memo of its own, so that no other test can have filled it or push anything out of it, and none asserts a time.
/// </summary>
public sealed class ScanModulesMemoTests
{
    private static readonly TimeSpan Budget = ScanModuleYaml.ParseBudget;

    private static string Manifest(string entries) => "recovery:\n  mode: basic\nspec:\n  modules:\n" + entries;

    // A manifest for each number, all of the same length for the numbers 0 to 9: the number is in an entry, so that every text has its own answer.
    private static string TextOf(int number) => Manifest($"    defender-ti:\n      enabled: true\n    marker-{number}: {number}\n");

    private static ScanModulesSection Read(string? text, ScanModulesMemo memo, TimeSpan? budget = null) => ScanModuleYaml.Extract(text, budget ?? Budget, memo);

    // The entries of an answer as one line, in the order the answer has them, so that two answers are the same when the lines are.
    private static string Json(ScanModulesSection section) =>
        section.Error ?? (section.Modules is null ? "none" : string.Join(";", section.Modules.Select(entry => entry.Key + "=" + entry.Value.GetRawText())));

    // ----- A text that was read is not read again -----

    [Fact]
    public void Extract_TheSameTextFiftyTimes_IsReadOnce_AndEveryCallGetsTheSameAnswer()
    {
        var memo = new ScanModulesMemo();
        var text = TextOf(1);

        var answers = Enumerable.Range(0, 50).Select(_ => Json(Read(text, memo))).ToList();

        Assert.Equal(1, memo.Extractions);
        Assert.Equal(1, memo.Count);
        Assert.Equal("defender-ti={\"enabled\":true};marker-1=1", Assert.Single(answers.Distinct()));
    }

    [Fact]
    public void Extract_TheSameTextAsTwoStringsOfItsOwn_IsOneEntry_BecauseTheKeyIsTheContentAndNotTheString()
    {
        var memo = new ScanModulesMemo();
        var text = TextOf(2);
        var copy = new string(text.AsSpan());
        Assert.NotSame(text, copy);

        _ = Read(text, memo);
        _ = Read(copy, memo);

        Assert.Equal((1, 1), (memo.Extractions, memo.Count));
    }

    [Fact]
    public void Extract_TwoTextsOfTheSameLengthWithTheSameFirstAndLastThousandCharacters_GetTheirOwnAnswers()
    {
        var memo = new ScanModulesMemo();
        var before = "# " + new string('a', 1_200) + "\nspec:\n  modules:\n    entry: ";
        var after = "\n# " + new string('b', 1_200) + "\n";
        string[] texts = [before + "1" + after, before + "2" + after];
        Assert.Equal(texts[0].Length, texts[1].Length);
        Assert.Equal(texts[0][..1_000], texts[1][..1_000]);
        Assert.Equal(texts[0][^1_000..], texts[1][^1_000..]);

        var first = Read(texts[0], memo);
        var second = Read(texts[1], memo);
        var firstAgain = Read(texts[0], memo);

        Assert.Equal("1", first.Modules!["entry"].GetRawText());
        Assert.Equal("2", second.Modules!["entry"].GetRawText());
        Assert.Equal("1", firstAgain.Modules!["entry"].GetRawText());
        Assert.Equal((2, 2), (memo.Extractions, memo.Count));
    }

    [Fact]
    public void Extract_TwoTextsThatDifferInOneCharacterInTheMiddleOfALongText_GetTheirOwnAnswers()
    {
        var memo = new ScanModulesMemo();
        var padding = string.Concat(Enumerable.Range(0, 400).Select(number => FormattableString.Invariant($"# line {number:D4} of padding\n")));
        var first = Read(padding + TextOf(1) + padding, memo);
        var second = Read(padding + TextOf(2) + padding, memo);

        Assert.NotEqual(Json(first), Json(second));
        Assert.Equal(2, memo.Extractions);
    }

    // ----- What the text alone decides is kept, and what it does not is not -----

    [Fact]
    public void Extract_AParseThatRanOutOfItsBudget_IsNotRemembered_SoTheNextCallReadsTheTextAgain()
    {
        var memo = new ScanModulesMemo();
        var text = TextOf(3);

        var refused = Read(text, memo, TimeSpan.Zero);

        Assert.Equal(ScanModuleYaml.Unparsable, refused.Error);
        Assert.Equal((1, 0), (memo.Extractions, memo.Count));

        var answered = Read(text, memo);

        Assert.Null(answered.Error);
        Assert.Equal(["defender-ti", "marker-3"], answered.Modules!.Keys);
        Assert.Equal((2, 1), (memo.Extractions, memo.Count));

        // An answer that is held was read within its budget, so a later budget has nothing left to judge.
        var held = Read(text, memo, TimeSpan.Zero);
        Assert.Null(held.Error);
        Assert.Equal(2, memo.Extractions);
    }

    public static TheoryData<string, string> TextsThatTheTextAloneDecides => new()
    {
        { "a syntax error", "spec:\n  modules: {a: [unclosed\n" },
        { "a depth beyond sixteen", "spec:\n  modules:\n    a: { enabled: true, options: { v: " + new string('[', 100) + " } }" },
        { "an anchor and an alias", "spec:\n  modules:\n    defender-ti: &a { enabled: true }\n    other: *a\n" },
        { "a merge key", "spec:\n  modules:\n    <<: { enabled: true }\n" },
        { "a key in a comment and no scan section", "# modules: is only a comment here\nspec:\n  region: x\n" },
        { "a scan section", "spec:\n  modules:\n    defender-ti: { enabled: true }\n" },
    };

    [Theory]
    [MemberData(nameof(TextsThatTheTextAloneDecides))]
    public void Extract_WhateverTheTextAloneDecided_IsRemembered_WhetherItWasASectionOrARefusal(string kind, string text)
    {
        var memo = new ScanModulesMemo();

        var first = Read(text, memo);
        var second = Read(text, memo);

        Assert.True(Json(first) == Json(second), kind);
        Assert.Equal((1, 1), (memo.Extractions, memo.Count));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("  \n ")]
    [InlineData("recovery:\n  mode: basic\n")]
    public void Extract_ATextThatNeverReachesTheParse_IsNeitherReadNorRemembered(string? text)
    {
        var memo = new ScanModulesMemo();

        var answer = Read(text, memo);

        Assert.Null(answer.Error);
        Assert.Null(answer.Modules);
        Assert.Equal((0, 0), (memo.Extractions, memo.Count));
    }

    [Fact]
    public void Extract_ATextBeyondTheLengthCap_IsRefusedWithoutBeingReadOrRemembered()
    {
        var memo = new ScanModulesMemo();

        var answer = Read("spec:\n  modules: {\n# " + new string('x', ManifestService.MaxYamlContentLength), memo);

        Assert.StartsWith("Manifest content is too long (", answer.Error, StringComparison.Ordinal);
        Assert.Equal((0, 0), (memo.Extractions, memo.Count));
    }

    // ----- The bounds -----

    [Fact]
    public void Memo_ThatKeepsThreeTexts_DropsTheLeastRecentlyUsedOne_AndNeverHoldsMore()
    {
        var memo = new ScanModulesMemo(maxEntries: 3, maxCharacters: 1_000_000);
        string[] texts = [.. Enumerable.Range(1, 5).Select(TextOf)];

        _ = Read(texts[0], memo);
        _ = Read(texts[1], memo);
        _ = Read(texts[2], memo);
        _ = Read(texts[0], memo); // asked for again, so the second text is now the oldest
        Assert.Equal((3, 3), (memo.Extractions, memo.Count));

        _ = Read(texts[3], memo); // a fourth text: the oldest one goes
        Assert.Equal((4, 3), (memo.Extractions, memo.Count));
        foreach (var held in new[] { 0, 2, 3 })
        {
            _ = Read(texts[held], memo);
        }

        Assert.Equal(4, memo.Extractions); // the first, third and fourth were all still held

        _ = Read(texts[1], memo); // the second was dropped
        Assert.Equal((5, 3), (memo.Extractions, memo.Count));
    }

    [Fact]
    public void Memo_ThatKeepsACountOfCharacters_DropsOldTexts_ToStayWithinIt_AndDoesNotKeepATextThatAloneIsLongerThanIt()
    {
        string[] texts = [.. Enumerable.Range(1, 3).Select(TextOf)];
        long bound = texts[0].Length + texts[1].Length;
        var memo = new ScanModulesMemo(maxEntries: 100, maxCharacters: bound);

        _ = Read(texts[0], memo);
        _ = Read(texts[1], memo);
        Assert.Equal((2, bound), (memo.Count, memo.Characters));

        _ = Read(texts[2], memo); // does not fit with the other two: the oldest goes
        Assert.Equal((2, bound), (memo.Count, memo.Characters));
        _ = Read(texts[0], memo);
        Assert.Equal(4, memo.Extractions); // it was dropped, so it is read again

        var tooLong = Manifest(string.Concat(Enumerable.Range(0, 200).Select(number => FormattableString.Invariant($"    k{number:D3}: {number}\n"))));
        Assert.True(tooLong.Length > bound);
        var answer = Read(tooLong, memo);
        Assert.Equal(200, answer.Modules!.Count);
        Assert.Equal((2, bound), (memo.Count, memo.Characters)); // answered, and nothing was dropped for it
    }

    [Fact]
    public void Memo_WithNoRoom_AnswersEveryCall_AndKeepsNothing()
    {
        var memo = new ScanModulesMemo(maxEntries: 0, maxCharacters: 0);
        var text = TextOf(4);

        var first = Json(Read(text, memo));
        var second = Json(Read(text, memo));

        Assert.Equal(first, second);
        Assert.Equal((2, 0, 0), (memo.Extractions, memo.Count, memo.Characters));
    }

    [Fact]
    public void Memo_OfTheProcess_KeepsAtMostSixteenTexts_AndTwoMillionCharacters()
    {
        Assert.Equal((16, 2_000_000L), (ScanModulesMemo.DefaultMaxEntries, ScanModulesMemo.DefaultMaxCharacters));

        var byCount = new ScanModulesMemo();
        foreach (var number in Enumerable.Range(0, 40))
        {
            _ = Read(Manifest(FormattableString.Invariant($"    marker: {number}\n")), byCount);
        }

        Assert.Equal(ScanModulesMemo.DefaultMaxEntries, byCount.Count);

        var byCharacters = new ScanModulesMemo();
        var texts = Enumerable.Range(0, 10).Select(number => Manifest(FormattableString.Invariant($"    marker: {number}\n")) + "# " + new string('x', 250_000) + "\n").ToList();
        foreach (var text in texts)
        {
            _ = Read(text, byCharacters);
        }

        Assert.True(byCharacters.Characters <= ScanModulesMemo.DefaultMaxCharacters, $"{byCharacters.Characters:N0} characters are held");
        Assert.Equal((int)(ScanModulesMemo.DefaultMaxCharacters / texts[0].Length), byCharacters.Count);
    }

    [Fact]
    public void Memo_ThatIsCleared_HoldsNothing_AndReadsAgain()
    {
        var memo = new ScanModulesMemo();
        var text = TextOf(5);
        _ = Read(text, memo);

        memo.Clear();
        Assert.Equal((0, 0L), (memo.Count, memo.Characters));
        _ = Read(text, memo);

        Assert.Equal((2, 1), (memo.Extractions, memo.Count));
    }

    [Fact]
    public void Memo_ThatIsResizedDown_DropsTheLeastRecentlyUsed_ToFitTheNewBounds()
    {
        var memo = new ScanModulesMemo(maxEntries: 5, maxCharacters: 1_000_000);
        string[] texts = [.. Enumerable.Range(1, 5).Select(TextOf)];
        foreach (var text in texts)
        {
            _ = Read(text, memo);
        }

        memo.Resize(newMaxEntries: 2, newMaxCharacters: 1_000_000);

        Assert.Equal(2, memo.Count);
        _ = Read(texts[4], memo);
        _ = Read(texts[3], memo);
        Assert.Equal(5, memo.Extractions); // the two newest were kept
        _ = Read(texts[0], memo);
        Assert.Equal(6, memo.Extractions); // the oldest was not
    }

    // ----- Many threads -----

    [Fact]
    public async Task Extract_ThirtyTwoThreadsAskingForOneText_AllGetTheSameAnswer_AndTheTextIsReadOnce()
    {
        var memo = new ScanModulesMemo();
        var text = Manifest(string.Concat(Enumerable.Range(0, 3_000).Select(number => FormattableString.Invariant($"    k{number:D4}: {{mode: gate}}\n"))));
        var expected = Json(Read(text, new ScanModulesMemo()));
        using var go = new ManualResetEventSlim();

        var calls = Enumerable.Range(0, 32).Select(_ => Task.Run(() =>
        {
            go.Wait();
            return Json(Read(text, memo));
        })).ToList();
        go.Set();
        var answers = await Task.WhenAll(calls);

        Assert.All(answers, answer => Assert.Equal(expected, answer));

        // A thread that asks while the text is being read waits for that reading and shares its answer, so it is read once. A caller can rely on the
        // answers; the count is the design's own promise, and it is what keeps a request of many aliases from reading a manifest once for each.
        Assert.Equal(1, memo.Extractions);
    }

    [Fact]
    public async Task Extract_ManyThreadsOverMoreTextsThanTheMemoKeeps_AlwaysAnswerRight_AndTheMemoNeverExceedsItsBounds()
    {
        var memo = new ScanModulesMemo(maxEntries: 3, maxCharacters: 1_000_000);
        string[] texts = [.. Enumerable.Range(0, 8).Select(TextOf)];
        var expected = texts.Select(text => Json(Read(text, new ScanModulesMemo()))).ToArray();

        var workers = Enumerable.Range(0, 8).Select(worker => Task.Run(() =>
        {
            var random = new Random(worker);
            for (var round = 0; round < 300; round++)
            {
                var which = random.Next(texts.Length);
                Assert.Equal(expected[which], Json(Read(texts[which], memo)));
                Assert.True(memo.Count <= 3, $"{memo.Count} texts are held");
            }
        }));
        await Task.WhenAll(workers);

        Assert.True(memo.Count <= 3);
        Assert.True(memo.Characters <= 1_000_000);
    }

    [Fact]
    public async Task Extract_AReadingThatThrows_ReachesEveryThreadThatWaitedForIt_AndIsNotKept()
    {
        var memo = new ScanModulesMemo();
        using var go = new ManualResetEventSlim();

        var calls = Enumerable.Range(0, 8).Select(_ => Task.Run(() =>
        {
            go.Wait();
            return memo.GetOrExtract("a text", () =>
            {
                Thread.Sleep(50);
                throw new InvalidOperationException("the reading failed");
            });
        })).ToList();
        go.Set();

        foreach (var call in calls)
        {
            var failure = await Assert.ThrowsAsync<InvalidOperationException>(() => call);
            Assert.Equal("the reading failed", failure.Message);
        }

        Assert.Equal(0, memo.Count);
        var answer = memo.GetOrExtract("a text", () => new ScanExtraction(ScanModulesSection.None, Deterministic: true));
        Assert.Same(ScanModulesSection.None, answer);
    }

    // ----- What it hands out cannot be changed -----

    [Fact]
    public void Extract_TheAnswerCannotBeChangedByACaller_SoNothingOneCallerDoesChangesWhatTheNextOneGets()
    {
        var memo = new ScanModulesMemo();
        var text = TextOf(6);
        var first = Read(text, memo);
        var expected = "defender-ti={\"enabled\":true};marker-6=6";
        Assert.Equal(expected, Json(first));

        ChangeWhateverCanBeChanged(first.Modules!);
        var second = Read(text, memo);

        Assert.Equal(1, memo.Extractions); // the second call was answered by the memo, so what it hands out is what the first caller held
        Assert.Equal(expected, Json(second));
        Assert.Equal(expected, Json(first));
    }

    [Fact]
    public void Extract_TheJsonValuesOfAnAnswer_OwnTheirDocuments_SoTheyStayReadableForEveryLaterCaller()
    {
        var memo = new ScanModulesMemo();
        var text = TextOf(7);
        _ = Read(text, memo);
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();

        var later = Read(text, memo);

        Assert.True(later.Modules!["defender-ti"].GetProperty("enabled").GetBoolean());
        Assert.Equal(7, later.Modules["marker-7"].GetInt32());
        Assert.Equal(1, memo.Extractions);
    }

    // Every way that a caller of the interface has to write to the dictionary it was given: each is refused, or it would show in the next answer.
    private static void ChangeWhateverCanBeChanged(IReadOnlyDictionary<string, JsonElement> modules)
    {
        var extra = JsonDocument.Parse("1").RootElement.Clone();
        if (modules is IDictionary<string, JsonElement> writable)
        {
            Attempt(() => writable.Add("intruder", extra));
            Attempt(() => writable["intruder-by-index"] = extra);
            Attempt(() => writable.Remove("marker-6"));
            Attempt(writable.Clear);
        }

        if (modules is ICollection<KeyValuePair<string, JsonElement>> pairs)
        {
            Attempt(() => pairs.Add(new KeyValuePair<string, JsonElement>("intruder-pair", extra)));
            Attempt(pairs.Clear);
        }

        if (modules is System.Collections.IDictionary legacy)
        {
            Attempt(() => legacy.Add("intruder-legacy", extra));
            Attempt(legacy.Clear);
        }
    }

    private static void Attempt(Action change)
    {
        try
        {
            change();
        }
        catch (NotSupportedException)
        {
            // The dictionary is read-only: the change was refused, which is what is wanted.
        }
    }
}

/// <summary>Counts the readings of one text through the memo of the process, whatever else is read at the same time by other tests.</summary>
internal sealed class ExtractionCounter : IDisposable
{
    private readonly string text;
    private int count;

    public ExtractionCounter(string text)
    {
        // The memo of the process holds a few texts, and every test that reads a manifest adds one: so that the text counted here is never pushed out by
        // the others, whose number is not under this test's control, the bounds are raised, as far as no run of the tests can fill.
        ScanModulesMemo.Shared.Resize(newMaxEntries: 100_000, newMaxCharacters: 1_000_000_000);
        this.text = text;
        ScanModuleYaml.Extracting += OnExtracting;
    }

    /// <summary>How many times the text was really read since this counter was made.</summary>
    public int Count => Volatile.Read(ref count);

    public void Dispose() => ScanModuleYaml.Extracting -= OnExtracting;

    private void OnExtracting(string seen)
    {
        if (string.Equals(seen, text, StringComparison.Ordinal))
        {
            Interlocked.Increment(ref count);
        }
    }
}
