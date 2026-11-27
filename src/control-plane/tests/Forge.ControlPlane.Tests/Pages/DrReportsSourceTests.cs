using Bunit;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

public sealed class DrReportsSourceTests : PageTestBase
{
    private const string UnconfiguredMessage = "Recorded drill results aren't configured. Set ScanResults:WorkspaceId to read them from a Log Analytics workspace.";
    private const string ReaderFailureMessage = "Recorded drill results can't be read from the workspace (service-error).";
    private static readonly DateTimeOffset AssessedAt = new(2026, 11, 1, 12, 0, 0, TimeSpan.Zero);

    [Fact]
    public void UnconfiguredHost_ShowsTheExactMessage_AndDoesNotReadDemoOperations()
    {
        UseReader(ScanResultsSources.Unconfigured);
        DrServiceMock
            .Setup(service => service.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync([Drill("demo-seed", "dr-validation-full")]);

        var cut = RenderPage();

        Assert.Contains(UnconfiguredMessage, cut.Markup, StringComparison.Ordinal);
        Assert.Contains("Not configured", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("demo-seed", cut.Markup, StringComparison.Ordinal);
        DrServiceMock.Verify(service => service.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    [Fact]
    public void WorkspaceHost_LabelsRecordedDrills_AndDoesNotShowSimulatedLabel()
    {
        UseReader(ScanResultsSources.Workspace);
        DrServiceMock
            .Setup(service => service.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync([Drill("recorded-1", "dr-validation-recorded")]);

        var cut = RenderPage();

        Assert.Contains("Workspace results", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("Recorded", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("Simulated", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void DemoHost_KeepsItsDrillContent_AndLabelsSimulatedDrills()
    {
        UseReader(ScanResultsSources.Demo);
        DrServiceMock
            .Setup(service => service.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync([Drill("demo-1", "dr-validation-full")]);

        var cut = RenderPage();

        Assert.Contains("Demo data", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("demo-1", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("Simulated", cut.Markup, StringComparison.Ordinal);
        Assert.Contains("Compliance History", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void WorkspaceReaderFailure_ShowsItsFixedMessage_AndHidesPreviouslyLoadedData()
    {
        UseReader(ScanResultsSources.Workspace);
        var calls = 0;
        DrServiceMock
            .Setup(service => service.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .Returns(() => ++calls == 1
                ? Task.FromResult<IEnumerable<Operation>>([Drill("stale-record", "dr-validation-recorded")])
                : Task.FromException<IEnumerable<Operation>>(new DependencyUnavailableException(ReaderFailureMessage)));
        var cut = RenderPage();
        cut.Find("tbody tr.fluent-data-grid-row").Click();
        cut.WaitForAssertion(
            () => Assert.Contains("Compliance Record stale-record", cut.Markup, StringComparison.Ordinal),
            DispatcherWait);

        cut.Find("fluent-button[title='Refresh']").Click();

        cut.WaitForAssertion(() => Assert.Contains(ReaderFailureMessage, cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("stale-record", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("Compliance Record stale-record", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain("demo-seed", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void Operations_StillRendersRecordedDrills()
    {
        UseReader(ScanResultsSources.Workspace);
        DrServiceMock
            .Setup(service => service.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync([Drill("recorded-operation", "dr-validation-recorded")]);

        var cut = Render<Operations>();

        cut.WaitForAssertion(() => Assert.Contains("recorded-operation", cut.Markup, StringComparison.Ordinal), DispatcherWait);
    }

    private IRenderedComponent<DrReports> RenderPage()
    {
        Render<FluentTooltipProvider>();
        var cut = Render<DrReports>();
        cut.WaitForAssertion(() => Assert.True(
            cut.Markup.Contains("Compliance History", StringComparison.Ordinal)
            || cut.Markup.Contains(UnconfiguredMessage, StringComparison.Ordinal)), DispatcherWait);
        return cut;
    }

    private void UseReader(string source)
    {
        var reader = new Mock<IScanResultsReader>();
        reader.SetupGet(value => value.Source).Returns(source);
        Services.AddSingleton<IScanResultsReader>(reader.Object);
    }

    private static Operation Drill(string id, string operationType) => new()
    {
        Id = id,
        CellId = "cell-test",
        CustomerId = "customer-test",
        OperationType = operationType,
        Status = OperationStatus.Succeeded,
        StartedAt = AssessedAt.AddMinutes(-30),
        CompletedAt = AssessedAt,
        ConfidenceResult = new DrConfidenceResult(id, 92, 40, 10, 15, 14, AssessedAt, []),
    };
}