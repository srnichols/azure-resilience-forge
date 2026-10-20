using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Tests.Components;
using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The Customers and DR Reports pages export what their grids show: every row, as the grid's columns, in text
/// a spreadsheet reads without surprises.
/// </summary>
public sealed class PageExportTests : PageTestBase
{
    [Fact]
    public async Task Customers_ExportsEveryCustomer_WithTheGridsColumnsAndTheId()
    {
        CustomerServiceMock
            .Setup(s => s.ListAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[]
            {
                new Customer
                {
                    Id = "cust-001", Name = "Contoso, Ltd", Tier = RecoveryTier.Gold, OwnerUpn = "ana@contoso.example",
                    DataResidency = "us", DeploymentModel = "saas-managed",
                    CreatedAt = new DateTimeOffset(2026, 3, 1, 9, 0, 0, TimeSpan.Zero),
                    OnboardedAt = new DateTimeOffset(2026, 3, 2, 9, 0, 0, TimeSpan.Zero),
                },
                new Customer
                {
                    Id = "cust-002", Name = "=HYPERLINK(1)", Tier = RecoveryTier.Bronze,
                    DataResidency = "eu", DeploymentModel = "standalone-otc",
                    CreatedAt = new DateTimeOffset(2026, 4, 1, 9, 0, 0, TimeSpan.Zero),
                },
            });
        var download = CapturedDownload.Capture(JSInterop);
        var cut = Render<Customers>();

        await ExportButton(cut).ClickAsync(new MouseEventArgs());

        Assert.Equal(
            [
                "ID,Name,Owner,Recovery Tier,Residency,Deployment Model,Status,Created",
                "cust-001,\"Contoso, Ltd\",ana@contoso.example,Gold,us,saas-managed,Onboarded,2026-03-01",
                "cust-002,'=HYPERLINK(1),,Bronze,eu,standalone-otc,Pending,2026-04-01",
            ],
            download.Lines);
        Assert.StartsWith("customers-", download.FileName);
    }

    [Fact]
    public async Task DrReports_ExportsTheComplianceHistory_InUtc()
    {
        DrServiceMock
            .Setup(s => s.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[]
            {
                new Operation
                {
                    Id = "op-1", CellId = "cell-1", CustomerId = "cust-1", OperationType = "dr-validation",
                    Status = OperationStatus.Succeeded,
                    ConfidenceResult = new DrConfidenceResult(
                        "op-1", 92.345, 41.6, 5, 12, 11, new DateTimeOffset(2026, 10, 1, 8, 30, 15, TimeSpan.FromHours(2)), []),
                },
                // Not assessed yet, so not part of the compliance history.
                new Operation
                {
                    Id = "op-2", CellId = "cell-2", CustomerId = "cust-1", OperationType = "dr-validation",
                    Status = OperationStatus.InProgress,
                },
            });
        var download = CapturedDownload.Capture(JSInterop);
        // The page's metric tooltips need the provider MainLayout renders in the app.
        Render<FluentTooltipProvider>();
        var cut = Render<DrReports>();

        // The chart's rendering is still queued on the dispatcher, so wait for the click's handler to finish.
        await ExportButton(cut).ClickAsync(new MouseEventArgs());

        Assert.Equal(
            [
                "Operation,Cell ID,Confidence (%),RTO Achieved (min),Apps Passed,Apps Tested,Status,Assessed (UTC)",
                "op-1,cell-1,92.3,42,11,12,Succeeded,2026-10-01 06:30:15",
            ],
            download.Lines);
        Assert.StartsWith("dr-compliance-history-", download.FileName);
    }

    private static IElement ExportButton<TPage>(IRenderedComponent<TPage> cut)
        where TPage : IComponent =>
        cut.FindAll("fluent-button").Single(button => button.TextContent.Trim() == "Export CSV");
}
