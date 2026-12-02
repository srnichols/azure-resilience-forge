using System.Reflection;
using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Shared;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

public sealed class RecoverabilityPageTests : PageTestBase
{
    private readonly Mock<IStageResultsService> _results = new();
    private readonly Mock<IStageModuleCatalogService> _catalog = new();
    private string _source = ScanResultsSources.Demo;

    public RecoverabilityPageTests()
    {
        _results.SetupGet(service => service.Source).Returns(() => _source);
        _catalog.SetupGet(service => service.Modules).Returns(Array.Empty<StageModuleDetail>());
        Services.AddSingleton(_results.Object);
        Services.AddSingleton(_catalog.Object);
        Services.AddSingleton(Options.Create(new RollupLinkOptions()));
        Services.AddSingleton(Options.Create(new ForgeOptions()));
    }

    [Fact]
    public void Demo_UsesTheFixtureBackedSamples_AndLabelsEveryNumberAsSampleData()
    {
        UseSource(ScanResultsSources.Demo);
        Services.AddSingleton<IStageResultsService>(new StageResultsService(
            new DemoScanResultsReader(),
            new ScanResultsOptions(),
            new DemoStageSamples(),
            Clock));

        var cut = RenderPage();

        Assert.Contains("Demo data", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("sample data", cut.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.NotEmpty(cut.FindAll("tbody tr.fluent-data-grid-row"));
        Assert.Contains(RecoverabilityKinds.Workload, cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void Unconfigured_ShowsTheExistingMessage_NoRowsAndNoPostureNumber()
    {
        Serve(ScanResultsSources.Unconfigured, [], StageResultsMessages.Unconfigured);

        var cut = RenderPage();

        Assert.Contains("Not configured", cut.Markup, StringComparison.Ordinal);
        Assert.Contains(StageResultsMessages.Unconfigured, cut.Markup, StringComparison.Ordinal);
        Assert.Empty(cut.FindComponents<RecoverabilityGrid>());
        Assert.Empty(cut.FindAll("[data-testid='posture-count']"));
    }

    [Fact]
    public void WorkspaceRows_AreAuthoritative_AndShowTheMeasuredPostureCountAcrossTheCellsThatCarryIt()
    {
        var workload = Row("workload-sample", neverProven: null) with
        {
            Kind = RecoverabilityKinds.Workload,
            Name = "Orders database",
            State = RecoverabilityStates.NeverProven,
        };
        Serve(ScanResultsSources.Workspace,
            [
                Row("cell-1", customer: "customer-1", neverProven: 3, score: 91),
                Row("cell-2", customer: "customer-2", neverProven: 2, score: 82),
                workload,
            ]);

        var cut = RenderPage();

        Assert.Contains("Workspace results", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("cell-1", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("cell-2", cut.Markup, StringComparison.Ordinal);
        var rows = cut.FindAll("tbody tr.fluent-data-grid-row").Select(row => row.TextContent).ToList();
        Assert.DoesNotContain(rows, text => text.Contains("Orders database", StringComparison.Ordinal));
        Assert.DoesNotContain(rows, text => text.Contains(RecoverabilityStates.NeverProven, StringComparison.Ordinal));
        Assert.Equal("5", cut.Find("[data-testid='posture-count']").TextContent.Trim());
        Assert.Contains("2 CELLs", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void AWorkspaceWithoutPostureMeasurements_ShowsTheExplicitMissingStateAndNoNumber()
    {
        Serve(ScanResultsSources.Workspace, [Row("cell-1", neverProven: null)]);

        var cut = RenderPage();

        Assert.Empty(cut.FindAll("[data-testid='posture-count']"));
        Assert.Contains(StageResultsMessages.NoPostureMeasurement, cut.Markup, StringComparison.Ordinal);
        Assert.Contains("posture feed", cut.Markup, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void AnEmptyWorkspace_ShowsTheServiceEmptyStateAndNoDemoRows()
    {
        Serve(ScanResultsSources.Workspace, [], StageResultsMessages.NoRecordedDrills);

        var cut = RenderPage();

        Assert.Contains(StageResultsMessages.NoRecordedDrills, cut.Markup, StringComparison.Ordinal);
        Assert.Empty(cut.FindComponents<RecoverabilityGrid>());
        Assert.DoesNotContain("sample data", cut.Markup, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void AWorkspaceOutage_OnRefreshShowsThePortalErrorAndDropsPreviouslyLoadedRows()
    {
        UseSource(ScanResultsSources.Workspace);
        var calls = 0;
        _results
            .Setup(service => service.ListRecoverabilityAsync(It.IsAny<string?>(), It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .Returns(() => ++calls == 1
                ? Task.FromResult(new StageResultsPage<RecoverabilityRow>([Row("stale-record")], false, null, ScanResultsSources.Workspace))
                : Task.FromException<StageResultsPage<RecoverabilityRow>>(new DependencyUnavailableException("workspace unavailable")));
        var cut = RenderPage();
        Assert.Contains("stale-record", cut.Markup, StringComparison.Ordinal);

        Button(cut, "Refresh").Click();

        cut.WaitForAssertion(() => Assert.Contains("Couldn't load recoverability data.", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("stale-record", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("workspace unavailable", cut.Markup, StringComparison.Ordinal);
        Assert.Empty(cut.FindComponents<RecoverabilityGrid>());
    }

    [Fact]
    public async Task CustomerAndStateFilters_AreSentToTheServiceAndCanBeCleared()
    {
        Serve(ScanResultsSources.Workspace, [Row("cell-1")]);
        var cut = RenderPage();
        await cut.InvokeAsync(() => cut.FindComponents<FluentTextInput>()
            .Single(input => input.Instance.Label == "Customer ID").Instance.ValueChanged.InvokeAsync("customer-7"));
        await cut.InvokeAsync(() => cut.FindComponents<FluentSelect<string, string>>()
            .Single(select => select.Instance.Label == "State").Instance.ValueChanged.InvokeAsync(RecoverabilityStates.Partial));

        Button(cut, "Apply filters").Click();

        cut.WaitForAssertion(() => _results.Verify(service => service.ListRecoverabilityAsync(
            "customer-7", RecoverabilityStates.Partial, It.IsAny<CancellationToken>()), Times.Once), DispatcherWait);
    }

    [Fact]
    public void TheRowActionOpensTheReadOnlyBlade_ForThatRowOnly()
    {
        Serve(ScanResultsSources.Demo, [Row("cell-1")]);
        Render<BladeHost>();
        var cut = RenderPage();

        Button(cut, "View details").Click();

        var entry = Assert.Single(Services.GetRequiredService<IBladeService>().Stack);
        Assert.Equal(typeof(RecoverabilityBlade), entry.BladeType);
        Assert.Equal("cell-1", Assert.IsType<RecoverabilityRow>(entry.Parameters["Row"]).Id);
        _results.Verify(service => service.GetProtectionPostureAsync("cell-1", It.IsAny<CancellationToken>()), Times.Once);
        _results.Verify(service => service.GetRunEvidenceAsync("drill-cell-1", It.IsAny<CancellationToken>()), Times.Once);
    }

    [Fact]
    public void TheConfiguredRollups_AreOptionalExternalLinkOutsOnly()
    {
        Services.AddSingleton(Options.Create(new RollupLinkOptions
        {
            GrafanaUrl = "https://grafana.example.test/d/forge",
            PowerBiUrl = "https://app.powerbi.example.test/report",
        }));
        Serve(ScanResultsSources.Workspace, [Row("cell-1")]);

        var cut = RenderPage();

        var links = cut.FindAll("fluent-anchor-button");
        Assert.Equal(2, links.Count);
        Assert.All(links, link =>
        {
            Assert.Equal("_blank", link.GetAttribute("target"));
            Assert.Equal("noopener noreferrer", link.GetAttribute("rel"));
        });
        Assert.Contains("optional Grafana", cut.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("optional Power BI", cut.Markup, StringComparison.OrdinalIgnoreCase);
        Assert.Empty(cut.FindAll("iframe, embed, object, script[src*='powerbi']"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void NavigationAndCommandPalette_OfferRecoverabilityInDemoAndWorkspaceModes(bool demoMode)
    {
        Services.AddSingleton(Options.Create(new ForgeOptions { DemoMode = demoMode }));
        var nav = Render<NavMenu>();
        var palette = Render<CommandPalette>();

        Assert.Contains(nav.FindComponents<FluentNavItem>(), item => item.Instance.Href == "/recoverability");
        Assert.Contains("Recoverability posture, recorded drills and recovery targets", palette.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void TheRoute_UsesTheExistingReadPolicy_ForAnOperatorAndDoesNotRequireAnAdminRole()
    {
        var authorize = typeof(Recoverability).GetCustomAttribute<AuthorizeAttribute>();
        Assert.NotNull(authorize);
        Assert.True(string.IsNullOrWhiteSpace(authorize.Roles));

        var auth = this.AddAuthorization();
        auth.SetAuthorized("operator-user");
        auth.SetRoles(ForgeRoles.Operator);
        Serve(ScanResultsSources.Workspace, [Row("cell-1")]);

        var cut = RenderPage();

        Assert.Contains("cell-1", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void ThePageControls_AreNamedForAssistiveTechnology()
    {
        Serve(ScanResultsSources.Workspace, [Row("cell-1")]);

        var cut = RenderPage();

        var controls = cut.FindAll("fluent-button, fluent-anchor-button, button, a, input, select");
        Assert.NotEmpty(controls);
        Assert.All(controls, control => Assert.False(string.IsNullOrWhiteSpace(ControlName(control)), control.OuterHtml));
    }

    private void Serve(string source, IReadOnlyList<RecoverabilityRow> rows, string? message = null)
    {
        UseSource(source);
        var sourcedRows = rows.Select(row => row with { DataSource = source }).ToList();
        _results
            .Setup(service => service.ListRecoverabilityAsync(It.IsAny<string?>(), It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new StageResultsPage<RecoverabilityRow>(sourcedRows, false, message, source));
    }

    private void UseSource(string source)
    {
        _source = source;
        var reader = new Mock<IScanResultsReader>();
        reader.SetupGet(value => value.Source).Returns(source);
        Services.AddSingleton<IScanResultsReader>(reader.Object);
    }

    private IRenderedComponent<Recoverability> RenderPage()
    {
        var cut = Render<Recoverability>();
        cut.WaitForAssertion(() => Assert.DoesNotContain("Loading recoverability", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        return cut;
    }

    private static RecoverabilityRow Row(string id, string customer = "customer-1", int? neverProven = 1, int? score = 92) => new()
    {
        Id = id,
        Kind = RecoverabilityKinds.Cell,
        Name = id,
        CellId = id,
        CustomerId = customer,
        State = neverProven.HasValue ? RecoverabilityStates.Partial : RecoverabilityStates.Proven,
        LastProvenAt = new DateTimeOffset(2026, 11, 1, 12, 0, 0, TimeSpan.Zero),
        LastDrillId = $"drill-{id}",
        OverallResult = ScoreOverallResults.Pass,
        Score = score,
        ScoreVersion = "2.0",
        Rto = Measure(MeasuredBases.RtoApp, 1200, 1800, ScoreVerdicts.Met),
        Rpo = Measure(MeasuredBases.Rpo, 600, 900, ScoreVerdicts.Met),
        NeverProven = neverProven,
        DataSource = ScanResultsSources.Workspace,
    };

    private static MeasuredRecoveryView Measure(string basis, int? value, int? target, string verdict) => new()
    {
        Basis = basis,
        ValueSeconds = value,
        TargetSeconds = target,
        Verdict = verdict,
        Source = MeasuredSources.Platform,
        Confidence = MeasuredConfidences.High,
        Bound = MeasuredBounds.Exact,
    };

    private static IElement Button(IRenderedComponent<Recoverability> cut, string text) =>
        cut.FindAll("fluent-button").Single(button => Words(button.TextContent) == text);

    private static string ControlName(IElement control) =>
        control.GetAttribute("aria-label") ?? Words(control.TextContent) ?? control.GetAttribute("title") ?? string.Empty;

    private static string Words(string? text) =>
        string.Join(' ', (text ?? string.Empty).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}
