using System.Collections.Immutable;
using System.Globalization;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class RecordedDrillMapperTests
{
    private static readonly DateTimeOffset RecordedAt = new(2026, 10, 22, 9, 30, 0, TimeSpan.Zero);

    [Theory]
    [InlineData(ScanOverallResults.Pass, OperationStatus.Succeeded)]
    [InlineData(ScanOverallResults.Fail, OperationStatus.Succeeded)]
    [InlineData(ScanOverallResults.Partial, OperationStatus.Succeeded)]
    [InlineData(ScanOverallResults.Error, OperationStatus.Failed)]
    public void ToOperation_MapsTheRecordedVerdictToTheExistingStatusShape(string overall, OperationStatus expectedStatus)
    {
        var drill = Drill() with { OverallResult = overall };

        var operation = RecordedDrillMapper.ToOperation(drill);

        Assert.Equal(drill.ValidationId, operation.Id);
        Assert.Equal(drill.CellId, operation.CellId);
        Assert.Equal(drill.CustomerId, operation.CustomerId);
        Assert.Equal("dr-validation-recorded", operation.OperationType);
        Assert.Equal(expectedStatus, operation.Status);
        Assert.Equal(RecordedAt, operation.StartedAt);
        Assert.Equal(RecordedAt, operation.CompletedAt);
        Assert.Null(operation.DurationMs);
        Assert.Equal(overall == ScanOverallResults.Error ? "The drill ended with an error." : null, operation.ErrorMessage);
    }

    [Fact]
    public void ToOperation_AttachesTheMeasuredConfidenceAndCoverageWithoutChangingThem()
    {
        var coverage = Coverage();
        var drill = Drill();

        var operation = RecordedDrillMapper.ToOperation(drill, coverage);

        Assert.Same(coverage, operation.ScanCoverage);
        Assert.Equal(88, operation.ConfidenceResult!.ConfidenceScore);
        Assert.Equal(45, operation.ConfidenceResult.RtoAchievedMinutes);
        Assert.Equal(10, operation.ConfidenceResult.RpoAchievedMinutes);
        Assert.Equal(3, operation.ConfidenceResult.ApplicationsTested);
        Assert.Equal(2, operation.ConfidenceResult.ApplicationsPassed);
        Assert.Equal(RecordedAt, operation.ConfidenceResult.AssessedAt);
    }

    [Fact]
    public void ToConfidenceResult_RoundsSecondsToMinutesToTwoDecimals()
    {
        var drill = Drill() with
        {
            RTOActualSeconds = 2701,
            RPOActualSeconds = 100,
        };

        var confidence = RecordedDrillMapper.ToConfidenceResult(drill);

        Assert.Equal(45.02, confidence!.RtoAchievedMinutes);
        Assert.Equal(1.67, confidence.RpoAchievedMinutes);
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public void ToConfidenceResult_WhenAnActualMeasurementIsMissing_ReturnsNull(bool missingRto, bool missingRpo)
    {
        var drill = Drill() with
        {
            RTOActualSeconds = missingRto ? null : 2700,
            RPOActualSeconds = missingRpo ? null : 600,
        };

        Assert.Null(RecordedDrillMapper.ToConfidenceResult(drill));
        Assert.Equal(OperationStatus.Succeeded, RecordedDrillMapper.ToOperation(drill).Status);
    }

    [Fact]
    public void ToConfidenceResult_ForAnError_ReturnsNull()
    {
        var drill = Drill() with { OverallResult = ScanOverallResults.Error };

        Assert.Null(RecordedDrillMapper.ToConfidenceResult(drill));
        Assert.Null(RecordedDrillMapper.ToOperation(drill).ConfidenceResult);
    }

    [Fact]
    public void ToConfidenceResult_UsesOnlyFixedFindingTemplatesAndStructuredValues()
    {
        var drill = Drill() with
        {
            OverallResult = ScanOverallResults.Fail,
            RTOActualSeconds = 3661,
            RTOTargetSeconds = 3600,
            RTOMet = false,
            RPOActualSeconds = 901,
            RPOTargetSeconds = 900,
            RPOMet = false,
            SmokeTestsTotal = 4,
            SmokeTestsPassed = 3,
        };

        var confidence = RecordedDrillMapper.ToConfidenceResult(drill);

        Assert.Equal(
            [
                "The drill failed validation.",
                "RTO exceeded target (61.02m vs 60m target)",
                "RPO exceeded target (15.02m vs 15m target)",
                "1 of 4 smoke tests failed.",
            ],
            confidence!.Findings);
    }

    [Fact]
    public void ToConfidenceResult_ForPartialAndMissingTargets_DoesNotInventUnmeasuredFindings()
    {
        var drill = Drill() with
        {
            OverallResult = ScanOverallResults.Partial,
            RTOTargetSeconds = null,
            RPOTargetSeconds = null,
            RTOMet = false,
            RPOMet = false,
            SmokeTestsTotal = 0,
            SmokeTestsPassed = 0,
        };

        var confidence = RecordedDrillMapper.ToConfidenceResult(drill);

        Assert.Equal(["The drill completed with partial results."], confidence!.Findings);
    }

    [Fact]
    public void Mapping_IsRepeatableAndDoesNotCopyValuesOutsideTheValidatedShape()
    {
        var drill = Drill() with
        {
            ScanModules = ImmutableArray.Create(new RecordedScanModule
            {
                Id = "partner-scan",
                Mode = ScanModes.Gate,
                Required = true,
                State = ScanCoverageStates.Unavailable,
                Reason = "private-canary",
                Fraction = 0,
                FindingCounts = new ScanFindingCounts(1, 0, 0, 0, 0),
            }),
        };

        var first = RecordedDrillMapper.ToOperation(drill);
        var second = RecordedDrillMapper.ToOperation(drill);

        Assert.Equal(JsonSerializer.Serialize(first), JsonSerializer.Serialize(second));
        Assert.DoesNotContain("private-canary", JsonSerializer.Serialize(first), StringComparison.Ordinal);
        Assert.Equal(
            string.Create(CultureInfo.InvariantCulture, $"{drill.ValidationId}|{drill.CellId}|{drill.CustomerId}"),
            $"{first.Id}|{first.CellId}|{first.CustomerId}");
    }

    private static RecordedDrill Drill() => new()
    {
        ValidationId = "val-20261022-001",
        CellId = "vtwin-dev-001",
        CustomerId = "cust-contoso",
        TimeGenerated = RecordedAt,
        OverallResult = ScanOverallResults.Pass,
        RTOActualSeconds = 2700,
        RTOTargetSeconds = 3600,
        RPOActualSeconds = 600,
        RPOTargetSeconds = 900,
        RTOMet = true,
        RPOMet = true,
        ConfidenceScore = 88,
        DataHealthScore = 86,
        InfraHealthScore = 84,
        RecoveryHealthScore = 90,
        SecurityHealthScore = 81,
        SmokeTestsTotal = 3,
        SmokeTestsPassed = 2,
        CellType = CellType.ValidationTwin,
    };

    private static DrScanCoverage Coverage() => new()
    {
        OperationId = "val-20261022-001",
        CellType = ScanCellTypes.ValidationTwin,
        Overall = ScanOverallResults.Pass,
        SecurityHealth = 81,
        Modules = [],
        RecommendedNotRun = [],
    };
}
