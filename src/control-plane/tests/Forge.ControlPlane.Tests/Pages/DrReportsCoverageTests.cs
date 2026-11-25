using System.Globalization;
using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Components;
using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// DR Reports opens the scan coverage of a drill in a blade: the compliance history gets an action for each
/// drill, and the blade shows the verdict and the security health as text, a grid of the modules, and a CSV export of that grid.
/// The blade is honest: a drill without coverage says so in words and shows no empty grid, a failed load says why in the service's
/// words or in a fixed message, and nothing that was not completely inspected is ever shown in a way that reads as a pass. Nothing
/// here changes anything: the page and the blade call only the two reads they need.
/// </summary>
public sealed class DrReportsCoverageTests : BladeTestBase
{
    private const string NoCoverageMessage = "This drill ran before scan coverage was recorded.";

    private static readonly DateTimeOffset Assessed = new(2026, 10, 1, 8, 30, 15, TimeSpan.Zero);
    private static readonly ScanFindingCounts NoFindings = new(0, 0, 0, 0, 0);

    private readonly RecordingLogger<ScanCoverageBlade> _log = new();

    public DrReportsCoverageTests()
    {
        Services.AddSingleton<ILogger<ScanCoverageBlade>>(_log);
        // Far from the real date, so a file name taken from the system clock would fail.
        Clock.Advance(TimeSpan.FromDays(400));
    }

    public static TheoryData<string, string[], string, string, string> SeededDrills => new()
    {
        { "op-001", ["defender-posture", "defender-storage-scan", "defender-ti"], "Pass", "0.96 (96%)", "recovery-twin-persistent" },
        { "op-003", ["defender-agentless-vm", "defender-ti", "defender-posture", "defender-storage-scan"], "Partial", "0.72 (72%)", "recovery-twin-persistent" },
        { "op-004", ["defender-storage-scan", "defender-posture", "defender-ti"], "Fail", "0.41 (41%)", "validation-twin" },
    };

    // ── The page: an action for each drill of the compliance history ──────────────────────────────────────────────

    [Fact]
    public void TheComplianceHistory_OffersTheScanCoverage_OfEveryDrillItLists_EachButtonNamedForItsDrill()
    {
        var page = RenderPage(Drill("op-1"), Drill("op-2"));

        var names = Openers(page).Select(NameOf).Order(StringComparer.Ordinal).ToList();

        Assert.Equal(["View scan coverage for drill op-1", "View scan coverage for drill op-2"], names);
        Assert.All(Openers(page), button => Assert.Equal("View scan coverage", Words(button.TextContent)));
        Assert.Single(page.FindAll("thead th"), header => Words(header.TextContent) == "Scan coverage");
    }

    [Fact]
    public void TheButton_OpensTheCoverageBlade_ForThatDrillOnly_AndLoadsItsCoverage()
    {
        Serves("op-2", Coverage([Module("m-two")]));
        var host = Render<BladeHost>();
        var page = RenderPage(Drill("op-1"), Drill("op-2"));

        Opener(page, "op-2").Click();

        var entry = Assert.Single(Blades.Stack);
        Assert.Equal(typeof(ScanCoverageBlade), entry.BladeType);
        Assert.Equal("op-2", entry.Parameters["OperationId"]);
        host.WaitForAssertion(() => Assert.Equal(["m-two"], ModuleIds(host)), DispatcherWait);
        Assert.Contains("Drill op-2", Words(host.Find(".forge-blade-title-block").TextContent), StringComparison.Ordinal);
        DrServiceMock.Verify(s => s.GetScanCoverageAsync("op-2", It.IsAny<CancellationToken>()), Times.Once);
        DrServiceMock.Verify(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>()), Times.Never);
    }

    [Fact]
    public void ClickingTheButton_DoesNotAlsoOpenTheInlineRecord_ButClickingTheRowStillDoes()
    {
        Render<BladeHost>();
        var page = RenderPage(Drill("op-1"));

        Opener(page, "op-1").Click();

        Assert.DoesNotContain("Compliance Record op-1", page.Markup, StringComparison.Ordinal);

        page.Find("tbody tr.fluent-data-grid-row").Click();

        page.WaitForAssertion(() => Assert.Contains("Compliance Record op-1", page.Markup, StringComparison.Ordinal), DispatcherWait);
    }

    [Fact]
    public void OpeningAndClosingTheBlade_FromThePage_TellsTheBrowserToTakeFocusAndToGiveItBack()
    {
        Serves("op-1", Coverage([Module("m-one")]));
        var host = Render<BladeHost>();
        var page = RenderPage(Drill("op-1"));

        Opener(page, "op-1").Click();

        host.WaitForAssertion(() => JSInterop.VerifyInvoke("forgeBlades.open"), DispatcherWait);
        JSInterop.VerifyNotInvoke("forgeBlades.close");

        host.Find("fluent-button[aria-label='Close blade']").Click();

        host.WaitForAssertion(() => JSInterop.VerifyInvoke("forgeBlades.close"), DispatcherWait);
        Assert.Empty(Blades.Stack);
        Assert.Single(Openers(page));
    }

    [Fact]
    public void ThePageAndTheBlade_OnlyRead_TheyChangeNothingAndCallNothingElse()
    {
        Serves("op-1", Coverage([Module("m-one")]));
        var host = Render<BladeHost>();
        var page = RenderPage(Drill("op-1"));
        Opener(page, "op-1").Click();
        host.WaitForAssertion(() => Assert.Equal(["m-one"], ModuleIds(host)), DispatcherWait);
        Button(host, "Refresh").Click();
        host.WaitForAssertion(() => Assert.Equal(["m-one"], ModuleIds(host)), DispatcherWait);

        DrServiceMock.Verify(s => s.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()), Times.Once);
        DrServiceMock.Verify(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>()), Times.Exactly(2));
        RecoveryServiceMock.Verify(s => s.ListAllAsync(It.IsAny<CancellationToken>()), Times.Once);
        DrServiceMock.VerifyNoOtherCalls();
        RecoveryServiceMock.VerifyNoOtherCalls();
        CellServiceMock.VerifyNoOtherCalls();
        CustomerServiceMock.VerifyNoOtherCalls();
        PluginServiceMock.VerifyNoOtherCalls();
        ManifestServiceMock.VerifyNoOtherCalls();
        InfraServiceMock.VerifyNoOtherCalls();
        AgentCatalogServiceMock.VerifyNoOtherCalls();
        MemoryExplorerServiceMock.VerifyNoOtherCalls();
    }

    [Fact]
    public void EveryControlOfThePageAction_AndOfTheBlade_HasAnAccessibleName()
    {
        Serves("op-1", Coverage([Module("m-one")], recommendedNotRun: ["m-zero"]));
        var host = Render<BladeHost>();
        var page = RenderPage(Drill("op-1"));
        Opener(page, "op-1").Click();
        host.WaitForAssertion(() => Assert.Equal(["m-zero", "m-one"], ModuleIds(host)), DispatcherWait);

        var controls = Openers(page).Concat(host.FindAll("fluent-button, fluent-anchor, a, button, input, select, textarea")).ToList();

        Assert.NotEmpty(controls);
        Assert.All(controls, control => Assert.False(string.IsNullOrWhiteSpace(NameOf(control)), control.OuterHtml));
    }

    // ── The blade: the verdict, the security health and the grid ─────────────────────────────────────────────────

    [Theory]
    [MemberData(nameof(SeededDrills))]
    public async Task TheSeededDrills_ShowTheirVerdictAndHealthAsText_AndTheirModulesProblemsFirst(
        string operationId, string[] order, string overall, string health, string cellType)
    {
        Serves(operationId, DemoScanSamples.Coverage(operationId));

        var host = await OpenBladeAsync(operationId);

        host.WaitForAssertion(() => Assert.Equal(order, ModuleIds(host)), DispatcherWait);
        var summary = Summary(host);
        Assert.Equal(overall, Words(OverallValue(host).FirstElementChild!.TextContent));
        Assert.Equal(health, summary["Security health"]);
        Assert.Equal(cellType, summary["CELL type"]);
    }

    [Fact]
    public async Task ADisabledRecommendedModule_OfASeededDrill_IsASkippedRowWithTheReasonDisabled_AndAPartialOneSaysHowMuch()
    {
        Serves("op-003", DemoScanSamples.Coverage("op-003"));

        var host = await OpenBladeAsync("op-003");

        host.WaitForAssertion(() => Assert.Equal(4, host.FindAll("tbody tr.fluent-data-grid-row").Count), DispatcherWait);
        var rows = Cells(host);
        Assert.Equal(["defender-agentless-vm", "advisory", "No", "Partial", "0.5 (50%)", "Awaiting scan", "1 medium"], rows[0]);
        Assert.Equal(["defender-ti", "advisory", "No", "Skipped", "0 (0%)", "Disabled", "None reported"], rows[1]);
    }

    [Fact]
    public async Task AGateModuleWithAHighFinding_OfASeededDrill_IsTheFirstRow_WithItsCountsBySeverity()
    {
        Serves("op-004", DemoScanSamples.Coverage("op-004"));

        var host = await OpenBladeAsync("op-004");

        host.WaitForAssertion(() => Assert.Equal(3, host.FindAll("tbody tr.fluent-data-grid-row").Count), DispatcherWait);
        Assert.Equal(["defender-storage-scan", "gate", "No", "Complete", "1 (100%)", "—", "1 high, 1 medium"], Cells(host)[0]);
    }

    [Theory]
    [InlineData(ScanOverallResults.Pass, "Pass", StatusPill.StatusKind.Success, "Every module that counts towards the score was complete, and no gate failed.")]
    [InlineData(ScanOverallResults.Partial, "Partial", StatusPill.StatusKind.Warning, "The drill passed, but at least one module that counts towards the score was not complete, so this is not a full pass.")]
    [InlineData(ScanOverallResults.Fail, "Fail", StatusPill.StatusKind.Error, "A stage failed, the score was too low, a gate module reported a high finding, or a required module was not complete.")]
    [InlineData(ScanOverallResults.Error, "Error", StatusPill.StatusKind.Critical, "The drill itself did not run to the end.")]
    [InlineData("odd", "Unknown", StatusPill.StatusKind.Warning, "The result is not one of: pass, partial, fail, error.")]
    public async Task EachOverallResult_HasItsOwnWordsAndOneSentence_AndOnlyAPassLooksLikeAPass(string overall, string label, StatusPill.StatusKind kind, string sentence)
    {
        Serves("op-1", Coverage([], overall: overall));

        var host = await OpenBladeAsync("op-1");

        host.WaitForAssertion(() => Assert.Single(host.FindComponents<StatusPill>()), DispatcherWait);
        var value = OverallValue(host);
        Assert.Equal(label, Words(value.FirstElementChild!.TextContent));
        Assert.Equal(sentence, Words(value.LastElementChild!.TextContent));
        var pill = Assert.Single(host.FindComponents<StatusPill>()).Instance;
        Assert.Equal(label, pill.Label);
        Assert.Equal(kind, pill.Kind);
        Assert.Equal(overall == ScanOverallResults.Pass, pill.Kind == StatusPill.StatusKind.Success);
    }

    [Theory]
    [InlineData(ScanCoverageStates.Partial, "Partial")]
    [InlineData(ScanCoverageStates.Unavailable, "Unavailable")]
    [InlineData(ScanCoverageStates.Skipped, "Skipped")]
    public async Task AModuleThatWasNotCompletelyInspected_NeverReadsAsAPass(string state, string label)
    {
        Serves("op-1", Coverage([Module("m-one", state, 0.5, reason: "some-reason")], overall: ScanOverallResults.Partial));

        var host = await OpenBladeAsync("op-1");

        host.WaitForAssertion(() => Assert.Equal(["m-one"], ModuleIds(host)), DispatcherWait);
        var pills = host.FindComponents<StatusPill>().Select(pill => pill.Instance).ToList();
        Assert.Equal(2, pills.Count);
        Assert.All(pills, pill =>
        {
            Assert.NotEqual(StatusPill.StatusKind.Success, pill.Kind);
            Assert.NotEqual("Pass", pill.Label);
            Assert.NotEqual("Complete", pill.Label);
        });
        Assert.Equal(label, Cells(host)[0][3]);
        Assert.DoesNotContain("Complete", Cells(host)[0][3], StringComparison.Ordinal);
    }

    [Fact]
    public async Task ARecommendedModuleThatWasNeverInspected_NeverReadsAsAPass_AndSaysItWasNotRun()
    {
        Serves("op-1", Coverage([Module("m-one")], recommendedNotRun: ["m-zero"], overall: ScanOverallResults.Partial));

        var host = await OpenBladeAsync("op-1");

        host.WaitForAssertion(() => Assert.Equal(["m-zero", "m-one"], ModuleIds(host)), DispatcherWait);
        var row = Cells(host)[0];
        Assert.Equal("Recommended, not run", row[3]);
        Assert.Equal("0 (0%)", row[4]);
        Assert.Equal("Not inspected", row[6]);
        var pill = host.FindComponents<StatusPill>().Select(found => found.Instance).Single(found => found.Label == "Recommended, not run");
        Assert.NotEqual(StatusPill.StatusKind.Success, pill.Kind);
    }

    // ── The blade: a drill without coverage, loading, failing, refreshing ────────────────────────────────────────

    [Fact]
    public async Task ADrillWithoutCoverage_ShowsTheEmptyStateMessage_NotAnEmptyGridAndNoInventedVerdict()
    {
        Serves("op-1", null);

        var host = await OpenBladeAsync("op-1");

        host.WaitForAssertion(() => Assert.Contains(NoCoverageMessage, host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Empty(host.FindAll("table"));
        Assert.Empty(host.FindAll(".forge-detail-row"));
        Assert.Empty(host.FindComponents<StatusPill>());
        Assert.DoesNotContain(host.FindAll("fluent-button"), button => Words(button.TextContent) == "Export CSV");
    }

    [Fact]
    public async Task WhileItLoads_TheBladeShowsASpinner_NotTheEmptyStateOrAGrid()
    {
        var pending = new TaskCompletionSource<DrScanCoverage?>();
        DrServiceMock.Setup(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>())).Returns(pending.Task);

        var host = await OpenBladeAsync("op-1");

        Assert.Single(host.FindComponents<FluentSpinner>());
        Assert.DoesNotContain(NoCoverageMessage, host.Markup, StringComparison.Ordinal);
        Assert.Empty(host.FindAll("table"));

        pending.SetResult(null);

        host.WaitForAssertion(() => Assert.Contains(NoCoverageMessage, host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Empty(host.FindComponents<FluentSpinner>());
    }

    [Fact]
    public async Task ARefusal_IsShownInTheServicesOwnWords_NotAsADrillWithoutCoverage()
    {
        DrServiceMock
            .Setup(s => s.GetScanCoverageAsync("op-5", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new BusinessRuleException("Operation 'op-5' has no scan coverage: coverage exists once the operation has succeeded, and its status is Failed."));

        var host = await OpenBladeAsync("op-5");

        host.WaitForAssertion(() => Assert.Contains("Operation 'op-5' has no scan coverage: coverage exists once the operation has succeeded", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain(NoCoverageMessage, host.Markup, StringComparison.Ordinal);
        Assert.Empty(host.FindAll("table"));
        Assert.Empty(host.FindComponents<FluentSpinner>());
    }

    [Fact]
    public async Task AnUnexpectedFailure_ShowsAFixedMessage_WithoutTheCause_AndLogsWhy()
    {
        var failure = new HttpRequestException("connection to cosmos-forge-dev refused");
        DrServiceMock.Setup(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>())).ThrowsAsync(failure);

        var host = await OpenBladeAsync("op-1");

        host.WaitForAssertion(() => Assert.Contains("Couldn't load the scan coverage.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", host.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain(NoCoverageMessage, host.Markup, StringComparison.Ordinal);
        Assert.Contains(_log.Entries, entry => entry.Level == LogLevel.Error && ReferenceEquals(entry.Exception, failure));
        Assert.Empty(host.FindAll("table"));
    }

    [Fact]
    public async Task TheCommandBar_HasRefreshFirst_ThenTheExport_OnlyOnceThereIsCoverage()
    {
        var pending = new TaskCompletionSource<DrScanCoverage?>();
        DrServiceMock.Setup(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>())).Returns(pending.Task);

        var host = await OpenBladeAsync("op-1");

        Assert.Equal(["Refresh"], CommandButtons(host));

        pending.SetResult(Coverage([Module("m-one")]));

        host.WaitForAssertion(() => Assert.Equal(["Refresh", "Export CSV"], CommandButtons(host)), DispatcherWait);
        Assert.Equal("Download the scan coverage as a CSV file", ExportButton(host).GetAttribute("title"));
    }

    [Fact]
    public async Task Refresh_LoadsTheCoverageAgain_AndIsOffWhileItLoads()
    {
        var pending = new TaskCompletionSource<DrScanCoverage?>();
        var calls = 0;
        DrServiceMock
            .Setup(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>()))
            .Returns(() => ++calls == 1 ? Task.FromResult<DrScanCoverage?>(Coverage([Module("m-first")])) : pending.Task);
        var host = await OpenBladeAsync("op-1");
        host.WaitForAssertion(() => Assert.Equal(["m-first"], ModuleIds(host)), DispatcherWait);
        var refresh = Button(host, "Refresh");

        refresh.Click();
        // A second click can reach the server before the page shows the button as off.
        refresh.Click();

        Assert.True(IsDisabled(Button(host, "Refresh")));
        Assert.Single(host.FindComponents<FluentSpinner>());
        pending.SetResult(Coverage([Module("m-second")]));
        host.WaitForAssertion(() => Assert.Equal(["m-second"], ModuleIds(host)), DispatcherWait);
        Assert.False(IsDisabled(Button(host, "Refresh")));
        DrServiceMock.Verify(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>()), Times.Exactly(2));
    }

    [Fact]
    public async Task ABladeGivenAnotherDrill_ShowsThatDrill_AndIgnoresALateAnswerForTheOldOne()
    {
        var late = new TaskCompletionSource<DrScanCoverage?>();
        DrServiceMock.Setup(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>())).Returns(late.Task);
        Serves("op-2", Coverage([Module("m-two")]));
        var cut = Render<ScanCoverageBlade>(parameters => parameters.Add(blade => blade.OperationId, "op-1"));

        cut.Render(parameters => parameters.Add(blade => blade.OperationId, "op-2"));

        cut.WaitForAssertion(() => Assert.Equal(["m-two"], ModuleIds(cut)), DispatcherWait);
        late.SetResult(Coverage([Module("m-one")]));
        await cut.InvokeAsync(() => { });
        Assert.Equal(["m-two"], ModuleIds(cut));
        Assert.Contains("Drill op-2", Words(cut.Find(".forge-blade-title-block").TextContent), StringComparison.Ordinal);
    }

    [Fact]
    public async Task ALateAnswerForTheOldDrill_DoesNotEndTheSpinnerOfTheNewOne()
    {
        var late = new TaskCompletionSource<DrScanCoverage?>();
        var pending = new TaskCompletionSource<DrScanCoverage?>();
        DrServiceMock.Setup(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>())).Returns(late.Task);
        DrServiceMock.Setup(s => s.GetScanCoverageAsync("op-2", It.IsAny<CancellationToken>())).Returns(pending.Task);
        var cut = Render<ScanCoverageBlade>(parameters => parameters.Add(blade => blade.OperationId, "op-1"));
        cut.Render(parameters => parameters.Add(blade => blade.OperationId, "op-2"));

        late.SetResult(Coverage([Module("m-one")]));
        await cut.InvokeAsync(() => { });

        Assert.Single(cut.FindComponents<FluentSpinner>());
        Assert.DoesNotContain(NoCoverageMessage, cut.Markup, StringComparison.Ordinal);
        Assert.Empty(cut.FindAll("table"));
        Assert.True(IsDisabled(Button(cut, "Refresh")));
        pending.SetResult(Coverage([Module("m-two")]));
        cut.WaitForAssertion(() => Assert.Equal(["m-two"], ModuleIds(cut)), DispatcherWait);
    }

    [Fact]
    public async Task AFailureOfTheOldDrill_IsLoggedButNeverShownOverTheNewOne()
    {
        var late = new TaskCompletionSource<DrScanCoverage?>();
        DrServiceMock.Setup(s => s.GetScanCoverageAsync("op-1", It.IsAny<CancellationToken>())).Returns(late.Task);
        Serves("op-2", Coverage([Module("m-two")]));
        var cut = Render<ScanCoverageBlade>(parameters => parameters.Add(blade => blade.OperationId, "op-1"));
        cut.Render(parameters => parameters.Add(blade => blade.OperationId, "op-2"));
        cut.WaitForAssertion(() => Assert.Equal(["m-two"], ModuleIds(cut)), DispatcherWait);
        var failure = new HttpRequestException("connection to cosmos-forge-dev refused");

        late.SetException(failure);
        await cut.InvokeAsync(() => { });

        Assert.Equal(["m-two"], ModuleIds(cut));
        Assert.DoesNotContain("Couldn't load the scan coverage.", cut.Markup, StringComparison.Ordinal);
        Assert.Contains(_log.Entries, entry => entry.Level == LogLevel.Error && ReferenceEquals(entry.Exception, failure));
    }

    [Fact]
    public async Task TheBlade_IsADialogNamedByItsTitle_AndSaysWhichDrillItIsFor()
    {
        Serves("op-1", Coverage([Module("m-one")]));

        var host = await OpenBladeAsync("op-1");

        var dialog = host.Find(".forge-blade");
        Assert.Equal("dialog", dialog.GetAttribute("role"));
        Assert.Equal("Scan coverage", Words(host.Find($"#{dialog.GetAttribute("aria-labelledby")}").TextContent));
        Assert.Contains("Drill op-1", Words(host.Find(".forge-blade-title-block").TextContent), StringComparison.Ordinal);
    }

    [Fact]
    public async Task TheBlade_IsTheWidestSize_SoTheSevenColumnsOfTheGridHaveRoom()
    {
        Serves("op-1", Coverage([Module("m-one")]));

        var host = await OpenBladeAsync("op-1");

        Assert.Contains($"width: {(int)BladeSize.XLarge}px", host.Find(".forge-blade").GetAttribute("style"), StringComparison.Ordinal);
    }

    [Fact]
    public async Task ADrillIdWithMarkup_IsShownAsText_InTheSubtitle()
    {
        const string id = "<img src=x onerror=alert(1)>";
        Serves(id, null);

        var host = await OpenBladeAsync(id);

        host.WaitForAssertion(() => Assert.Contains(NoCoverageMessage, host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Empty(host.FindAll("img"));
        Assert.Contains($"Drill {id}", Words(host.Find(".forge-blade-title-block").TextContent), StringComparison.Ordinal);
    }

    // ── The blade: the CSV export ────────────────────────────────────────────────────────────────────────────────

    [Fact]
    public async Task TheCsvExport_IsTheGridAsText_ForEveryRow_InTheGridsOrder_NamedForTheDrillAndTheDate()
    {
        var download = CapturedDownload.Capture(JSInterop);
        Serves("op-1", Coverage(
            [
                Module("m2", findings: new ScanFindingCounts(0, 0, 0, 2, 0)),
                Module("m1", ScanCoverageStates.Partial, 0.5, ScanModes.Gate, required: true, reason: "awaiting-scan", findings: new ScanFindingCounts(0, 1, 0, 0, 0)),
            ],
            recommendedNotRun: ["m0"]));
        var host = await OpenBladeAsync("op-1");
        host.WaitForAssertion(() => Assert.Equal(["m1", "m0", "m2"], ModuleIds(host)), DispatcherWait);

        await ExportButton(host).ClickAsync(new MouseEventArgs());

        Assert.Equal(
            [
                "Module,Mode,Required,Coverage state,Fraction inspected (0-1),Inspected (%),Reason,Critical findings,High findings,Medium findings,Low findings,Info findings",
                "m1,gate,Yes,Partial,0.5,50,Awaiting scan,0,1,0,0,0",
                "m0,,,\"Recommended, not run\",0,0,\"Recommended for this CELL type, but it has no result: nothing was inspected.\",,,,,",
                "m2,advisory,No,Complete,1,100,,0,0,0,2,0",
            ],
            download.Lines);
        Assert.Equal($"scan-coverage-op-1-{Today}.csv", download.FileName);
        Assert.Equal("text/csv", download.ContentType);
    }

    [Fact]
    public async Task TheCsvFileName_NeverCarriesACharacterAFileNameCannotHold()
    {
        var download = CapturedDownload.Capture(JSInterop);
        Serves("op:1/x y", Coverage([Module("m1")]));
        var host = await OpenBladeAsync("op:1/x y");
        host.WaitForAssertion(() => Assert.Equal(["m1"], ModuleIds(host)), DispatcherWait);

        await ExportButton(host).ClickAsync(new MouseEventArgs());

        Assert.Equal($"scan-coverage-op-1-x-y-{Today}.csv", download.FileName);
    }

    [Fact]
    public async Task TheCsvExport_ExportsAllTheRowsOfTheGrid_TheMostACoverageCanHold()
    {
        var download = CapturedDownload.Capture(JSInterop);
        Serves("op-1", Coverage(
            [.. Enumerable.Range(0, 32).Select(index => Module($"module-{index:D2}"))],
            recommendedNotRun: [.. Enumerable.Range(0, 32).Select(index => $"recommended-{index:D2}")]));
        var host = await OpenBladeAsync("op-1");
        host.WaitForAssertion(() => Assert.Equal(64, host.FindAll("tbody tr.fluent-data-grid-row").Count), DispatcherWait);

        await ExportButton(host).ClickAsync(new MouseEventArgs());

        Assert.Equal(65, download.Lines.Length);
    }

    // ── Helpers ──────────────────────────────────────────────────────────────────────────────────────────────────

    private Task<IRenderedComponent<BladeHost>> OpenBladeAsync(string operationId) =>
        OpenAsync<ScanCoverageBlade>(new { OperationId = operationId });

    // The day of the page's clock, which the export puts in the file name; the clock stands still until a test moves it.
    private string Today => Clock.GetUtcNow().ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

    private IRenderedComponent<DrReports> RenderPage(params Operation[] drills)
    {
        DrServiceMock
            .Setup(s => s.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(drills);
        // The page's metric tooltips need the provider that MainLayout renders in the app.
        Render<FluentTooltipProvider>();
        var page = Render<DrReports>();
        page.WaitForAssertion(() => Assert.Equal(drills.Length, page.FindAll("tbody tr.fluent-data-grid-row").Count), DispatcherWait);
        return page;
    }

    private void Serves(string operationId, DrScanCoverage? coverage) =>
        DrServiceMock.Setup(s => s.GetScanCoverageAsync(operationId, It.IsAny<CancellationToken>())).ReturnsAsync(coverage);

    private static IElement[] Openers(IRenderedComponent<DrReports> page) =>
        [.. page.FindAll("fluent-button").Where(button => (button.GetAttribute("aria-label") ?? string.Empty).StartsWith("View scan coverage for drill ", StringComparison.Ordinal))];

    private static IElement Opener(IRenderedComponent<DrReports> page, string operationId) =>
        Assert.Single(Openers(page), button => button.GetAttribute("aria-label") == $"View scan coverage for drill {operationId}");

    private static IElement ExportButton(IRenderedComponent<BladeHost> host) =>
        Assert.Single(host.FindAll("fluent-button"), button => Words(button.TextContent) == "Export CSV");

    private static List<string> CommandButtons(IRenderedComponent<BladeHost> host) =>
        [.. host.FindAll(".forge-command-bar fluent-button").Select(button => Words(button.TextContent))];

    // The module ids of the grid, top to bottom.
    private static List<string> ModuleIds(IRenderedComponent<IComponent> cut) =>
        [.. cut.FindAll("tbody tr.fluent-data-grid-row").Select(row => Words(row.QuerySelectorAll("td")[0].TextContent))];

    private static List<string[]> Cells(IRenderedComponent<BladeHost> host) =>
        [.. host.FindAll("tbody tr.fluent-data-grid-row").Select(row => row.QuerySelectorAll("td").Select(cell => Words(cell.TextContent)).ToArray())];

    // The value of the line of the summary that holds the verdict: the pill first, then the sentence that explains it.
    private static IElement OverallValue(IRenderedComponent<BladeHost> host) =>
        Assert.Single(host.FindAll(".forge-detail-row"), row => Words(row.QuerySelector(".forge-detail-row__label")!.TextContent) == "Overall result")
            .QuerySelector(".forge-detail-row__value")!;

    // The label and the value of each line of the summary above the grid.
    private static Dictionary<string, string> Summary(IRenderedComponent<BladeHost> host) =>
        host.FindAll(".forge-detail-row").ToDictionary(
            row => Words(row.QuerySelector(".forge-detail-row__label")!.TextContent),
            row => Words(row.QuerySelector(".forge-detail-row__value")!.TextContent),
            StringComparer.Ordinal);

    // What a screen reader announces for a control: its aria-label, else its text, else its title.
    private static string NameOf(IElement control)
    {
        var label = control.GetAttribute("aria-label");
        if (!string.IsNullOrWhiteSpace(label))
        {
            return Words(label);
        }

        var text = Words(control.TextContent);
        return text.Length > 0 ? text : Words(control.GetAttribute("title"));
    }

    // The text of an element as a reader sees it: one space between words, none at the ends.
    private static string Words(string? text) =>
        string.Join(' ', (text ?? string.Empty).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    private static Operation Drill(string id) => new()
    {
        Id = id,
        CellId = $"cell-{id}",
        CustomerId = "cust-1",
        OperationType = "dr-validation-full",
        Status = OperationStatus.Succeeded,
        StartedAt = Assessed.AddMinutes(-45),
        CompletedAt = Assessed,
        ConfidenceResult = new DrConfidenceResult(id, 92.3, 42, 12, 15, 14, Assessed, []),
    };

    private static ScanModuleCoverage Module(
        string id,
        string state = ScanCoverageStates.Complete,
        double fraction = 1,
        string mode = ScanModes.Advisory,
        bool required = false,
        string? reason = null,
        ScanFindingCounts? findings = null) => new()
        {
            Id = id,
            Mode = mode,
            Required = required,
            State = state,
            Fraction = fraction,
            Reason = reason,
            FindingCounts = findings ?? NoFindings,
        };

    private static DrScanCoverage Coverage(
        IEnumerable<ScanModuleCoverage> modules,
        IEnumerable<string>? recommendedNotRun = null,
        string overall = ScanOverallResults.Pass,
        double securityHealth = 1) => new()
        {
            OperationId = "op-test",
            CellType = ScanCellTypes.ValidationTwin,
            Overall = overall,
            SecurityHealth = securityHealth,
            Modules = [.. modules],
            RecommendedNotRun = [.. recommendedNotRun ?? []],
        };
}
