using System.Globalization;
using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Grid;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Tests.Pages;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The scan coverage grid shows what each scan module covered in one drill, and it is honest about it: a
/// module that was only partly inspected, could not run, was left out, or was recommended and never ran is never shown in a
/// way that reads as a pass. Each coverage state has words of its own, so no state is told by colour alone; the fraction is
/// shown as text and as a percentage that only a whole scope reaches 100 on; and the rows come problems first (a required module
/// that is not complete, then a gate module with a high finding, then the other modules that are not complete), ties by id.
/// </summary>
public sealed class ScanCoverageGridTests : PageTestBase
{
    private const string NoCoverageMessage = "This drill ran before scan coverage was recorded.";

    private static readonly ScanFindingCounts NoFindings = new(0, 0, 0, 0, 0);
    private static readonly ScanFindingCounts OneCritical = new(1, 0, 0, 0, 0);
    private static readonly ScanFindingCounts OneHigh = new(0, 1, 0, 0, 0);
    private static readonly ScanFindingCounts OneMedium = new(0, 0, 1, 0, 0);

    private static readonly string[] Headers = ["Module", "Mode", "Required", "Coverage", "Inspected", "Reason", "Findings"];

    // The four buckets of the order, each one in id order: required and not complete; a gate module with a high or critical
    // finding; every other module that is not complete, with the recommended modules that did not run; the rest.
    private static readonly string[] MixedOrder =
    [
        "a-required-partial", "b-required-skipped", "c-required-unavailable", "z-required-partial-and-gate-high",
        "d-gate-high", "e-gate-critical",
        "a2-not-run", "f-partial", "g-skipped", "h-unavailable", "i-not-run",
        "j-complete", "k-not-applicable", "l-gate-medium-only", "m-advisory-critical", "n-required-not-applicable",
    ];

    public static TheoryData<string, string, StatusPill.StatusKind> StateTexts => new()
    {
        { ScanCoverageStates.Complete, "Complete", StatusPill.StatusKind.Success },
        { ScanCoverageStates.Partial, "Partial", StatusPill.StatusKind.Warning },
        { ScanCoverageStates.Skipped, "Skipped", StatusPill.StatusKind.Neutral },
        { ScanCoverageStates.Unavailable, "Unavailable", StatusPill.StatusKind.Warning },
        { ScanCoverageStates.NotApplicable, "Not applicable", StatusPill.StatusKind.Neutral },
    };

    [Fact]
    public void EachModule_HasARow_WithItsIdItsModeAndItsRequiredFlag()
    {
        var cut = RenderGrid(Coverage([Module("defender-storage-scan", mode: ScanModes.Gate, required: true), Module("defender-posture")]), 2);

        var rows = Cells(cut);

        Assert.Equal(["defender-posture", "advisory", "No"], rows[0][..3]);
        Assert.Equal(["defender-storage-scan", "gate", "Yes"], rows[1][..3]);
    }

    [Fact]
    public void TheGrid_HasTheSevenColumns_InOrder_AtTheCompactDensity()
    {
        var cut = RenderGrid(Coverage([Module("a")]), 1);

        Assert.Equal(Headers, cut.FindAll("thead th").Select(header => Words(header.TextContent)));
        Assert.Contains("forge-grid", cut.Find("table").ClassList);
    }

    [Fact]
    public void TheGrid_IsNamedForAScreenReader()
    {
        var cut = RenderGrid(Coverage([Module("a")]), 1);

        Assert.Equal("Scan coverage by module", cut.Find("table").GetAttribute("aria-label"));
    }

    [Fact]
    public void TheGrid_CallsNoService_ItOnlyShowsWhatItIsGiven()
    {
        RenderGrid(MixedCoverage(), MixedOrder.Length);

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

    [Theory]
    [MemberData(nameof(StateTexts))]
    public void EachState_HasItsOwnText_AndOnlyACompleteModuleLooksLikeAPass(string state, string label, StatusPill.StatusKind kind)
    {
        var complete = state == ScanCoverageStates.Complete;
        var cut = RenderGrid(Coverage([Module("a", state, complete ? 1 : 0.5, reason: complete ? null : "some-reason")]), 1);

        var pill = Assert.Single(cut.FindComponents<StatusPill>()).Instance;

        Assert.Equal(label, pill.Label);
        Assert.Equal(kind, pill.Kind);
        Assert.Equal(label, Cells(cut)[0][3]);
        Assert.Equal(complete, pill.Kind == StatusPill.StatusKind.Success);
    }

    [Fact]
    public void EveryStateOfTheVocabulary_HasALabelOfItsOwn_SoNoStateIsShownByColourAlone()
    {
        var labels = new List<string>();
        foreach (var state in ScanCoverageStates.All)
        {
            var cut = RenderGrid(Coverage([Module("a", state, 0.5, reason: "some-reason")]), 1);
            labels.Add(Assert.Single(cut.FindComponents<StatusPill>()).Instance.Label ?? string.Empty);
        }

        Assert.Equal(ScanCoverageStates.All.Count, labels.Distinct(StringComparer.Ordinal).Count());
        Assert.All(labels, label => Assert.False(string.IsNullOrWhiteSpace(label)));
        Assert.DoesNotContain("Unknown", labels);
    }

    // A state is exact text: a spelling that is not in the vocabulary (another case, a stray space, nothing at all) is unknown, and never
    // taken for the one it resembles.
    [Theory]
    [InlineData("mostly-fine")]
    [InlineData("Complete")]
    [InlineData("COMPLETE")]
    [InlineData(" complete")]
    [InlineData("")]
    public void AnUnknownState_IsShownAsUnknown_NeverAsAPass_AndSortsAmongTheProblems(string state)
    {
        var cut = RenderGrid(Coverage([Module("a-clean"), Module("b-odd", state, 1)]), 2);

        var pills = cut.FindComponents<StatusPill>().Select(pill => $"{pill.Instance.Label}/{pill.Instance.Kind}").ToList();

        Assert.Equal(["Unknown/Warning", "Complete/Success"], pills);
        Assert.Equal(["b-odd", "a-clean"], Cells(cut).Select(row => row[0]));
    }

    [Theory]
    [InlineData(0.0, "0 (0%)")]
    [InlineData(0.5, "0.5 (50%)")]
    [InlineData(1.0, "1 (100%)")]
    [InlineData(0.625, "0.625 (62.5%)")]
    [InlineData(0.57, "0.57 (57%)")]
    [InlineData(0.333333, "0.333 (33.3%)")]
    [InlineData(0.9996, "0.999 (99.9%)")]
    [InlineData(0.0004, "0 (0%)")]
    [InlineData(double.NaN, "0 (0%)")]
    [InlineData(-0.5, "0 (0%)")]
    [InlineData(1.5, "0 (0%)")]
    [InlineData(double.PositiveInfinity, "0 (0%)")]
    public void TheFraction_IsShownAsTextAndAsAPercentage_RoundedDown_SoOnlyAWholeScopeReads100(double fraction, string shown)
    {
        var cut = RenderGrid(Coverage([Module("a", ScanCoverageStates.Partial, fraction, reason: "some-reason")]), 1);

        Assert.Equal(shown, Cells(cut)[0][4]);
    }

    [Theory]
    [InlineData("de-DE")]
    [InlineData("fr-FR")]
    public void TheNumbers_UseADecimalPointAndNoGrouping_WhateverTheCurrentCulture(string culture)
    {
        var before = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = new CultureInfo(culture);
            var coverage = Coverage([Module("a", ScanCoverageStates.Partial, 0.625, reason: "some-reason", findings: new ScanFindingCounts(0, 0, 0, 0, 1500))]);

            var cut = RenderGrid(coverage, 1);
            var csv = CsvExport.Build(ScanCoverageGrid.RowsOf(coverage), ScanCoverageGrid.CsvColumns).Split("\r\n", StringSplitOptions.RemoveEmptyEntries);

            Assert.Equal("0.625 (62.5%)", Cells(cut)[0][4]);
            Assert.Equal("1500 info", Cells(cut)[0][6]);
            Assert.Equal("a,advisory,No,Partial,0.625,62.5,Some reason,0,0,0,0,1500", csv[1]);
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Theory]
    [InlineData(ScanCoverageStates.Partial, "awaiting-scan", "Awaiting scan")]
    [InlineData(ScanCoverageStates.Skipped, "disabled", "Disabled")]
    [InlineData(ScanCoverageStates.Unavailable, "engine-error", "Engine error")]
    [InlineData(ScanCoverageStates.Unavailable, "not-implemented", "Not implemented")]
    [InlineData(ScanCoverageStates.Partial, "not-recorded", "Not recorded")]
    [InlineData(ScanCoverageStates.NotApplicable, "no-vm-disk", "No vm disk")]
    [InlineData(ScanCoverageStates.Unavailable, "defender-for-storage-plan", "Defender for storage plan")]
    [InlineData(ScanCoverageStates.Partial, null, "Not recorded")]
    [InlineData(ScanCoverageStates.Partial, "   ", "Not recorded")]
    [InlineData(ScanCoverageStates.Partial, "-", "Not recorded")]
    [InlineData(ScanCoverageStates.Complete, null, "—")]
    [InlineData(ScanCoverageStates.Complete, "   ", "—")]
    public void TheReason_IsShownInWords_AMissingOneIsSaidSo_AndACompleteModuleNeedsNone(string state, string? reason, string shown)
    {
        var cut = RenderGrid(Coverage([Module("a", state, state == ScanCoverageStates.Complete ? 1 : 0.5, reason: reason)]), 1);

        Assert.Equal(shown, Cells(cut)[0][5]);
    }

    [Theory]
    [InlineData(0, 0, 0, 0, 0, "None reported")]
    [InlineData(1, 0, 0, 0, 0, "1 critical")]
    [InlineData(0, 2, 0, 0, 0, "2 high")]
    [InlineData(0, 0, 3, 0, 0, "3 medium")]
    [InlineData(0, 0, 0, 4, 0, "4 low")]
    [InlineData(0, 0, 0, 0, 5, "5 info")]
    [InlineData(1, 2, 3, 4, 5, "1 critical, 2 high, 3 medium, 4 low, 5 info")]
    [InlineData(0, 12, 0, 0, 1500, "12 high, 1500 info")]
    public void TheFindings_AreCountedBySeverity_AndOnlyTheOnesThatWereReportedAreNamed(int critical, int high, int medium, int low, int info, string shown)
    {
        var cut = RenderGrid(Coverage([Module("a", findings: new ScanFindingCounts(critical, high, medium, low, info))]), 1);

        Assert.Equal(shown, Cells(cut)[0][6]);
    }

    [Fact]
    public void TheRows_AreSortedProblemsFirst_ThenById()
    {
        var cut = RenderGrid(MixedCoverage(), MixedOrder.Length);

        Assert.Equal(MixedOrder, Cells(cut).Select(row => row[0]));
    }

    [Fact]
    public void ARequiredModuleThatIsNotComplete_ComesBeforeAGateModuleWithAFinding_EvenWithALaterId()
    {
        var coverage = Coverage(
        [
            Module("a-gate-high", mode: ScanModes.Gate, findings: OneHigh),
            Module("z-required-partial", ScanCoverageStates.Partial, 0.5, ScanModes.Gate, required: true, reason: "awaiting-scan"),
        ]);

        Assert.Equal(["z-required-partial", "a-gate-high"], ScanCoverageGrid.RowsOf(coverage).Select(row => row.Id));
    }

    [Fact]
    public void AGateModuleWithAFinding_ComesBeforeAModuleThatIsOnlyNotComplete_EvenWithALaterId()
    {
        var coverage = Coverage(
        [
            Module("a-advisory-partial", ScanCoverageStates.Partial, 0.5, reason: "awaiting-scan"),
            Module("z-gate-critical", mode: ScanModes.Gate, findings: OneCritical),
        ]);

        Assert.Equal(["z-gate-critical", "a-advisory-partial"], ScanCoverageGrid.RowsOf(coverage).Select(row => row.Id));
    }

    [Theory]
    [InlineData(ScanModes.Gate, 1, 0, 0, true)]
    [InlineData(ScanModes.Gate, 0, 1, 0, true)]
    [InlineData(ScanModes.Gate, 0, 0, 1, false)]
    [InlineData(ScanModes.Gate, 0, 0, 0, false)]
    [InlineData(ScanModes.Advisory, 1, 0, 0, false)]
    [InlineData(ScanModes.Advisory, 0, 1, 0, false)]
    public void OnlyAGateModuleWithAHighOrCriticalFinding_IsAGateFindingThatSortsFirst(string mode, int critical, int high, int medium, bool sortsFirst)
    {
        var coverage = Coverage([Module("a-clean"), Module("z-subject", mode: mode, findings: new ScanFindingCounts(critical, high, medium, 0, 0))]);

        var first = ScanCoverageGrid.RowsOf(coverage)[0].Id;

        Assert.Equal(sortsFirst ? "z-subject" : "a-clean", first);
    }

    [Theory]
    [InlineData(ScanCoverageStates.Partial)]
    [InlineData(ScanCoverageStates.Skipped)]
    [InlineData(ScanCoverageStates.Unavailable)]
    public void ARequiredModuleInAnyIncompleteState_IsAProblemThatSortsFirst(string state)
    {
        var coverage = Coverage([Module("a-clean"), Module("z-required", state, 0, ScanModes.Gate, required: true, reason: "some-reason")]);

        Assert.Equal("z-required", ScanCoverageGrid.RowsOf(coverage)[0].Id);
    }

    [Fact]
    public void ARequiredModuleThatIsNotApplicable_IsNotAProblem_ItNeverBlocksTheGate()
    {
        var coverage = Coverage([Module("a-clean"), Module("z-required", ScanCoverageStates.NotApplicable, 0, ScanModes.Gate, required: true, reason: "no-vm-disk")]);

        Assert.Equal(["a-clean", "z-required"], ScanCoverageGrid.RowsOf(coverage).Select(row => row.Id));
    }

    [Fact]
    public void TiesAreBrokenById_ByOrdinalComparison_WhateverTheCurrentCulture()
    {
        var before = CultureInfo.CurrentCulture;
        try
        {
            // In Lithuanian "y" sorts between "i" and "j"; an ordinal order does not care which culture is current.
            CultureInfo.CurrentCulture = new CultureInfo("lt-LT");
            var clean = Coverage([Module("y"), Module("j"), Module("i")]);
            var problems = Coverage([Module("y", ScanCoverageStates.Partial, 0.5, reason: "r"), Module("j", ScanCoverageStates.Partial, 0.5, reason: "r"), Module("i", ScanCoverageStates.Partial, 0.5, reason: "r")]);

            Assert.Equal(["i", "j", "y"], Cells(RenderGrid(clean, 3)).Select(row => row[0]));
            Assert.Equal(["i", "j", "y"], Cells(RenderGrid(problems, 3)).Select(row => row[0]));
            Assert.Equal(["i", "j", "y"], ScanCoverageGrid.RowsOf(Coverage([], ["y", "j", "i"])).Select(row => row.Id));
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Fact]
    public void TheIdComparison_IsCaseSensitive_AnUpperCaseLetterSortsBeforeALowerCaseOne()
    {
        var coverage = Coverage([Module("a"), Module("B")]);

        Assert.Equal(["B", "a"], ScanCoverageGrid.RowsOf(coverage).Select(row => row.Id));
    }

    [Fact]
    public void TheOrder_IsTheSame_WhateverOrderTheModulesAndTheRecommendedIdsComeIn()
    {
        var coverage = MixedCoverage();
        var modules = coverage.Modules.ToList();
        var notRun = coverage.RecommendedNotRun.ToList();

        for (var shift = 0; shift < modules.Count; shift++)
        {
            var rotated = modules.Skip(shift).Concat(modules.Take(shift)).ToList();
            var reversed = Enumerable.Reverse(rotated).ToList();
            foreach (var arrangement in new[] { rotated, reversed })
            {
                var shuffled = coverage with { Modules = arrangement, RecommendedNotRun = shift % 2 == 0 ? notRun : Enumerable.Reverse(notRun).ToList() };

                Assert.Equal(MixedOrder, ScanCoverageGrid.RowsOf(shuffled).Select(row => row.Id));
            }
        }
    }

    [Fact]
    public void ARecommendedModuleThatDidNotRun_HasItsOwnClearlyLabelledRow_NeverAPassingOne()
    {
        var cut = RenderGrid(Coverage([Module("b-ran")], recommendedNotRun: ["a-not-run"]), 2);

        var row = Cells(cut)[0];
        var pill = cut.FindComponents<StatusPill>()[0].Instance;

        Assert.Equal(
            ["a-not-run", "—", "—", "Recommended, not run", "0 (0%)", "Recommended for this CELL type, but it has no result: nothing was inspected.", "Not inspected"],
            row);
        Assert.Equal("Recommended, not run", pill.Label);
        Assert.Equal(StatusPill.StatusKind.Warning, pill.Kind);
        Assert.NotEqual(StatusPill.StatusKind.Success, pill.Kind);
    }

    [Fact]
    public void EveryRecommendedModuleThatDidNotRun_GetsARow_AndNoneOfThemReadsAsComplete()
    {
        var cut = RenderGrid(Coverage([], recommendedNotRun: ["x", "y", "z"]), 3);

        var labels = cut.FindComponents<StatusPill>().Select(pill => pill.Instance.Label ?? string.Empty).ToList();

        Assert.Equal(["Recommended, not run", "Recommended, not run", "Recommended, not run"], labels);
        Assert.Equal(["x", "y", "z"], Cells(cut).Select(row => row[0]));
    }

    [Fact]
    public void APartnerScanRow_IsNamedByItsId_WithNoCatalogLookupAndNoLink()
    {
        var cut = RenderGrid(Coverage([Module("partner-scan", mode: ScanModes.Gate, required: true)]), 1);

        var row = cut.Find("tbody tr.fluent-data-grid-row");

        Assert.Equal("partner-scan", Words(row.QuerySelectorAll("td")[0].TextContent));
        Assert.Empty(row.QuerySelectorAll("a, fluent-anchor, fluent-button, button, [role=link]"));
    }

    [Fact]
    public void AModuleIdWithMarkup_IsShownAsText_NotAsMarkup()
    {
        const string id = "<img src=x onerror=alert(1)>";

        var cut = RenderGrid(Coverage([Module(id)]), 1);

        Assert.Equal(id, Cells(cut)[0][0]);
        Assert.Empty(cut.FindAll("img"));
    }

    [Fact]
    public void WithoutCoverage_TheGridSaysSo_AndShowsNoGrid()
    {
        var cut = Render<ScanCoverageGrid>(parameters => parameters.Add(grid => grid.Coverage, (DrScanCoverage?)null));

        Assert.Contains(NoCoverageMessage, cut.Markup, StringComparison.Ordinal);
        Assert.Empty(cut.FindAll("table"));
        Assert.Empty(cut.FindAll("tbody tr"));
    }

    [Fact]
    public void ACoverageWithNoRows_SaysNoModuleRan_AndShowsNoGrid()
    {
        var cut = Render<ScanCoverageGrid>(parameters => parameters.Add(grid => grid.Coverage, Coverage([])));

        Assert.Contains("No scan module ran in this drill, and none was recommended for its CELL type.", cut.Markup, StringComparison.Ordinal);
        Assert.DoesNotContain(NoCoverageMessage, cut.Markup, StringComparison.Ordinal);
        Assert.Empty(cut.FindAll("table"));
    }

    [Fact]
    public void TheGrid_OnlyShowsWhatWasRecorded_ItHasNoControls()
    {
        var cut = RenderGrid(MixedCoverage(), MixedOrder.Length);

        Assert.Empty(cut.FindAll("a, button, input, select, textarea, fluent-anchor, fluent-button, fluent-text-input"));
    }

    [Fact]
    public void TheGridCarriesTheMostRowsACoverageCanHold()
    {
        var modules = Enumerable.Range(0, 32).Select(index => Module($"module-{index:D2}")).ToList();
        var notRun = Enumerable.Range(0, 32).Select(index => $"recommended-{index:D2}").ToList();

        var cut = RenderGrid(Coverage(modules, notRun), 64);

        Assert.Equal(64, cut.FindAll("tbody tr.fluent-data-grid-row").Count);
        Assert.Equal("recommended-00", Cells(cut)[0][0]);
        Assert.Equal("module-31", Cells(cut)[63][0]);
    }

    [Fact]
    public void TheCsv_IsTheGridAsText_OneLineForEachRow_InTheGridsOrder()
    {
        var coverage = Coverage(
            [
                Module("m2", findings: new ScanFindingCounts(0, 0, 0, 2, 0)),
                Module("m1", ScanCoverageStates.Partial, 0.5, ScanModes.Gate, required: true, reason: "awaiting-scan", findings: OneHigh),
            ],
            recommendedNotRun: ["m0"]);

        var lines = CsvExport.Build(ScanCoverageGrid.RowsOf(coverage), ScanCoverageGrid.CsvColumns).Split("\r\n", StringSplitOptions.RemoveEmptyEntries);

        Assert.Equal(
            [
                "Module,Mode,Required,Coverage state,Fraction inspected (0-1),Inspected (%),Reason,Critical findings,High findings,Medium findings,Low findings,Info findings",
                "m1,gate,Yes,Partial,0.5,50,Awaiting scan,0,1,0,0,0",
                "m0,,,\"Recommended, not run\",0,0,\"Recommended for this CELL type, but it has no result: nothing was inspected.\",,,,,",
                "m2,advisory,No,Complete,1,100,,0,0,0,2,0",
            ],
            lines);
    }

    [Fact]
    public void TheCsv_NamesEveryStateOfTheVocabularyInWordsOfItsOwn()
    {
        var coverage = Coverage([.. ScanCoverageStates.All.Select((state, index) => Module($"m{index}", state, 0.5, reason: "some-reason"))]);
        var stateColumn = Assert.Single(ScanCoverageGrid.CsvColumns, column => column.Header == "Coverage state");

        var states = ScanCoverageGrid.RowsOf(coverage).Select(row => stateColumn.Value(row)).ToList();

        Assert.Equal(ScanCoverageStates.All.Count, states.Count);
        Assert.Equal(states.Count, states.Distinct(StringComparer.Ordinal).Count());
        Assert.DoesNotContain("Unknown", states);
    }

    private IRenderedComponent<ScanCoverageGrid> RenderGrid(DrScanCoverage coverage, int expectedRows)
    {
        var cut = Render<ScanCoverageGrid>(parameters => parameters.Add(grid => grid.Coverage, coverage));
        cut.WaitForAssertion(() => Assert.Equal(expectedRows, cut.FindAll("tbody tr.fluent-data-grid-row").Count), DispatcherWait);
        return cut;
    }

    private static List<string[]> Cells(IRenderedComponent<ScanCoverageGrid> cut) =>
        [.. cut.FindAll("tbody tr.fluent-data-grid-row").Select(row => row.QuerySelectorAll("td").Select(cell => Words(cell.TextContent)).ToArray())];

    // The text of an element as a reader sees it: one space between words, none at the ends.
    private static string Words(string? text) =>
        string.Join(' ', (text ?? string.Empty).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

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

    // One module for each way the order tells them apart, written out of order: four problems that block (the last has a gate
    // finding too), two gate findings, five other modules that are not complete or did not run, and five that are no problem.
    private static DrScanCoverage MixedCoverage() => Coverage(
        [
            Module("n-required-not-applicable", ScanCoverageStates.NotApplicable, 0, ScanModes.Gate, required: true, reason: "no-vm-disk"),
            Module("l-gate-medium-only", mode: ScanModes.Gate, findings: OneMedium),
            Module("m-advisory-critical", findings: OneCritical),
            Module("j-complete"),
            Module("k-not-applicable", ScanCoverageStates.NotApplicable, 0, reason: "no-storage"),
            Module("h-unavailable", ScanCoverageStates.Unavailable, 0, reason: "engine-error"),
            Module("g-skipped", ScanCoverageStates.Skipped, 0, reason: "disabled"),
            Module("f-partial", ScanCoverageStates.Partial, 0.5, reason: "awaiting-scan"),
            Module("e-gate-critical", mode: ScanModes.Gate, findings: OneCritical),
            Module("d-gate-high", mode: ScanModes.Gate, findings: OneHigh),
            Module("z-required-partial-and-gate-high", ScanCoverageStates.Partial, 0.5, ScanModes.Gate, required: true, reason: "awaiting-scan", findings: OneHigh),
            Module("c-required-unavailable", ScanCoverageStates.Unavailable, 0, ScanModes.Gate, required: true, reason: "engine-error"),
            Module("b-required-skipped", ScanCoverageStates.Skipped, 0, ScanModes.Gate, required: true, reason: "disabled"),
            Module("a-required-partial", ScanCoverageStates.Partial, 0.5, ScanModes.Gate, required: true, reason: "awaiting-scan"),
        ],
        recommendedNotRun: ["i-not-run", "a2-not-run"]);
}
