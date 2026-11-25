using System.Diagnostics;
using System.Text.Json;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// What an untrusted manifest can cost the YAML path of the scan entries, and which spellings of the key <c>modules</c> open it
///. The inputs that cost 4 to
/// 90 seconds before the fix are built inside a valid prefix, so that the gate opens and the text reaches the parser, and none is longer
/// than <see cref="ManifestService.MaxYamlContentLength"/>. The expectations are written here from the decisions, not read back from the code.
/// </summary>
public sealed class ScanModuleYamlBoundsTests
{
    private const string AnchorsRefused = "YAML anchors, aliases and tags are not allowed in a manifest.";
    private const string Unparsable = "Manifest YAML can't be parsed.";
    private const string TooDeep = "Manifest YAML is nested too deeply (the most is 16 levels).";
    private const string BadMode = "Module 'defender-ti': mode must be 'gate' or 'advisory'";

    // A manifest whose entry "a" has an option "v": the gate opens, and what follows is the value of "v".
    private const string UpToV = "spec:\n  modules:\n    a: { enabled: true, options: { v: ";

    // The same documents cost 4 to 90 seconds before the fix and a few milliseconds after it: the limit leaves a very wide margin on purpose.
    private static readonly TimeSpan TimeLimit = TimeSpan.FromSeconds(3);

    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();

    private static (ScanModulesSection Section, TimeSpan Elapsed) Timed(string yaml)
    {
        Assert.True(yaml.Length <= ManifestService.MaxYamlContentLength, "The input must stay within the cap, or the refusal for its length answers first.");
        var clock = Stopwatch.StartNew();

        // Through a memo of its own: what is timed is a reading of the text, never an answer that another test left in the memo of the process.
        var section = ScanModuleYaml.Extract(yaml, ScanModuleYaml.ParseBudget, new ScanModulesMemo());
        return (section, clock.Elapsed);
    }

    private static void AssertFast(TimeSpan elapsed) =>
        Assert.True(elapsed < TimeLimit, FormattableString.Invariant($"Extract took {elapsed.TotalSeconds:N2} s; the limit is {TimeLimit.TotalSeconds:N0} s."));

    private static string Entries(int count) =>
        "spec:\n  modules:\n" + string.Concat(Enumerable.Range(1, count).Select(number => FormattableString.Invariant($"    k{number:D5}: {{mode: gate}}\n")));

    // ----- Cost: depth is judged as the parser opens each level, so no nesting costs more than a few levels' worth -----

    [Theory]
    [InlineData("closed brackets", 32_000)] // 64,000 characters
    [InlineData("unclosed brackets", 100_000)] // 100,000 characters
    [InlineData("flow mappings", 16_384)] // 65,536 characters, never closed
    public void Extract_ADocumentNestedFarBeyondTheLimit_IsRefusedAsTooDeep_InUnderThreeSeconds(string shape, int count)
    {
        var payload = shape switch
        {
            "closed brackets" => new string('[', count) + new string(']', count) + " } }",
            "unclosed brackets" => new string('[', count),
            _ => string.Concat(Enumerable.Repeat("{a: ", count)),
        };

        var (section, elapsed) = Timed(UpToV + payload);

        Assert.Equal(TooDeep, section.Error);
        Assert.Null(section.Modules);
        AssertFast(elapsed);
    }

    [Theory]
    [InlineData("")]
    [InlineData("0o")]
    [InlineData("0x")]
    public void Extract_AHugeNumber_StaysText_InUnderThreeSeconds_AndTheOptionValidatorRefusesItAsTheWrongType(string prefix)
    {
        var scalar = prefix + new string(prefix == "0x" ? 'F' : '7', 240_000 - prefix.Length);

        var (section, elapsed) = Timed("spec:\n  modules:\n    defender-ti:\n      enabled: true\n      options:\n        timeoutMinutes: " + scalar);

        Assert.Null(section.Error);
        var value = section.Modules!["defender-ti"].GetProperty("options").GetProperty("timeoutMinutes");
        Assert.Equal(JsonValueKind.String, value.ValueKind);
        Assert.Equal(scalar, value.GetString());
        AssertFast(elapsed);
        Assert.Equal(
            ["Module 'defender-ti': option 'timeoutMinutes' is invalid: must be of type integer"],
            ScanModuleValidation.Validate(Catalog.Modules, section.Modules, cellType: null).Errors);
    }

    [Theory]
    [InlineData("decimal", 64, JsonValueKind.Number)]
    [InlineData("decimal", 65, JsonValueKind.String)]
    [InlineData("signed decimal", 64, JsonValueKind.Number)]
    [InlineData("signed decimal", 65, JsonValueKind.String)]
    [InlineData("octal", 64, JsonValueKind.Number)]
    [InlineData("octal", 65, JsonValueKind.String)]
    [InlineData("hex", 64, JsonValueKind.Number)]
    [InlineData("hex", 65, JsonValueKind.String)]
    [InlineData("float", 64, JsonValueKind.Number)]
    [InlineData("float", 65, JsonValueKind.String)]
    public void Extract_ANumberOfUpToSixtyFourCharacters_IsConverted_AndALongerOneStaysText(string kind, int length, JsonValueKind expected)
    {
        var scalar = kind switch
        {
            "decimal" => new string('7', length),
            "signed decimal" => "-" + new string('7', length - 1),
            "octal" => "0o" + new string('7', length - 2),
            "hex" => "0x" + new string('F', length - 2),
            _ => "1." + new string('5', length - 2),
        };
        Assert.Equal(length, scalar.Length);

        var section = ScanModuleYaml.Extract(UpToV + scalar + " } }");

        Assert.Null(section.Error);
        var value = section.Modules!["a"].GetProperty("options").GetProperty("v");
        Assert.Equal(expected, value.ValueKind);
        if (expected == JsonValueKind.String)
        {
            Assert.Equal(scalar, value.GetString());
        }
    }

    // ----- Depth: exactly sixteen levels are accepted and seventeen are refused, whatever the style of the nesting -----

    // The root, spec, modules and the entry are four levels; what options holds makes the rest.
    private static string Nested(string style, int levels)
    {
        var below = levels - 4;
        const string upToOptions = "spec:\n  modules:\n    a:\n      options:";
        switch (style)
        {
            case "block mappings":
                var lines = new List<string> { "spec:", "  modules:", "    a:", "      options:" };
                for (var level = 1; level <= below; level++)
                {
                    lines.Add(new string(' ', 6 + (2 * level)) + FormattableString.Invariant($"k{level}:") + (level == below ? " 1" : string.Empty));
                }

                return string.Join('\n', lines);
            case "block sequences":
                return upToOptions + "\n        " + string.Concat(Enumerable.Repeat("- ", below)) + "1";
            case "flow mappings":
                return upToOptions + " " + string.Concat(Enumerable.Repeat("{k: ", below)) + "1" + new string('}', below);
            default:
                return upToOptions + " " + new string('[', below) + "1" + new string(']', below);
        }
    }

    [Theory]
    [InlineData("block mappings", 15, true)]
    [InlineData("block mappings", 16, true)]
    [InlineData("block mappings", 17, false)]
    [InlineData("block mappings", 18, false)]
    [InlineData("block sequences", 15, true)]
    [InlineData("block sequences", 16, true)]
    [InlineData("block sequences", 17, false)]
    [InlineData("block sequences", 18, false)]
    [InlineData("flow mappings", 15, true)]
    [InlineData("flow mappings", 16, true)]
    [InlineData("flow mappings", 17, false)]
    [InlineData("flow mappings", 18, false)]
    [InlineData("flow sequences", 15, true)]
    [InlineData("flow sequences", 16, true)]
    [InlineData("flow sequences", 17, false)]
    [InlineData("flow sequences", 18, false)]
    public void Extract_SixteenLevelsAreAccepted_AndSeventeenAreRefused_ForEveryStyleOfNesting(string style, int levels, bool accepted)
    {
        var section = ScanModuleYaml.Extract(Nested(style, levels));

        Assert.Equal(accepted ? null : TooDeep, section.Error);
        Assert.Equal(accepted, section.Modules is not null);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void Extract_ADocumentThatHasTheKeyAndIsDeeperThanSixteen_IsRefusedAsTooDeep_WhetherOrNotSpecModulesFollows(bool specModulesFollows)
    {
        // The parse stops at the seventeenth level, before it could tell whether spec.modules comes later or never.
        var deep = string.Concat(Enumerable.Range(0, 17).Select(level => new string(' ', 2 * level) + FormattableString.Invariant($"d{level}:\n")));
        var yaml = "other:\n  modules: 1\n" + deep + (specModulesFollows ? "spec:\n  modules:\n    a: { enabled: true }" : string.Empty);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(TooDeep, section.Error);
        Assert.Null(section.Modules);
    }

    [Fact]
    public void Extract_ADocumentThatHasAnAliasAndIsDeeperThanSixteen_IsRefusedAsTooDeep()
    {
        // The depth is judged first: the parse stops at the seventeenth level, and an alias that came before it does not change the answer.
        var yaml = "spec:\n  modules:\n    a: &x { enabled: true }\n    b: *x\n    c: " + new string('[', 20) + "1" + new string(']', 20);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(TooDeep, section.Error);
        Assert.Null(section.Modules);
    }

    [Fact]
    public void Extract_ADeepDocumentWithoutTheKeyModules_IsNeverParsed_SoItIsUntouched()
    {
        var yaml = "recovery:\n  mode: basic\n  a: " + new string('[', 60_000) + new string(']', 60_000);

        var (section, elapsed) = Timed(yaml);

        Assert.Null(section.Error);
        Assert.Null(section.Modules);
        AssertFast(elapsed);
    }

    // ----- The budget: a backstop for whatever else the third-party scanner turns out to cost -----

    [Fact]
    public void Extract_WithAZeroBudget_AnswersTheFixedUnparsableMessage_ForADocumentThatReachesTheParse()
    {
        var yaml = "spec:\n  modules:\n    defender-ti: { enabled: true }";

        // A memo of its own: the same text is read within its budget by another test, and an answer that was kept would hide the refusal.
        var section = ScanModuleYaml.Extract(yaml, TimeSpan.Zero, new ScanModulesMemo());

        Assert.Equal(Unparsable, section.Error);
        Assert.Null(section.Modules);
    }

    [Fact]
    public void Extract_ABudgetThatRunsOutInTheMiddleOfTheParse_AnswersTheFixedUnparsableMessage()
    {
        // The parse of this document takes far longer than a millisecond, so the check is made at more events than the first.
        var section = ScanModuleYaml.Extract(Entries(10_000), TimeSpan.FromMilliseconds(1), new ScanModulesMemo());

        Assert.Equal(Unparsable, section.Error);
        Assert.Null(section.Modules);
    }

    [Fact]
    public void TheProductionBudget_IsExactlyFiveSeconds()
    {
        // Every other test passes a budget of its own, so this is the only one that pins the value the app runs with.
        Assert.True(
            ScanModuleYaml.ParseBudget == TimeSpan.FromSeconds(5),
            FormattableString.Invariant(
                $"The production parse budget is {ScanModuleYaml.ParseBudget.TotalSeconds:N0} s, but the public contract requires exactly 5 s."));
    }

    [Fact]
    public void Extract_TheNormalBudget_ReadsTheSameDocumentsAsBefore()
    {
        var small = "spec:\n  modules:\n    defender-ti: { enabled: true }";

        Assert.Equal(["defender-ti"], ScanModuleYaml.Extract(small).Modules!.Keys);

        // 50 KB is far more than a real manifest, and a slow machine still reads it well within the budget.
        var large = ScanModuleYaml.Extract(Entries(2_000));
        Assert.Null(large.Error);
        Assert.Equal(2_000, large.Modules!.Count);
    }

    [Fact]
    public void Extract_AZeroBudget_IsNotSpentOnADocumentThatDoesNotReachTheParse()
    {
        var withoutTheKey = ScanModuleYaml.Extract("recovery:\n  mode: basic\n  a: [unclosed", TimeSpan.Zero);
        var beyondTheCap = ScanModuleYaml.Extract("spec:\n  modules: {\n# " + new string('x', ManifestService.MaxYamlContentLength), TimeSpan.Zero);

        Assert.Null(withoutTheKey.Error);
        Assert.Null(withoutTheKey.Modules);
        Assert.StartsWith("Manifest content is too long (", beyondTheCap.Error, StringComparison.Ordinal);
    }

    // ----- Gate: the key "modules" in any spelling visible without decoding YAML -----

    // Each template spells the key in another way; the mapping of entries goes where @@ stands.
    public static TheoryData<string> SpellingsOfTheKey =>
    [
        "spec:\n  modules: @@", // block style: the key starts the line
        "spec:\r\n  modules: @@",
        "spec: {modules: @@}", // flow style, right after the brace
        "spec: { modules: @@ }",
        "spec: {region: x, modules: @@}", // after a comma
        "spec: {region: x,modules: @@}", // right after the comma
        "spec:\n  region: x\n  \"modules\": @@", // a double-quoted key
        "spec:\n  'modules': @@", // a single-quoted key
        "{\"spec\": {\"modules\": @@}}", // JSON style
        "{'spec': {'modules': @@}}",
        "spec:\n  ? modules\n  : @@", // a complex key
        "spec:\n  ? \"modules\"\n  : @@",
        "spec:\n  ? 'modules'\n  : @@",
        "spec:\n  ?   modules\n  : @@",
        "spec:\n  ?\n    modules\n  : @@", // the indicator alone on its line
        "spec:\n  modules   : @@", // blanks before the colon
        "spec:\n  modules\t: @@",
        "spec:\n  \"modules\"  : @@",
        "spec:\n  'modules'\t: @@",
        "{spec: {\nmodules: @@}}", // the key right after a line break: the breaks that the parser knows
        "{spec: {\rmodules: @@}}",
        "{spec: {\u0085modules: @@}}",
        "{spec: {\u2028modules: @@}}",
        "{spec: {\u2029modules: @@}}",
    ];

    private const string BadEntries = "{ defender-ti: { enabled: true, mode: bogus } }";
    private const string AliasedEntries = "{ defender-ti: &t { enabled: true }, purview: *t }";

    [Theory]
    [MemberData(nameof(SpellingsOfTheKey))]
    public void TheGate_OpensForEverySpellingOfTheKey_SoABadEntryIsRefusedAsInBlockStyle(string template)
    {
        var yaml = template.Replace("@@", BadEntries, StringComparison.Ordinal);

        Assert.Equal(["defender-ti"], ScanModuleYaml.Extract(yaml).Modules!.Keys);
        Assert.Equal([BadMode], ScanModuleValidation.ValidateManifest(Catalog.Modules, yaml));
    }

    [Theory]
    [MemberData(nameof(SpellingsOfTheKey))]
    public void TheGate_OpensForEverySpellingOfTheKey_SoAnAliasUnderItIsRefused(string template)
    {
        var yaml = template.Replace("@@", AliasedEntries, StringComparison.Ordinal);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(AnchorsRefused, section.Error);
        Assert.Null(section.Modules);
        Assert.Equal([AnchorsRefused], ScanModuleValidation.ValidateManifest(Catalog.Modules, yaml));
    }

    [Theory]
    [InlineData("recovery:\n  mode: basic\n  broken: [unclosed")]
    [InlineData("my-modules:\n  a: [unclosed")]
    [InlineData("modulesX:\n  a: [unclosed")]
    [InlineData("submodules: [unclosed")]
    [InlineData("spec:\n  moduless: [unclosed")]
    [InlineData("spec:\n  module: { a: [unclosed")]
    [InlineData("spec:\n  \"my modules\":\n    a: [unclosed")] // the key is "my modules"
    [InlineData("recovery:\n  mode: modules\n  a: [unclosed")] // the word as a value
    [InlineData("# the modules of this CELL\nrecovery:\n  mode: basic\n  a: [unclosed")] // the word in prose
    [InlineData("recovery:\n  a: { b: \"modules\", c: [unclosed")] // the word as a quoted value
    [InlineData("spec:\n  ?modules: [unclosed")] // a question mark with no blank after it is no complex key
    public void TheGate_StaysClosed_WhenNoKeyIsCalledModules_SoABrokenDocumentIsNeitherParsedNorRefused(string yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);

        Assert.Null(section.Error);
        Assert.Null(section.Modules);
        Assert.Empty(ScanModuleValidation.ValidateManifest(Catalog.Modules, yaml));
    }

    [Theory]
    [InlineData("other:\n  modules:\n    defender-ti: { enabled: true, mode: bogus }")]
    [InlineData("other: { modules: { defender-ti: { enabled: true, mode: bogus } } }")]
    [InlineData("other:\n  modules:\n    defender-ti: &t { enabled: true }\n    purview: *t")]
    [InlineData("spec:\n  other:\n    modules:\n      defender-ti: { enabled: true, mode: bogus }")]
    [InlineData("modules:\n  defender-ti: { enabled: true, mode: bogus }")]
    [InlineData("spec:\n  region: x\nrecovery:\n  modules: { defender-ti: { enabled: true, mode: bogus } }")]
    public void AModulesKeyThatIsNotSpecModules_IsParsedAndReadsAsNoScanSection(string yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);

        Assert.Null(section.Error);
        Assert.Null(section.Modules);
        Assert.Empty(ScanModuleValidation.ValidateManifest(Catalog.Modules, yaml));
    }

    [Theory]
    [InlineData("# modules:\n  a: [unclosed")]
    [InlineData("x: modules:\n  a: [unclosed")]
    [InlineData("spec: { modules: { a: [unclosed } }")]
    public void TheGate_AlsoOpensForAMatchInACommentOrInText_AndTheParseThenRefusesASyntaxError(string yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(Unparsable, section.Error);
        Assert.Null(section.Modules);
    }

    [Fact]
    public void TheGate_OpenedByAMatchInAComment_LeavesAValidDocumentWithoutSpecModulesUntouched()
    {
        var section = ScanModuleYaml.Extract("recovery:\n  mode: basic\n# modules: are explained in the runbook\n  a: &x 1\n  b: *x");

        Assert.Null(section.Error);
        Assert.Null(section.Modules);
    }

    [Theory]
    [InlineData("\"m\\x6fdules\"")] // a YAML escape for the letter o
    [InlineData("\"\\u006dodules\"")]
    [InlineData("\"modul\\x65s\"")]
    public void AnEscapedSpellingOfTheKey_IsNotSeen_ByDesign_SoTheManifestIsUntouched(string key)
    {
        var yaml = "spec:\n  " + key + ":\n    defender-ti: { enabled: true, mode: bogus }";

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(ScanModulesSection.None, section);
        Assert.Empty(ScanModuleValidation.ValidateManifest(Catalog.Modules, yaml));

        // Only the gate is blind to it: once another line opens the gate, the parser reads the key and the entry is judged.
        Assert.Equal([BadMode], ScanModuleValidation.ValidateManifest(Catalog.Modules, yaml + "\n# modules: are explained in the runbook"));
    }

    // The gate reads the text, not the structure: the scalar of a complex key has to follow the question mark. A block scalar (its header comes
    // first, then the line with the word) and a node property (an anchor or a tag comes first) are read by the parser as the key "modules" all the same.
    [Theory]
    [InlineData("? |-\n    modules", BadMode)] // a literal block scalar with the chomping stripped, so that its value is exactly "modules"
    [InlineData("? >-\n    modules", BadMode)] // a folded one
    [InlineData("? &k modules", AnchorsRefused)] // the anchor is what the parser then refuses
    [InlineData("? !!str modules", AnchorsRefused)] // so is the tag
    public void AComplexKeyWhoseScalarDoesNotFollowTheQuestionMark_IsNotSeen_ByDesign_SoTheManifestIsUntouched(string key, string answerOnceTheGateIsOpen)
    {
        var yaml = "spec:\n  " + key + "\n  :\n    defender-ti: { enabled: true, mode: bogus }";

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(ScanModulesSection.None, section);
        Assert.Empty(ScanModuleValidation.ValidateManifest(Catalog.Modules, yaml));

        // Only the gate is blind to it: once another line opens the gate, the parser reads the key and judges the document.
        Assert.Equal([answerOnceTheGateIsOpen], ScanModuleValidation.ValidateManifest(Catalog.Modules, yaml + "\n# modules: are explained in the runbook"));
    }

    [Theory]
    [InlineData("the word and a blank, repeated")]
    [InlineData("the word, then a quarter million blanks")]
    [InlineData("the word, then a quarter million line breaks")]
    [InlineData("the word in quotes, repeated")]
    public void TheGate_CostsLittle_EvenOnATextThatIsNothingButCandidates(string shape)
    {
        var yaml = shape switch
        {
            "the word and a blank, repeated" => string.Concat(Enumerable.Repeat("modules ", 32_000)),
            "the word, then a quarter million blanks" => "modules" + new string(' ', 250_000),
            "the word, then a quarter million line breaks" => "modules" + new string('\n', 250_000),
            _ => string.Concat(Enumerable.Repeat("\"modules\" ", 25_000)),
        };

        var (section, elapsed) = Timed(yaml);

        Assert.Null(section.Error);
        Assert.Null(section.Modules);
        AssertFast(elapsed);
    }

    [Fact]
    public void TheGate_FindsTheKeyAtTheEndOfAnEndlessRunOfCandidates_InUnderThreeSeconds()
    {
        var yaml = "# " + string.Concat(Enumerable.Repeat("modules ", 30_000)) + "\nspec:\n  modules:\n    a: { enabled: true }";

        var (section, elapsed) = Timed(yaml);

        Assert.Equal(["a"], section.Modules!.Keys);
        AssertFast(elapsed);
    }

    [Fact]
    public void TheCap_AppliesAfterTheGate_ForTheFlowSpellingToo()
    {
        var yaml = "spec: { modules: { a: [unclosed }\n# " + new string('x', ManifestService.MaxYamlContentLength);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(
            FormattableString.Invariant($"Manifest content is too long ({yaml.Length:N0} characters; the most is {ManifestService.MaxYamlContentLength:N0})."),
            section.Error);
    }
}
