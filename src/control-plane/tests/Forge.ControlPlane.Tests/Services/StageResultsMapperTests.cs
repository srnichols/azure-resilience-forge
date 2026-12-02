using System.Collections.Immutable;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The mapping from recorded stage drills to the views of the surfaces: the score, RTO and RPO are
/// copied from the recorded row and never computed, an unknown verdict is never met, the legacy actual columns never become a measured value,
/// and a protected-but-never-proven count exists only where a posture measurement stands behind it.
/// </summary>
public sealed class StageResultsMapperTests
{
    private static readonly DateTimeOffset Noon = new(2026, 10, 22, 12, 0, 0, TimeSpan.Zero);

    private static RecordedDrill Drill(
        string id = "val-1", string cell = "cell-a", string customer = "cust-a", string overall = ScanOverallResults.Pass, DateTimeOffset? at = null,
        int score = 90, int? rtoTarget = 3600, int? rpoTarget = 900, int? rtoActual = 100, int? rpoActual = 100) => new()
        {
            ValidationId = id,
            CellId = cell,
            CustomerId = customer,
            OverallResult = overall,
            TimeGenerated = at ?? Noon,
            ConfidenceScore = score,
            RTOTargetSeconds = rtoTarget,
            RPOTargetSeconds = rpoTarget,
            RTOActualSeconds = rtoActual,
            RPOActualSeconds = rpoActual,
        };

    private static RecordedMeasured Measured(
        string verdict, string basis = "rto-app", int? value = 100, int? target = 3600, string? reason = null, string source = "platform", string confidence = "high", string bound = "exact") => new()
        {
            Basis = basis,
            ValueSeconds = value,
            TargetSeconds = target,
            Verdict = verdict,
            Reason = reason,
            Source = source,
            Confidence = confidence,
            Bound = bound,
        };

    private static RecordedStageModule Module(string stage, string id, string state = "complete", int? protectedItems = null, int? neverDrilled = null) => new()
    {
        Stage = stage,
        Id = id,
        Version = "1.0.0",
        Mode = "advisory",
        State = state,
        Fraction = 1,
        PostureProtected = protectedItems,
        PostureNeverDrilled = neverDrilled,
    };

    private static RecordedStageDrill Stage(RecordedDrill drill, RecordedMeasured? rto = null, RecordedMeasured? rpo = null, string? version = "2.0", params RecordedStageModule[] modules) => new()
    {
        Drill = drill,
        Rto = rto,
        Rpo = rpo,
        ScoreVersion = version,
        Modules = [.. modules],
    };

    private static RecordedStageModule Inventory(int? protectedItems, int? neverDrilled) => Module("protect", "recoverability-inventory", protectedItems: protectedItems, neverDrilled: neverDrilled);

    // ----- The state of a row -----

    [Theory]
    [InlineData("pass", "met", "met", "proven")]
    [InlineData("pass", "met", "unknown", "partial")]
    [InlineData("pass", "unknown", "met", "partial")]
    [InlineData("pass", "unknown", "unknown", "partial")]
    [InlineData("pass", "met", "missed", "failing")]
    [InlineData("pass", "missed", "met", "failing")]
    [InlineData("partial", "met", "met", "partial")]
    [InlineData("partial", "unknown", "unknown", "partial")]
    [InlineData("partial", "missed", "met", "failing")]
    [InlineData("fail", "met", "met", "failing")]
    [InlineData("fail", "unknown", "unknown", "failing")]
    [InlineData("error", "met", "met", "failing")]
    public void TheState_IsProvenOnlyWhenTheResultIsPassAndBothVerdictsAreMet(string overall, string rtoVerdict, string rpoVerdict, string expected)
    {
        var drill = Stage(Drill(overall: overall), Measured(rtoVerdict), Measured(rpoVerdict, basis: "rpo"));

        var row = Assert.Single(StageResultsMapper.ToCellRows([drill], ScanResultsSources.Workspace));

        Assert.Equal(expected, row.State);
    }

    [Fact]
    public void ARowWithNoMeasuredObject_HasTheVerdictUnknownWithTheReasonNotMeasured_AndIsNeverProven()
    {
        var drill = Stage(Drill(rtoActual: 100, rpoActual: 100, rtoTarget: 3600, rpoTarget: 900));

        var row = Assert.Single(StageResultsMapper.ToCellRows([drill], ScanResultsSources.Workspace));

        Assert.Equal(RecoverabilityStates.Partial, row.State);
        Assert.Equal(("unknown", "not-measured", null, 3600, "none", "none", "none"), Shown(row.Rto!));
        Assert.Equal(("unknown", "not-measured", null, 900, "none", "none", "none"), Shown(row.Rpo!));
    }

    private static (string Verdict, string? Reason, int? Value, int? Target, string Source, string Confidence, string Bound) Shown(MeasuredRecoveryView view) =>
        (view.Verdict, view.Reason, view.ValueSeconds, view.TargetSeconds, view.Source, view.Confidence, view.Bound);

    [Fact]
    public void TheLegacyActualColumns_NeverBecomeAMeasuredValue()
    {
        // The legacy columns say 100 seconds and met; the measured object says nothing was measured, and that is what the view shows.
        var measured = Measured("unknown", value: null, reason: "not-measured", source: "none", confidence: "none", bound: "none");
        var drill = Stage(Drill(rtoActual: 100, rpoActual: 100), measured, measured);

        var row = Assert.Single(StageResultsMapper.ToCellRows([drill], ScanResultsSources.Workspace));

        Assert.Null(row.Rto!.ValueSeconds);
        Assert.Null(row.Rpo!.ValueSeconds);
        Assert.Equal("unknown", row.Rto.Verdict);
    }

    [Fact]
    public void TheTarget_ComesFromTheMeasuredObject_ElseFromTheLegacyTargetColumn()
    {
        var withTarget = Stage(Drill(rtoTarget: 3600, rpoTarget: 900), Measured("met", target: 7200), Measured("met", basis: "rpo", target: 1800));
        var withoutTarget = Stage(Drill(id: "val-2", cell: "cell-b", rtoTarget: 3600, rpoTarget: 900), Measured("unknown", target: null, reason: "no-target"), Measured("unknown", basis: "rpo", target: null, reason: "no-target"));
        var none = Stage(Drill(id: "val-3", cell: "cell-c", rtoTarget: null, rpoTarget: null), Measured("unknown", target: null, reason: "no-target"));

        var rows = StageResultsMapper.ToCellRows([withTarget, withoutTarget, none], ScanResultsSources.Workspace).ToDictionary(row => row.CellId!);

        Assert.Equal((7200, 1800), (rows["cell-a"].Rto!.TargetSeconds, rows["cell-a"].Rpo!.TargetSeconds));
        Assert.Equal((3600, 900), (rows["cell-b"].Rto!.TargetSeconds, rows["cell-b"].Rpo!.TargetSeconds));
        Assert.Null(rows["cell-c"].Rto!.TargetSeconds);
        Assert.Equal("no-target", rows["cell-c"].Rto!.Reason);
    }

    [Fact]
    public void AnUnknownVerdict_KeepsItsRecordedReason_AndAMetOneHasNone()
    {
        var drill = Stage(Drill(), Measured("unknown", value: 900, reason: "lower-bound", source: "forge-timer", confidence: "medium", bound: "lower-bound"), Measured("met", basis: "rpo"));

        var row = Assert.Single(StageResultsMapper.ToCellRows([drill], ScanResultsSources.Workspace));

        Assert.Equal(("unknown", "lower-bound", 900, 3600, "forge-timer", "medium", "lower-bound"), Shown(row.Rto!));
        Assert.Equal(("met", null, 100, 3600, "platform", "high", "exact"), Shown(row.Rpo!));
        Assert.Equal("rto-app", row.Rto!.Basis);
    }

    // ----- Rows, one for each CELL -----

    [Fact]
    public void ACellRow_IsTheLatestDrillOfItsCellAmongTheRowsRead_AndRemembersWhenTheCellWasLastProven()
    {
        var older = Stage(Drill(id: "val-old", at: Noon.AddDays(-3), score: 95), Measured("met"), Measured("met", basis: "rpo"));
        var newer = Stage(Drill(id: "val-new", at: Noon, overall: ScanOverallResults.Fail, score: 40), Measured("missed", value: 9000), Measured("met", basis: "rpo"));
        var other = Stage(Drill(id: "val-b", cell: "cell-b", customer: "cust-b", at: Noon.AddDays(-1)), Measured("met"), Measured("met", basis: "rpo"));

        var rows = StageResultsMapper.ToCellRows([older, other, newer], ScanResultsSources.Workspace);

        Assert.Equal(["cell-a", "cell-b"], rows.Select(row => row.Id));
        var cellA = rows[0];
        Assert.Equal(("cell", "cell-a", "cell-a", "cust-a", "failing", "val-new", "fail", 40, "2.0"), (cellA.Kind, cellA.Name, cellA.CellId, cellA.CustomerId, cellA.State, cellA.LastDrillId, cellA.OverallResult, cellA.Score, cellA.ScoreVersion));
        Assert.Equal(Noon.AddDays(-3), cellA.LastProvenAt);
        var cellB = rows[1];
        Assert.Equal(("proven", "val-b", Noon.AddDays(-1)), (cellB.State, cellB.LastDrillId, cellB.LastProvenAt));
        Assert.All(rows, row => Assert.Equal(ScanResultsSources.Workspace, row.DataSource));
    }

    [Fact]
    public void ACellThatWasNeverProvenAmongTheRowsRead_HasNoLastProvenAt()
    {
        var drill = Stage(Drill(overall: ScanOverallResults.Fail), Measured("met"), Measured("met", basis: "rpo"));

        Assert.Null(Assert.Single(StageResultsMapper.ToCellRows([drill], ScanResultsSources.Workspace)).LastProvenAt);
    }

    [Fact]
    public void TheRowsAreOrderedByIdInOrdinalOrder_WhateverTheOrderTheyWereReadIn()
    {
        string[] cells = ["cell-c", "cell-A", "cell-b", "cell-a"];
        var drills = cells.Select((cell, index) => Stage(Drill(id: $"val-{index}", cell: cell))).ToArray();

        var ids = StageResultsMapper.ToCellRows(drills, ScanResultsSources.Workspace).Select(row => row.Id).ToArray();

        Assert.Equal(["cell-A", "cell-a", "cell-b", "cell-c"], ids);
    }

    [Fact]
    public void TheScoreAndTheMeasuredValues_AreCopiedFromTheRecordedRow_NeverComputed()
    {
        // Every dimension is 100 and the recorded score is 55: a score computed from the row would not be 55.
        var drill = Stage(
            Drill(score: 55) with { DataHealthScore = 100, InfraHealthScore = 100, RecoveryHealthScore = 100, SecurityHealthScore = 100, SmokeTestsTotal = 9, SmokeTestsPassed = 9 },
            Measured("met", value: 1234),
            Measured("met", basis: "rpo", value: 77));

        var row = Assert.Single(StageResultsMapper.ToCellRows([drill], ScanResultsSources.Workspace));

        Assert.Equal((55, "2.0", 1234, 77), (row.Score, row.ScoreVersion, row.Rto!.ValueSeconds, row.Rpo!.ValueSeconds));
    }

    // ----- The protected-but-never-proven count -----

    [Theory]
    [InlineData(10, 3, 3)]
    [InlineData(10, 0, 0)]
    [InlineData(10, 10, 10)]
    [InlineData(10, 11, null)]
    [InlineData(null, 3, null)]
    [InlineData(10, null, null)]
    [InlineData(null, null, null)]
    public void NeverProven_IsTheCountOnlyWhenBothPostureMeasurementsAreThere_AndNeverDrilledIsAtMostProtected(int? protectedItems, int? neverDrilled, int? expected)
    {
        var drill = Stage(Drill(), null, null, "2.0", Inventory(protectedItems, neverDrilled));

        Assert.Equal(expected, StageResultsMapper.NeverProvenOf(drill));
        Assert.Equal(expected, Assert.Single(StageResultsMapper.ToCellRows([drill], ScanResultsSources.Workspace)).NeverProven);
    }

    [Fact]
    public void NeverProven_IsReadFromTheLatestDrillOfTheCellAlone_AndFromNoOtherModule()
    {
        var older = Stage(Drill(id: "val-old", at: Noon.AddDays(-1)), null, null, "2.0", Inventory(10, 3));
        var newer = Stage(Drill(id: "val-new", at: Noon), null, null, "2.0", Module("restore", "azure-backup-vm", protectedItems: 10, neverDrilled: 3));

        var row = Assert.Single(StageResultsMapper.ToCellRows([older, newer], ScanResultsSources.Workspace));

        Assert.Null(row.NeverProven);
        Assert.Null(StageResultsMapper.NeverProvenOf(newer));
        Assert.Equal(3, StageResultsMapper.NeverProvenOf(older));
    }

    [Fact]
    public void ACountsOnlyPosture_HoldsTheTwoCountsAndNothingTheTelemetryDoesNotCarry()
    {
        var drill = Stage(Drill(), null, null, "2.0", Inventory(14, 3));

        var posture = StageResultsMapper.ToCountsOnlyPosture(drill);

        Assert.NotNull(posture);
        Assert.Equal((null, 14, 3, Noon), (posture.Items.Total, posture.Items.Protected, posture.Items.NeverDrilled, posture.Items.LastDrillAt));
        Assert.Equal(Noon, posture.CheckedAt);
        Assert.Null(posture.Scope);
        Assert.Null(posture.Baseline);
        Assert.Null(posture.Gate);
        Assert.Empty(posture.Vaults);
        Assert.Empty(posture.Findings);
        Assert.Equal((0, 0), (posture.VaultsOmitted, posture.FindingsOmitted));
    }

    [Theory]
    [InlineData(null, 3)]
    [InlineData(14, null)]
    [InlineData(2, 3)]
    public void ACountsOnlyPosture_IsNull_WhenAMeasurementIsMissingOrNeverDrilledExceedsProtected(int? protectedItems, int? neverDrilled)
    {
        Assert.Null(StageResultsMapper.ToCountsOnlyPosture(Stage(Drill(), null, null, "2.0", Inventory(protectedItems, neverDrilled))));
        Assert.Null(StageResultsMapper.ToCountsOnlyPosture(Stage(Drill())));
    }

    // ----- What a run holds -----

    [Fact]
    public void RunEvidence_CarriesTheRecordedValues_TheWholeModuleListInStageOrder_AndANullPointerWithTheMessageThatSaysWhy()
    {
        var modules = new[]
        {
            Module("score", "rto-collector"), Module("scan", "defender-ti", "partial"), Module("protect", "vault-cmk"), Module("scan", "defender-posture"), Module("protect", "drill-queue"),
        };
        var drill = Stage(Drill(id: "val-9", score: 71), Measured("met"), Measured("unknown", basis: "rpo", value: null, reason: "not-measured", source: "none", confidence: "none", bound: "none"), "2.0", modules);

        var evidence = StageResultsMapper.ToRunEvidence(drill, ScanResultsSources.Workspace);

        Assert.Equal(("val-9", "cell-a", Noon, "pass", 71, "2.0", ScanResultsSources.Workspace), (evidence.OperationId, evidence.CellId, evidence.CompletedAt, evidence.OverallResult, evidence.Score, evidence.ScoreVersion, evidence.DataSource));
        Assert.Equal("met", evidence.Rto!.Verdict);
        Assert.Equal("unknown", evidence.Rpo!.Verdict);
        Assert.Equal(
            [("protect", "drill-queue"), ("protect", "vault-cmk"), ("scan", "defender-posture"), ("scan", "defender-ti"), ("score", "rto-collector")],
            evidence.Modules.Select(module => (module.Stage, module.Id)));
        Assert.Null(evidence.EvidenceBundle);
        Assert.Equal(StageResultsMessages.EvidencePointer, evidence.Message);
    }

    [Fact]
    public void TheEvidenceMessage_IsTypedOnce_SaysWhyAndNamesNoDecisionOrConcern()
    {
        Assert.Equal("No evidence pointer is available: no evidence index is published yet. Verify a bundle offline with Test-EvidenceBundle.", StageResultsMessages.EvidencePointer);
        Assert.DoesNotMatch(new Regex(@"\b(?:D|DC|CL|CGI|C|CHG)-\d+", RegexOptions.CultureInvariant), StageResultsMessages.EvidencePointer);
        Assert.Equal("Recorded drill results aren't configured. Set ScanResults:WorkspaceId to read them from a Log Analytics workspace.", StageResultsMessages.Unconfigured);
    }

    [Fact]
    public void RunEvidence_KeepsEveryModuleOfTheDrill_TheTools_NotTheMapper_DoThePaging()
    {
        var modules = Enumerable.Range(0, 150).Select(index => Module("score", $"module-{index:000}")).ToArray();

        var evidence = StageResultsMapper.ToRunEvidence(Stage(Drill(), null, null, "2.0", modules), ScanResultsSources.Demo);

        Assert.Equal(150, evidence.Modules.Count);
        Assert.Equal(ScanResultsSources.Demo, evidence.DataSource);
    }

    [Fact]
    public void AModule_IsShownWithItsCoverageAndFindingCountsAndNothingElse()
    {
        var recorded = Module("scan", "defender-posture", "partial") with { Reason = "timeout", Fraction = 0.5, FindingCounts = new ScanFindingCounts(1, 2, 3, 4, 5), Required = true, Mode = "gate" };

        var view = Assert.Single(StageResultsMapper.ToRunEvidence(Stage(Drill(), null, null, "2.0", recorded), ScanResultsSources.Workspace).Modules);

        Assert.Equal(("scan", "defender-posture", "1.0.0", "gate", true, "partial", "timeout", 0.5, new ScanFindingCounts(1, 2, 3, 4, 5)), (view.Stage, view.Id, view.Version, view.Mode, view.Required, view.State, view.Reason, view.Fraction, view.FindingCounts));
    }

    [Fact]
    public void TheVocabularies_AreTypedOnce_AndTheViewLimitsAreTheCapsOfThePlan()
    {
        Assert.Equal(StageNames.Names, string.Join(", ", ScoreStages.All));
        Assert.Equal(ScoreStages.All, StageNames.All);
        Assert.Equal(["P1", "P2", "P3", "P4"], StageTiers.All);
        Assert.Equal(["proven", "failing", "partial", "never-proven"], RecoverabilityStates.All);
        Assert.Equal(["cell", "workload"], RecoverabilityKinds.All);
        Assert.Equal(["posture.items.protected", "posture.items.neverdrilled"], PostureMeasurementNames.All);
        Assert.Equal(["rto-app", "rto-data", "rpo"], MeasuredBases.All);
        Assert.Equal(["platform", "in-guest", "forge-timer", "estimate", "none"], MeasuredSources.All);
        Assert.Equal(["high", "medium", "low", "none"], MeasuredConfidences.All);
        Assert.Equal(["exact", "lower-bound", "none"], MeasuredBounds.All);
        Assert.Equal(["not-measured", "no-target", "estimate", "lower-bound", "clock-order", "invalid-target"], MeasuredReasons.All);
        Assert.Equal((50, 25, 25, 10, 10, 25, 25, 10, 25), (StageViewLimits.Options, StageViewLimits.Prerequisites, StageViewLimits.EgressHosts, StageViewLimits.IdentityRoles, StageViewLimits.DocumentationLinks, StageViewLimits.Vaults, StageViewLimits.Findings, StageViewLimits.Suggestions, StageViewLimits.Warnings));
    }

    [Fact]
    public void NeitherTheMapperNorTheSamplesNorTheService_DependsOnTheScoreInputSource()
    {
        var flags = System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.Static | System.Reflection.BindingFlags.DeclaredOnly;
        foreach (var type in new[] { typeof(StageResultsMapper), typeof(StageResultsService), typeof(DemoStageSamples) })
        {
            var parameters = type.GetConstructors(System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)
                .SelectMany(constructor => constructor.GetParameters())
                .Concat(type.GetMethods(flags).SelectMany(method => method.GetParameters()))
                .Select(parameter => parameter.ParameterType)
                .Concat(type.GetFields(flags).Select(field => field.FieldType))
                .Concat(type.GetProperties(flags).Select(property => property.PropertyType));

            Assert.DoesNotContain(parameters, parameterType => typeof(IScoreInputSource).IsAssignableFrom(parameterType));
        }
    }
}
