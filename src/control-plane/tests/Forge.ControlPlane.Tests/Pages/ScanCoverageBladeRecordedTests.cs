using Bunit;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

public sealed class ScanCoverageBladeRecordedTests : BladeTestBase
{
    [Fact]
    public async Task ANotRecordedReason_ShowsTheExactExplanation()
    {
        Serve(Coverage("validation-twin", "not-recorded"));

        var host = await OpenAsync<ScanCoverageBlade>(new { OperationId = "recorded-1" });

        host.WaitForAssertion(() => Assert.Contains("Reason not recorded", host.Markup, StringComparison.Ordinal), DispatcherWait);
    }

    [Fact]
    public async Task AnUnknownCellType_ShowsTheExactComparisonLimitation()
    {
        Serve(Coverage("unknown", null));

        var host = await OpenAsync<ScanCoverageBlade>(new { OperationId = "recorded-1" });

        host.WaitForAssertion(() => Assert.Contains("CELL type unknown. Recommended modules can't be compared.", host.Markup, StringComparison.Ordinal), DispatcherWait);
    }

    private void Serve(DrScanCoverage coverage) =>
        DrServiceMock.Setup(service => service.GetScanCoverageAsync("recorded-1", It.IsAny<CancellationToken>())).ReturnsAsync(coverage);

    private static DrScanCoverage Coverage(string cellType, string? reason) => new()
    {
        OperationId = "recorded-1",
        CellType = cellType,
        Overall = ScanOverallResults.Partial,
        SecurityHealth = 0.5,
        Modules =
        [
            new ScanModuleCoverage
            {
                Id = "module-one",
                Mode = ScanModes.Advisory,
                Required = false,
                State = ScanCoverageStates.Partial,
                Fraction = 0.5,
                Reason = reason,
                FindingCounts = new ScanFindingCounts(0, 0, 0, 0, 0),
            },
        ],
        RecommendedNotRun = [],
    };
}