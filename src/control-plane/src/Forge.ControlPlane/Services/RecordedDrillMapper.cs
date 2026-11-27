using System.Globalization;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

public static class RecordedDrillMapper
{
    public const string RecordedOperationType = "dr-validation-recorded";
    public const string DrillErrorMessage = "The drill ended with an error.";

    private const double SecondsPerMinute = 60.0;
    private const int MinuteDecimals = 2;
    private const string FailedFinding = "The drill failed validation.";
    private const string PartialFinding = "The drill completed with partial results.";

    public static Operation ToOperation(RecordedDrill drill, DrScanCoverage? coverage = null)
    {
        ArgumentNullException.ThrowIfNull(drill);
        var failed = drill.OverallResult == ScanOverallResults.Error;

        return new Operation
        {
            Id = drill.ValidationId,
            CellId = drill.CellId,
            CustomerId = drill.CustomerId,
            OperationType = RecordedOperationType,
            Status = failed ? OperationStatus.Failed : OperationStatus.Succeeded,
            StartedAt = drill.TimeGenerated,
            CompletedAt = drill.TimeGenerated,
            ErrorMessage = failed ? DrillErrorMessage : null,
            ConfidenceResult = ToConfidenceResult(drill),
            ScanCoverage = coverage,
        };
    }

    public static DrConfidenceResult? ToConfidenceResult(RecordedDrill drill)
    {
        ArgumentNullException.ThrowIfNull(drill);
        if (drill.OverallResult == ScanOverallResults.Error
            || drill.RTOActualSeconds is not { } rtoActual
            || drill.RPOActualSeconds is not { } rpoActual)
        {
            return null;
        }

        var findings = new List<string>();
        if (drill.OverallResult == ScanOverallResults.Fail)
        {
            findings.Add(FailedFinding);
        }
        else if (drill.OverallResult == ScanOverallResults.Partial)
        {
            findings.Add(PartialFinding);
        }

        if (!drill.RTOMet && drill.RTOTargetSeconds is { } rtoTarget)
        {
            findings.Add(TargetFinding("RTO", rtoActual, rtoTarget));
        }

        if (!drill.RPOMet && drill.RPOTargetSeconds is { } rpoTarget)
        {
            findings.Add(TargetFinding("RPO", rpoActual, rpoTarget));
        }

        if (drill.SmokeTestsPassed < drill.SmokeTestsTotal)
        {
            findings.Add(string.Create(
                CultureInfo.InvariantCulture,
                $"{drill.SmokeTestsTotal - drill.SmokeTestsPassed} of {drill.SmokeTestsTotal} smoke tests failed."));
        }

        return new DrConfidenceResult(
            drill.ValidationId,
            drill.ConfidenceScore,
            Minutes(rtoActual),
            Minutes(rpoActual),
            drill.SmokeTestsTotal,
            drill.SmokeTestsPassed,
            drill.TimeGenerated,
            findings.ToArray());
    }

    private static double Minutes(int seconds) => Math.Round(seconds / SecondsPerMinute, MinuteDecimals);

    private static string TargetFinding(string metric, int actualSeconds, int targetSeconds) =>
        string.Create(
            CultureInfo.InvariantCulture,
            $"{metric} exceeded target ({Minutes(actualSeconds):0.##}m vs {Minutes(targetSeconds):0.##}m target)");
}
