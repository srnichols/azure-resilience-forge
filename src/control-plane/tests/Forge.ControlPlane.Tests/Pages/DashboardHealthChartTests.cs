using ApexCharts;
using Bunit;
using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The dashboard's health chart colours a slice by what it says. A chart takes its colours in slice order, and the
/// slices come out in the order the fleet's CELLs list them, so a fleet whose first CELL is degraded used to show
/// Degraded in green and Healthy in amber, and a failed CELL was amber when nothing was degraded.
/// </summary>
public sealed class DashboardHealthChartTests : PageTestBase
{
    [Fact]
    public void ADegradedCellListedFirst_IsStillAmber_AndHealthyStillGreen()
    {
        UseFleet(Cell("c1", CellStatus.Degraded), Cell("c2", CellStatus.Active), Cell("c3", CellStatus.Failed), Cell("c4", CellStatus.Provisioning));

        var cut = Render<Forge.ControlPlane.Pages.Index>();

        // Slices are in the order the CELLs list their statuses: Degraded, Healthy, Failed, Other.
        Assert.Equal(
            [StatusColors.Warning, StatusColors.Success, StatusColors.Error, StatusColors.Neutral],
            HealthChartColours(cut));
    }

    [Fact]
    public void AFailedCell_IsRed_EvenWhenNothingIsDegraded()
    {
        UseFleet(Cell("c1", CellStatus.Active), Cell("c2", CellStatus.Failed));

        var cut = Render<Forge.ControlPlane.Pages.Index>();

        // Slices: Healthy, Failed. By position, the second colour was amber.
        Assert.Equal([StatusColors.Success, StatusColors.Error], HealthChartColours(cut));
    }

    [Theory]
    [InlineData("Healthy", StatusColors.Success)]
    [InlineData("Degraded", StatusColors.Warning)]
    [InlineData("Failed", StatusColors.Error)]
    [InlineData("Other", StatusColors.Neutral)]
    [InlineData("Anything else", StatusColors.Neutral)]
    public void ASlice_IsColouredByItsLabel(string label, string expected)
    {
        Assert.Equal(expected, DashboardSnapshot.HealthColor(label));
    }

    private void UseFleet(params Cell[] cells)
    {
        CustomerServiceMock.Setup(s => s.ListAsync(It.IsAny<CancellationToken>())).ReturnsAsync([]);
        CellServiceMock.Setup(s => s.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync(cells);

        // The dashboard's summary cards have tooltips, which need the provider the layout supplies.
        Render<FluentTooltipProvider>();
    }

    // The health chart is the first of the dashboard's two charts.
    private static List<string> HealthChartColours(IRenderedComponent<Forge.ControlPlane.Pages.Index> cut)
    {
        cut.WaitForState(() => cut.FindComponents<ApexChart<ChartSlice>>().Count == 2, DispatcherWait);
        return cut.FindComponents<ApexChart<ChartSlice>>()[0].Instance.Options.Colors;
    }

    private static Cell Cell(string id, CellStatus status) => new()
    {
        Id = id,
        CustomerId = "cust-1",
        Region = "westus",
        Type = CellType.ValidationTwin,
        Status = status,
        Size = CellSizes.Standard,
    };
}
