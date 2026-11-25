using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The memo of the scan entries is reached by every way that the app reads a stored manifest: resolving
/// its scan profile, validating it and validating its text, so that a manifest that is resolved again and again, as one request can ask for with
/// aliases, is read once. The tests count the real readings of a text of their own through the memo of the process, whatever other tests read at
/// the same time, and none asserts a time.
/// </summary>
public sealed class ScanManifestMemoWiringTests
{
    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // A text that no other test has, so that the readings counted are the ones of the test that made it.
    private static string UniqueManifest(string entries = "    defender-ti:\n      enabled: false\n    purview:\n      enabled: true\n    notes: [a, b]\n") =>
        $"# {Guid.NewGuid():N}\nrecovery:\n  mode: basic\nspec:\n  modules:\n{entries}";

    private static ManifestService NewService() =>
        new(new InMemoryManifestSigner(), new InMemoryManifestSealStore(TimeProvider.System), TimeProvider.System, customers: null, scanCatalog: Catalog);

    // What a resolution says, in one line.
    private static string Summary(ScanProfileResolution profile) =>
        string.Join(
            "|",
            profile.Source,
            string.Join(",", profile.Entries.Select(entry => $"{entry.Id}:{entry.Enabled}:{entry.Mode}:{entry.Required}:{entry.Source}:{entry.WillRun}:{entry.SkipReason}")),
            string.Join(",", profile.PassThroughKeys),
            string.Join(",", profile.Warnings));

    [Fact]
    public async Task OneStoredManifest_ResolvedFiftyTimes_IsReadOnce_ByTheFirstResolution()
    {
        // Stored as seeds are, with no check on the way in, so that no reading has been made when the first resolution asks.
        var text = UniqueManifest();
        using var counter = new ExtractionCounter(text);
        var service = NewService();
        service.SeedManifest(new Manifest { Id = "mfst-seeded", CustomerId = "cust-1", Name = "seeded", Version = "1.0.0", TemplateType = "custom", YamlContent = text, IsValid = true });
        Assert.Equal(0, counter.Count);

        var first = Summary(await service.ResolveScanProfileAsync("mfst-seeded", ScanCellTypes.Forensic, Ct));
        Assert.Equal(1, counter.Count);

        for (var call = 0; call < 49; call++)
        {
            Assert.Equal(first, Summary(await service.ResolveScanProfileAsync("mfst-seeded", ScanCellTypes.Forensic, Ct)));
        }

        Assert.Equal(1, counter.Count);
    }

    [Fact]
    public async Task OneStoredManifest_CreatedThenResolvedAndValidatedFiftyTimes_IsReadOnce_AndEveryAnswerIsTheSame()
    {
        var text = UniqueManifest();
        using var counter = new ExtractionCounter(text);
        var service = NewService();
        var manifest = await service.CreateAsync("cust-1", "memo", text, Ct); // checking a new manifest is the one reading

        var profiles = new List<string>();
        var validations = new List<string>();
        for (var call = 0; call < 50; call++)
        {
            profiles.Add(Summary(await service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct)));
            var validation = JsonSerializer.Serialize(await service.ValidateAsync(manifest.Id, Ct));
            validations.Add(validation[..validation.IndexOf("\"validatedAt\"", StringComparison.OrdinalIgnoreCase)]);
        }

        Assert.Equal(1, counter.Count);
        Assert.Single(profiles.Distinct());
        Assert.Single(validations.Distinct());
        Assert.StartsWith("overrides|", profiles[0], StringComparison.Ordinal);
        Assert.Contains("notes", profiles[0], StringComparison.Ordinal); // a key that is no scan module passes through
    }

    [Fact]
    public void ValidatingTheTextOfOneManifestFiftyTimes_ReadsItOnce_AndEveryAnswerIsTheSame()
    {
        var text = UniqueManifest("    defender-ti:\n      enabled: false\n      mode: nonsense\n");
        using var counter = new ExtractionCounter(text);

        var answers = Enumerable.Range(0, 50).Select(_ => string.Join("|", ScanModuleValidation.ValidateManifest(Catalog.Modules, text))).ToList();

        Assert.Equal(1, counter.Count);
        Assert.Equal("Module 'defender-ti': mode must be 'gate' or 'advisory'", Assert.Single(answers.Distinct()));
    }

    [Fact]
    public async Task TwoStoredManifestsWithTheSameText_AreReadOnce_BecauseTheMemoKnowsTextsAndNotIds()
    {
        var text = UniqueManifest();
        using var counter = new ExtractionCounter(text);
        var service = NewService();

        var first = await service.CreateAsync("cust-1", "one", text, Ct);
        var second = await service.CreateAsync("cust-2", "two", text, Ct);
        var firstProfile = await service.ResolveScanProfileAsync(first.Id, ScanCellTypes.Analytics, Ct);
        var secondProfile = await service.ResolveScanProfileAsync(second.Id, ScanCellTypes.Analytics, Ct);

        Assert.NotEqual(first.Id, second.Id);
        Assert.Equal(Summary(firstProfile), Summary(secondProfile));
        Assert.Equal(1, counter.Count);
    }

    [Fact]
    public async Task ATextThatIsRefused_IsRefusedInTheSameWordsEveryTime_AndReadOnce()
    {
        var text = UniqueManifest("    defender-ti: &a { enabled: true }\n    other: *a\n");
        using var counter = new ExtractionCounter(text);
        var service = NewService();
        var manifest = await service.CreateAsync("cust-1", "refused", text, Ct);

        var messages = new List<string>();
        for (var call = 0; call < 20; call++)
        {
            var refusal = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct));
            messages.Add(refusal.Message);
        }

        Assert.Equal(1, counter.Count);
        Assert.Contains(ScanModuleYaml.AnchorsRefused, Assert.Single(messages.Distinct()), StringComparison.Ordinal);
    }

    [Fact]
    public async Task AnotherTextIsAnotherReading_SoAManifestThatWasEditedIsNotAnsweredWithTheOldAnswer()
    {
        var service = NewService();
        var before = UniqueManifest("    purview:\n      enabled: true\n");
        var after = before.Replace("enabled: true", "enabled: false", StringComparison.Ordinal);
        using var counterBefore = new ExtractionCounter(before);
        using var counterAfter = new ExtractionCounter(after);

        var oldManifest = await service.CreateAsync("cust-1", "before", before, Ct);
        var newManifest = await service.CreateAsync("cust-1", "after", after, Ct);
        var oldProfile = await service.ResolveScanProfileAsync(oldManifest.Id, ScanCellTypes.Forensic, Ct);
        var newProfile = await service.ResolveScanProfileAsync(newManifest.Id, ScanCellTypes.Forensic, Ct);

        Assert.True(oldProfile.Entries.Single(entry => entry.Id == "purview").Enabled);
        Assert.False(newProfile.Entries.Single(entry => entry.Id == "purview").Enabled);
        Assert.Equal((1, 1), (counterBefore.Count, counterAfter.Count));
    }
}
