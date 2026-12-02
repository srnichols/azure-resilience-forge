using System.Text.Json;
using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

public sealed class RecoverabilityBladeTests : BladeTestBase
{
    private readonly Mock<IStageResultsService> _results = new();
    private readonly Mock<IStageModuleCatalogService> _catalog = new();

    public RecoverabilityBladeTests()
    {
        _catalog.SetupGet(service => service.Modules).Returns(Array.Empty<StageModuleDetail>());
        Services.AddSingleton(_results.Object);
        Services.AddSingleton(_catalog.Object);
    }

    [Fact]
    public async Task ItShowsDemoPostureSignalsAndVaultFlags_AndRecordedDrillModuleProjection()
    {
        _catalog.SetupGet(service => service.Modules).Returns([Module("module-1", "Restore validation", "preview", prerequisiteId: "role-ready")]);
        Serve(
            Row("cell-1", ScanResultsSources.Demo),
            Posture(ScanResultsSources.Demo, protectedCount: 12, neverDrilled: 2, showVault: true),
            Evidence("module-1", "unknown-module"));

        var host = await OpenAsync<RecoverabilityBlade>(new { Row = Row("cell-1", ScanResultsSources.Demo) });

        host.WaitForAssertion(() => Assert.Contains("Restore validation", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Contains("12", host.Markup, StringComparison.Ordinal);
        Assert.Contains("2", host.Markup, StringComparison.Ordinal);
        Assert.Contains("vault-1", host.Markup, StringComparison.Ordinal);
        Assert.Contains("Immutability", host.Markup, StringComparison.Ordinal);
        Assert.Contains("preview", host.Markup, StringComparison.Ordinal);
        Assert.Contains("role-ready", host.Markup, StringComparison.Ordinal);
        Assert.Contains("unknown-module", host.Markup, StringComparison.Ordinal);
        Assert.Contains("Not in catalog", host.Markup, StringComparison.Ordinal);
        Assert.Contains("The recorded result carries no reason", host.Markup, StringComparison.Ordinal);
        Assert.Contains("/dr-reports", host.Markup, StringComparison.Ordinal);
        Assert.Contains("Last drill", host.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public async Task AWorkspacePosture_IsCountsOnly_EvenIfItsInputCarriesVaultFlags()
    {
        Serve(Row("cell-1", ScanResultsSources.Workspace), Posture(ScanResultsSources.Workspace, 8, 1, showVault: true), Evidence());

        var host = await OpenAsync<RecoverabilityBlade>(new { Row = Row("cell-1", ScanResultsSources.Workspace) });

        host.WaitForAssertion(() => Assert.Contains("8", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("vault-1", host.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("Immutability", host.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void APostureWithoutItsTwoMeasurements_ShowsTheCanonicalMissingMessageAndNoCount()
    {
        var cut = Render<PostureSignals>(parameters => parameters.Add(
            component => component.Result,
            new ProtectionPostureResult(null, StageResultsMessages.NoPostureMeasurement, ScanResultsSources.Workspace)));

        Assert.Contains(StageResultsMessages.NoPostureMeasurement, cut.Markup, StringComparison.Ordinal);
        Assert.Empty(cut.FindAll("[data-testid='posture-protected'], [data-testid='posture-never-drilled']"));
    }

    [Fact]
    public async Task MissingRunEvidence_ShowsNoModulesAndTheExplicitNoDrillState()
    {
        var row = Row("cell-1", ScanResultsSources.Workspace) with { LastDrillId = null };
        _results
            .Setup(service => service.GetProtectionPostureAsync("cell-1", It.IsAny<CancellationToken>()))
            .ReturnsAsync(Posture(ScanResultsSources.Workspace, 8, 1));

        var host = await OpenAsync<RecoverabilityBlade>(new { Row = row });

        host.WaitForAssertion(() => Assert.Contains(StageResultsMessages.NoDrillForCell, host.Markup, StringComparison.Ordinal), DispatcherWait);
        _results.Verify(service => service.GetRunEvidenceAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        Assert.Empty(host.FindAll("table"));
    }

    [Fact]
    public async Task ModuleLists_AreBoundedByAPaginator_AndCoverageUsesNeutralBadges()
    {
        var modules = Enumerable.Range(1, 26)
            .Select(index => new StageModuleResultView("protect", $"module-{index:D2}", "1.0", ScanModes.Advisory, false, ScanCoverageStates.Complete, null, 1, new(0, 0, 0, 0, 0)))
            .ToList();
        Serve(Row("cell-1", ScanResultsSources.Workspace), Posture(ScanResultsSources.Workspace, 8, 1), Evidence(modules));

        var host = await OpenAsync<RecoverabilityBlade>(new { Row = Row("cell-1", ScanResultsSources.Workspace) });

        host.WaitForAssertion(() => Assert.Equal(25, host.FindAll("tbody tr.fluent-data-grid-row").Count), DispatcherWait);
        Assert.Single(host.FindComponents<FluentPaginator>());
        var badges = host.FindAll("fluent-badge").Where(item => item.TextContent.Trim() == ScanCoverageStates.Complete).ToList();
        Assert.NotEmpty(badges);
        Assert.All(badges, badge => Assert.Contains(StatusColors.Neutral, badge.OuterHtml, StringComparison.Ordinal));
    }

    [Fact]
    public async Task ALoadFailureUsesPortalErrorsAndDoesNotRenderStalePostureOrModules()
    {
        _results
            .Setup(service => service.GetProtectionPostureAsync("cell-1", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException("internal-workspace.example"));

        var host = await OpenAsync<RecoverabilityBlade>(new { Row = Row("cell-1", ScanResultsSources.Workspace) });

        host.WaitForAssertion(() => Assert.Contains("Couldn't load the recoverability details.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("internal-workspace.example", host.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("vault-1", host.Markup, StringComparison.Ordinal);
        Assert.Empty(host.FindAll("table"));
    }

    [Fact]
    public async Task TheBlade_IsAReadOnlyDialogNamedForTheRow_AndEveryControlIsNamed()
    {
        Serve(Row("cell-1", ScanResultsSources.Workspace), Posture(ScanResultsSources.Workspace, 8, 1), Evidence());

        var host = await OpenAsync<RecoverabilityBlade>(new { Row = Row("cell-1", ScanResultsSources.Workspace) });

        var blade = host.Find(".forge-blade");
        Assert.Equal("dialog", blade.GetAttribute("role"));
        Assert.Equal("Recoverability details", host.Find($"#{blade.GetAttribute("aria-labelledby")}").TextContent.Trim());
        var controls = host.FindAll("fluent-button, fluent-anchor-button, button, a");
        Assert.NotEmpty(controls);
        Assert.All(controls, control => Assert.False(string.IsNullOrWhiteSpace(ControlName(control)), control.OuterHtml));
    }

    private void Serve(RecoverabilityRow row, ProtectionPostureResult posture, RunEvidence? evidence)
    {
        _results
            .Setup(service => service.GetProtectionPostureAsync(row.CellId!, It.IsAny<CancellationToken>()))
            .ReturnsAsync(posture);
        if (row.LastDrillId is { } drillId)
        {
            _results
                .Setup(service => service.GetRunEvidenceAsync(drillId, It.IsAny<CancellationToken>()))
                .ReturnsAsync(evidence);
        }
    }

    private static RecoverabilityRow Row(string id, string source) => new()
    {
        Id = id,
        Kind = RecoverabilityKinds.Cell,
        Name = id,
        CellId = id,
        CustomerId = "customer-1",
        State = RecoverabilityStates.Proven,
        LastProvenAt = new DateTimeOffset(2026, 11, 1, 12, 0, 0, TimeSpan.Zero),
        LastDrillId = "drill-1",
        OverallResult = ScoreOverallResults.Pass,
        Score = 92,
        ScoreVersion = "2.0",
        DataSource = source,
    };

    private static ProtectionPostureResult Posture(string source, int? protectedCount, int? neverDrilled, bool showVault = false) => new(
        new ProtectionPostureView
        {
            CellId = "cell-1",
            Scope = new PostureScope("subscription-sample", "rg-source", ["vault-1"]),
            CheckedAt = new DateTimeOffset(2026, 11, 1, 10, 0, 0, TimeSpan.Zero),
            Baseline = new PostureBaselineView("baseline", "1.0"),
            Vaults = showVault
                ? [new PostureVaultView { Id = "vault-1", Type = "RecoveryServices", Immutability = true, ResourceGuard = true, SoftDelete = true }]
                : [],
            Items = new PostureItemsView(protectedCount + neverDrilled, protectedCount, neverDrilled, new DateTimeOffset(2026, 11, 1, 11, 0, 0, TimeSpan.Zero)),
            Findings = [],
            Gate = new PostureGateView("pass", []),
        },
        null,
        source);

    private static RunEvidence Evidence(params string[] moduleIds) => Evidence(ModuleViews(moduleIds));

    private static RunEvidence Evidence(IReadOnlyList<StageModuleResultView> modules) => new()
    {
        OperationId = "drill-1",
        CellId = "cell-1",
        CompletedAt = new DateTimeOffset(2026, 11, 1, 12, 0, 0, TimeSpan.Zero),
        OverallResult = ScoreOverallResults.Pass,
        Score = 92,
        ScoreVersion = "2.0",
        Modules = modules,
        EvidenceBundle = null,
        Message = StageResultsMessages.EvidencePointer,
        DataSource = ScanResultsSources.Demo,
    };

    private static IReadOnlyList<StageModuleResultView> ModuleViews(IEnumerable<string> ids) =>
        [.. ids.Select(id => new StageModuleResultView("protect", id, "1.0", ScanModes.Advisory, false, ScanCoverageStates.Partial, null, 0.5, new(0, 0, 0, 0, 0)))];

    private static StageModuleDetail Module(string id, string displayName, string maturity, string? prerequisiteId = null)
    {
        using var json = JsonDocument.Parse("{}");
        return new StageModuleDetail
        {
            Id = id,
            DisplayName = displayName,
            Stage = ScoreStages.Protect,
            Class = "protection-posture",
            Maturity = maturity,
            Tier = ScanPriorities.P1,
            Group = "recoverability-surfaces",
            Status = ScanModuleStatuses.Available,
            Native = true,
            AppliesTo = ["vm"],
            Defaults = new Dictionary<string, ScanCellDefault>(StringComparer.Ordinal)
            {
                [ScanCellTypes.ValidationTwin] = new(false, ScanModes.Advisory, false),
            },
            BillingModel = "none",
            PrerequisiteKinds = prerequisiteId is null ? [] : ["role"],
            VerdictSource = "cloud-side",
            Weight = 1,
            Billing = new ScanBilling("none", "", ""),
            Options = new ScanModuleOptions(json.RootElement.Clone(), json.RootElement.Clone()),
            Prerequisites = prerequisiteId is null ? [] : [new ScanPrerequisite(prerequisiteId, "role", "The role is assigned", null)],
            Egress = [],
            IdentityRoles = [],
            Docs = [],
        };
    }

    private static string ControlName(IElement control) =>
        control.GetAttribute("aria-label") ?? control.TextContent.Trim() ?? control.GetAttribute("title") ?? string.Empty;
}
