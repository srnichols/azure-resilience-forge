using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.FluentUI.AspNetCore.Components;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

public sealed class RecoverabilityGridTests : PageTestBase
{
    [Fact]
    public void ItShowsRecordedScoreRtoRpoTargetSourceConfidenceAndEveryStateInWords()
    {
        var cut = RenderGrid(Row(
            id: "cell-1",
            state: RecoverabilityStates.NeverProven,
            rto: Measure(MeasuredBases.RtoApp, 720, 900, ScoreVerdicts.Met, MeasuredSources.Platform, MeasuredConfidences.High),
            rpo: Measure(MeasuredBases.Rpo, null, 300, ScoreVerdicts.Unknown, MeasuredSources.None, MeasuredConfidences.None, MeasuredReasons.NotMeasured)));

        var markup = cut.Markup;
        Assert.Contains("cell-1", markup, StringComparison.Ordinal);
        Assert.Contains(RecoverabilityStates.NeverProven, markup, StringComparison.Ordinal);
        Assert.Contains("92", markup, StringComparison.Ordinal);
        Assert.Contains("v2.0", markup, StringComparison.Ordinal);
        Assert.Contains("12 min", markup, StringComparison.Ordinal);
        Assert.Contains("15 min", markup, StringComparison.Ordinal);
        Assert.Contains(MeasuredSources.Platform, markup, StringComparison.Ordinal);
        Assert.Contains(MeasuredConfidences.High, markup, StringComparison.Ordinal);
        Assert.Contains("Not measured", markup, StringComparison.Ordinal);

        var state = Badge(cut, RecoverabilityStates.NeverProven);
        Assert.Contains(StatusColors.Warning, state.OuterHtml, StringComparison.Ordinal);
        var unknown = Badge(cut, "Not measured");
        Assert.Contains(StatusColors.Neutral, unknown.OuterHtml, StringComparison.Ordinal);
        Assert.DoesNotContain(StatusColors.Success, unknown.OuterHtml, StringComparison.Ordinal);
    }

    [Fact]
    public void ARowWithNoScoreAndNoMeasuredObjects_SaysSoInsteadOfInventingValues()
    {
        var row = Row(id: "cell-empty", score: null, scoreVersion: null) with { Rto = null, Rpo = null };

        var cut = RenderGrid(row);

        Assert.Contains("Not scored", cut.Markup, StringComparison.Ordinal);
        Assert.Equal(2, cut.FindAll("fluent-badge").Count(badge => Words(badge.TextContent) == "Not measured"));
        Assert.DoesNotContain("0 min", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public async Task TheRowsArePagedAtTwentyFive_AndTheExportContainsTheWholeBoundedList()
    {
        var rows = Enumerable.Range(1, 26)
            .Select(index => Row(id: $"cell-{index:D2}", score: 80 + index))
            .ToList();
        var download = CapturedDownload.Capture(JSInterop);
        var cut = RenderGrid([.. rows]);

        Assert.Equal(25, cut.FindAll("tbody tr.fluent-data-grid-row").Count);
        Assert.Single(cut.FindComponents<FluentPaginator>());

        await Button(cut, "Export CSV").ClickAsync(new MouseEventArgs());

        Assert.Equal(27, download.Lines.Length);
        Assert.StartsWith("ID,Kind,Name,CELL ID,Customer ID,State,Score,Score version,Overall result,", download.Lines[0], StringComparison.Ordinal);
        Assert.Contains(download.Lines, line => line.StartsWith("cell-01,cell,cell-01,cell-01,customer-1,", StringComparison.Ordinal));
        Assert.Contains(download.Lines, line => line.StartsWith("cell-26,cell,cell-26,cell-26,customer-1,", StringComparison.Ordinal));
    }

    [Fact]
    public void SelectingAReadOnlyRowOpensItsDetails_AndEveryControlHasAnAccessibleName()
    {
        RecoverabilityRow? selected = null;
        var row = Row(id: "cell-1");
        var cut = Render<RecoverabilityGrid>(parameters => parameters
            .Add(component => component.Rows, new[] { row })
            .Add(component => component.RowSelected, EventCallback.Factory.Create<RecoverabilityRow>(this, value => selected = value)));

        var opener = Button(cut, "View details");
        opener.Click();

        Assert.Same(row, selected);
        var controls = cut.FindAll("fluent-button, button, a, input, select");
        Assert.NotEmpty(controls);
        Assert.All(controls, control => Assert.False(string.IsNullOrWhiteSpace(ControlName(control)), control.OuterHtml));
    }

    [Fact]
    public void AStateBadge_ComesFromStatusColors_AndNeverFromAStatusPill()
    {
        var cut = RenderGrid(
            Row(id: "cell-proven", state: RecoverabilityStates.Proven),
            Row(id: "cell-partial", state: RecoverabilityStates.Partial),
            Row(id: "cell-failing", state: RecoverabilityStates.Failing));

        Assert.Empty(cut.FindComponents<StatusPill>());
        Assert.Equal(StatusColors.Success, ColorOf(Badge(cut, RecoverabilityStates.Proven)));
        Assert.Equal(StatusColors.Warning, ColorOf(Badge(cut, RecoverabilityStates.Partial)));
        Assert.Equal(StatusColors.Error, ColorOf(Badge(cut, RecoverabilityStates.Failing)));
    }

    private IRenderedComponent<RecoverabilityGrid> RenderGrid(params RecoverabilityRow[] rows) =>
        Render<RecoverabilityGrid>(parameters => parameters
            .Add(component => component.Rows, rows)
            .Add(component => component.RowSelected, EventCallback.Factory.Create<RecoverabilityRow>(this, _ => { })));

    private static RecoverabilityRow Row(
        string id,
        string state = RecoverabilityStates.Proven,
        int? score = 92,
        string? scoreVersion = "2.0",
        MeasuredRecoveryView? rto = null,
        MeasuredRecoveryView? rpo = null) => new()
        {
            Id = id,
            Kind = RecoverabilityKinds.Cell,
            Name = id,
            CellId = id,
            CustomerId = "customer-1",
            State = state,
            LastProvenAt = new DateTimeOffset(2026, 11, 1, 12, 0, 0, TimeSpan.Zero),
            LastDrillId = $"drill-{id}",
            OverallResult = ScoreOverallResults.Pass,
            Score = score,
            ScoreVersion = scoreVersion,
            Rto = rto ?? Measure(MeasuredBases.RtoApp, 720, 900, ScoreVerdicts.Met, MeasuredSources.Platform, MeasuredConfidences.High),
            Rpo = rpo ?? Measure(MeasuredBases.Rpo, 300, 600, ScoreVerdicts.Met, MeasuredSources.ForgeTimer, MeasuredConfidences.Medium),
            DataSource = ScanResultsSources.Workspace,
        };

    private static MeasuredRecoveryView Measure(
        string basis,
        int? valueSeconds,
        int? targetSeconds,
        string verdict,
        string source,
        string confidence,
        string? reason = null) => new()
        {
            Basis = basis,
            ValueSeconds = valueSeconds,
            TargetSeconds = targetSeconds,
            Verdict = verdict,
            Reason = reason,
            Source = source,
            Confidence = confidence,
            Bound = valueSeconds is null ? MeasuredBounds.None : MeasuredBounds.Exact,
        };

    private static IElement Badge(IRenderedComponent<RecoverabilityGrid> cut, string text) =>
        cut.FindAll("fluent-badge").Single(badge => Words(badge.TextContent) == text);

    private static string? ColorOf(IElement badge)
    {
        var style = badge.GetAttribute("style") ?? string.Empty;
        return StatusTokens.SingleOrDefault(style.Contains);
    }

    private static readonly string[] StatusTokens =
    [
        StatusColors.Success,
        StatusColors.Warning,
        StatusColors.Error,
        StatusColors.Critical,
        StatusColors.Info,
        StatusColors.Neutral,
        StatusColors.Disabled,
    ];

    private static IElement Button(IRenderedComponent<RecoverabilityGrid> cut, string text) =>
        cut.FindAll("fluent-button").Single(button => Words(button.TextContent) == text);

    private static string ControlName(IElement control) =>
        control.GetAttribute("aria-label") ?? Words(control.TextContent) ?? control.GetAttribute("title") ?? string.Empty;

    private static string Words(string? text) =>
        string.Join(' ', (text ?? string.Empty).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}
