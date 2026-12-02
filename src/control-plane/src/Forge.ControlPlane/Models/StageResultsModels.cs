using System.Collections.Immutable;

namespace Forge.ControlPlane.Models;

// The results read model of the stage modules: what the results reader keeps of the
// stage columns of a recorded drill, and the views that the tools, the pages and the GraphQL schema show of it. A recorded row is untrusted
// input, so everything the reader keeps is a closed vocabulary, a token or a bounded number; the views copy the recorded score, RTO and RPO
// and never compute one. Every allowed value is typed once here, or is a constant that already exists (the stages, the verdicts, the coverage
// states and the overall results of the score and of the scan stage; the sources of the results feed).

/// <summary>What a measured value is the measure of: the application RTO, the data RTO or the RPO.</summary>
public static class MeasuredBases
{
    /// <summary>The time until the application answers.</summary>
    public const string RtoApp = "rto-app";

    /// <summary>The time until the data is restored.</summary>
    public const string RtoData = "rto-data";

    /// <summary>The age of the newest recovery point that was used.</summary>
    public const string Rpo = "rpo";

    /// <summary>The bases, comma-separated, for messages.</summary>
    public const string Names = RtoApp + ", " + RtoData + ", " + Rpo;

    private static readonly ScanVocabulary Vocabulary = new("basis", Names);

    /// <summary>Every basis.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the bases.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);
}

/// <summary>Where a measured value came from: the sources of the score, an estimate that a person gave, and no source at all.</summary>
public static class MeasuredSources
{
    /// <summary>The platform's own metadata.</summary>
    public const string Platform = ScoreSources.Platform;

    /// <summary>A measurement taken inside the guest.</summary>
    public const string InGuest = ScoreSources.InGuest;

    /// <summary>A Forge timer.</summary>
    public const string ForgeTimer = ScoreSources.ForgeTimer;

    /// <summary>A value that a person gave.</summary>
    public const string Estimate = "estimate";

    /// <summary>Nothing was measured.</summary>
    public const string None = "none";

    /// <summary>The sources, comma-separated, for messages.</summary>
    public const string Names = Platform + ", " + InGuest + ", " + ForgeTimer + ", " + Estimate + ", " + None;

    private static readonly ScanVocabulary Vocabulary = new("source", Names);

    /// <summary>Every source.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the sources.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);
}

/// <summary>How far a measured value is trusted: the confidences of the score, and none.</summary>
public static class MeasuredConfidences
{
    /// <summary>A platform value.</summary>
    public const string High = ScoreConfidences.High;

    /// <summary>A Forge timer or an in-guest value.</summary>
    public const string Medium = ScoreConfidences.Medium;

    /// <summary>An estimate.</summary>
    public const string Low = ScoreConfidences.Low;

    /// <summary>Nothing was measured.</summary>
    public const string None = "none";

    /// <summary>The confidences, comma-separated, for messages.</summary>
    public const string Names = High + ", " + Medium + ", " + Low + ", " + None;

    private static readonly ScanVocabulary Vocabulary = new("confidence", Names);

    /// <summary>Every confidence.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the confidences.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);
}

/// <summary>Whether a measured value is exact or only a bound: the bounds of the score, and none.</summary>
public static class MeasuredBounds
{
    /// <summary>The value is exact.</summary>
    public const string Exact = ScoreBounds.Exact;

    /// <summary>The value can only be too small.</summary>
    public const string LowerBound = ScoreBounds.LowerBound;

    /// <summary>Nothing was measured.</summary>
    public const string None = "none";

    /// <summary>The bounds, comma-separated, for messages.</summary>
    public const string Names = Exact + ", " + LowerBound + ", " + None;

    private static readonly ScanVocabulary Vocabulary = new("bound", Names);

    /// <summary>Every bound.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the bounds.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);
}

/// <summary>The reasons that a measured value has the verdict unknown: the comparison reasons of the score.</summary>
public static class MeasuredReasons
{
    /// <summary>The clock has no value.</summary>
    public const string NotMeasured = ScoreComparisonReasons.NotMeasured;

    /// <summary>The metric has no target.</summary>
    public const string NoTarget = ScoreComparisonReasons.NoTarget;

    /// <summary>The value is an estimate.</summary>
    public const string Estimate = ScoreComparisonReasons.Estimate;

    /// <summary>The value is a lower bound.</summary>
    public const string LowerBound = ScoreComparisonReasons.LowerBound;

    /// <summary>The instants of the clock are in the wrong order.</summary>
    public const string ClockOrder = ScoreComparisonReasons.ClockOrder;

    /// <summary>The target is not a valid duration.</summary>
    public const string InvalidTarget = ScoreComparisonReasons.InvalidTarget;

    /// <summary>Every reason.</summary>
    public static IReadOnlyList<string> All => ScoreComparisonReasons.All;

    /// <summary>Whether the value is exactly one of the reasons.</summary>
    public static bool Contains(string? value) => value is not null && ScoreComparisonReasons.All.Contains(value);
}

/// <summary>What the recoverability list says about a CELL or a workload.</summary>
public static class RecoverabilityStates
{
    /// <summary>The latest drill passed and both verdicts are met.</summary>
    public const string Proven = "proven";

    /// <summary>The latest drill failed or errored, or a verdict was missed.</summary>
    public const string Failing = "failing";

    /// <summary>Anything else: something is incomplete or unknown, and nothing failed.</summary>
    public const string Partial = "partial";

    /// <summary>No drill ever proved the item restorable; only a sample item has this state.</summary>
    public const string NeverProven = "never-proven";

    /// <summary>The states, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = Proven + ", " + Failing + ", " + Partial + ", " + NeverProven;

    private static readonly ScanVocabulary Vocabulary = new("state", Names);

    /// <summary>Every state.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the states.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>The state's canonical name.</summary>
    /// <param name="state">The state as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value is blank or isn't one of the states.</exception>
    public static string Normalize(string? state, string paramName = "state") => Vocabulary.Normalize(state, paramName);
}

/// <summary>What one row of the recoverability list stands for.</summary>
public static class RecoverabilityKinds
{
    /// <summary>A CELL, with the latest drill recorded for it.</summary>
    public const string Cell = "cell";

    /// <summary>A protected workload; only a sample has such a row.</summary>
    public const string Workload = "workload";

    /// <summary>The kinds, comma-separated, for messages.</summary>
    public const string Names = Cell + ", " + Workload;

    private static readonly ScanVocabulary Vocabulary = new("kind", Names);

    /// <summary>Every kind.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the kinds.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);
}

/// <summary>
/// The two canonical measurements of the protection posture: the counts of the
/// protected items and of the protected items that no drill ever proved restorable. Only the recoverability inventory writes them.
/// </summary>
public static class PostureMeasurementNames
{
    /// <summary>The number of protected items.</summary>
    public const string Protected = "posture.items.protected";

    /// <summary>The number of protected items that no drill ever restored (spelt in lower case: a measurement name has no capital letters).</summary>
    public const string NeverDrilled = "posture.items.neverdrilled";

    /// <summary>The stage of the module that carries the two measurements.</summary>
    public const string Stage = ScoreStages.Protect;

    /// <summary>The id of the module that carries the two measurements.</summary>
    public const string Module = "recoverability-inventory";

    /// <summary>The unit of both measurements.</summary>
    public const string Unit = "count";

    private static readonly ScanVocabulary Vocabulary = new("posture measurement", Protected + ", " + NeverDrilled);

    /// <summary>Both names.</summary>
    public static IReadOnlyList<string> All => Vocabulary.All;

    /// <summary>Whether the value is exactly one of the names.</summary>
    public static bool Contains(string? value) => Vocabulary.Contains(value);

    /// <summary>Whether a module entry is the one that carries the posture measurements: the recoverability inventory of stage protect.</summary>
    /// <param name="stage">The stage of the entry.</param>
    /// <param name="id">The id of the entry.</param>
    public static bool IsCarrier(string? stage, string? id) =>
        string.Equals(stage, Stage, StringComparison.Ordinal) && string.Equals(id, Module, StringComparison.Ordinal);
}

/// <summary>The caps of the nested collections of a single-object view, so no view grows with what a descriptor or a report holds.</summary>
public static class StageViewLimits
{
    /// <summary>The options of a module.</summary>
    public const int Options = 50;

    /// <summary>The prerequisites of a module.</summary>
    public const int Prerequisites = 25;

    /// <summary>The egress hosts of a module.</summary>
    public const int EgressHosts = 25;

    /// <summary>The identity roles of a module.</summary>
    public const int IdentityRoles = 10;

    /// <summary>The documentation links of a module.</summary>
    public const int DocumentationLinks = 10;

    /// <summary>The vaults of a protection posture.</summary>
    public const int Vaults = 25;

    /// <summary>The findings of a protection posture.</summary>
    public const int Findings = 25;

    /// <summary>The suggestions of a scenario or a profile.</summary>
    public const int Suggestions = 10;

    /// <summary>The warnings of a resolved profile.</summary>
    public const int Warnings = 25;
}

/// <summary>The texts that a page, a tool and a view say when they have no rows, typed once so each surface says the same thing.</summary>
public static class StageResultsMessages
{
    /// <summary>The source is not configured. It is the text that the DR Reports page shows.</summary>
    public const string Unconfigured = "Recorded drill results aren't configured. Set ScanResults:WorkspaceId to read them from a Log Analytics workspace.";

    /// <summary>Why a run has no evidence pointer.</summary>
    public const string EvidencePointer = "No evidence pointer is available: no evidence index is published yet. Verify a bundle offline with Test-EvidenceBundle.";

    /// <summary>The workspace holds no drill within the lookback window.</summary>
    public const string NoRecordedDrills = "No drill is recorded in the workspace for the lookback window.";

    /// <summary>Rows exist, and the filters leave none.</summary>
    public const string NoRowsMatch = "No row matches the filters. Remove a filter, or check the customer id and the state.";

    /// <summary>The recorded drills carry no posture measurement, so a workspace shows counts only where one exists.</summary>
    public const string NoPostureMeasurement =
        "The latest recorded drill of this CELL carries no posture measurement (the counts of protected items and of protected items never drilled); a posture feed is the follow-up.";

    /// <summary>The workspace holds no drill of the CELL.</summary>
    public const string NoDrillForCell = "No drill is recorded for this CELL in the lookback window.";

    /// <summary>The demo has no sample posture for the CELL.</summary>
    public const string NoSamplePosture = "The demo has no sample posture for this CELL.";
}

/// <summary>A workload's recorded RTO or RPO of a stage-aware drill, as the reader keeps it.</summary>
/// <param name="Workload">The workload, a token.</param>
/// <param name="ValueSeconds">The measured seconds, or <see langword="null"/>.</param>
/// <param name="TargetSeconds">The target in seconds, or <see langword="null"/>.</param>
/// <param name="Verdict">The verdict (<see cref="ScoreVerdicts"/>).</param>
public sealed record RecordedWorkloadMeasure(string Workload, int? ValueSeconds, int? TargetSeconds, string Verdict);

/// <summary>The measured RTO or RPO of a recorded drill: validated values only. The legacy actual columns are never read into it.</summary>
public sealed record RecordedMeasured
{
    /// <summary>What it measures (<see cref="MeasuredBases"/>).</summary>
    public required string Basis { get; init; }

    /// <summary>The measured seconds, 0 to 31,622,400, or <see langword="null"/> when nothing was measured.</summary>
    public int? ValueSeconds { get; init; }

    /// <summary>The target in seconds, or <see langword="null"/> when there is none.</summary>
    public int? TargetSeconds { get; init; }

    /// <summary>The verdict (<see cref="ScoreVerdicts"/>); unknown when the recorded one was missing or not one of the three.</summary>
    public required string Verdict { get; init; }

    /// <summary>Why the verdict is unknown (<see cref="MeasuredReasons"/>); <see langword="null"/> for any other verdict.</summary>
    public string? Reason { get; init; }

    /// <summary>Where the value came from (<see cref="MeasuredSources"/>).</summary>
    public required string Source { get; init; }

    /// <summary>How far the value is trusted (<see cref="MeasuredConfidences"/>).</summary>
    public required string Confidence { get; init; }

    /// <summary>Whether the value is exact or a bound (<see cref="MeasuredBounds"/>).</summary>
    public required string Bound { get; init; }

    /// <summary>The same measure for each workload, at most 50.</summary>
    public ImmutableArray<RecordedWorkloadMeasure> ByWorkload { get; init; } = [];
}

/// <summary>One module of a recorded drill, of any stage: validated tokens, bounded coverage and counts, and the two posture counts where they belong.</summary>
public sealed record RecordedStageModule
{
    /// <summary>The stage it ran in (<see cref="ScoreStages"/>).</summary>
    public required string Stage { get; init; }

    /// <summary>The module id, a token.</summary>
    public required string Id { get; init; }

    /// <summary>The version of the module, <c>major.minor</c> or <c>major.minor.patch</c>; <see langword="null"/> for a scan module read from the scan engine column, which carries none.</summary>
    public string? Version { get; init; }

    /// <summary>Its mode (<see cref="ScanModes"/>).</summary>
    public required string Mode { get; init; }

    /// <summary>Whether incomplete coverage of the module failed the stage.</summary>
    public bool Required { get; init; }

    /// <summary>How much of its scope it covered (<see cref="ScanCoverageStates"/>).</summary>
    public required string State { get; init; }

    /// <summary>A token that says why the coverage is not complete; <see langword="null"/> for a complete one or a reason that is not a token.</summary>
    public string? Reason { get; init; }

    /// <summary>The covered fraction, 0 to 1.</summary>
    public double Fraction { get; init; }

    /// <summary>What it found, by severity, each count 0 to 1,000,000.</summary>
    public ScanFindingCounts FindingCounts { get; init; } = new(0, 0, 0, 0, 0);

    /// <summary>The recorded <see cref="PostureMeasurementNames.Protected"/>, kept only on the recoverability inventory of stage protect; otherwise <see langword="null"/>.</summary>
    public int? PostureProtected { get; init; }

    /// <summary>The recorded <see cref="PostureMeasurementNames.NeverDrilled"/>, kept only on the recoverability inventory of stage protect; otherwise <see langword="null"/>.</summary>
    public int? PostureNeverDrilled { get; init; }
}

/// <summary>A recorded drill with the stage columns.</summary>
public sealed record RecordedStageDrill
{
    /// <summary>The drill as the scan results reader reads it, with its scan modules from the scan engine column.</summary>
    public required RecordedDrill Drill { get; init; }

    /// <summary>
    /// Every module of the drill, at most 128, ordered by stage and then by id. A scan module is listed once: from the scan engine column when
    /// the row has it, and from the scan entries of the stage column otherwise.
    /// </summary>
    public ImmutableArray<RecordedStageModule> Modules { get; init; } = [];

    /// <summary>The measured RTO, or <see langword="null"/> when the row has none or it was refused.</summary>
    public RecordedMeasured? Rto { get; init; }

    /// <summary>The measured RPO, or <see langword="null"/> when the row has none or it was refused.</summary>
    public RecordedMeasured? Rpo { get; init; }

    /// <summary>The version of the score definition that scored the drill, <c>major.minor</c>; <see langword="null"/> when the row has none or it is not one.</summary>
    public string? ScoreVersion { get; init; }
}

/// <summary>The measured RTO or RPO of a view: what was recorded, and nothing that was computed.</summary>
public sealed record MeasuredRecoveryView
{
    /// <summary>What it measures (<see cref="MeasuredBases"/>).</summary>
    public required string Basis { get; init; }

    /// <summary>The recorded seconds, or <see langword="null"/> when nothing was measured.</summary>
    public int? ValueSeconds { get; init; }

    /// <summary>The target in seconds: the one of the measured object, else the legacy target column of the row.</summary>
    public int? TargetSeconds { get; init; }

    /// <summary>The recorded verdict; a row with no measured object says unknown.</summary>
    public required string Verdict { get; init; }

    /// <summary>Why the verdict is unknown; <see langword="null"/> for any other verdict.</summary>
    public string? Reason { get; init; }

    /// <summary>Where the value came from (<see cref="MeasuredSources"/>).</summary>
    public required string Source { get; init; }

    /// <summary>How far the value is trusted (<see cref="MeasuredConfidences"/>).</summary>
    public required string Confidence { get; init; }

    /// <summary>Whether the value is exact or a bound (<see cref="MeasuredBounds"/>).</summary>
    public required string Bound { get; init; }

    /// <summary>The same measure for each workload.</summary>
    public IReadOnlyList<RecordedWorkloadMeasure> ByWorkload { get; init; } = [];
}

/// <summary>One row of the recoverability list: a CELL with its latest recorded drill, or a protected workload of the demo.</summary>
public sealed record RecoverabilityRow
{
    /// <summary>The CELL id for a row of kind cell, the item id for a row of kind workload.</summary>
    public required string Id { get; init; }

    /// <summary>What the row stands for (<see cref="RecoverabilityKinds"/>).</summary>
    public required string Kind { get; init; }

    /// <summary>The name shown to people: the CELL id, or the name of the workload.</summary>
    public required string Name { get; init; }

    /// <summary>The CELL the row belongs to.</summary>
    public string? CellId { get; init; }

    /// <summary>The customer the CELL belongs to.</summary>
    public string? CustomerId { get; init; }

    /// <summary>What the row says (<see cref="RecoverabilityStates"/>).</summary>
    public required string State { get; init; }

    /// <summary>When the CELL was last proven, among the drills that were read; <see langword="null"/> when none of them proved it.</summary>
    public DateTimeOffset? LastProvenAt { get; init; }

    /// <summary>The latest drill of the CELL.</summary>
    public string? LastDrillId { get; init; }

    /// <summary>The overall result of the latest drill, as recorded.</summary>
    public string? OverallResult { get; init; }

    /// <summary>The score of the latest drill, as recorded; <see langword="null"/> for a workload.</summary>
    public int? Score { get; init; }

    /// <summary>The version of the score definition, as recorded.</summary>
    public string? ScoreVersion { get; init; }

    /// <summary>The recorded RTO of the latest drill.</summary>
    public MeasuredRecoveryView? Rto { get; init; }

    /// <summary>The recorded RPO of the latest drill.</summary>
    public MeasuredRecoveryView? Rpo { get; init; }

    /// <summary>
    /// The number of protected items that no drill ever proved restorable: set only when the latest recorded drill of the CELL holds both
    /// posture measurements and the count is at most the number of protected items; otherwise <see langword="null"/>.
    /// </summary>
    public int? NeverProven { get; init; }

    /// <summary>Where the row comes from (<see cref="ScanResultsSources"/>).</summary>
    public required string DataSource { get; init; }
}

/// <summary>One module of a run, as the evidence of the run shows it.</summary>
/// <param name="Stage">The stage it ran in.</param>
/// <param name="Id">The module id.</param>
/// <param name="Version">The version of the module, or <see langword="null"/> for a scan module the scan engine column recorded.</param>
/// <param name="Mode">Its mode.</param>
/// <param name="Required">Whether incomplete coverage failed the stage.</param>
/// <param name="State">How much of its scope it covered.</param>
/// <param name="Reason">Why the coverage is not complete, a token, or <see langword="null"/>.</param>
/// <param name="Fraction">The covered fraction.</param>
/// <param name="FindingCounts">What it found, by severity.</param>
public sealed record StageModuleResultView(
    string Stage, string Id, string? Version, string Mode, bool Required, string State, string? Reason, double Fraction, ScanFindingCounts FindingCounts);

/// <summary>What one recorded run holds, with the pointer to its evidence bundle, which no source publishes yet.</summary>
public sealed record RunEvidence
{
    /// <summary>The drill's operation id.</summary>
    public required string OperationId { get; init; }

    /// <summary>The CELL it ran in.</summary>
    public required string CellId { get; init; }

    /// <summary>When the drill was recorded.</summary>
    public DateTimeOffset CompletedAt { get; init; }

    /// <summary>The overall result, as recorded.</summary>
    public required string OverallResult { get; init; }

    /// <summary>The score, as recorded.</summary>
    public int? Score { get; init; }

    /// <summary>The version of the score definition, as recorded.</summary>
    public string? ScoreVersion { get; init; }

    /// <summary>The recorded RTO.</summary>
    public MeasuredRecoveryView? Rto { get; init; }

    /// <summary>The recorded RPO.</summary>
    public MeasuredRecoveryView? Rpo { get; init; }

    /// <summary>Every module of the run, ordered by stage and then by id. The tools and the GraphQL type page it.</summary>
    public required IReadOnlyList<StageModuleResultView> Modules { get; init; }

    /// <summary>The pointer to the evidence bundle; always <see langword="null"/>, and <see cref="Message"/> says why.</summary>
    public string? EvidenceBundle { get; init; }

    /// <summary>Why there is no pointer (<see cref="StageResultsMessages.EvidencePointer"/>).</summary>
    public string? Message { get; init; }

    /// <summary>Where the run comes from (<see cref="ScanResultsSources"/>).</summary>
    public required string DataSource { get; init; }
}

/// <summary>The scope a protection posture was read for.</summary>
/// <param name="SubscriptionId">The subscription.</param>
/// <param name="SourceCellRg">The resource group of the source CELL, or <see langword="null"/>.</param>
/// <param name="VaultIds">The vaults the posture was limited to, or <see langword="null"/> when it covers every vault of the subscription.</param>
public sealed record PostureScope(string SubscriptionId, string? SourceCellRg, IReadOnlyList<string>? VaultIds);

/// <summary>The baseline a protection posture was judged against.</summary>
/// <param name="Id">The baseline id, a token.</param>
/// <param name="Version">The version of the baseline, <c>major.minor.patch</c>.</param>
public sealed record PostureBaselineView(string Id, string Version);

/// <summary>The counts of a protection posture; each is <see langword="null"/> when the source does not carry it.</summary>
/// <param name="Total">The protected and unprotected items, from the resource inventory.</param>
/// <param name="Protected">The protected items.</param>
/// <param name="NeverDrilled">The protected items that no drill ever restored.</param>
/// <param name="LastDrillAt">When the latest drill ran.</param>
public sealed record PostureItemsView(int? Total, int? Protected, int? NeverDrilled, DateTimeOffset? LastDrillAt);

/// <summary>One vault of a protection posture; a flag is <see langword="true"/>, <see langword="false"/>, or <see langword="null"/> when it could not be read.</summary>
public sealed record PostureVaultView
{
    /// <summary>The vault id.</summary>
    public required string Id { get; init; }

    /// <summary>The kind of vault.</summary>
    public required string Type { get; init; }

    /// <summary>The redundancy of the vault.</summary>
    public string? Redundancy { get; init; }

    /// <summary>Whether immutability is on.</summary>
    public bool? Immutability { get; init; }

    /// <summary>Whether a resource guard protects the vault.</summary>
    public bool? ResourceGuard { get; init; }

    /// <summary>Whether soft delete is on.</summary>
    public bool? SoftDelete { get; init; }

    /// <summary>Whether a customer-managed key encrypts the vault.</summary>
    public bool? Cmk { get; init; }

    /// <summary>Whether the vault is open to the public network.</summary>
    public bool? PublicAccess { get; init; }

    /// <summary>Whether a private endpoint is approved.</summary>
    public bool? PrivateEndpoint { get; init; }

    /// <summary>Whether restores into another region are enabled.</summary>
    public bool? CrossRegionRestore { get; init; }

    /// <summary>Whether restores into another subscription are enabled.</summary>
    public bool? CrossSubscriptionRestore { get; init; }
}

/// <summary>One finding of a protection posture.</summary>
/// <param name="Id">The finding id.</param>
/// <param name="Severity">The severity (<see cref="ScanFindingSeverities"/>).</param>
/// <param name="Category">The category.</param>
/// <param name="Title">What was found.</param>
public sealed record PostureFindingView(string Id, string Severity, string Category, string Title);

/// <summary>The gate of a protection posture: pass, warn or block, with the reasons for any decision but pass.</summary>
/// <param name="Decision">The decision.</param>
/// <param name="Reasons">Why; empty for a pass.</param>
public sealed record PostureGateView(string Decision, IReadOnlyList<string> Reasons);

/// <summary>
/// The protection posture of a CELL. A workspace source fills <see cref="Items"/> with the two recorded counts and nothing else: the
/// telemetry carries no vault, finding or name. The demo source fills every member.
/// </summary>
public sealed record ProtectionPostureView
{
    /// <summary>The CELL it is the posture of.</summary>
    public required string CellId { get; init; }

    /// <summary>The scope it was read for; <see langword="null"/> when the source does not carry it.</summary>
    public PostureScope? Scope { get; init; }

    /// <summary>When it was checked.</summary>
    public DateTimeOffset? CheckedAt { get; init; }

    /// <summary>The baseline it was judged against; <see langword="null"/> when the source does not carry it.</summary>
    public PostureBaselineView? Baseline { get; init; }

    /// <summary>The vaults, at most <see cref="StageViewLimits.Vaults"/>.</summary>
    public IReadOnlyList<PostureVaultView> Vaults { get; init; } = [];

    /// <summary>The vaults that the cap left out.</summary>
    public int VaultsOmitted { get; init; }

    /// <summary>The counts.</summary>
    public required PostureItemsView Items { get; init; }

    /// <summary>The findings, at most <see cref="StageViewLimits.Findings"/>.</summary>
    public IReadOnlyList<PostureFindingView> Findings { get; init; } = [];

    /// <summary>The findings that the cap left out.</summary>
    public int FindingsOmitted { get; init; }

    /// <summary>The gate decision; <see langword="null"/> when the source does not carry it.</summary>
    public PostureGateView? Gate { get; init; }
}

/// <summary>The answer to a question about the protection posture of a CELL: the posture, or the reason there is none.</summary>
/// <param name="Posture">The posture, or <see langword="null"/>.</param>
/// <param name="Message">What is missing when there is no posture; <see langword="null"/> otherwise.</param>
/// <param name="DataSource">Where the answer comes from (<see cref="ScanResultsSources"/>).</param>
public sealed record ProtectionPostureResult(ProtectionPostureView? Posture, string? Message, string DataSource);

/// <summary>A page of a list: the rows, whether the reader stopped before the end, what to say when there are none, and where they come from.</summary>
/// <typeparam name="T">The row type.</typeparam>
/// <param name="Items">The rows.</param>
/// <param name="HasMore">Whether the reader stopped at its row limit, so more drills may exist.</param>
/// <param name="Message">What to say when <paramref name="Items"/> is empty; <see langword="null"/> when there are rows.</param>
/// <param name="DataSource">Where the rows come from (<see cref="ScanResultsSources"/>).</param>
public sealed record StageResultsPage<T>(IReadOnlyList<T> Items, bool HasMore, string? Message, string DataSource);
