using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Maps recorded stage drills to the views of the surfaces. It is pure: it reads its arguments and nothing
/// else, depends on no service, and computes no score, no RTO and no RPO. Every number a view shows was recorded: the score, the measured seconds,
/// the targets and the posture counts are copied, an <c>unknown</c> verdict is never <c>met</c>, and the legacy actual columns of a row never become a
/// measured value.
/// </summary>
public static class StageResultsMapper
{
    /// <summary>
    /// One row for each CELL among the drills that were read, ordered by CELL id in ordinal order: the latest drill of the CELL, with the time the CELL
    /// was last proven among those drills.
    /// </summary>
    /// <param name="drills">The recorded drills.</param>
    /// <param name="dataSource">Where the drills come from (<see cref="ScanResultsSources"/>).</param>
    public static IReadOnlyList<RecoverabilityRow> ToCellRows(IEnumerable<RecordedStageDrill> drills, string dataSource)
    {
        ArgumentNullException.ThrowIfNull(drills);
        return [.. drills
            .GroupBy(drill => drill.Drill.CellId, StringComparer.Ordinal)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => CellRow(group.Key, [.. group], dataSource))];
    }

    /// <summary>
    /// The number of protected items that no drill ever proved restorable: the recorded count of the recoverability inventory of stage protect
    /// when that module holds both posture counts and the never-drilled count is at most the protected one; otherwise <see langword="null"/>. A posture
    /// count of any other module is never read.
    /// </summary>
    /// <param name="drill">The recorded drill, which for a CELL is its latest.</param>
    public static int? NeverProvenOf(RecordedStageDrill drill) => PostureCounts(drill)?.NeverDrilled;

    /// <summary>
    /// The protection posture that the telemetry of a drill supports: the two recorded counts, the time of the drill, and nothing else (no scope,
    /// baseline, vault, finding or gate: the telemetry carries none). <see langword="null"/> when the drill holds no usable pair of counts.
    /// </summary>
    /// <param name="drill">The latest recorded drill of the CELL.</param>
    public static ProtectionPostureView? ToCountsOnlyPosture(RecordedStageDrill drill) =>
        PostureCounts(drill) is { } counts
            ? new ProtectionPostureView
            {
                CellId = drill.Drill.CellId,
                CheckedAt = drill.Drill.TimeGenerated,
                Items = new PostureItemsView(null, counts.Protected, counts.NeverDrilled, drill.Drill.TimeGenerated),
            }
            : null;

    /// <summary>What a recorded run holds, with every module in stage order and a pointer to the evidence bundle that is always <see langword="null"/>.</summary>
    /// <param name="drill">The recorded drill.</param>
    /// <param name="dataSource">Where the drill comes from (<see cref="ScanResultsSources"/>).</param>
    public static RunEvidence ToRunEvidence(RecordedStageDrill drill, string dataSource)
    {
        ArgumentNullException.ThrowIfNull(drill);
        return new RunEvidence
        {
            OperationId = drill.Drill.ValidationId,
            CellId = drill.Drill.CellId,
            CompletedAt = drill.Drill.TimeGenerated,
            OverallResult = drill.Drill.OverallResult,
            Score = drill.Drill.ConfidenceScore,
            ScoreVersion = drill.ScoreVersion,
            Rto = Measured(drill.Rto, MeasuredBases.RtoApp, drill.Drill.RTOTargetSeconds),
            Rpo = Measured(drill.Rpo, MeasuredBases.Rpo, drill.Drill.RPOTargetSeconds),
            Modules = [.. drill.Modules.OrderBy(module => StageNames.OrderOf(module.Stage)).ThenBy(module => module.Id, StringComparer.Ordinal).Select(ModuleView)],
            EvidenceBundle = null,
            Message = StageResultsMessages.EvidencePointer,
            DataSource = dataSource,
        };
    }

    /// <summary>
    /// The measured RTO or RPO of a view. A row with no measured object says <c>unknown</c> with the reason <c>not-measured</c>; the seconds are the
    /// recorded ones and never the legacy actual column; the target is the one of the measured object, else the legacy target column.
    /// </summary>
    /// <param name="recorded">The recorded object, or <see langword="null"/> when the row had none.</param>
    /// <param name="basis">The basis to show when there is no recorded object.</param>
    /// <param name="legacyTarget">The target of the legacy column of the row, in seconds.</param>
    public static MeasuredRecoveryView Measured(RecordedMeasured? recorded, string basis, int? legacyTarget) =>
        recorded is null
            ? new MeasuredRecoveryView
            {
                Basis = basis,
                TargetSeconds = legacyTarget,
                Verdict = ScoreVerdicts.Unknown,
                Reason = MeasuredReasons.NotMeasured,
                Source = MeasuredSources.None,
                Confidence = MeasuredConfidences.None,
                Bound = MeasuredBounds.None,
            }
            : new MeasuredRecoveryView
            {
                Basis = recorded.Basis,
                ValueSeconds = recorded.ValueSeconds,
                TargetSeconds = recorded.TargetSeconds ?? legacyTarget,
                Verdict = recorded.Verdict,
                Reason = recorded.Reason,
                Source = recorded.Source,
                Confidence = recorded.Confidence,
                Bound = recorded.Bound,
                ByWorkload = recorded.ByWorkload,
            };

    /// <summary>What the state of a drill is: proven only for a pass with both verdicts met, failing for a fail or an error or a missed verdict, partial otherwise.</summary>
    /// <param name="drill">The recorded drill.</param>
    public static string StateOf(RecordedStageDrill drill)
    {
        ArgumentNullException.ThrowIfNull(drill);
        var rto = Measured(drill.Rto, MeasuredBases.RtoApp, drill.Drill.RTOTargetSeconds);
        var rpo = Measured(drill.Rpo, MeasuredBases.Rpo, drill.Drill.RPOTargetSeconds);
        if (drill.Drill.OverallResult is ScoreOverallResults.Fail or ScoreOverallResults.Error
            || rto.Verdict == ScoreVerdicts.Missed || rpo.Verdict == ScoreVerdicts.Missed)
        {
            return RecoverabilityStates.Failing;
        }

        return drill.Drill.OverallResult == ScoreOverallResults.Pass && rto.Verdict == ScoreVerdicts.Met && rpo.Verdict == ScoreVerdicts.Met
            ? RecoverabilityStates.Proven
            : RecoverabilityStates.Partial;
    }

    private static RecoverabilityRow CellRow(string cellId, List<RecordedStageDrill> drills, string dataSource)
    {
        var latest = drills.OrderByDescending(drill => drill.Drill.TimeGenerated).ThenByDescending(drill => drill.Drill.ValidationId, StringComparer.Ordinal).First();
        DateTimeOffset? lastProven = drills
            .Where(drill => StateOf(drill) == RecoverabilityStates.Proven)
            .Select(drill => (DateTimeOffset?)drill.Drill.TimeGenerated)
            .Max();
        return new RecoverabilityRow
        {
            Id = cellId,
            Kind = RecoverabilityKinds.Cell,
            Name = cellId,
            CellId = cellId,
            CustomerId = latest.Drill.CustomerId,
            State = StateOf(latest),
            LastProvenAt = lastProven,
            LastDrillId = latest.Drill.ValidationId,
            OverallResult = latest.Drill.OverallResult,
            Score = latest.Drill.ConfidenceScore,
            ScoreVersion = latest.ScoreVersion,
            Rto = Measured(latest.Rto, MeasuredBases.RtoApp, latest.Drill.RTOTargetSeconds),
            Rpo = Measured(latest.Rpo, MeasuredBases.Rpo, latest.Drill.RPOTargetSeconds),
            NeverProven = NeverProvenOf(latest),
            DataSource = dataSource,
        };
    }

    // The two counts of the recoverability inventory, when both are there and the never-drilled one is at most the protected one.
    private static (int Protected, int NeverDrilled)? PostureCounts(RecordedStageDrill drill)
    {
        ArgumentNullException.ThrowIfNull(drill);
        var inventory = drill.Modules.FirstOrDefault(module => PostureMeasurementNames.IsCarrier(module.Stage, module.Id));
        return inventory is { PostureProtected: { } protectedItems, PostureNeverDrilled: { } neverDrilled } && neverDrilled <= protectedItems
            ? (protectedItems, neverDrilled)
            : null;
    }

    private static StageModuleResultView ModuleView(RecordedStageModule module) =>
        new(module.Stage, module.Id, module.Version, module.Mode, module.Required, module.State, module.Reason, module.Fraction, module.FindingCounts);
}
