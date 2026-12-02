using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The scenario resolver: a pure port of the PowerShell <c>Resolve-Scenario</c>.
/// Every golden <c>scenario.*.json</c> that was exported from the PowerShell resolver must equal what this one gives for the same scenario, CELL
/// type and manifest, member for member and row for row. The cases the goldens do not hold (a disabled module, a module that is not in the catalog,
/// a licence that needs an opt-in, a pre-flight that fails, an explicit entry that conflicts) were run through the PowerShell resolver once and are
/// written out here, so the two resolvers cannot drift apart on them either.
/// </summary>
public sealed class ScenarioResolverParityTests
{
    private static readonly JsonSerializerOptions Web = new(JsonSerializerDefaults.Web);

    private static ScenarioResolver Resolver()
    {
        var catalog = StageFixtures.Service();
        return new ScenarioResolver(catalog, new StageProfileResolver(catalog, new ScanCatalogService(StageFixtures.ScanEngines)));
    }

    private static JsonElement Json(string text)
    {
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }

    // A template read straight from the seed file with JsonDocument, never through the service, so a reader that loses an entry fails the parity too.
    private static ScenarioTemplate Template(string id)
    {
        var root = StageFixtures.ReadFile(Path.Combine(StageSourceCatalog.Scenarios, id + ".json"));
        var stages = root.GetProperty("stages");
        var entries = new List<ScenarioEntry>();
        foreach (var stage in StageNames.All.Where(name => stages.TryGetProperty(name, out _)))
        {
            entries.AddRange(stages.GetProperty(stage).GetProperty("modules").EnumerateObject()
                .OrderBy(module => module.Name, StringComparer.Ordinal)
                .Select(module => new ScenarioEntry(stage, module.Name, module.Value)));
        }

        var defaults = root.GetProperty("defaults");
        return new ScenarioTemplate
        {
            Id = root.GetProperty("id").GetString()!,
            Title = root.GetProperty("title").GetString()!,
            Purpose = root.GetProperty("purpose").GetString()!,
            AppliesTo = [.. root.GetProperty("appliesTo").EnumerateArray().Select(value => value.GetString()!)],
            Entries = entries,
            Defaults = new ScenarioDefaults(
                defaults.TryGetProperty("schedule", out var schedule) ? schedule.GetProperty("frequency").GetString() : null,
                defaults.TryGetProperty("restore", out var restore) ? restore.GetProperty("recoveryPoint").GetProperty("tierPreference").GetString() : null),
            Docs = [.. root.GetProperty("docs").EnumerateArray().Select(value => value.GetString()!)],
        };
    }

    private static ScenarioTemplate Custom(string[] appliesTo, params (string Stage, string Id, string Entry)[] entries) => new()
    {
        Id = "custom-check",
        Title = "Custom check",
        Purpose = "A scenario a test made.",
        AppliesTo = appliesTo,
        Entries = [.. entries.Select(item => new ScenarioEntry(item.Stage, item.Id, Json(item.Entry))).OrderBy(item => StageNames.OrderOf(item.Stage)).ThenBy(item => item.Id, StringComparer.Ordinal)],
        Defaults = new ScenarioDefaults(ScenarioFrequencies.Monthly, null),
        Docs = [],
    };

    private static StageEntries Entries(string manifest) => StageEntries.FromDocument(StageFixtures.ReadFile(Path.Combine(StageFixtures.Manifests, manifest + ".json")));

    private static IReadOnlyList<ScenarioPreflightResult> Preflight(string name) =>
    [
        .. StageFixtures.ReadFile(Path.Combine(StageFixtures.Root, "preflight", name + ".json")).EnumerateArray()
            .Select(item => new ScenarioPreflightResult(item.GetProperty("id").GetString()!, item.GetProperty("ok").GetBoolean(), item.GetProperty("kind").GetString(), item.GetProperty("message").GetString())),
    ];

    private static ScenarioDiffRow DiffOf(ScenarioResolution resolution, string module) => resolution.Diff.Single(row => row.Module == module);

    private static ScenarioPlanRow PlanOf(ScenarioResolution resolution, string module) => resolution.Plan.Rows.Single(row => row.Id == module);

    private static string Unverified(string module, string prerequisite) => $"Module '{module}' prerequisite '{prerequisite}' is unverified; the drill-time pre-flight decides.";

    // ----- The goldens of the PowerShell resolver -----

    private static (string Scenario, string CellType, string Manifest)[] GoldenKeys() =>
    [
        .. Directory.EnumerateFiles(StageFixtures.Expected, "scenario.*.json").Order(StringComparer.Ordinal)
            .Select(file => Path.GetFileNameWithoutExtension(file).Split('.'))
            .Select(parts => (Scenario: parts[1], CellType: parts[2], Manifest: parts[3])),
    ];

    public static TheoryData<string, string, string> Goldens()
    {
        var data = new TheoryData<string, string, string>();
        foreach (var (scenario, cellType, manifest) in GoldenKeys())
        {
            data.Add(scenario, cellType, manifest);
        }

        return data;
    }

    [Fact]
    public void TheGoldens_CoverTheFiveSeedsForFiveCellTypesAndTwoManifests()
    {
        var keys = GoldenKeys();
        var seeds = Directory.EnumerateFiles(StageSourceCatalog.Scenarios, "*.json").Select(file => Path.GetFileNameWithoutExtension(file)).Order(StringComparer.Ordinal).ToArray();

        Assert.Equal(50, keys.Length);
        Assert.Equal(5, seeds.Length);
        Assert.Equal(seeds, keys.Select(key => key.Scenario).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal));
        Assert.Equal(ScanCellTypes.All.Order(StringComparer.Ordinal), keys.Select(key => key.CellType).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal));
        Assert.Equal(["empty", "explicit-entries"], keys.Select(key => key.Manifest).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal));
        Assert.Equal(5 * 5 * 2, keys.Distinct().Count());
    }

    [Theory]
    [MemberData(nameof(Goldens))]
    public void EveryGolden_EqualsTheResolutionOfThePowerShellResolver(string scenario, string cellType, string manifest)
    {
        var golden = StageFixtures.ReadFile(Path.Combine(StageFixtures.Expected, $"scenario.{scenario}.{cellType}.{manifest}.json"));

        var resolution = Resolver().Resolve(Template(scenario), cellType, Entries(manifest));

        var difference = FirstDifference(golden, JsonSerializer.SerializeToElement(resolution, Web), "$");
        Assert.True(difference is null, difference);
    }

    [Fact]
    public void ARepeatedResolution_IsByteIdentical_AndHoldsNoTimestamp()
    {
        var template = Template("compliance-audit-drill");

        var first = JsonSerializer.Serialize(Resolver().Resolve(template, ScanCellTypes.ValidationTwin, Entries("explicit-entries")), Web);
        var second = JsonSerializer.Serialize(Resolver().Resolve(template, ScanCellTypes.ValidationTwin, Entries("explicit-entries")), Web);

        Assert.Equal(first, second);
        Assert.Equal(ScenarioResolution.CurrentSchemaVersion, JsonDocument.Parse(first).RootElement.GetProperty("schemaVersion").GetInt32());
        Assert.DoesNotMatch(@"\d{4}-\d{2}-\d{2}T", first);
    }

    // ----- Precedence: the default, then the scenario, then an explicit manifest entry -----

    [Fact]
    public void AnExplicitEntryThatDiffers_IsAConflict_ItWins_AndTheRowStaysAsTheManifestSaysIt()
    {
        var resolution = Resolver().Resolve(Template("compliance-audit-drill"), ScanCellTypes.ValidationTwin, Entries("conflicting"));

        var row = Assert.Single(resolution.Diff, candidate => candidate.Change == ScenarioChanges.Conflict);
        Assert.Equal(("integrity", "filesystem-check", ScenarioReasons.ExplicitManifestEntry), (row.Stage, row.Module, row.Reason));
        Assert.False(row.Before.Enabled);
        Assert.False(row.After.Enabled);
        Assert.Equal(StageProfileSources.Manifest, row.Before.Source);
        Assert.Equal(StageProfileSources.Manifest, row.After.Source);
        Assert.Equal(StageProfileReasons.Disabled, row.After.Reason);
        var plan = PlanOf(resolution, "filesystem-check");
        Assert.False(plan.WillRun);
        Assert.Equal(StageProfileReasons.Disabled, plan.SkipReason);
    }

    [Fact]
    public void AnExplicitEntryThatTheScenarioAgreesWith_IsUnchanged_AndTheRowCarriesTheSourceManifest()
    {
        var template = Custom([ScanCellTypes.ValidationTwin], ("protect", "restore-readiness", """{"enabled": false}"""), ("score", "evidence-export", """{"enabled": true}"""), ("protect", "unknown-module", """{"enabled": true}"""));

        var resolution = Resolver().Resolve(template, ScanCellTypes.ValidationTwin, Entries("explicit-entries"));

        Assert.Equal(ScenarioChanges.Unchanged, DiffOf(resolution, "restore-readiness").Change);
        var licence = DiffOf(resolution, "evidence-export");
        Assert.Equal(ScenarioChanges.Unchanged, licence.Change);
        Assert.True(licence.After.Enabled);
        Assert.Equal(StageProfileSources.Manifest, licence.After.Source);
        Assert.True(PlanOf(resolution, "evidence-export").WillRun);
        Assert.Equal(11, resolution.Plan.Summary.Run);
        Assert.Equal(22, resolution.Plan.Summary.Skipped);
        Assert.Equal(6, resolution.Plan.Summary.UnverifiedPrerequisites);
        Assert.Equal(1, resolution.Plan.Summary.NotApplied);
        Assert.Equal(
            [
                Unverified("defender-posture", "defender-reader"),
                Unverified("defender-storage-scan", "storage-defender-plan"),
                Unverified("evidence-export", "export-destination"),
                Unverified("recovery-consistency", "baseline-config"),
                Unverified("smoke-test-runner", "smoke-tests"),
                Unverified("vault-immutability", "vault-reader"),
            ],
            resolution.Warnings);
    }

    // ----- Each change, with its reason -----

    [Fact]
    public void ChangedAndUnchanged_AreToldByWhatTheScenarioSaysComparedWithTheDefault()
    {
        var template = Custom(
            [ScanCellTypes.ValidationTwin],
            ("protect", "vault-immutability", """{"enabled": false}"""),
            ("protect", "restore-readiness", """{"enabled": true, "mode": "gate"}"""),
            ("integrity", "filesystem-check", """{"enabled": true, "mode": "gate", "required": true}"""),
            ("integrity", "vm-boot-health", """{"enabled": true}"""));

        var resolution = Resolver().Resolve(template, ScanCellTypes.ValidationTwin);

        Assert.Equal(["restore-readiness", "vault-immutability", "filesystem-check", "vm-boot-health"], resolution.Diff.Select(row => row.Module));
        var changed = DiffOf(resolution, "restore-readiness");
        Assert.Equal(ScenarioChanges.Changed, changed.Change);
        Assert.Equal((true, ScanModes.Advisory, false, StageProfileSources.Default, (string?)null), (changed.Before.Enabled, changed.Before.Mode, changed.Before.Required, changed.Before.Source, changed.Before.Reason));
        Assert.Equal((true, ScanModes.Gate, false, ScenarioRowSources.Scenario, (string?)null), (changed.After.Enabled, changed.After.Mode, changed.After.Required, changed.After.Source, changed.After.Reason));
        var stronger = DiffOf(resolution, "filesystem-check");
        Assert.Equal(ScenarioChanges.Changed, stronger.Change);
        Assert.Equal((ScanModes.Gate, true), (stronger.After.Mode, stronger.After.Required));
        var same = DiffOf(resolution, "vault-immutability");
        Assert.Equal(ScenarioChanges.Unchanged, same.Change);
        Assert.Equal(ScenarioRowSources.Scenario, same.After.Source);
        Assert.Equal(StageProfileReasons.Disabled, same.After.Reason);
        Assert.Equal(15, same.After.Options["timeoutMinutes"].GetInt32());
        var planned = DiffOf(resolution, "vm-boot-health");
        Assert.Equal((ScenarioChanges.NotApplied, ScenarioReasons.NotAvailable("planned")), (planned.Change, planned.Reason));
        Assert.Equal(StageProfileSources.Default, planned.After.Source);
        Assert.False(planned.After.Enabled);
        Assert.Equal((8, 25, 3, 1), (resolution.Plan.Summary.Run, resolution.Plan.Summary.Skipped, resolution.Plan.Summary.UnverifiedPrerequisites, resolution.Plan.Summary.NotApplied));
        Assert.Equal((8, 5, 20), (resolution.Plan.Summary.ByBillingModel.Episodic, resolution.Plan.Summary.ByBillingModel.Standing, resolution.Plan.Summary.ByBillingModel.None));
        Assert.Equal(3, resolution.Warnings.Count);
    }

    [Fact]
    public void ADefaultThatIsOnAndTheScenarioSwitchesOff_IsDisabled_AndAnOffModuleItSwitchesOnIsAdded()
    {
        var template = Custom([ScanCellTypes.ValidationTwin], ("protect", "restore-readiness", """{"enabled": false}"""), ("protect", "vault-cmk", """{"enabled": true}"""));

        var resolution = Resolver().Resolve(template, ScanCellTypes.ValidationTwin);

        var disabled = DiffOf(resolution, "restore-readiness");
        Assert.Equal(ScenarioChanges.Disabled, disabled.Change);
        Assert.True(disabled.Before.Enabled);
        Assert.False(disabled.After.Enabled);
        Assert.Equal((ScenarioRowSources.Scenario, StageProfileReasons.Disabled), (disabled.After.Source, disabled.After.Reason));
        Assert.Null(disabled.Reason);
        var added = DiffOf(resolution, "vault-cmk");
        Assert.Equal(ScenarioChanges.Added, added.Change);
        Assert.False(added.Before.Enabled);
        Assert.True(added.After.Enabled);
        Assert.Equal(ScenarioRowSources.Scenario, added.After.Source);
        Assert.True(PlanOf(resolution, "vault-cmk").WillRun);
        Assert.False(PlanOf(resolution, "restore-readiness").WillRun);
    }

    [Fact]
    public void AModuleThatIsNotInTheCatalog_IsNotApplied_WithARowThatSaysSo()
    {
        var template = Custom([ScanCellTypes.ValidationTwin], ("protect", "unknown-module", """{"enabled": true}"""));

        var resolution = Resolver().Resolve(template, ScanCellTypes.ValidationTwin);

        var row = Assert.Single(resolution.Diff);
        Assert.Equal((ScenarioChanges.NotApplied, ScenarioReasons.NotInCatalog, "protect"), (row.Change, row.Reason, row.Stage));
        Assert.Equal((false, (string?)null, false, ScenarioRowSources.NotInCatalog, (string?)null), (row.Before.Enabled, row.Before.Mode, row.Before.Required, row.Before.Source, row.Before.Reason));
        Assert.Empty(row.Before.Options);
        Assert.Equal((false, (string?)null, ScenarioRowSources.NotInCatalog), (row.After.Enabled, row.After.Mode, row.After.Source));
        Assert.DoesNotContain(resolution.Plan.Rows, plan => plan.Id == "unknown-module");
    }

    [Fact]
    public void ALicenceThatNeedsAnOptIn_IsNeverAdded_WithoutAnExplicitEntry_AndTheModuleStaysOff()
    {
        var template = Custom([ScanCellTypes.ValidationTwin], ("score", "evidence-export", """{"enabled": true}"""));

        var resolution = Resolver().Resolve(template, ScanCellTypes.ValidationTwin);

        var row = Assert.Single(resolution.Diff);
        Assert.Equal((ScenarioChanges.NotApplied, ScenarioReasons.LicenceOptInRequired), (row.Change, row.Reason));
        Assert.False(row.After.Enabled);
        Assert.Equal(StageProfileSources.Default, row.After.Source);
        var plan = PlanOf(resolution, "evidence-export");
        Assert.False(plan.WillRun);
        Assert.Equal(StageProfileReasons.Disabled, plan.SkipReason);
        Assert.Empty(plan.Prerequisites);
        Assert.Equal(("standing", "report", ScenarioEstimates.MeteredAfterRun), (plan.EstimatedCost.Model, plan.EstimatedCost.Unit, plan.EstimatedCost.Estimate));
        Assert.Equal((8, 25, 3, 1), (resolution.Plan.Summary.Run, resolution.Plan.Summary.Skipped, resolution.Plan.Summary.UnverifiedPrerequisites, resolution.Plan.Summary.NotApplied));
    }

    [Fact]
    public void ThreeEntriesAgainstNoManifest_GiveTheSummaryThePowerShellResolverGave()
    {
        var template = Custom([ScanCellTypes.ValidationTwin], ("protect", "restore-readiness", """{"enabled": false}"""), ("protect", "unknown-module", """{"enabled": true}"""), ("score", "evidence-export", """{"enabled": true}"""));

        var resolution = Resolver().Resolve(template, ScanCellTypes.ValidationTwin);

        Assert.Equal([ScenarioChanges.Disabled, ScenarioChanges.NotApplied, ScenarioChanges.NotApplied], resolution.Diff.Select(row => row.Change));
        Assert.Equal([null, ScenarioReasons.NotInCatalog, ScenarioReasons.LicenceOptInRequired], resolution.Diff.Select(row => row.Reason));
        Assert.Equal((7, 26, 2, 2), (resolution.Plan.Summary.Run, resolution.Plan.Summary.Skipped, resolution.Plan.Summary.UnverifiedPrerequisites, resolution.Plan.Summary.NotApplied));
        Assert.Equal([new ScenarioSuggestion(ScenarioSuggestionPaths.ScheduleFrequency, ScenarioFrequencies.Monthly)], resolution.Suggestions);
        Assert.Equal([Unverified("defender-posture", "defender-reader"), Unverified("defender-storage-scan", "storage-defender-plan")], resolution.Warnings);
    }

    [Fact]
    public void AnUnavailableModule_IsNeverEnabled_EvenWhenTheScenarioSwitchesItOn()
    {
        var template = Custom([ScanCellTypes.ValidationTwin], ("deploy", "isolated-reip", """{"enabled": true}"""), ("score", "score-trend", """{"enabled": true}"""));

        var resolution = Resolver().Resolve(template, ScanCellTypes.ValidationTwin);

        Assert.Equal(ScenarioReasons.NotAvailable("in-development"), DiffOf(resolution, "isolated-reip").Reason);
        Assert.Equal(ScenarioReasons.NotAvailable("planned"), DiffOf(resolution, "score-trend").Reason);
        Assert.All(resolution.Diff, row => Assert.Equal(ScenarioChanges.NotApplied, row.Change));
        Assert.All(["isolated-reip", "score-trend"], module => Assert.False(PlanOf(resolution, module).WillRun));
    }

    // ----- The pre-flight -----

    [Fact]
    public void APreflightThatSaysNotOk_MakesTheModuleNotApplied_AndTheRowCarriesWhatItSaid()
    {
        var resolution = Resolver().Resolve(Template("compliance-audit-drill"), ScanCellTypes.ValidationTwin, StageEntries.None, Preflight("blocked"));

        var row = DiffOf(resolution, "recovery-consistency");
        Assert.Equal((ScenarioChanges.NotApplied, ScenarioReasons.PrerequisiteUnmet), (row.Change, row.Reason));
        var plan = PlanOf(resolution, "recovery-consistency");
        Assert.False(plan.WillRun);
        Assert.Equal(StageProfileReasons.Disabled, plan.SkipReason);
        var prerequisite = Assert.Single(plan.Prerequisites);
        Assert.Equal(new ScenarioPrerequisite("recovery-consistency", "customer-config", false, "The consistency baseline is missing.", null), prerequisite);
        Assert.Equal((15, 18, 7, 8), (resolution.Plan.Summary.Run, resolution.Plan.Summary.Skipped, resolution.Plan.Summary.UnverifiedPrerequisites, resolution.Plan.Summary.NotApplied));
        Assert.Equal(7, resolution.Warnings.Count);
    }

    [Fact]
    public void APreflightThatSaysOk_AddsTheModule_AndItsPrerequisiteIsNoLongerUnverified()
    {
        var resolution = Resolver().Resolve(Template("compliance-audit-drill"), ScanCellTypes.ValidationTwin, StageEntries.None, Preflight("all-pass"));

        Assert.Equal(ScenarioChanges.Added, DiffOf(resolution, "recovery-consistency").Change);
        var plan = PlanOf(resolution, "recovery-consistency");
        Assert.True(plan.WillRun);
        Assert.Null(plan.SkipReason);
        Assert.Equal(new ScenarioPrerequisite("recovery-consistency", "customer-config", true, "The consistency baseline is available.", null), Assert.Single(plan.Prerequisites));
        Assert.Equal((16, 17, 7, 7), (resolution.Plan.Summary.Run, resolution.Plan.Summary.Skipped, resolution.Plan.Summary.UnverifiedPrerequisites, resolution.Plan.Summary.NotApplied));
        Assert.DoesNotContain(resolution.Warnings, warning => warning.Contains("'recovery-consistency'", StringComparison.Ordinal));
    }

    [Fact]
    public void AnUnverifiedPrerequisite_KeepsTheModuleEnabled_SaysSo_AndAddsOneWarning()
    {
        var resolution = Resolver().Resolve(Template("scheduled-validation-drill"), ScanCellTypes.ValidationTwin);

        var plan = PlanOf(resolution, "smoke-test-runner");
        Assert.True(plan.WillRun);
        var prerequisite = Assert.Single(plan.Prerequisites);
        Assert.Equal(new ScenarioPrerequisite("smoke-tests", "customer-config", null, ScenarioReasons.Unverified, null), prerequisite);
        Assert.Contains(Unverified("smoke-test-runner", "smoke-tests"), resolution.Warnings);
        Assert.Equal(resolution.Warnings.Order(StringComparer.Ordinal), resolution.Warnings);
        Assert.Equal(resolution.Warnings.Distinct(StringComparer.Ordinal), resolution.Warnings);
        Assert.Equal(resolution.Plan.Rows.Sum(row => row.Prerequisites.Count(item => item.Ok is null)), resolution.Plan.Summary.UnverifiedPrerequisites);
    }

    // ----- The CELL type -----

    [Fact]
    public void ACellTypeTheScenarioIsNotFor_IsNotApplicable_AndEveryRowIsNotAppliedForThatReason()
    {
        var template = Template("compliance-audit-drill");

        var resolution = Resolver().Resolve(template, ScanCellTypes.Analytics);

        Assert.False(resolution.Applicable);
        Assert.Equal(template.Entries.Count, resolution.Diff.Count);
        Assert.All(resolution.Diff, row => Assert.Equal((ScenarioChanges.NotApplied, ScenarioReasons.CellTypeNotApplicable), (row.Change, row.Reason)));
        Assert.Equal(template.Entries.Count, resolution.Plan.Summary.NotApplied);
        Assert.All(resolution.Diff, row => Assert.Equal(row.Before.Enabled, row.After.Enabled));
        Assert.Equal(ScanCellTypes.Analytics, resolution.CellType);
    }

    [Fact]
    public void TheCellTypeIsReadAnyCase_AndAnUnknownOneIsRefusedByName()
    {
        var template = Template("ransomware-response");

        Assert.Equal(ScanCellTypes.Forensic, Resolver().Resolve(template, "  FORENSIC ").CellType);
        var refusal = Assert.Throws<ArgumentException>(() => Resolver().Resolve(template, "recovery-twin"));
        Assert.Equal("cellType", refusal.ParamName);
        Assert.Contains("Unknown CELL type 'recovery-twin'", ServiceErrors.MessageOf(refusal), StringComparison.Ordinal);
        Assert.Throws<ArgumentException>(() => Resolver().Resolve(template, " "));
    }

    [Fact]
    public void TheSuggestions_AreTheDefaultsOfTheScenario_WithTheirManifestPath_AndNothingIsApplied()
    {
        var resolution = Resolver().Resolve(Template("compliance-audit-drill"), ScanCellTypes.ValidationTwin);

        Assert.Equal(
            [new ScenarioSuggestion(ScenarioSuggestionPaths.ScheduleFrequency, "quarterly"), new ScenarioSuggestion(ScenarioSuggestionPaths.TierPreference, "vault")],
            resolution.Suggestions);
        var none = Resolver().Resolve(Custom([ScanCellTypes.ValidationTwin], ("protect", "restore-readiness", """{"enabled": true}""")) with { Defaults = new ScenarioDefaults(null, null) }, ScanCellTypes.ValidationTwin);
        Assert.Empty(none.Suggestions);
    }

    // ----- What the resolver refuses -----

    [Fact]
    public void ADuplicatePreflightResult_AnUnsafeId_AndAManifestThatBreaksARule_AreRefused()
    {
        var template = Template("ransomware-response");
        var twice = new[] { new ScenarioPreflightResult("filesystem-check", true), new ScenarioPreflightResult("filesystem-check", false) };
        var unsafeId = new[] { new ScenarioPreflightResult("Filesystem Check", true) };
        using var bad = JsonDocument.Parse("""{"spec":{"modules":{"restore-readiness":{"enabled":true,"bogus":1}}}}""");

        Assert.Contains("'filesystem-check' is listed more than once", ServiceErrors.MessageOf(Assert.Throws<ArgumentException>(() => Resolver().Resolve(template, ScanCellTypes.Forensic, null, twice))), StringComparison.Ordinal);
        Assert.Contains("needs a token id", ServiceErrors.MessageOf(Assert.Throws<ArgumentException>(() => Resolver().Resolve(template, ScanCellTypes.Forensic, null, unsafeId))), StringComparison.Ordinal);
        Assert.Contains("unknown key 'bogus'", ServiceErrors.MessageOf(Assert.Throws<ArgumentException>(() => Resolver().Resolve(template, ScanCellTypes.Forensic, StageEntries.FromDocument(bad.RootElement)))), StringComparison.Ordinal);
        Assert.Throws<ArgumentNullException>(() => Resolver().Resolve(null!, ScanCellTypes.Forensic));
    }

    // ----- Comparison with a golden -----

    // The first difference of two JSON values, as a path and what each side holds; null when they are equal. A string is compared by its value, so
    // two spellings of one escape are the same string, and an object by its members, in any order.
    internal static string? FirstDifference(JsonElement want, JsonElement got, string path)
    {
        if (want.ValueKind != got.ValueKind)
        {
            return $"{path}: expected {want.ValueKind} {want.GetRawText()} but was {got.ValueKind} {got.GetRawText()}";
        }

        switch (want.ValueKind)
        {
            case JsonValueKind.Object:
                var wantNames = want.EnumerateObject().Select(member => member.Name).Order(StringComparer.Ordinal).ToArray();
                var gotNames = got.EnumerateObject().Select(member => member.Name).Order(StringComparer.Ordinal).ToArray();
                if (!wantNames.SequenceEqual(gotNames, StringComparer.Ordinal))
                {
                    return $"{path}: expected the members [{string.Join(", ", wantNames)}] but it has [{string.Join(", ", gotNames)}]";
                }

                return wantNames.Select(name => FirstDifference(want.GetProperty(name), got.GetProperty(name), $"{path}.{name}")).FirstOrDefault(difference => difference is not null);
            case JsonValueKind.Array:
                if (want.GetArrayLength() != got.GetArrayLength())
                {
                    return $"{path}: expected {want.GetArrayLength()} items but it has {got.GetArrayLength()}";
                }

                return want.EnumerateArray().Zip(got.EnumerateArray()).Select((pair, index) => FirstDifference(pair.First, pair.Second, $"{path}[{index}]")).FirstOrDefault(difference => difference is not null);
            case JsonValueKind.String:
                return string.Equals(want.GetString(), got.GetString(), StringComparison.Ordinal) ? null : $"{path}: expected \"{want.GetString()}\" but was \"{got.GetString()}\"";
            default:
                return string.Equals(want.GetRawText(), got.GetRawText(), StringComparison.Ordinal) ? null : $"{path}: expected {want.GetRawText()} but was {got.GetRawText()}";
        }
    }
}
