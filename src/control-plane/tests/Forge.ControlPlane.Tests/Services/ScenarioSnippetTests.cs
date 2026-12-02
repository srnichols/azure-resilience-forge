using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>The copy-only YAML that the Designer builds from a scenario resolution.</summary>
public sealed class ScenarioSnippetTests
{
    [Fact]
    public void Build_WritesOnlyApplicableChangesInManifestSectionsWithTheScenarioReference()
    {
        var resolution = Resolution(
            Diff(ScoreStages.Protect, "vault-check", ScenarioChanges.Added, ScenarioReasons.Unverified),
            Diff(ScoreStages.Integrity, "filesystem-check", ScenarioChanges.Disabled),
            Diff(ScoreStages.Functional, "smoke-test-runner", ScenarioChanges.Conflict, ScenarioReasons.ExplicitManifestEntry),
            Diff(ScoreStages.Score, "score-trend", ScenarioChanges.NotApplied, ScenarioReasons.CellTypeNotApplicable));

        var snippet = ScenarioSnippet.Build(resolution);

        Assert.Contains("spec:\n  scenario:\n    id: scenario-check\n", snippet, StringComparison.Ordinal);
        Assert.Contains("  modules:\n    vault-check:\n      enabled: true\n      mode: gate\n      required: true\n", snippet, StringComparison.Ordinal);
        Assert.Contains("  validation:\n    integrity:\n      filesystem-check:\n        enabled: false\n", snippet, StringComparison.Ordinal);
        Assert.DoesNotContain("smoke-test-runner", snippet, StringComparison.Ordinal);
        Assert.DoesNotContain("score-trend", snippet, StringComparison.Ordinal);
        Assert.DoesNotContain("explicit-manifest-entry", snippet, StringComparison.Ordinal);
        Assert.DoesNotContain("unverified", snippet, StringComparison.Ordinal);
    }

    [Fact]
    public void Build_PutsFunctionalEntriesUnderValidationAndSortsByStageThenId()
    {
        var resolution = Resolution(
            Diff(ScoreStages.Functional, "z-functional", ScenarioChanges.Added),
            Diff(ScoreStages.Protect, "z-protect", ScenarioChanges.Added),
            Diff(ScoreStages.Protect, "a-protect", ScenarioChanges.Changed),
            Diff(ScoreStages.Functional, "a-functional", ScenarioChanges.Disabled));

        var snippet = ScenarioSnippet.Build(resolution);

        Assert.True(snippet.IndexOf("a-protect:", StringComparison.Ordinal) < snippet.IndexOf("z-protect:", StringComparison.Ordinal));
        Assert.Contains("  validation:\n    functional:\n      a-functional:\n        enabled: false\n      z-functional:\n", snippet, StringComparison.Ordinal);
        Assert.EndsWith("\n", snippet, StringComparison.Ordinal);
    }

    [Fact]
    public void HasChanges_IsFalseWhenEveryDiffRowIsExcluded()
    {
        var resolution = Resolution(
            Diff(ScoreStages.Protect, "unchanged", ScenarioChanges.Unchanged),
            Diff(ScoreStages.Integrity, "conflict", ScenarioChanges.Conflict, ScenarioReasons.ExplicitManifestEntry),
            Diff(ScoreStages.Score, "not-applied", ScenarioChanges.NotApplied, ScenarioReasons.NotInCatalog));

        Assert.False(ScenarioSnippet.HasChanges(resolution));
        Assert.DoesNotContain("  modules:", ScenarioSnippet.Build(resolution), StringComparison.Ordinal);
        Assert.DoesNotContain("  validation:", ScenarioSnippet.Build(resolution), StringComparison.Ordinal);
    }

    public static TheoryData<string, string> ScenarioCellTypes()
    {
        var cases = new TheoryData<string, string>();
        foreach (var scenario in Directory.EnumerateFiles(StageSourceCatalog.Scenarios, "*.json").Select(file => Path.GetFileNameWithoutExtension(file)).Order(StringComparer.Ordinal))
        {
            foreach (var cellType in ScanCellTypes.All)
            {
                cases.Add(scenario, cellType);
            }
        }

        return cases;
    }

    [Theory]
    [MemberData(nameof(ScenarioCellTypes))]
    public async Task Build_RoundTripsEverySeedAndCellTypeThroughTheExistingStageEntryReader(string scenarioId, string cellType)
    {
        var catalog = StageFixtures.Service();
        var profiles = new StageProfileResolver(catalog, new ScanCatalogService(StageFixtures.ScanEngines));
        var scenarios = new ScenarioService(StageSourceCatalog.Scenarios, catalog, new ScenarioResolver(catalog, profiles), profiles, () => throw new InvalidOperationException("No stored manifest is needed."));
        var template = await scenarios.GetAsync(scenarioId, TestContext.Current.CancellationToken);
        var expected = new ScenarioResolver(catalog, profiles).Resolve(template, cellType);

        var snippet = ScenarioSnippet.Build(expected);
        var entries = ScanModuleYaml.ExtractStageEntries(snippet);

        Assert.Null(entries.Error);
        var actual = new ScenarioResolver(catalog, profiles).Resolve(template, cellType, entries.Entries);
        Assert.Equal(expected.Diff.Select(AfterState), actual.Diff.Select(AfterState));
    }

    private static string AfterState(ScenarioDiffRow row) =>
        $"{row.Stage}|{row.Module}|{row.After.Enabled}|{row.After.Mode ?? string.Empty}|{row.After.Required}|"
        + string.Join(";", row.After.Options.OrderBy(option => option.Key, StringComparer.Ordinal).Select(option => $"{option.Key}={option.Value.GetRawText()}"));

    private static ScenarioResolution Resolution(params ScenarioDiffRow[] diff) => new()
    {
        SchemaVersion = ScenarioResolution.CurrentSchemaVersion,
        Scenario = new ScenarioReference("scenario-check", "Scenario check"),
        CellType = ScanCellTypes.ValidationTwin,
        Applicable = true,
        Diff = diff,
        Plan = new ScenarioPlan([], new ScenarioPlanSummary(0, 0, 0, 0, new ScenarioBillingCounts(0, 0, 0))),
        Suggestions = [],
        Warnings = [],
    };

    private static ScenarioDiffRow Diff(string stage, string module, string change, string? reason = null)
    {
        var before = State(enabled: false, mode: ScanModes.Advisory, required: false, source: StageProfileSources.Default);
        var after = string.Equals(change, ScenarioChanges.Disabled, StringComparison.Ordinal)
            ? State(enabled: false, mode: ScanModes.Gate, required: false, source: ScenarioRowSources.Scenario)
            : State(enabled: true, mode: ScanModes.Gate, required: true, source: ScenarioRowSources.Scenario, options: Json("""{"threshold": 5}"""));
        return new ScenarioDiffRow
        {
            Stage = stage,
            Module = module,
            Change = change,
            Before = before,
            After = after,
            Reason = reason,
        };
    }

    private static ScenarioRowState State(
        bool enabled,
        string mode,
        bool required,
        string source,
        JsonElement? options = null) => new()
        {
            Enabled = enabled,
            Mode = mode,
            Required = required,
            Options = options is { } value
                ? value.EnumerateObject().ToDictionary(property => property.Name, property => property.Value.Clone(), StringComparer.Ordinal)
                : new Dictionary<string, JsonElement>(StringComparer.Ordinal),
            Source = source,
        };

    private static JsonElement Json(string text)
    {
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }
}
