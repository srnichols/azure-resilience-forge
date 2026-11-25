using System.Globalization;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// ScoreV2 in C#. <see cref="ScoreV2.Compute"/> derives four dimensions from
/// the coverage, the findings and the measured verdicts of every stage and follows the PowerShell engine
/// (<c>Get-ScoreV2</c>) rule by rule; <see cref="ScoreV2ParityTests"/> proves the two agree on the shared fixtures and
/// this file pins each rule on its own: the constants against <c>definition.json</c>, the arithmetic (the midpoints, the
/// 4-decimal dimensions, the cap), the sets that count, the gate rules, the reasons, the refusals and the mapper into the
/// eight members of <see cref="DrConfidenceResult"/> (CL-4).
/// </summary>
public sealed class ScoreV2Tests
{
    private const string Canary = "canary";

    private static readonly DateTimeOffset Assessed = new(2026, 11, 13, 12, 0, 0, TimeSpan.Zero);

    private static readonly IReadOnlyDictionary<string, double> ScanWeights =
        new Dictionary<string, double>(StringComparer.Ordinal) { ["malware-scan"] = 3, ["posture-scan"] = 2 };

    // ---- the constants equal definition.json -------------------------------------------------------------------

    [Fact]
    public void TheVersion_IsTheOneOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();

        Assert.Equal(ScoreConstants.Version, definition.RootElement.GetProperty("version").GetString());
        Assert.Equal("2.0", ScoreConstants.Version);
    }

    [Fact]
    public void TheDimensionWeights_AreThoseOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();
        var expected = definition.RootElement.GetProperty("dimensionWeights").EnumerateObject().ToDictionary(p => p.Name, p => p.Value.GetDouble(), StringComparer.Ordinal);

        Assert.Equal(expected.OrderBy(p => p.Key, StringComparer.Ordinal), ScoreConstants.DimensionWeights.OrderBy(p => p.Key, StringComparer.Ordinal));
        Assert.Equal(4, expected.Count);
    }

    [Fact]
    public void TheStageToDimensionMap_IsThatOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();
        var expected = definition.RootElement.GetProperty("stageDimension").EnumerateObject().ToDictionary(p => p.Name, p => p.Value.GetString()!, StringComparer.Ordinal);

        Assert.Equal(expected.OrderBy(p => p.Key, StringComparer.Ordinal), ScoreConstants.StageDimension.OrderBy(p => p.Key, StringComparer.Ordinal));
        Assert.Equal(
            definition.RootElement.GetProperty("outsideEveryDimension").EnumerateArray().Select(e => e.GetString()!),
            ScoreConstants.OutsideEveryDimension);
    }

    [Fact]
    public void TheStageOrder_IsThatOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();

        Assert.Equal(definition.RootElement.GetProperty("stageOrder").EnumerateArray().Select(e => e.GetString()!), ScoreStages.All);
        Assert.Equal(8, ScoreStages.All.Count);
    }

    [Fact]
    public void TheSeverityScores_AreThoseOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();
        var expected = definition.RootElement.GetProperty("severityScore").EnumerateObject().ToDictionary(p => p.Name, p => p.Value.GetDouble(), StringComparer.Ordinal);

        Assert.Equal(expected.OrderBy(p => p.Key, StringComparer.Ordinal), ScoreConstants.SeverityScore.OrderBy(p => p.Key, StringComparer.Ordinal));
        Assert.Equal(ScoreSeverities.All.Order(StringComparer.Ordinal), expected.Keys.Order(StringComparer.Ordinal));
    }

    [Fact]
    public void TheThresholdsTheGradesAndTheCap_AreThoseOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();
        var root = definition.RootElement;

        Assert.Equal(ScoreConstants.PassThreshold, root.GetProperty("passThreshold").GetDouble());
        Assert.Equal(ScoreConstants.RecoveryCap, root.GetProperty("recoveryCap").GetDouble());
        Assert.Equal(
            root.GetProperty("grades").EnumerateArray().Select(g => $"{g.GetProperty("name").GetString()}:{g.GetProperty("from").GetDouble().ToString(CultureInfo.InvariantCulture)}"),
            ScoreConstants.Grades.Select(g => $"{g.Name}:{g.From.ToString(CultureInfo.InvariantCulture)}"));
    }

    [Fact]
    public void TheRoundingAndTheReasonLimit_AreThoseOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();
        var root = definition.RootElement;

        Assert.Equal(ScoreConstants.DimensionDecimals, root.GetProperty("dimensionDecimals").GetInt32());
        Assert.Equal(ScoreConstants.OverallDecimals, root.GetProperty("overallDecimals").GetInt32());
        Assert.Equal(root.GetProperty("rounding").GetString(), ScoreConstants.Rounding.ToString());
        Assert.Equal(ScoreConstants.ReasonLimit, root.GetProperty("reasonLimit").GetInt32());
    }

    [Fact]
    public void TheReasonCodes_AreThoseOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();

        Assert.Equal(
            definition.RootElement.GetProperty("reasonCodes").EnumerateArray().Select(e => e.GetString()!).Order(StringComparer.Ordinal),
            ScoreReasonCodes.All.Order(StringComparer.Ordinal));
        Assert.Equal(10, ScoreReasonCodes.All.Count);
    }

    [Fact]
    public void TheCorroborationModules_AreThoseOfTheDefinition()
    {
        using var definition = ScoreFixtures.ReadDefinition();

        Assert.Equal(
            definition.RootElement.GetProperty("corroborationModules").EnumerateArray().Select(e => e.GetString()!),
            ScoreConstants.CorroborationModules);
    }

    [Fact]
    public void TheWeights_OfTheFourDimensionsAddUpToOne()
    {
        var sum = 0.0;
        foreach (var dimension in ScoreDimensions.All)
        {
            sum += ScoreConstants.DimensionWeights[dimension];
        }

        Assert.Equal(1.0, sum, 12);
        Assert.Equal(["dataHealth", "infraHealth", "recoveryHealth", "securityHealth"], ScoreDimensions.All);
    }

    // ---- the arithmetic ----------------------------------------------------------------------------------------

    [Fact]
    public void AllCompleteWithMetTargets_IsOneHundred_Excellent_Pass()
    {
        var measurements = Measurements(Row("drill", ScoreMetrics.Rpo, ScoreVerdicts.Met), Row("drill", ScoreMetrics.Rto, ScoreVerdicts.Met));

        var result = ScoreV2.Compute(Input(Healthy(), targets: [Target("drill", "1h", "15m")], measurements: measurements, weights: ScanWeights));

        Assert.Equal("2.0", result.ScoreVersion);
        Assert.Equal(100.0, result.Overall);
        Assert.Equal(ScoreGrades.Excellent, result.Grade);
        Assert.True(result.Pass);
        Assert.Equal(ScoreOverallResults.Pass, result.OverallResult);
        Assert.Equal([1.0, 1.0, 1.0, 1.0], new[] { result.DataHealth, result.InfraHealth, result.RecoveryHealth, result.SecurityHealth });
        Assert.Empty(result.Reasons);
        Assert.Empty(result.Caps);
        Assert.Empty(result.Corroboration);
        Assert.Equal(["dataHealth", "infraHealth", "recoveryHealth", "securityHealth"], result.Dimensions.Select(d => d.Name));
        Assert.Equal([0.30, 0.20, 0.30, 0.20], result.Dimensions.Select(d => d.Weight));
    }

    [Fact]
    public void TheOverallOfExactly8125_RoundsToEven_ToEightyOnePointTwo()
    {
        // data 0.375 (one restore module with the fraction 0.375), the other three dimensions 1: 0.3 x 0.375 + 0.2 + 0.3 + 0.2 = 0.8125.
        Assert.Equal(81.3, Math.Round(81.25, 1, MidpointRounding.AwayFromZero));

        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, 0.375),
                Module(ScoreStages.Protect, "protection-posture"),
                Module(ScoreStages.Functional, "functional-probes"),
                Module(ScoreStages.Scan, "malware-scan"),
            ]));

        Assert.Equal(0.375, result.DataHealth);
        Assert.Equal(81.2, result.Overall);
    }

    [Fact]
    public void TheOverallOfExactly8625_RoundsToEven_ToEightySixPointTwo()
    {
        // The four terms in the engine order add up to 0.8624999999999999, and times 100 that is exactly 86.25 in doubles.
        var sum = 0.0;
        sum += 0.875 * 0.30;
        sum += 1.0 * 0.20;
        sum += 1.0 * 0.30;
        sum += 0.5 * 0.20;
        Assert.Equal(86.25, sum * 100);
        Assert.Equal(86.3, Math.Round(86.25, 1, MidpointRounding.AwayFromZero));

        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider"),
                Module(ScoreStages.Integrity, "integrity-check", ScoreCoverageStates.Partial, 0.75),
                Module(ScoreStages.Protect, "protection-posture"),
                Module(ScoreStages.Functional, "functional-probes"),
                Module(ScoreStages.Scan, "malware-scan", ScoreCoverageStates.Partial, 0.5),
                Module(ScoreStages.Scan, "posture-scan", ScoreCoverageStates.Partial, 0.5),
            ],
            weights: ScanWeights));

        Assert.Equal(0.875, result.DataHealth);
        Assert.Equal(0.5, result.SecurityHealth);
        Assert.Equal(86.2, result.Overall);
    }

    [Fact]
    public void ADimension_IsRoundedToFourDecimals_TwoThirdsGivesZeroPointSixSixSixSeven()
    {
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider"),
                Module(ScoreStages.Restore, "restore-copy"),
                Module(ScoreStages.Restore, "restore-extra", ScoreCoverageStates.Skipped),
            ]));

        Assert.Equal(0.6667, result.DataHealth);
    }

    [Fact]
    public void ADimension_IsRoundedToEven_AtTheFourthDecimal()
    {
        // 0.03125 is exactly representable, so it is a true midpoint: to even gives 0.0312, away from zero 0.0313.
        Assert.Equal(0.0313, Math.Round(0.03125, 4, MidpointRounding.AwayFromZero));

        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, 0.03125),
            ]));

        Assert.Equal(0.0312, result.DataHealth);
    }

    [Fact]
    public void TheOverall_IsComputedFromTheDimensionsRoundedToFourDecimals()
    {
        // A data fraction of 0.01501 gives the dimension 0.015; the overall of the rounded value is 70.4 and that of the unrounded one 70.5.
        Assert.Equal(70.5, Math.Round((0.3 * 0.01501 + 0.2 + 0.3 + 0.2) * 100, 1, MidpointRounding.ToEven));

        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, 0.01501),
                Module(ScoreStages.Protect, "protection-posture"),
                Module(ScoreStages.Functional, "functional-probes"),
                Module(ScoreStages.Scan, "malware-scan"),
            ]));

        Assert.Equal(0.015, result.DataHealth);
        Assert.Equal(70.4, result.Overall);
    }

    [Fact]
    public void TheOverall_IsRoundedToOneDecimal()
    {
        // 100 x (0.3 x 0.1255 + 0.2 + 0.3 + 0.2) = 73.765: one decimal gives 73.8, two decimals would give 73.77.
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, 0.1255),
                Module(ScoreStages.Protect, "protection-posture"),
                Module(ScoreStages.Functional, "functional-probes"),
                Module(ScoreStages.Scan, "malware-scan"),
            ]));

        Assert.Equal(0.1255, result.DataHealth);
        Assert.Equal(73.8, result.Overall);
    }

    [Theory]
    [InlineData(1.0, 1.0, 0.5, 1.0, 85.0, ScoreGrades.Excellent, true)]
    [InlineData(1.0, 1.0, 0.25, 1.0, 77.5, ScoreGrades.Good, true)]
    [InlineData(1.0, 0.5, 1.0, 0.25, 75.0, ScoreGrades.Good, true)]
    [InlineData(0.5, 0.5, 0.5, 1.0, 60.0, ScoreGrades.Fair, false)]
    [InlineData(0.5, 0.0, 0.5, 1.0, 50.0, ScoreGrades.Fair, false)]
    [InlineData(0.5, 0.0, 0.25, 0.5, 32.5, ScoreGrades.Poor, false)]
    public void TheGradeAndThePassFlag_FollowTheOverallAlone(double data, double infra, double recovery, double security, double overall, string grade, bool pass)
    {
        // One module for each dimension whose coverage is the value that the dimension should take.
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, data),
                Module(ScoreStages.Protect, "protection-posture", ScoreCoverageStates.Partial, infra),
                Module(ScoreStages.Functional, "functional-probes", ScoreCoverageStates.Partial, recovery),
                Module(ScoreStages.Scan, "malware-scan", ScoreCoverageStates.Partial, security),
            ]));

        Assert.Equal(overall, result.Overall);
        Assert.Equal(grade, result.Grade);
        Assert.Equal(pass, result.Pass);
    }

    [Theory]
    [InlineData(1.0, 70.0, true)]
    [InlineData(0.9967, 69.9, false)]
    public void ThePassThreshold_IsSeventy_AndAnOverallOfExactlySeventyPasses(double dataFraction, double overall, bool pass)
    {
        // Data 1, infra 0.5, recovery 1, security 0 gives exactly 70.0 (0.3 + 0.1 + 0.3); a data fraction of 0.9967 lowers it to 69.9.
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, dataFraction),
                Module(ScoreStages.Protect, "protection-posture", ScoreCoverageStates.Partial, 0.5),
                Module(ScoreStages.Functional, "functional-probes"),
                Module(ScoreStages.Scan, "malware-scan", ScoreCoverageStates.Unavailable),
            ]));

        Assert.Equal(overall, result.Overall);
        Assert.Equal(pass, result.Pass);
        Assert.Equal(pass, !result.Reasons.Contains("below-threshold", StringComparer.Ordinal));
    }

    [Fact]
    public void AnOverallBelowSeventy_IsBelowThreshold_AndFails()
    {
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, 0.5),
                Module(ScoreStages.Protect, "protection-posture", ScoreCoverageStates.Partial, 0.5),
                Module(ScoreStages.Functional, "functional-probes", ScoreCoverageStates.Partial, 0.5),
                Module(ScoreStages.Scan, "malware-scan", ScoreCoverageStates.Partial, 0.5),
            ]));

        Assert.Equal(50.0, result.Overall);
        Assert.False(result.Pass);
        Assert.Contains("below-threshold", result.Reasons);
        Assert.Equal(ScoreOverallResults.Fail, result.OverallResult);
        Assert.Equal(ScoreGrades.Fair, result.Grade);
    }

    [Fact]
    public void ThePartialFraction_IsClampedToZeroAndOne()
    {
        var high = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, 1.7)]));
        var low = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, -0.3)]));

        Assert.Equal(1.0, high.DataHealth);
        Assert.Equal(0.0, low.DataHealth);
    }

    [Theory]
    [InlineData(ScoreSeverities.Critical, 0.0)]
    [InlineData(ScoreSeverities.High, 0.25)]
    [InlineData(ScoreSeverities.Medium, 0.6)]
    [InlineData(ScoreSeverities.Low, 0.85)]
    [InlineData(ScoreSeverities.Info, 1.0)]
    public void TheScoreOfAModule_IsTheMinimumOfTheSeverityTable(string severity, double score)
    {
        var result = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider", severities: [ScoreSeverities.Info, severity, ScoreSeverities.Info])]));

        Assert.Equal(score, Assert.Single(Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Data).Components).Score);
        Assert.Equal(score, result.DataHealth);
    }

    [Fact]
    public void AModuleWithNoFinding_ScoresOne_AndANullFindingsListIsNoFinding()
    {
        var none = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider")]));
        var nothing = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider") with { Findings = null }]));

        Assert.Equal(1.0, none.DataHealth);
        Assert.Equal(1.0, nothing.DataHealth);
    }

    [Fact]
    public void ANullItemOfTheFindings_IsSkipped_LikeTheOneOfThePowerShellEngine()
    {
        var result = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider") with { Findings = [null!, new ScoreFinding(ScoreSeverities.High)] }]));

        Assert.Equal(0.25, result.DataHealth);
    }

    // ---- the targets and the cap -------------------------------------------------------------------------------

    [Fact]
    public void AMissedTarget_CapsRecoveryHealthAtHalf_AndFailsTheDrill()
    {
        // recovery = (functional 1 + rpo met 1 + rto missed 0) / 3 = 0.6667, capped to 0.5; overall 100 x (0.3 + 0.2 + 0.3 x 0.5 + 0.2) = 85.0.
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider"),
                Module(ScoreStages.Protect, "protection-posture"),
                Module(ScoreStages.Functional, "functional-probes"),
                Module(ScoreStages.Scan, "malware-scan"),
            ],
            targets: [Target("web", "30m", "1h")],
            measurements: Measurements(Row("web", ScoreMetrics.Rpo, ScoreVerdicts.Met), Row("web", ScoreMetrics.Rto, ScoreVerdicts.Missed))));

        Assert.Equal(0.5, result.RecoveryHealth);
        Assert.Equal(85.0, result.Overall);
        Assert.Equal(ScoreOverallResults.Fail, result.OverallResult);
        Assert.Equal(["target-missed:web:rto"], result.Reasons);
        var cap = Assert.Single(result.Caps);
        Assert.Equal(new ScoreCap(ScoreDimensions.Recovery, 0.5, true), cap);
        var recovery = Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Recovery);
        Assert.True(recovery.Capped);
        Assert.Equal(["module:functional-probes", "target:web:rpo", "target:web:rto"], recovery.Components.Select(c => $"{c.Kind}:{c.Id}"));
        Assert.All(result.Dimensions.Where(d => d.Name != ScoreDimensions.Recovery), d => Assert.False(d.Capped));
    }

    [Fact]
    public void TheCap_IsAppliedOnlyWhenTheUncappedValueIsAboveIt_ButTheEntryExistsForAnyMissedVerdict()
    {
        // recovery = (rpo met 1 + rto missed 0) / 2 = exactly 0.5: not above the cap, so the cap is not applied; the entry still says so.
        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Restore, "restore-provider")],
            targets: [Target("web", "30m", "1h")],
            measurements: Measurements(Row("web", ScoreMetrics.Rpo, ScoreVerdicts.Met), Row("web", ScoreMetrics.Rto, ScoreVerdicts.Missed))));

        Assert.Equal(0.5, result.RecoveryHealth);
        var cap = Assert.Single(result.Caps);
        Assert.False(cap.Applied);
        Assert.False(Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Recovery).Capped);
        Assert.Equal(ScoreOverallResults.Fail, result.OverallResult);
    }

    [Fact]
    public void TheCap_IsAppliedBeforeTheRoundingTo4Decimals_SoAValueJustAboveItIsStillCapped()
    {
        // recovery = (functional 2 x 0.75006 + target rto missed 1 x 0) / 3 = 0.50004: above the cap, so the cap is applied and says so;
        // rounded first it would be 0.5, which is not above the cap, and the entry would say that it was not applied.
        var weights = new Dictionary<string, double>(StringComparer.Ordinal) { ["functional-probes"] = 2 };

        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Functional, "functional-probes", ScoreCoverageStates.Partial, 0.75006)],
            targets: [Target("web", "30m", null)],
            measurements: Measurements(Row("web", ScoreMetrics.Rto, ScoreVerdicts.Missed)),
            weights: weights));

        Assert.Equal(0.5, result.RecoveryHealth);
        Assert.True(Assert.Single(result.Caps).Applied);
        Assert.True(Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Recovery).Capped);
    }

    [Fact]
    public void WithNoMissedVerdict_ThereIsNoCapEntry()
    {
        var met = ScoreV2.Compute(Input([Module(ScoreStages.Functional, "functional-probes")], targets: [Target("web", "30m", "1h")], measurements: Measurements(Row("web", ScoreMetrics.Rpo, ScoreVerdicts.Met), Row("web", ScoreMetrics.Rto, ScoreVerdicts.Met))));
        var unknown = ScoreV2.Compute(Input([Module(ScoreStages.Functional, "functional-probes")], targets: [Target("web", "30m", "1h")], measurements: Measurements(Row("web", ScoreMetrics.Rpo, ScoreVerdicts.Unknown, ScoreComparisonReasons.NotMeasured))));

        Assert.Empty(met.Caps);
        Assert.Empty(unknown.Caps);
    }

    [Theory]
    [InlineData(ScoreVerdicts.Met, 1.0, 1.0)]
    [InlineData(ScoreVerdicts.Missed, 1.0, 0.0)]
    [InlineData(ScoreVerdicts.Unknown, 0.0, 0.0)]
    public void ATargetComponent_HasTheWeightOne_AndItsCoverageAndScoreFollowItsVerdict(string verdict, double coverage, double score)
    {
        var comparison = verdict == ScoreVerdicts.Unknown
            ? Row("web", ScoreMetrics.Rto, verdict, ScoreComparisonReasons.LowerBound)
            : Row("web", ScoreMetrics.Rto, verdict);

        var result = ScoreV2.Compute(Input([Module(ScoreStages.Functional, "functional-probes")], targets: [Target("web", "30m", null)], measurements: Measurements(comparison)));

        var target = Assert.Single(Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Recovery).Components, c => c.Kind == ScoreComponentKinds.Target);
        Assert.Equal(new ScoreComponent(ScoreComponentKinds.Target, "web:rto", null, 1.0, coverage, score, true), target);
    }

    [Fact]
    public void AnUnknownVerdict_NeverRaisesAScore_IsNeverPass_AndKeepsItsReason()
    {
        var result = ScoreV2.Compute(Input(
            Healthy(),
            targets: [Target("web", "30m", "1h")],
            measurements: Measurements(Row("web", ScoreMetrics.Rpo, ScoreVerdicts.Unknown, ScoreComparisonReasons.Estimate), Row("web", ScoreMetrics.Rto, ScoreVerdicts.Met)),
            weights: ScanWeights));

        // recovery = (1 + rpo unknown 0 + rto met 1) / 3 = 0.6667; overall 100 x (0.3 + 0.2 + 0.3 x 0.6667 + 0.2) = 90.0.
        Assert.Equal(0.6667, result.RecoveryHealth);
        Assert.Equal(90.0, result.Overall);
        Assert.Equal(ScoreOverallResults.Partial, result.OverallResult);
        Assert.Equal(["target-unknown:web:rpo:estimate"], result.Reasons);
        Assert.Empty(result.Caps);
    }

    [Fact]
    public void ATargetWithNoComparisonRow_IsUnknownAndNotMeasured()
    {
        var result = ScoreV2.Compute(Input(Healthy(), targets: [Target("web", "30m", "1h")], measurements: Measurements(Row("web", ScoreMetrics.Rto, ScoreVerdicts.Met)), weights: ScanWeights));

        Assert.Equal(["target-unknown:web:rpo:not-measured"], result.Reasons);
        Assert.Equal(ScoreOverallResults.Partial, result.OverallResult);
    }

    [Fact]
    public void NullMeasurements_MakeEveryTargetUnknown()
    {
        var result = ScoreV2.Compute(Input(Healthy(), targets: [Target("web", "30m", "1h"), Target(null, "1h", null)], measurements: null, weights: ScanWeights));

        Assert.Equal(
            ["target-unknown:drill:rto:not-measured", "target-unknown:web:rpo:not-measured", "target-unknown:web:rto:not-measured"],
            result.Reasons);
        Assert.Equal(ScoreOverallResults.Partial, result.OverallResult);
        var recovery = Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Recovery);
        Assert.All(recovery.Components.Where(c => c.Kind == ScoreComponentKinds.Target), c => Assert.Equal((0.0, 0.0), (c.Coverage, c.Score)));
        Assert.Equal(0.25, result.RecoveryHealth);
    }

    [Fact]
    public void TheTargetRows_AreOneComponentForEachNonNullMetric_AbsentNullAndEmptyWorkloadsAreDrill()
    {
        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Functional, "functional-probes")],
            targets: [Target(null, "1h", null), Target("api", null, "5m"), Target("Web", "30m", "1h")],
            measurements: Measurements()));

        var recovery = Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Recovery);
        Assert.Equal(
            ["functional-probes", "Web:rpo", "Web:rto", "api:rpo", "drill:rto"],
            recovery.Components.Select(c => c.Id));
    }

    [Fact]
    public void TheTargetOrder_IsOrdinal_AnUpperCaseWorkloadSortsBeforeALowerCaseOne()
    {
        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Functional, "functional-probes")],
            targets: [Target("app", "1h", null), Target("Web", "1h", null)],
            measurements: Measurements()));

        Assert.Equal(
            ["target-unknown:Web:rto:not-measured", "target-unknown:app:rto:not-measured"],
            result.Reasons.Where(r => r.StartsWith("target-unknown:", StringComparison.Ordinal)));
        Assert.Equal(
            ["Web:rto", "app:rto"],
            Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Recovery).Components.Where(c => c.Kind == ScoreComponentKinds.Target).Select(c => c.Id));
    }

    // ---- the sets that count -----------------------------------------------------------------------------------

    [Fact]
    public void ARecommendedModuleThatDidNotRun_CountsWithCoverageZero_AndIsListed()
    {
        // security = (malware 3 x 1 x 1 + posture recommended 2 x 0 x 0) / 5 = 0.6; overall 92.0.
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider"),
                Module(ScoreStages.Protect, "protection-posture"),
                Module(ScoreStages.Functional, "functional-probes"),
                Module(ScoreStages.Scan, "malware-scan"),
            ],
            recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "posture-scan")],
            weights: ScanWeights));

        Assert.Equal(0.6, result.SecurityHealth);
        Assert.Equal(92.0, result.Overall);
        Assert.Equal(ScoreOverallResults.Partial, result.OverallResult);
        Assert.Equal(["recommended-not-run:posture-scan"], result.Reasons);
        var security = Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Security);
        Assert.Equal(
            [new ScoreComponent(ScoreComponentKinds.Module, "malware-scan", ScoreStages.Scan, 3.0, 1.0, 1.0, true), new ScoreComponent(ScoreComponentKinds.Recommended, "posture-scan", ScoreStages.Scan, 2.0, 0.0, 0.0, true)],
            security.Components);
    }

    [Fact]
    public void ARecommendedRowWeight_BeatsTheWeightMap_AndAZeroWeightRecommendedModuleIsOutsideD()
    {
        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Scan, "malware-scan")],
            recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "posture-scan", 1.0), new ScoreRecommendedModule(ScoreStages.Scan, "ti-scan", 0.0)],
            weights: ScanWeights));

        // malware 3, posture 1 (the row), ti 0: security = 3 / 4 = 0.75.
        Assert.Equal(0.75, result.SecurityHealth);
        var security = Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Security);
        Assert.Equal(
            [("malware-scan", true), ("posture-scan", true), ("ti-scan", false)],
            security.Components.Select(c => (c.Id, c.Included)));
        Assert.Equal(["recommended-not-run:posture-scan"], result.Reasons.Where(r => r.StartsWith("recommended", StringComparison.Ordinal)));
    }

    [Fact]
    public void ARecommendedRowWithoutAWeight_TakesTheWeightMapAndThenOne()
    {
        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Scan, "malware-scan")],
            recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "posture-scan"), new ScoreRecommendedModule(ScoreStages.Scan, "ti-scan")],
            weights: ScanWeights));

        var security = Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Security);
        Assert.Equal([3.0, 2.0, 1.0], security.Components.Select(c => c.Weight));
    }

    [Fact]
    public void ARecommendedModuleOfAStageWithoutADimension_GivesNoComponentAndNoReason()
    {
        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Restore, "restore-provider")],
            recommended: [new ScoreRecommendedModule(ScoreStages.Respond, "responder"), new ScoreRecommendedModule(ScoreStages.Score, "score-engine")]));

        Assert.DoesNotContain(result.Reasons, r => r.StartsWith("recommended-not-run", StringComparison.Ordinal));
        Assert.Equal(["restore-provider"], result.Dimensions.SelectMany(d => d.Components).Select(c => c.Id));
    }

    [Fact]
    public void AModuleOfWeightZero_IsListedOutsideD_AndAffectsNothing()
    {
        var weights = new Dictionary<string, double>(StringComparer.Ordinal) { ["twin-builder"] = 0 };

        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Deploy, "twin-builder", ScoreCoverageStates.Unavailable), Module(ScoreStages.Protect, "protection-posture")],
            weights: weights));

        Assert.Equal(1.0, result.InfraHealth);
        var infra = Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Infra);
        Assert.Equal([("protection-posture", true), ("twin-builder", false)], infra.Components.Select(c => (c.Id, c.Included)));
        Assert.DoesNotContain(result.Reasons, r => r.Contains("twin-builder", StringComparison.Ordinal));
    }

    [Fact]
    public void ANotApplicableModule_IsListedOutsideD_WithItsRealCoverage_AndAffectsNothing()
    {
        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Scan, "malware-scan"), Module(ScoreStages.Scan, "posture-scan", ScoreCoverageStates.NotApplicable, mode: ScoreModes.Gate, required: true)],
            weights: ScanWeights));

        Assert.Equal(1.0, result.SecurityHealth);
        var security = Assert.Single(result.Dimensions, d => d.Name == ScoreDimensions.Security);
        Assert.Equal(
            [("malware-scan", true), ("posture-scan", false)],
            security.Components.Select(c => (c.Id, c.Included)));
        Assert.Equal(0.0, security.Components.Single(c => c.Id == "posture-scan").Coverage);
        Assert.DoesNotContain(result.Reasons, r => r.Contains("posture-scan", StringComparison.Ordinal));
    }

    [Fact]
    public void ADimensionWithAnEmptySet_IsZero_WithItsReason_AndTheDrillIsNeverPass()
    {
        var result = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider")]));

        Assert.Equal([1.0, 0.0, 0.0, 0.0], new[] { result.DataHealth, result.InfraHealth, result.RecoveryHealth, result.SecurityHealth });
        Assert.Contains("empty-dimension:infraHealth", result.Reasons);
        Assert.Contains("empty-dimension:recoveryHealth", result.Reasons);
        Assert.Contains("empty-dimension:securityHealth", result.Reasons);
        Assert.DoesNotContain("empty-dimension:dataHealth", result.Reasons);
        Assert.NotEqual(ScoreOverallResults.Pass, result.OverallResult);
    }

    [Fact]
    public void NoModuleAtAll_ScoresZero_FailsBelowTheThreshold_AndNamesFourEmptyDimensions()
    {
        var result = ScoreV2.Compute(Input([]));

        Assert.Equal(0.0, result.Overall);
        Assert.Equal(ScoreGrades.Poor, result.Grade);
        Assert.False(result.Pass);
        Assert.Equal(ScoreOverallResults.Fail, result.OverallResult);
        Assert.Equal(
            ["below-threshold", "empty-dimension:dataHealth", "empty-dimension:infraHealth", "empty-dimension:recoveryHealth", "empty-dimension:securityHealth"],
            result.Reasons);
    }

    [Fact]
    public void AModuleThatRanWithoutFullCoverage_IsIncomplete_AndOnlyWhenItIsInD()
    {
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, 0.5),
                Module(ScoreStages.Restore, "restore-skipped", ScoreCoverageStates.Skipped),
                Module(ScoreStages.Restore, "restore-unavailable", ScoreCoverageStates.Unavailable),
                Module(ScoreStages.Restore, "restore-na", ScoreCoverageStates.NotApplicable),
            ]));

        Assert.Equal(
            ["incomplete:restore-provider", "incomplete:restore-skipped", "incomplete:restore-unavailable"],
            result.Reasons.Where(r => r.StartsWith("incomplete", StringComparison.Ordinal)));
    }

    [Fact]
    public void TheComponentsOfADimension_AreInStageOrderThenModuleId_AndTheTargetsComeLast()
    {
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Scan, "zeta-scan"),
                Module(ScoreStages.Scan, "alpha-scan"),
                Module(ScoreStages.Integrity, "m-integrity"),
                Module(ScoreStages.Restore, "z-restore"),
                Module(ScoreStages.Restore, "a-restore"),
                Module(ScoreStages.Functional, "functional-probes"),
            ],
            recommended: [new ScoreRecommendedModule(ScoreStages.Integrity, "b-integrity")],
            targets: [Target("web", "1h", null)],
            measurements: Measurements(Row("web", ScoreMetrics.Rto, ScoreVerdicts.Met))));

        Assert.Equal(["a-restore", "z-restore", "b-integrity", "m-integrity"], result.Dimensions.Single(d => d.Name == ScoreDimensions.Data).Components.Select(c => c.Id));
        Assert.Equal(["alpha-scan", "zeta-scan"], result.Dimensions.Single(d => d.Name == ScoreDimensions.Security).Components.Select(c => c.Id));
        Assert.Equal(["functional-probes", "web:rto"], result.Dimensions.Single(d => d.Name == ScoreDimensions.Recovery).Components.Select(c => c.Id));
    }

    [Fact]
    public void TheStageOrder_IsProtectDeployRestoreIntegrityScanFunctional_NotTheOrderOfTheInput()
    {
        // Two stages of one dimension: restore comes before integrity (dataHealth); protect before deploy (infraHealth).
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Integrity, "a-integrity"),
                Module(ScoreStages.Restore, "z-restore"),
                Module(ScoreStages.Deploy, "a-deploy"),
                Module(ScoreStages.Protect, "z-protect"),
            ]));

        Assert.Equal(["z-restore", "a-integrity"], result.Dimensions.Single(d => d.Name == ScoreDimensions.Data).Components.Select(c => c.Id));
        Assert.Equal(["z-protect", "a-deploy"], result.Dimensions.Single(d => d.Name == ScoreDimensions.Infra).Components.Select(c => c.Id));
    }

    [Fact]
    public void AModuleOfStageRespond_IsInNoDimension_ButItsGateRulesApply()
    {
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Restore, "restore-provider"),
                Module(ScoreStages.Respond, "responder", mode: ScoreModes.Gate, severities: [ScoreSeverities.High]),
            ]));

        Assert.DoesNotContain(result.Dimensions.SelectMany(d => d.Components), c => c.Id == "responder");
        Assert.Contains("gate-finding:responder", result.Reasons);
        Assert.Equal(ScoreOverallResults.Fail, result.OverallResult);
    }

    // ---- the gate rules ----------------------------------------------------------------------------------------

    [Theory]
    [InlineData(ScoreSeverities.High, true)]
    [InlineData(ScoreSeverities.Critical, true)]
    [InlineData(ScoreSeverities.Medium, false)]
    [InlineData(ScoreSeverities.Low, false)]
    public void AGateModuleWithAHighOrCriticalFinding_Fails_AdvisoryNeverDoes(string severity, bool blocks)
    {
        var gate = ScoreV2.Compute(Input(Healthy().Where(m => m.ModuleId != "malware-scan").Append(Module(ScoreStages.Scan, "malware-scan", mode: ScoreModes.Gate, severities: [severity])), weights: ScanWeights));
        var advisory = ScoreV2.Compute(Input(Healthy().Where(m => m.ModuleId != "malware-scan").Append(Module(ScoreStages.Scan, "malware-scan", mode: ScoreModes.Advisory, severities: [severity])), weights: ScanWeights));

        Assert.Equal(blocks, gate.Reasons.Contains("gate-finding:malware-scan"));
        Assert.DoesNotContain("gate-finding:malware-scan", advisory.Reasons);
        Assert.Equal(blocks, gate.OverallResult == ScoreOverallResults.Fail);
    }

    [Theory]
    [InlineData(ScoreCoverageStates.Partial, true)]
    [InlineData(ScoreCoverageStates.Skipped, true)]
    [InlineData(ScoreCoverageStates.Unavailable, true)]
    [InlineData(ScoreCoverageStates.Complete, false)]
    [InlineData(ScoreCoverageStates.NotApplicable, false)]
    public void ARequiredGateModuleThatIsNotComplete_Fails_AndANotApplicableOneNever(string state, bool blocks)
    {
        var result = ScoreV2.Compute(Input([Module(ScoreStages.Scan, "malware-scan", state, state == ScoreCoverageStates.Partial ? 0.9 : null, ScoreModes.Gate, required: true)]));

        Assert.Equal(blocks, result.Reasons.Contains("required-incomplete:malware-scan"));
    }

    [Fact]
    public void ANotRequiredGateModule_NeverGivesRequiredIncomplete()
    {
        var notRequired = ScoreV2.Compute(Input([Module(ScoreStages.Scan, "malware-scan", ScoreCoverageStates.Unavailable, mode: ScoreModes.Gate, required: false)]));

        Assert.DoesNotContain(notRequired.Reasons, r => r.StartsWith("required-incomplete", StringComparison.Ordinal));
    }

    [Fact]
    public void AGateModuleThatIsNotApplicable_StillGivesTheGateFinding()
    {
        var result = ScoreV2.Compute(Input([Module(ScoreStages.Scan, "posture-scan", ScoreCoverageStates.NotApplicable, mode: ScoreModes.Gate, severities: [ScoreSeverities.Critical])]));

        Assert.Contains("gate-finding:posture-scan", result.Reasons);
    }

    [Fact]
    public void AFailedStageGate_Fails_OnceForEachStage()
    {
        var result = ScoreV2.Compute(Input(Healthy(), weights: ScanWeights, gates: [ScoreStages.Restore, ScoreStages.Restore, ScoreStages.Scan]));

        Assert.Equal(["stage-gate-failed:restore", "stage-gate-failed:scan"], result.Reasons);
        Assert.Equal(ScoreOverallResults.Fail, result.OverallResult);
        Assert.Equal(100.0, result.Overall);
    }

    [Fact]
    public void ThePassVerdict_NeedsNoReasonAtAll()
    {
        var result = ScoreV2.Compute(Input(Healthy(), weights: ScanWeights));

        Assert.Equal(ScoreOverallResults.Pass, result.OverallResult);
        Assert.Empty(result.Reasons);
    }

    [Fact]
    public void AFailureBeatsAPartial_AndAPartialBeatsAPass()
    {
        var partial = ScoreV2.Compute(Input(Healthy().Append(Module(ScoreStages.Restore, "restore-extra", ScoreCoverageStates.Partial, 0.99)), weights: ScanWeights));
        var failed = ScoreV2.Compute(Input(Healthy().Append(Module(ScoreStages.Restore, "restore-extra", ScoreCoverageStates.Partial, 0.99)), weights: ScanWeights, gates: [ScoreStages.Deploy]));

        Assert.Equal(ScoreOverallResults.Partial, partial.OverallResult);
        Assert.Equal(ScoreOverallResults.Fail, failed.OverallResult);
    }

    // ---- self-reported scores, corroboration, legacy items -----------------------------------------------------

    [Fact]
    public void ASelfReportedScoresObject_ChangesNoNumber_AndEachOneIsListedWithItsStage()
    {
        var plain = ScoreV2.Compute(Input(Healthy(), weights: ScanWeights));
        var results = Healthy().Select(item => item.Stage is ScoreStages.Deploy or ScoreStages.Scan ? item with { HasSelfReportedScores = true } : item).ToList();

        var reported = ScoreV2.Compute(Input(results, weights: ScanWeights));

        Assert.Equal(["ignored:self-reported-scores:deploy", "ignored:self-reported-scores:scan"], reported.Reasons);
        Assert.Equal(Json(plain with { Reasons = reported.Reasons }), Json(reported));
        Assert.Equal(ScoreOverallResults.Pass, plain.OverallResult);
        Assert.Equal(ScoreOverallResults.Pass, reported.OverallResult);
    }

    [Fact]
    public void ALegacyItem_GivesItsDimensionNoModule_AndIsListed()
    {
        var result = ScoreV2.Compute(Input(
            [
                new ScoreStageResult { Stage = ScoreStages.Restore, HasSelfReportedScores = true },
                Module(ScoreStages.Protect, "protection-posture"),
            ]));

        Assert.Contains("ignored:self-reported-scores:restore", result.Reasons);
        Assert.Contains("empty-dimension:dataHealth", result.Reasons);
        Assert.Empty(result.Dimensions.Single(d => d.Name == ScoreDimensions.Data).Components);
    }

    [Fact]
    public void ACorroborationModule_IsListedAndChangesNoNumber_EvenInGateModeWithAHighFinding()
    {
        var baseline = ScoreV2.Compute(Input(Healthy(), weights: ScanWeights));
        var results = Healthy().Concat(
        [
            Module(ScoreStages.Score, "wara-benchmark", ScoreCoverageStates.Partial, 0.5, ScoreModes.Gate, severities: [ScoreSeverities.High, ScoreSeverities.Info, ScoreSeverities.Info]),
            Module(ScoreStages.Score, "secure-score-signal", ScoreCoverageStates.Unavailable, mode: ScoreModes.Gate, required: true, severities: [ScoreSeverities.Critical]),
            Module(ScoreStages.Score, "advisor-signal", severities: [ScoreSeverities.Low]),
        ]).ToList();

        var result = ScoreV2.Compute(Input(results, weights: ScanWeights));

        Assert.Equal(Json(baseline with { Corroboration = result.Corroboration }), Json(result));
        Assert.Equal(
            [
                new ScoreCorroboration("advisor-signal", ScoreCoverageStates.Complete, new ScoreFindingCounts(0, 0, 0, 1, 0)),
                new ScoreCorroboration("secure-score-signal", ScoreCoverageStates.Unavailable, new ScoreFindingCounts(1, 0, 0, 0, 0)),
                new ScoreCorroboration("wara-benchmark", ScoreCoverageStates.Partial, new ScoreFindingCounts(0, 1, 0, 0, 2)),
            ],
            result.Corroboration);
    }

    [Fact]
    public void AStageScoreResultOfAnyOtherModule_IsNotListedAndNotRead()
    {
        var baseline = ScoreV2.Compute(Input(Healthy(), weights: ScanWeights));
        var results = Healthy().Concat(
        [
            Module(ScoreStages.Score, "rto-collector", ScoreCoverageStates.Partial, 0.25, ScoreModes.Gate, required: true, severities: [ScoreSeverities.Critical]),
            Module(ScoreStages.Score, "rpo-collector", ScoreCoverageStates.Unavailable),
        ]).ToList();

        var result = ScoreV2.Compute(Input(results, weights: ScanWeights));

        Assert.Equal(Json(baseline), Json(result));
        Assert.Empty(result.Corroboration);
    }

    [Fact]
    public void AStageScoreModuleWhoseIdOnlyStartsLikeACorroborationModule_IsNotCorroboration()
    {
        var other = ScoreV2.Compute(Input([Module(ScoreStages.Score, "wara-benchmark-extra"), Module(ScoreStages.Restore, "restore-provider")]));

        Assert.Empty(other.Corroboration);
    }

    [Fact]
    public void TheCorroborationList_IsSortedByModuleId()
    {
        var result = ScoreV2.Compute(Input(
            [
                Module(ScoreStages.Score, "wara-benchmark"),
                Module(ScoreStages.Score, "secure-score-signal"),
                Module(ScoreStages.Score, "advisor-signal"),
            ]));

        Assert.Equal(["advisor-signal", "secure-score-signal", "wara-benchmark"], result.Corroboration.Select(c => c.Module));
    }

    // ---- the reasons -------------------------------------------------------------------------------------------

    [Fact]
    public void TheReasons_AreDistinct_SortedOrdinally_AndCappedAtTwentyFive()
    {
        var results = Enumerable.Range(1, 30).Select(n => Module(ScoreStages.Restore, $"m-{n:D2}", ScoreCoverageStates.Partial, 0.99)).ToList();

        var result = ScoreV2.Compute(Input(results));

        // 30 incomplete modules, 3 empty dimensions: 33 codes, and the score (0.99 everywhere in dataHealth only) is below 70, so 34 with below-threshold.
        var codes = new List<string> { "below-threshold", "empty-dimension:infraHealth", "empty-dimension:recoveryHealth", "empty-dimension:securityHealth" };
        codes.AddRange(Enumerable.Range(1, 30).Select(n => $"incomplete:m-{n:D2}"));
        codes.Sort(StringComparer.Ordinal);
        Assert.Equal(34, codes.Count);
        Assert.Equal(codes.Take(25).Append("reasons-truncated:9"), result.Reasons);
        Assert.Equal(26, result.Reasons.Count);
    }

    [Theory]
    [InlineData(24, 24)]
    [InlineData(25, 25)]
    [InlineData(26, 26)]
    public void TheReasonLimit_AddsOneCountingEntry_OnlyWhenMoreThanTwentyFiveWereProduced(int codes, int listed)
    {
        // Each partial module adds one code; four more come from the empty dimensions and the threshold, so `codes - 4` modules.
        var results = Enumerable.Range(1, codes - 4).Select(n => Module(ScoreStages.Restore, $"m-{n:D2}", ScoreCoverageStates.Partial, 0.99)).ToList();

        var result = ScoreV2.Compute(Input(results));

        Assert.Equal(listed, result.Reasons.Count);
        Assert.Equal(codes > 25, result.Reasons[^1].StartsWith("reasons-truncated:", StringComparison.Ordinal));
        if (codes > 25)
        {
            Assert.Equal("reasons-truncated:" + (codes - 25).ToString(CultureInfo.InvariantCulture), result.Reasons[^1]);
        }
    }

    [Fact]
    public void AReasonCode_IsBuiltFromItsTemplate_ByFillingThePlaceholdersFromTheLeft()
    {
        Assert.Equal("target-unknown:web:rto:lower-bound", ScoreReasonCodes.Format(ScoreReasonCodes.TargetUnknown, "web", "rto", "lower-bound"));
        Assert.Equal("below-threshold", ScoreReasonCodes.Format(ScoreReasonCodes.BelowThreshold));
        Assert.Equal("incomplete:<module>", ScoreReasonCodes.Format(ScoreReasonCodes.Incomplete, "<module>"));
        Assert.Equal("target-missed:a:b:rto", ScoreReasonCodes.Format(ScoreReasonCodes.TargetMissed, "a:b", "rto"));
    }

    [Theory]
    [InlineData("incomplete:restore-provider", "incomplete:<module>", "restore-provider")]
    [InlineData("target-missed:web:rto", "target-missed:<workload>:<metric>", "web|rto")]
    [InlineData("target-missed:a:b:rto", "target-missed:<workload>:<metric>", "a:b|rto")]
    [InlineData("target-unknown:a:b:rpo:not-measured", "target-unknown:<workload>:<metric>:<reason>", "a:b|rpo|not-measured")]
    [InlineData("below-threshold", "below-threshold", "")]
    public void AReasonCode_IsParsedFromTheRight_SoAColonInAWorkloadIsNoAmbiguity(string code, string template, string values)
    {
        Assert.True(ScoreReasonCodes.TryParse(template, code, out var parsed));
        Assert.Equal(values.Length == 0 ? [] : values.Split('|'), parsed);
    }

    [Fact]
    public void AReasonCode_OfAnotherTemplate_IsNotParsed()
    {
        Assert.False(ScoreReasonCodes.TryParse(ScoreReasonCodes.Incomplete, "gate-finding:x", out _));
        Assert.False(ScoreReasonCodes.TryParse(ScoreReasonCodes.TargetMissed, "target-missed:rto", out _));
    }

    // ---- the weights, the order and the identity of a result ---------------------------------------------------

    [Fact]
    public void TheWeights_ComeFromTheMap_AndDefaultToOne()
    {
        var result = ScoreV2.Compute(Input(
            [Module(ScoreStages.Scan, "malware-scan", severities: []), Module(ScoreStages.Scan, "posture-scan", severities: [ScoreSeverities.Medium]), Module(ScoreStages.Scan, "ti-scan", severities: [ScoreSeverities.High])],
            weights: ScanWeights));

        // (3 x 1 + 2 x 0.6 + 1 x 0.25) / 6 = 0.7417
        Assert.Equal(0.7417, result.SecurityHealth);
        Assert.Equal([3.0, 2.0, 1.0], result.Dimensions.Single(d => d.Name == ScoreDimensions.Security).Components.Select(c => c.Weight));
    }

    [Fact]
    public void AnInputInAnyOrder_GivesTheSameResult()
    {
        var results = Healthy().Concat([Module(ScoreStages.Restore, "restore-extra", ScoreCoverageStates.Partial, 0.5)]).ToList();
        var targets = new List<ScoreTarget> { Target("web", "1h", "5m"), Target("api", "1h", null) };
        var measurements = Measurements(Row("web", ScoreMetrics.Rto, ScoreVerdicts.Missed), Row("web", ScoreMetrics.Rpo, ScoreVerdicts.Met), Row("api", ScoreMetrics.Rto, ScoreVerdicts.Unknown, ScoreComparisonReasons.LowerBound));
        var forward = ScoreV2.Compute(Input(results, targets: targets, measurements: measurements, weights: ScanWeights, gates: [ScoreStages.Deploy, ScoreStages.Scan]));

        var reversed = ScoreV2.Compute(Input(Enumerable.Reverse(results), targets: Enumerable.Reverse(targets).ToList(), measurements: measurements with { Comparison = Enumerable.Reverse(measurements.Comparison).ToList() }, weights: ScanWeights, gates: [ScoreStages.Scan, ScoreStages.Deploy]));

        Assert.Equal(Json(forward), Json(reversed));
    }

    [Fact]
    public void TheSameInput_GivesTheSameResultTwice_AndTheInputIsNotChanged()
    {
        var input = Input(Healthy(), targets: [Target("web", "1h", "5m")], measurements: Measurements(Row("web", ScoreMetrics.Rto, ScoreVerdicts.Missed)), weights: ScanWeights);
        var before = JsonSerializer.Serialize(input);

        var first = ScoreV2.Compute(input);
        var second = ScoreV2.Compute(input);

        Assert.Equal(Json(first), Json(second));
        Assert.Equal(before, JsonSerializer.Serialize(input));
    }

    [Fact]
    public void ThePartialCoverageOfAModule_IsItsFractionAndNotItsState()
    {
        var result = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider", ScoreCoverageStates.Partial, 0.25)]));

        Assert.Equal(0.25, Assert.Single(result.Dimensions.Single(d => d.Name == ScoreDimensions.Data).Components).Coverage);
    }

    [Theory]
    [InlineData(ScoreCoverageStates.Skipped)]
    [InlineData(ScoreCoverageStates.Unavailable)]
    [InlineData(ScoreCoverageStates.NotApplicable)]
    public void TheCoverageOfAModuleThatDidNotCoverAnything_IsZero(string state)
    {
        var result = ScoreV2.Compute(Input([Module(ScoreStages.Restore, "restore-provider", state, 0.9)]));

        Assert.Equal(0.0, Assert.Single(result.Dimensions.Single(d => d.Name == ScoreDimensions.Data).Components).Coverage);
    }

    // ---- the refusals ------------------------------------------------------------------------------------------

    public static TheoryData<string> RefusedInputs()
    {
        var names = new TheoryData<string>();
        foreach (var name in Refusals.Keys)
        {
            names.Add(name);
        }

        return names;
    }

    [Fact]
    public void ANullInput_IsRefused()
    {
        Assert.ThrowsAny<ArgumentException>(() => ScoreV2.Compute(null!));
    }

    [Theory]
    [MemberData(nameof(RefusedInputs))]
    public void AnInvalidInput_ThrowsAnArgumentException_ThatNamesNoValue(string name)
    {
        var input = Refusals[name]();

        var error = Assert.ThrowsAny<ArgumentException>(() => ScoreV2.Compute(input));

        Assert.DoesNotContain(Canary, error.Message, StringComparison.OrdinalIgnoreCase);
        Assert.False(string.IsNullOrWhiteSpace(error.Message));
    }

    [Fact]
    public void TheRefusalTable_CoversTheMembersThatTheDefinitionValidates()
    {
        // A table that shrank would hide a lost check: every kind of input that the PowerShell engine refuses has a row.
        Assert.True(Refusals.Count >= 50, $"The refusal table has {Refusals.Count} rows.");
    }

    [Fact]
    public void AValidInputThatLooksLikeARefusedOne_IsAccepted()
    {
        // The neighbours of the refused values: the longest module id, the longest label, the stage names, the modes, a zero weight, a drill row once.
        var weights = new Dictionary<string, double>(StringComparer.Ordinal) { [new string('a', 64)] = 0, ["x"] = double.MaxValue / 4 };
        var input = Input(
            [Module(ScoreStages.Restore, new string('a', 64)), Module(ScoreStages.Restore, "0-id", mode: ScoreModes.Gate, required: true)],
            targets: [Target(new string('w', 128), "1h", null), Target(null, "1h", null), Target("api", null, "5m")],
            weights: weights,
            recommended: [new ScoreRecommendedModule(ScoreStages.Respond, "responder", 0.0)],
            gates: ScoreStages.All.ToList());

        var result = ScoreV2.Compute(input);

        Assert.Equal(8, result.Reasons.Count(r => r.StartsWith("stage-gate-failed", StringComparison.Ordinal)));
    }

    // ---- the mapper into the eight members of DrConfidenceResult (CL-4) ----------------------------------------

    [Fact]
    public void TheMapper_WritesTheEightMembers_FromTheScoreAndTheMeasuredDrillRows()
    {
        var input = MapperInput(rtoSeconds: 3725, rpoSeconds: 840);
        var result = ScoreV2.Compute(input);

        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-1", Assessed, input, result);

        Assert.Equal("op-map-1", confidence.OperationId);
        Assert.Equal(result.Overall, confidence.ConfidenceScore);
        Assert.Equal(62.1, confidence.RtoAchievedMinutes);
        Assert.Equal(14.0, confidence.RpoAchievedMinutes);
        Assert.Equal(Assessed, confidence.AssessedAt);
    }

    [Theory]
    [InlineData(3750.0, 62.5)]
    [InlineData(3725.0, 62.1)]
    [InlineData(3721.0, 62.0)]
    [InlineData(60.0, 1.0)]
    [InlineData(0.0, 0.0)]
    public void TheMeasuredMinutes_AreTheSecondsOverSixty_RoundedToOneDecimal(double seconds, double minutes)
    {
        var input = MapperInput(rtoSeconds: seconds, rpoSeconds: seconds);

        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-2", Assessed, input, ScoreV2.Compute(input));

        Assert.Equal(minutes, confidence.RtoAchievedMinutes);
        Assert.Equal(minutes, confidence.RpoAchievedMinutes);
    }

    [Fact]
    public void AnUnknownMeasurement_IsWrittenAsMinusOne_WithAFindingThatNamesTheMetric()
    {
        var input = MapperInput(rtoSeconds: null, rpoSeconds: 840);
        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-3", Assessed, input, ScoreV2.Compute(input));

        Assert.Equal(-1.0, ScoreConstants.UnknownMeasuredMinutes);
        Assert.Equal(ScoreConstants.UnknownMeasuredMinutes, confidence.RtoAchievedMinutes);
        Assert.Equal(14.0, confidence.RpoAchievedMinutes);
        Assert.Single(confidence.Findings, f => f.Contains("RTO", StringComparison.Ordinal) && f.Contains("-1", StringComparison.Ordinal));
        Assert.DoesNotContain(confidence.Findings, f => f.Contains("RPO was not measured", StringComparison.Ordinal));
    }

    [Fact]
    public void NoMeasurementsAtAll_GiveMinusOneForBothMetrics_AndOneFindingForEach()
    {
        var input = Input([Module(ScoreStages.Functional, "functional-probes")], measurements: null);
        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-4", Assessed, input, ScoreV2.Compute(input));

        Assert.Equal([-1.0, -1.0], new[] { confidence.RtoAchievedMinutes, confidence.RpoAchievedMinutes });
        Assert.Single(confidence.Findings, f => f.Contains("RTO", StringComparison.Ordinal) && f.Contains("not measured", StringComparison.Ordinal));
        Assert.Single(confidence.Findings, f => f.Contains("RPO", StringComparison.Ordinal) && f.Contains("not measured", StringComparison.Ordinal));
    }

    [Fact]
    public void TheApplicationCounts_AreTheFunctionalModulesThatRan_AndThoseWithoutAHighOrCriticalFinding()
    {
        var input = Input(
            [
                Module(ScoreStages.Functional, "app-complete"),
                Module(ScoreStages.Functional, "app-partial-medium", ScoreCoverageStates.Partial, 0.5, severities: [ScoreSeverities.Medium]),
                Module(ScoreStages.Functional, "app-high", severities: [ScoreSeverities.High]),
                Module(ScoreStages.Functional, "app-critical", severities: [ScoreSeverities.Critical]),
                Module(ScoreStages.Functional, "app-skipped", ScoreCoverageStates.Skipped, severities: [ScoreSeverities.Critical]),
                Module(ScoreStages.Functional, "app-unavailable", ScoreCoverageStates.Unavailable),
                Module(ScoreStages.Functional, "app-na", ScoreCoverageStates.NotApplicable),
                Module(ScoreStages.Scan, "malware-scan", severities: [ScoreSeverities.Critical]),
                Module(ScoreStages.Score, "wara-benchmark", severities: [ScoreSeverities.Critical]),
                new ScoreStageResult { Stage = ScoreStages.Functional, HasSelfReportedScores = true },
            ]);

        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-5", Assessed, input, ScoreV2.Compute(input));

        Assert.Equal(4, confidence.ApplicationsTested);
        Assert.Equal(2, confidence.ApplicationsPassed);
        Assert.Contains("2 application(s) failed validation", confidence.Findings);
    }

    [Fact]
    public void AMissedTarget_KeepsTheInterimWording_InWholeMinutes()
    {
        var input = MapperInput(rtoSeconds: 3725, rpoSeconds: 840);
        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-6", Assessed, input, ScoreV2.Compute(input));

        Assert.Contains("RTO exceeded target (62m vs 60m target)", confidence.Findings);
        Assert.DoesNotContain(confidence.Findings, f => f.StartsWith("RPO exceeded", StringComparison.Ordinal));
    }

    [Fact]
    public void AMissedTargetOfAnotherWorkload_NamesIt()
    {
        var input = Input(
            [Module(ScoreStages.Functional, "functional-probes")],
            targets: [Target("web", null, "15m")],
            measurements: Measurements(Row("web", ScoreMetrics.Rpo, ScoreVerdicts.Missed, valueSeconds: 1200, targetSeconds: 900)));

        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-7", Assessed, input, ScoreV2.Compute(input));

        Assert.Contains("RPO exceeded target (20m vs 15m target) for workload web", confidence.Findings);
    }

    [Fact]
    public void EveryReasonCode_BecomesASentence_AndNoCodeReachesTheFindings()
    {
        string[] reasons =
        [
            "below-threshold",
            "empty-dimension:infraHealth",
            "gate-finding:malware-scan",
            "ignored:self-reported-scores:restore",
            "incomplete:restore-provider",
            "recommended-not-run:posture-scan",
            "required-incomplete:integrity-check",
            "stage-gate-failed:deploy",
            "target-missed:drill:rto",
            "target-unknown:drill:rpo:not-measured",
            "reasons-truncated:9",
        ];
        var input = MapperInput(rtoSeconds: 3725, rpoSeconds: 840);
        var stub = ScoreV2.Compute(input) with { Reasons = reasons };

        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-8", Assessed, input, stub);

        Assert.Equal(reasons.Length, confidence.Findings.Count(f => !f.Contains("application(s) failed", StringComparison.Ordinal)));
        foreach (var reason in reasons)
        {
            Assert.DoesNotContain(confidence.Findings, f => f.Contains(reason, StringComparison.Ordinal));
        }

        Assert.DoesNotContain(confidence.Findings, f => f.Contains("empty-dimension", StringComparison.Ordinal) || f.Contains("gate-finding", StringComparison.Ordinal));
        Assert.Contains("The overall score is below the pass threshold of 70.", confidence.Findings);
        Assert.Contains("RTO exceeded target (62m vs 60m target)", confidence.Findings);
        Assert.Contains("9 more reasons were left out.", confidence.Findings);
        Assert.Contains("Module malware-scan reported a high or critical finding in gate mode.", confidence.Findings);
        Assert.Contains("The gate of stage deploy failed.", confidence.Findings);
    }

    [Fact]
    public void AnUnknownTargetSentence_NamesTheMetricAndTheReason_AndNeverTheCode()
    {
        var input = MapperInput(rtoSeconds: 600, rpoSeconds: 600);
        var stub = ScoreV2.Compute(input) with { Reasons = ["target-unknown:a:b:rpo:lower-bound"] };

        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-9", Assessed, input, stub);

        var sentence = Assert.Single(confidence.Findings);
        Assert.Contains("RPO", sentence, StringComparison.Ordinal);
        Assert.Contains("a:b", sentence, StringComparison.Ordinal);
        Assert.Contains("lower-bound", sentence, StringComparison.Ordinal);
        Assert.DoesNotContain("target-unknown", sentence, StringComparison.Ordinal);
    }

    [Fact]
    public void AnUnrecognizedReasonCode_BecomesAFixedSentence_NotTheCode()
    {
        var input = MapperInput(rtoSeconds: 600, rpoSeconds: 600);
        var stub = ScoreV2.Compute(input) with { Reasons = ["canary-made-up:x"] };

        var confidence = ScoreV2Mapper.ToConfidenceResult("op-map-10", Assessed, input, stub);

        Assert.DoesNotContain(confidence.Findings, f => f.Contains("canary", StringComparison.Ordinal));
        Assert.Single(confidence.Findings);
    }

    [Fact]
    public void TheMapper_ChangesNoNumberOfTheScore_AndItsFindingsAreTheSameForTheSameInput()
    {
        var input = MapperInput(rtoSeconds: 3725, rpoSeconds: 840);
        var result = ScoreV2.Compute(input);

        var first = ScoreV2Mapper.ToConfidenceResult("op-map-11", Assessed, input, result);
        var second = ScoreV2Mapper.ToConfidenceResult("op-map-11", Assessed, input, result);

        Assert.Equal(first.Findings, second.Findings);
        Assert.Equal(result.Overall, first.ConfidenceScore);
    }

    [Fact]
    public void TheMapper_RefusesNullArguments()
    {
        var input = MapperInput(rtoSeconds: 1, rpoSeconds: 1);
        var result = ScoreV2.Compute(input);

        Assert.ThrowsAny<ArgumentException>(() => ScoreV2Mapper.ToConfidenceResult(null!, Assessed, input, result));
        Assert.ThrowsAny<ArgumentException>(() => ScoreV2Mapper.ToConfidenceResult("op", Assessed, null!, result));
        Assert.ThrowsAny<ArgumentException>(() => ScoreV2Mapper.ToConfidenceResult("op", Assessed, input, null!));
    }

    // ---- builders ----------------------------------------------------------------------------------------------

    private static string Json<T>(T value) => JsonSerializer.Serialize(value);

    private static ScoreStageResult Module(
        string stage,
        string id,
        string state = ScoreCoverageStates.Complete,
        double? fraction = null,
        string mode = ScoreModes.Advisory,
        bool required = false,
        IReadOnlyList<string>? severities = null) => new()
        {
            Stage = stage,
            ModuleId = id,
            Mode = mode,
            Required = required,
            Coverage = new ScoreCoverage(state, fraction),
            Findings = (severities ?? []).Select(severity => new ScoreFinding(severity)).ToList(),
        };

    private static List<ScoreStageResult> Healthy() =>
    [
        Module(ScoreStages.Restore, "restore-provider"),
        Module(ScoreStages.Integrity, "integrity-check"),
        Module(ScoreStages.Protect, "protection-posture"),
        Module(ScoreStages.Deploy, "twin-builder"),
        Module(ScoreStages.Functional, "functional-probes"),
        Module(ScoreStages.Scan, "malware-scan", mode: ScoreModes.Gate, required: true),
        Module(ScoreStages.Scan, "posture-scan"),
    ];

    private static ScoreTarget Target(string? workload, string? rto, string? rpo) => new(workload, rto, rpo);

    private static ScoreComparisonRow Row(
        string workload, string metric, string verdict, string? reason = null, double? valueSeconds = null, double? targetSeconds = null) =>
        new(workload, metric, verdict, reason, valueSeconds, targetSeconds, ScoreSources.ForgeTimer, ScoreConfidences.Medium, ScoreBounds.Exact);

    private static ScoreMeasurements Measurements(params ScoreComparisonRow[] rows) =>
        new(rows.ToList(), rows.FirstOrDefault(r => r.Workload == ScoreConstants.DrillWorkload && r.Metric == ScoreMetrics.Rto), rows.FirstOrDefault(r => r.Workload == ScoreConstants.DrillWorkload && r.Metric == ScoreMetrics.Rpo));

    private static ScoreInput Input(
        IEnumerable<ScoreStageResult> results,
        IReadOnlyList<ScoreTarget>? targets = null,
        ScoreMeasurements? measurements = null,
        IReadOnlyList<ScoreRecommendedModule>? recommended = null,
        IReadOnlyDictionary<string, double>? weights = null,
        IReadOnlyList<string>? gates = null) =>
        new(results.ToList(), targets ?? [], measurements, recommended, weights, gates);

    /// <summary>A drill with one workload `drill` whose RTO target is 60 minutes and RPO target 15; null seconds are not measured.</summary>
    private static ScoreInput MapperInput(double? rtoSeconds, double? rpoSeconds)
    {
        var rto = rtoSeconds is { } r ? Row(ScoreConstants.DrillWorkload, ScoreMetrics.Rto, r > 3600 ? ScoreVerdicts.Missed : ScoreVerdicts.Met, valueSeconds: r, targetSeconds: 3600) : null;
        var rpo = rpoSeconds is { } p ? Row(ScoreConstants.DrillWorkload, ScoreMetrics.Rpo, p > 900 ? ScoreVerdicts.Missed : ScoreVerdicts.Met, valueSeconds: p, targetSeconds: 900) : null;
        var rows = new[] { rpo, rto }.Where(row => row is not null).Select(row => row!).ToList();
        return new ScoreInput(
            [Module(ScoreStages.Functional, "functional-probes")],
            [Target(ScoreConstants.DrillWorkload, "60m", "15m")],
            new ScoreMeasurements(rows, rto, rpo));
    }

    // ---- the refusal table -------------------------------------------------------------------------------------

    private static ScoreInput WithResults(params ScoreStageResult[] results) => Input(results);

    private static ScoreStageResult Bare(string stage) => new() { Stage = stage };

    private static readonly Dictionary<string, Func<ScoreInput>> Refusals = new(StringComparer.Ordinal)
    {
        ["stage-results-null"] = () => Input([]) with { StageResults = null! },
        ["stage-result-null"] = () => Input([null!]),
        ["stage-unknown"] = () => WithResults(Module("canary-stage", "m-1")),
        ["stage-letter-case"] = () => WithResults(Module("Scan", "m-1")),
        ["stage-empty"] = () => WithResults(Module(string.Empty, "m-1")),
        ["module-id-upper-case"] = () => WithResults(Module(ScoreStages.Restore, "Canary-Id")),
        ["module-id-empty"] = () => WithResults(Module(ScoreStages.Restore, string.Empty)),
        ["module-id-too-long"] = () => WithResults(Module(ScoreStages.Restore, new string('c', 65))),
        ["module-id-leading-dash"] = () => WithResults(Module(ScoreStages.Restore, "-canary")),
        ["module-id-with-space"] = () => WithResults(Module(ScoreStages.Restore, "canary id")),
        ["module-id-absent"] = () => WithResults(Module(ScoreStages.Restore, "m-1") with { ModuleId = null }),
        ["module-id-twice"] = () => WithResults(Module(ScoreStages.Restore, "canary-m"), Module(ScoreStages.Deploy, "canary-m")),
        ["mode-unknown"] = () => WithResults(Module(ScoreStages.Restore, "m-1", mode: "canary-mode")),
        ["mode-letter-case"] = () => WithResults(Module(ScoreStages.Restore, "m-1", mode: "Gate")),
        ["required-in-advisory-mode"] = () => WithResults(Module(ScoreStages.Restore, "m-1", mode: ScoreModes.Advisory, required: true)),
        ["coverage-state-unknown"] = () => WithResults(Module(ScoreStages.Restore, "m-1", state: "canary-state")),
        ["coverage-state-letter-case"] = () => WithResults(Module(ScoreStages.Restore, "m-1", state: "Complete")),
        ["coverage-absent"] = () => WithResults(Module(ScoreStages.Restore, "m-1") with { Coverage = null }),
        ["partial-without-fraction"] = () => WithResults(Module(ScoreStages.Restore, "m-1", ScoreCoverageStates.Partial)),
        ["partial-fraction-not-a-number"] = () => WithResults(Module(ScoreStages.Restore, "m-1", ScoreCoverageStates.Partial, double.NaN)),
        ["finding-severity-unknown"] = () => WithResults(Module(ScoreStages.Restore, "m-1", severities: ["canary-severity"])),
        ["finding-severity-letter-case"] = () => WithResults(Module(ScoreStages.Restore, "m-1", severities: ["High"])),
        ["item-with-nothing"] = () => WithResults(Bare(ScoreStages.Restore)),
        ["corroboration-id-twice"] = () => WithResults(Module(ScoreStages.Score, "wara-benchmark"), Module(ScoreStages.Score, "wara-benchmark")),
        ["corroboration-id-is-also-a-module"] = () => WithResults(Module(ScoreStages.Score, "wara-benchmark"), Module(ScoreStages.Restore, "wara-benchmark")),
        ["corroboration-coverage-absent"] = () => WithResults(Module(ScoreStages.Score, "wara-benchmark") with { Coverage = null }),
        ["corroboration-coverage-state-unknown"] = () => WithResults(Module(ScoreStages.Score, "advisor-signal", state: "canary")),
        ["recommended-item-null"] = () => Input([], recommended: [null!]),
        ["recommended-stage-unknown"] = () => Input([], recommended: [new ScoreRecommendedModule("canary-stage", "m-1")]),
        ["recommended-module-invalid"] = () => Input([], recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "Canary-Id")]),
        ["recommended-module-has-a-result"] = () => Input([Module(ScoreStages.Scan, "canary-m")], recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "canary-m")]),
        ["recommended-module-is-a-corroboration-result"] = () => Input([Module(ScoreStages.Score, "wara-benchmark")], recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "wara-benchmark")]),
        ["recommended-module-twice"] = () => Input([], recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "canary-m"), new ScoreRecommendedModule(ScoreStages.Deploy, "canary-m")]),
        ["recommended-weight-negative"] = () => Input([], recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "canary-m", -1)]),
        ["recommended-weight-not-a-number"] = () => Input([], recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "canary-m", double.NaN)]),
        ["recommended-weight-infinite"] = () => Input([], recommended: [new ScoreRecommendedModule(ScoreStages.Scan, "canary-m", double.PositiveInfinity)]),
        ["weight-negative"] = () => Input([], weights: new Dictionary<string, double> { ["canary-m"] = -0.5 }),
        ["weight-not-a-number"] = () => Input([], weights: new Dictionary<string, double> { ["canary-m"] = double.NaN }),
        ["weight-infinite"] = () => Input([], weights: new Dictionary<string, double> { ["canary-m"] = double.PositiveInfinity }),
        ["weights-too-large-to-add-up"] = () => Input([Module(ScoreStages.Restore, "canary-a"), Module(ScoreStages.Restore, "canary-b")], weights: new Dictionary<string, double> { ["canary-a"] = double.MaxValue, ["canary-b"] = double.MaxValue }),
        ["targets-null"] = () => Input([]) with { Targets = null! },
        ["target-null"] = () => Input([], targets: [null!]),
        ["workload-too-long"] = () => Input([], targets: [Target(new string('w', 129), "1h", null)]),
        ["workload-with-a-slash"] = () => Input([], targets: [Target("canary/web", "1h", null)]),
        ["target-pair-twice"] = () => Input([], targets: [Target("canary-web", "1h", null), Target("canary-web", "2h", null)]),
        ["two-drill-rows"] = () => Input([], targets: [Target(null, "1h", null), Target(ScoreConstants.DrillWorkload, "2h", null), Target(string.Empty, "3h", null)]),
        ["comparison-absent"] = () => Input([], measurements: new ScoreMeasurements(null!)),
        ["comparison-row-null"] = () => Input([], measurements: new ScoreMeasurements([null!])),
        ["comparison-workload-invalid"] = () => Input([], measurements: new ScoreMeasurements([Row("canary/web", ScoreMetrics.Rto, ScoreVerdicts.Met)])),
        ["comparison-workload-empty"] = () => Input([], measurements: new ScoreMeasurements([Row(string.Empty, ScoreMetrics.Rto, ScoreVerdicts.Met)])),
        ["comparison-metric-unknown"] = () => Input([], measurements: new ScoreMeasurements([Row("canary-web", "canary-metric", ScoreVerdicts.Met)])),
        ["comparison-metric-letter-case"] = () => Input([], measurements: new ScoreMeasurements([Row("canary-web", "RTO", ScoreVerdicts.Met)])),
        ["comparison-verdict-unknown"] = () => Input([], measurements: new ScoreMeasurements([Row("canary-web", ScoreMetrics.Rto, "canary-verdict")])),
        ["comparison-verdict-letter-case"] = () => Input([], measurements: new ScoreMeasurements([Row("canary-web", ScoreMetrics.Rto, "Met")])),
        ["comparison-unknown-without-a-reason"] = () => Input([], measurements: new ScoreMeasurements([Row("canary-web", ScoreMetrics.Rto, ScoreVerdicts.Unknown)])),
        ["comparison-unknown-with-an-unlisted-reason"] = () => Input([], measurements: new ScoreMeasurements([Row("canary-web", ScoreMetrics.Rto, ScoreVerdicts.Unknown, "canary-reason")])),
        ["comparison-row-twice"] = () => Input([], measurements: new ScoreMeasurements([Row("canary-web", ScoreMetrics.Rto, ScoreVerdicts.Met), Row("canary-web", ScoreMetrics.Rto, ScoreVerdicts.Missed)])),
        ["gate-unknown-stage"] = () => Input([], gates: ["canary-stage"]),
        ["gate-letter-case"] = () => Input([], gates: ["Scan"]),
        ["gate-null-entry"] = () => Input([], gates: [null!]),
    };
}
