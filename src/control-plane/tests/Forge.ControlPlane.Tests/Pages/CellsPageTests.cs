using Bunit;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>Verifies Cells.razor renders without errors, and shows how a CELL pairs with its secondary.</summary>
public class CellsPageTests : PageTestBase
{
    [Fact]
    public void Cells_RendersWithoutError()
    {
        var cut = Render<Cells>();

        cut.MarkupMatches(cut.Markup);
        Assert.Contains("CELL", cut.Markup);
    }

    [Theory]
    [InlineData(PairingModes.ActiveSync, "active-sync")]
    [InlineData(null, "—")]
    public void SelectingACell_ShowsItsPairingMode(string? mode, string shown)
    {
        CellServiceMock
            .Setup(s => s.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync([new Cell
            {
                Id = "cell-a",
                CustomerId = "cust-1",
                Region = "eastus2",
                Type = CellType.RecoveryTwinPersistent,
                Status = CellStatus.Active,
                Size = CellSizes.Standard,
                PairedCellId = mode is null ? null : "cell-b",
                PairedRegion = mode is null ? null : "westus3",
                PairingMode = mode,
            }]);
        var cut = Render<Cells>();

        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait).Click();

        var row = cut.WaitForElements(".forge-detail-grid > *", DispatcherWait).Single(e => e.TextContent.Contains("Pairing Mode", StringComparison.Ordinal));
        Assert.Contains(shown, row.TextContent, StringComparison.Ordinal);
    }
}
