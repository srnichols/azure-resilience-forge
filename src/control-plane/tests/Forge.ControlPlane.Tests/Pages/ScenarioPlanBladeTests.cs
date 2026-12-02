using System.Text.Json;
using Bunit;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Components;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>The read-only evidence blade for a resolved scenario before a copy-only snippet.</summary>
public sealed class ScenarioPlanBladeTests : BladeTestBase
{
    [Fact]
    public async Task ItShowsSummaryDiffPlanCostWarningsAndSuggestionsBeforeTheCopyAction()
    {
        var host = await OpenAsync<ScenarioPlanBlade>(new { Resolution = ResolutionWithChanges() });

        var text = host.Markup;
        Assert.Contains("Scenario plan summary", text, StringComparison.Ordinal);
        Assert.Contains("Scenario diff", text, StringComparison.Ordinal);
        Assert.Contains("Resolved plan", text, StringComparison.Ordinal);
        Assert.Contains("Cost meters", text, StringComparison.Ordinal);
        Assert.Contains("A prerequisite has not been checked.", text, StringComparison.Ordinal);
        Assert.Contains("spec.schedule.frequency", text, StringComparison.Ordinal);
        Assert.True(text.IndexOf("Scenario plan summary", StringComparison.Ordinal) < text.IndexOf("Resolved plan", StringComparison.Ordinal));
        Assert.True(text.IndexOf("Resolved plan", StringComparison.Ordinal) < text.IndexOf("Copy snippet", StringComparison.Ordinal));
        Assert.Empty(host.FindComponents<FluentTextArea>());
        Assert.DoesNotContain("Apply", host.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("Save", host.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public async Task CopySnippetIsDisabledWhenNoRowWouldChangeTheManifest()
    {
        var host = await OpenAsync<ScenarioPlanBlade>(new { Resolution = ResolutionWithoutChanges() });

        Assert.True(IsDisabled(Button(host, "Copy snippet")));
        Assert.Empty(host.FindComponents<FluentTextArea>());
        Assert.Contains("This preview has no module change to copy.", host.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public async Task CopySnippetRevealsAReadOnlyTextAreaAndNeverWritesTheManifest()
    {
        var host = await OpenAsync<ScenarioPlanBlade>(new { Resolution = ResolutionWithChanges() });

        Button(host, "Copy snippet").Click();

        host.WaitForAssertion(() => Assert.Single(host.FindComponents<FluentTextArea>()), DispatcherWait);
        var component = host.FindComponent<FluentTextArea>();
        Assert.Equal("Scenario snippet", component.Instance.Label);
        Assert.True(component.Instance.ReadOnly);
        Assert.Contains("spec:\n  scenario:\n    id:", component.Instance.Value, StringComparison.Ordinal);
        ManifestServiceMock.Verify(service => service.CreateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        ManifestServiceMock.Verify(service => service.CreateFromTemplateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        ManifestServiceMock.Verify(service => service.PublishAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    [Fact]
    public async Task ConflictsAndUnverifiedPrerequisitesHaveVisibleExplanations()
    {
        var host = await OpenAsync<ScenarioPlanBlade>(new { Resolution = ResolutionWithChanges() });

        Assert.Contains("Explicit manifest entry", host.Markup, StringComparison.Ordinal);
        Assert.Contains("explicit-manifest-entry", host.Markup, StringComparison.Ordinal);
        Assert.Contains("unverified", host.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("The drill-time pre-flight decides.", host.Markup, StringComparison.Ordinal);
        Assert.Contains("Unverified prerequisite", host.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public async Task TheBladeShowsNoRawScenarioRowJsonOrUnpermittedModuleNames()
    {
        var resolution = ResolutionWithChanges();
        var row = resolution.Diff[0] with
        {
            Before = resolution.Diff[0].Before with
            {
                Options = new Dictionary<string, JsonElement>(StringComparer.Ordinal)
                {
                    ["private-value"] = Json("\"not-for-the-view\""),
                },
            },
        };
        resolution = resolution with { Diff = [row, .. resolution.Diff.Skip(1)] };

        var host = await OpenAsync<ScenarioPlanBlade>(new { Resolution = resolution });

        Assert.DoesNotContain("not-for-the-view", host.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("private-value", host.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public async Task ACellTypeTheScenarioDoesNotApplyToIsExplicitAndStillReadOnly()
    {
        var host = await OpenAsync<ScenarioPlanBlade>(new { Resolution = ResolutionWithChanges() with { Applicable = false } });

        Assert.Contains("This scenario does not apply to this CELL type.", host.Markup, StringComparison.Ordinal);
        Assert.True(IsDisabled(Button(host, "Copy snippet")));
    }

    [Theory]
    [InlineData("viewer")]
    [InlineData(ForgeRoles.Operator)]
    [InlineData(ForgeRoles.PlatformAdmin)]
    public async Task EverySignedInRoleGetsTheSameReadOnlyPlan(string role)
    {
        var auth = this.AddAuthorization();
        auth.SetAuthorized($"{role}-user");
        auth.SetRoles(role);

        var host = await OpenAsync<ScenarioPlanBlade>(new { Resolution = ResolutionWithChanges() });

        Assert.NotNull(host.FindComponent<ScenarioPlanBlade>());
        Assert.DoesNotContain("Apply", host.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("Save", host.Markup, StringComparison.Ordinal);
        Assert.False(IsDisabled(Button(host, "Copy snippet")));
    }

    private static ScenarioResolution ResolutionWithChanges()
    {
        var added = Diff("vault-check", ScoreStages.Protect, ScenarioChanges.Added);
        var conflict = Diff("filesystem-check", ScoreStages.Integrity, ScenarioChanges.Conflict, ScenarioReasons.ExplicitManifestEntry);
        return new ScenarioResolution
        {
            SchemaVersion = ScenarioResolution.CurrentSchemaVersion,
            Scenario = new ScenarioReference("scenario-check", "Scenario check"),
            CellType = ScanCellTypes.ValidationTwin,
            Applicable = true,
            Diff = [added, conflict],
            Plan = new ScenarioPlan(
                [
                    PlanRow("vault-check", ScoreStages.Protect, willRun: true),
                    PlanRow("filesystem-check", ScoreStages.Integrity, willRun: false, skipReason: StageProfileReasons.Disabled),
                ],
                new ScenarioPlanSummary(1, 1, 1, 0, new ScenarioBillingCounts(1, 1, 0))),
            Suggestions = [new ScenarioSuggestion(ScenarioSuggestionPaths.ScheduleFrequency, ScenarioFrequencies.Quarterly)],
            Warnings = ["A prerequisite has not been checked."],
        };
    }

    private static ScenarioResolution ResolutionWithoutChanges() => ResolutionWithChanges() with
    {
        Diff =
        [
            Diff("vault-check", ScoreStages.Protect, ScenarioChanges.Unchanged),
            Diff("filesystem-check", ScoreStages.Integrity, ScenarioChanges.NotApplied, ScenarioReasons.NotInCatalog),
        ],
    };

    private static ScenarioDiffRow Diff(string module, string stage, string change, string? reason = null) => new()
    {
        Stage = stage,
        Module = module,
        Change = change,
        Before = State(enabled: false, StageProfileSources.Default),
        After = State(enabled: change != ScenarioChanges.NotApplied && change != ScenarioChanges.Conflict, ScenarioRowSources.Scenario),
        Reason = reason,
    };

    private static ScenarioPlanRow PlanRow(string id, string stage, bool willRun, string? skipReason = null) => new()
    {
        Stage = stage,
        Id = id,
        WillRun = willRun,
        SkipReason = skipReason,
        Mode = ScanModes.Gate,
        Required = false,
        Maturity = StageMaturities.Ga,
        Tier = "P1",
        Native = true,
        Prerequisites =
        [
            new ScenarioPrerequisite("runner-access", "role", null, ScenarioReasons.Unverified, "The drill-time pre-flight decides."),
        ],
        EstimatedCost = new ScenarioEstimatedCost(ScenarioBillingModels.Episodic, "run", "One run meter.", ScenarioEstimates.MeteredAfterRun),
    };

    private static ScenarioRowState State(bool enabled, string source) => new()
    {
        Enabled = enabled,
        Mode = ScanModes.Gate,
        Required = false,
        Options = new Dictionary<string, JsonElement>(StringComparer.Ordinal),
        Source = source,
        Reason = enabled ? null : StageProfileReasons.Disabled,
    };

    private static JsonElement Json(string text)
    {
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }
}
