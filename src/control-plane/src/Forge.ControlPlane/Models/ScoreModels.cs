using System.Collections.Frozen;
using System.Text;

namespace Forge.ControlPlane.Models;

// ScoreV2 in C#. This file is the one place that
// types the words and the numbers of the definition: tests/scoring/fixtures/score/definition.json holds the same values
// and ScoreV2Tests compares the two, and ScoreV2LiteralsTests fails when ScoreV2.cs, IScoreInputSource.cs or
// SimulatedScoreInputSource.cs types one of these words again. The records at the end are the typed input and the typed
// result of ScoreV2.Compute; they mirror the public contract stage results, the public contract comparison rows and the score-v2-result
// schema that the PowerShell engine reads and writes.

/// <summary>The eight pipeline stages, in the order that ScoreV2 sorts every collection in.</summary>
public static class ScoreStages
{
    /// <summary>Protection posture of the source (infraHealth).</summary>
    public const string Protect = "protect";

    /// <summary>The twin deployment (infraHealth).</summary>
    public const string Deploy = "deploy";

    /// <summary>The restore (dataHealth).</summary>
    public const string Restore = "restore";

    /// <summary>The integrity checks (dataHealth).</summary>
    public const string Integrity = "integrity";

    /// <summary>The scan engines (securityHealth).</summary>
    public const string Scan = "scan";

    /// <summary>The functional probes (recoveryHealth).</summary>
    public const string Functional = "functional";

    /// <summary>The score stage: outside every dimension; only the corroboration modules are read.</summary>
    public const string Score = "score";

    /// <summary>The respond stage: outside every dimension; only its gate rules are read.</summary>
    public const string Respond = "respond";

    /// <summary>The stages in the order that every collection is sorted in.</summary>
    public static IReadOnlyList<string> All { get; } = [Protect, Deploy, Restore, Integrity, Scan, Functional, Score, Respond];
}

/// <summary>The four dimensions of the score.</summary>
public static class ScoreDimensions
{
    /// <summary>Stages restore and integrity.</summary>
    public const string Data = "dataHealth";

    /// <summary>Stages protect and deploy.</summary>
    public const string Infra = "infraHealth";

    /// <summary>Stage functional plus the target components.</summary>
    public const string Recovery = "recoveryHealth";

    /// <summary>Stage scan.</summary>
    public const string Security = "securityHealth";

    /// <summary>The dimensions in the order that the overall adds them in: data, infra, recovery, security.</summary>
    public static IReadOnlyList<string> All { get; } = [Data, Infra, Recovery, Security];
}

/// <summary>The coverage states of a module result (public contract).</summary>
public static class ScoreCoverageStates
{
    /// <summary>The module covered its whole scope.</summary>
    public const string Complete = "complete";

    /// <summary>The module covered a fraction of its scope.</summary>
    public const string Partial = "partial";

    /// <summary>The module was switched off.</summary>
    public const string Skipped = "skipped";

    /// <summary>The module could not run.</summary>
    public const string Unavailable = "unavailable";

    /// <summary>The module does not apply to this drill.</summary>
    public const string NotApplicable = "not-applicable";

    /// <summary>Every state.</summary>
    public static IReadOnlyList<string> All { get; } = [Complete, Partial, Skipped, Unavailable, NotApplicable];
}

/// <summary>The verdict of a measured clock against its target (public contract).</summary>
public static class ScoreVerdicts
{
    /// <summary>Measured exactly, by a source that is trusted, and within the target.</summary>
    public const string Met = "met";

    /// <summary>Measured above the target.</summary>
    public const string Missed = "missed";

    /// <summary>Not measured, a lower bound, an estimate or no target: never counted as met.</summary>
    public const string Unknown = "unknown";

    /// <summary>Every verdict.</summary>
    public static IReadOnlyList<string> All { get; } = [Met, Missed, Unknown];
}

/// <summary>The verdict of a drill. <see cref="Error"/> is typed here once although ScoreV2 never returns it: the pipeline writes it when scoring throws.</summary>
public static class ScoreOverallResults
{
    /// <summary>Nothing stands against the drill.</summary>
    public const string Pass = "pass";

    /// <summary>Something is incomplete or unknown, and nothing failed.</summary>
    public const string Partial = "partial";

    /// <summary>A gate failed, a target was missed or the overall is below the pass threshold.</summary>
    public const string Fail = "fail";

    /// <summary>Scoring itself failed (written by the pipeline, never by ScoreV2).</summary>
    public const string Error = "error";

    /// <summary>Every verdict.</summary>
    public static IReadOnlyList<string> All { get; } = [Pass, Partial, Fail, Error];
}

/// <summary>The grade names; the grade follows the overall alone.</summary>
public static class ScoreGrades
{
    /// <summary>Overall of 85 or more.</summary>
    public const string Excellent = "Excellent";

    /// <summary>Overall of 70 or more.</summary>
    public const string Good = "Good";

    /// <summary>Overall of 50 or more.</summary>
    public const string Fair = "Fair";

    /// <summary>Anything lower.</summary>
    public const string Poor = "Poor";

    /// <summary>Every grade, best first.</summary>
    public static IReadOnlyList<string> All { get; } = [Excellent, Good, Fair, Poor];
}

/// <summary>The finding severities.</summary>
public static class ScoreSeverities
{
    /// <summary>Score 0; blocks a gate.</summary>
    public const string Critical = "critical";

    /// <summary>Score 0.25; blocks a gate.</summary>
    public const string High = "high";

    /// <summary>Score 0.6.</summary>
    public const string Medium = "medium";

    /// <summary>Score 0.85.</summary>
    public const string Low = "low";

    /// <summary>Score 1.</summary>
    public const string Info = "info";

    /// <summary>Every severity, worst first.</summary>
    public static IReadOnlyList<string> All { get; } = [Critical, High, Medium, Low, Info];
}

/// <summary>The scoring engines that <c>Forge:Scoring:Engine</c> picks between.</summary>
public static class ScoreEngines
{
    /// <summary>The portal's interim formula (RTO 30%, RPO 30%, application pass rate 40%). The default.</summary>
    public const string Interim = "interim";

    /// <summary>ScoreV2 over the simulated input.</summary>
    public const string V2 = "v2";

    /// <summary>The engines, comma-separated, for messages.</summary>
    public const string Names = Interim + ", " + V2;

    /// <summary>Every engine.</summary>
    public static IReadOnlyList<string> All { get; } = [Interim, V2];

    /// <summary>Whether <paramref name="engine"/> is one of the engines, compared ordinally.</summary>
    public static bool IsKnown(string? engine) => engine is not null && All.Contains(engine, StringComparer.Ordinal);
}

/// <summary>How a module's result takes part in a gate.</summary>
public static class ScoreModes
{
    /// <summary>A high or critical finding fails the stage gate.</summary>
    public const string Gate = "gate";

    /// <summary>Never blocks.</summary>
    public const string Advisory = "advisory";

    /// <summary>Every mode.</summary>
    public static IReadOnlyList<string> All { get; } = [Gate, Advisory];
}

/// <summary>The two measured objectives.</summary>
public static class ScoreMetrics
{
    /// <summary>Recovery point objective.</summary>
    public const string Rpo = "rpo";

    /// <summary>Recovery time objective.</summary>
    public const string Rto = "rto";

    /// <summary>The metrics in the order that target rows are sorted in within a workload.</summary>
    public static IReadOnlyList<string> All { get; } = [Rpo, Rto];
}

/// <summary>The kinds of component of a dimension.</summary>
public static class ScoreComponentKinds
{
    /// <summary>A module that ran.</summary>
    public const string Module = "module";

    /// <summary>A recommended module that did not run.</summary>
    public const string Recommended = "recommended";

    /// <summary>A target (workload and metric) with its verdict.</summary>
    public const string Target = "target";

    /// <summary>Every kind.</summary>
    public static IReadOnlyList<string> All { get; } = [Module, Recommended, Target];
}

/// <summary>The reasons that public contract gives for an unknown verdict.</summary>
public static class ScoreComparisonReasons
{
    /// <summary>The clock has no value.</summary>
    public const string NotMeasured = "not-measured";

    /// <summary>The metric has no target.</summary>
    public const string NoTarget = "no-target";

    /// <summary>The value is an estimate.</summary>
    public const string Estimate = "estimate";

    /// <summary>The value is a lower bound.</summary>
    public const string LowerBound = "lower-bound";

    /// <summary>The instants of the clock are in the wrong order.</summary>
    public const string ClockOrder = "clock-order";

    /// <summary>The target is not a valid duration.</summary>
    public const string InvalidTarget = "invalid-target";

    /// <summary>Every reason.</summary>
    public static IReadOnlyList<string> All { get; } = [NotMeasured, NoTarget, Estimate, LowerBound, ClockOrder, InvalidTarget];
}

/// <summary>Where a measured value came from (public contract).</summary>
public static class ScoreSources
{
    /// <summary>The platform's own metadata.</summary>
    public const string Platform = "platform";

    /// <summary>A measurement taken inside the guest.</summary>
    public const string InGuest = "in-guest";

    /// <summary>A Forge timer; the label of every simulated measurement.</summary>
    public const string ForgeTimer = "forge-timer";
}

/// <summary>How far a measured value is trusted (public contract).</summary>
public static class ScoreConfidences
{
    /// <summary>A platform value.</summary>
    public const string High = "high";

    /// <summary>A Forge timer or an in-guest value.</summary>
    public const string Medium = "medium";

    /// <summary>An estimate.</summary>
    public const string Low = "low";
}

/// <summary>Whether a measured value is exact or only a bound (public contract).</summary>
public static class ScoreBounds
{
    /// <summary>The value is exact.</summary>
    public const string Exact = "exact";

    /// <summary>The value can only be too small.</summary>
    public const string LowerBound = "lower-bound";
}

/// <summary>The modules whose stage score results are corroboration, matched by module id (the class is shared with the collectors).</summary>
public static class ScoreCorroborationModules
{
    /// <summary>The Well-Architected benchmark summary.</summary>
    public const string WaraBenchmark = "wara-benchmark";

    /// <summary>The Azure Advisor reliability signal.</summary>
    public const string AdvisorSignal = "advisor-signal";

    /// <summary>The Defender for Cloud secure score.</summary>
    public const string SecureScoreSignal = "secure-score-signal";

    /// <summary>The three modules.</summary>
    public static IReadOnlyList<string> All { get; } = [WaraBenchmark, AdvisorSignal, SecureScoreSignal];
}

/// <summary>
/// The reason codes of a result: ten templates (CL-3) and the counting entry that follows a full list. A template is
/// filled from the left (<see cref="Format"/>) and parsed from the right (<see cref="TryParse"/>), so a colon inside a
/// workload label is no ambiguity.
/// </summary>
public static class ScoreReasonCodes
{
    // Each template names its placeholders in angle brackets; the regular comments keep them out of the XML documentation.

    /// <summary>A self-reported scores object was ignored: the stage.</summary>
    public const string IgnoredSelfReportedScores = "ignored:self-reported-scores:<stage>";

    /// <summary>A module in D ran without full coverage: the module.</summary>
    public const string Incomplete = "incomplete:<module>";

    /// <summary>A recommended module did not run: the module.</summary>
    public const string RecommendedNotRun = "recommended-not-run:<module>";

    /// <summary>A required gate module is not complete: the module.</summary>
    public const string RequiredIncomplete = "required-incomplete:<module>";

    /// <summary>A gate-mode module has a high or critical finding: the module.</summary>
    public const string GateFinding = "gate-finding:<module>";

    /// <summary>The gate of a stage failed: the stage.</summary>
    public const string StageGateFailed = "stage-gate-failed:<stage>";

    /// <summary>A dimension has no module in D: the dimension.</summary>
    public const string EmptyDimension = "empty-dimension:<dimension>";

    /// <summary>A target was missed: the workload and the metric.</summary>
    public const string TargetMissed = "target-missed:<workload>:<metric>";

    /// <summary>A target is unknown: the workload, the metric and the reason.</summary>
    public const string TargetUnknown = "target-unknown:<workload>:<metric>:<reason>";

    /// <summary>The overall is below the pass threshold.</summary>
    public const string BelowThreshold = "below-threshold";

    /// <summary>The entry that counts the reasons left out of a full list: the count.</summary>
    public const string Truncated = "reasons-truncated:<count>";

    /// <summary>The ten templates of the definition.</summary>
    public static IReadOnlyList<string> All { get; } =
    [
        IgnoredSelfReportedScores, Incomplete, RecommendedNotRun, RequiredIncomplete, GateFinding,
        StageGateFailed, EmptyDimension, TargetMissed, TargetUnknown, BelowThreshold,
    ];

    /// <summary>Fills the placeholders of <paramref name="template"/> from the left; a value is never searched for placeholders.</summary>
    public static string Format(string template, params string[] values)
    {
        ArgumentNullException.ThrowIfNull(template);
        ArgumentNullException.ThrowIfNull(values);
        var builder = new StringBuilder();
        var position = 0;
        var next = 0;
        while (true)
        {
            var open = template.IndexOf('<', position);
            if (open < 0)
            {
                builder.Append(template, position, template.Length - position);
                break;
            }

            var close = template.IndexOf('>', open);
            builder.Append(template, position, open - position).Append(values[next]);
            next++;
            position = close + 1;
        }

        return builder.ToString();
    }

    /// <summary>
    /// Reads the values that fill <paramref name="template"/> out of <paramref name="code"/>, parsing from the right: the last
    /// placeholders take the last segments and the first one takes the rest, so only it may hold a colon.
    /// </summary>
    /// <returns><see langword="false"/> when <paramref name="code"/> is not an instance of the template.</returns>
    public static bool TryParse(string template, string code, out IReadOnlyList<string> values)
    {
        ArgumentNullException.ThrowIfNull(template);
        ArgumentNullException.ThrowIfNull(code);
        values = [];
        var open = template.IndexOf('<');
        if (open < 0)
        {
            return string.Equals(code, template, StringComparison.Ordinal);
        }

        var prefix = template[..open];
        if (!code.StartsWith(prefix, StringComparison.Ordinal))
        {
            return false;
        }

        var placeholders = template.Count(c => c == '<');
        var rest = code[prefix.Length..];
        if (placeholders == 1)
        {
            if (rest.Length == 0)
            {
                return false;
            }

            values = [rest];
            return true;
        }

        var parts = rest.Split(':');
        if (parts.Length < placeholders)
        {
            return false;
        }

        var head = string.Join(':', parts[..^(placeholders - 1)]);
        if (head.Length == 0)
        {
            return false;
        }

        values = [head, .. parts[^(placeholders - 1)..]];
        return true;
    }
}

/// <summary>One step of the grade table: the best grade whose <see cref="From"/> the overall reaches.</summary>
public sealed record ScoreGradeStep(string Name, double From);

/// <summary>The numbers and the tables of the definition (definition.json, version 2.0).</summary>
public static class ScoreConstants
{
    /// <summary>The definition version carried by every result.</summary>
    public const string Version = "2.0";

    /// <summary>The label of a drill-level target: an absent, null or empty workload is this one.</summary>
    public const string DrillWorkload = "drill";

    /// <summary>
    /// The value that <c>RtoAchievedMinutes</c> and <c>RpoAchievedMinutes</c> take when the metric was not measured: the
    /// eight members of <c>DrConfidenceResult</c> cannot say unknown, so the mapper writes this value and a finding that names
    /// the metric, and the verdict stays in the ScoreV2 result.
    /// </summary>
    public const double UnknownMeasuredMinutes = -1.0;

    /// <summary>An overall at or above this is a pass (the legacy meaning of <c>pass</c>).</summary>
    public const double PassThreshold = 70.0;

    /// <summary>A missed target caps recoveryHealth at this value.</summary>
    public const double RecoveryCap = 0.5;

    /// <summary>A dimension value is rounded to this many decimals.</summary>
    public const int DimensionDecimals = 4;

    /// <summary>The overall is rounded to this many decimals.</summary>
    public const int OverallDecimals = 1;

    /// <summary>Both roundings send a midpoint to the even neighbour.</summary>
    public const MidpointRounding Rounding = MidpointRounding.ToEven;

    /// <summary>A result lists at most this many reasons before the counting entry.</summary>
    public const int ReasonLimit = 25;

    /// <summary>The weight of a target component.</summary>
    public const double TargetWeight = 1.0;

    /// <summary>The weight of a module that the caller gives none.</summary>
    public const double DefaultWeight = 1.0;

    /// <summary>A workload label has at most this many characters.</summary>
    public const int MaxLabelLength = 128;

    /// <summary>A module id has at most this many characters (the public contract token grammar).</summary>
    public const int MaxModuleIdLength = 64;

    /// <summary>The weights of the dimensions in the overall.</summary>
    public static IReadOnlyDictionary<string, double> DimensionWeights { get; } = new Dictionary<string, double>(StringComparer.Ordinal)
    {
        [ScoreDimensions.Data] = 0.30,
        [ScoreDimensions.Infra] = 0.20,
        [ScoreDimensions.Recovery] = 0.30,
        [ScoreDimensions.Security] = 0.20,
    }.ToFrozenDictionary(StringComparer.Ordinal);

    /// <summary>The dimension that a stage feeds; the stages that are not keys (score, respond) are outside every dimension.</summary>
    public static IReadOnlyDictionary<string, string> StageDimension { get; } = new Dictionary<string, string>(StringComparer.Ordinal)
    {
        [ScoreStages.Restore] = ScoreDimensions.Data,
        [ScoreStages.Integrity] = ScoreDimensions.Data,
        [ScoreStages.Protect] = ScoreDimensions.Infra,
        [ScoreStages.Deploy] = ScoreDimensions.Infra,
        [ScoreStages.Functional] = ScoreDimensions.Recovery,
        [ScoreStages.Scan] = ScoreDimensions.Security,
    }.ToFrozenDictionary(StringComparer.Ordinal);

    /// <summary>The stages that feed no dimension.</summary>
    public static IReadOnlyList<string> OutsideEveryDimension { get; } = [ScoreStages.Score, ScoreStages.Respond];

    /// <summary>The score of a finding by severity; a module scores the minimum over its findings and 1 with none.</summary>
    public static IReadOnlyDictionary<string, double> SeverityScore { get; } = new Dictionary<string, double>(StringComparer.Ordinal)
    {
        [ScoreSeverities.Critical] = 0.0,
        [ScoreSeverities.High] = 0.25,
        [ScoreSeverities.Medium] = 0.6,
        [ScoreSeverities.Low] = 0.85,
        [ScoreSeverities.Info] = 1.0,
    }.ToFrozenDictionary(StringComparer.Ordinal);

    /// <summary>The grades from the best down.</summary>
    public static IReadOnlyList<ScoreGradeStep> Grades { get; } =
    [
        new(ScoreGrades.Excellent, 85.0),
        new(ScoreGrades.Good, 70.0),
        new(ScoreGrades.Fair, 50.0),
        new(ScoreGrades.Poor, 0.0),
    ];

    /// <summary>The corroboration modules of the definition.</summary>
    public static IReadOnlyList<string> CorroborationModules => ScoreCorroborationModules.All;
}

/// <summary>A finding of a module result: only its severity is read.</summary>
public sealed record ScoreFinding(string Severity);

/// <summary>The coverage of a module result: a state and, for a partial one, the fraction that it covered.</summary>
public sealed record ScoreCoverage(string State, double? Fraction = null);

/// <summary>
/// One item of the stage results (a public contract result, a public contract result read as stage scan, or a legacy item). A legacy item has
/// no module id, no coverage and no findings, and only <see cref="HasSelfReportedScores"/>; the scores themselves are never read.
/// </summary>
public sealed record ScoreStageResult
{
    /// <summary>One of <see cref="ScoreStages.All"/>.</summary>
    public required string Stage { get; init; }

    /// <summary>The module id (<c>module.id</c>, or <c>engine.id</c> of a public contract result).</summary>
    public string? ModuleId { get; init; }

    /// <summary>One of <see cref="ScoreModes.All"/>; not read for a corroboration result.</summary>
    public string Mode { get; init; } = ScoreModes.Advisory;

    /// <summary>Whether the profile requires the module; only meaningful in gate mode, and not read for a corroboration result.</summary>
    public bool Required { get; init; }

    /// <summary>The coverage of the result.</summary>
    public ScoreCoverage? Coverage { get; init; }

    /// <summary>The findings; null is no finding.</summary>
    public IReadOnlyList<ScoreFinding>? Findings { get; init; }

    /// <summary>Whether the item carries a scores object of its own, which is ignored and listed.</summary>
    public bool HasSelfReportedScores { get; init; }
}

/// <summary>A recommended module that did not run; <see cref="Weight"/> beats the weight map when it is given.</summary>
public sealed record ScoreRecommendedModule(string Stage, string Module, double? Weight = null);

/// <summary>A target row: only whether <see cref="Rto"/> and <see cref="Rpo"/> are null is read; an absent, null or empty workload is the drill.</summary>
public sealed record ScoreTarget(string? Workload, string? Rto, string? Rpo);

/// <summary>A row of the public contract comparison: the verdict of one metric of one workload and the numbers behind it.</summary>
public sealed record ScoreComparisonRow(
    string Workload,
    string Metric,
    string Verdict,
    string? Reason = null,
    double? ValueSeconds = null,
    double? TargetSeconds = null,
    string? Source = null,
    string? Confidence = null,
    string? Bound = null);

/// <summary>The part of the public contract object that ScoreV2 and its mapper read: the comparison rows and the drill-level worst cases.</summary>
public sealed record ScoreMeasurements(
    IReadOnlyList<ScoreComparisonRow> Comparison,
    ScoreComparisonRow? DrillRto = null,
    ScoreComparisonRow? DrillRpo = null);

/// <summary>
/// The input of <see cref="Forge.ControlPlane.Services.ScoreV2.Compute"/>. <c>StageResults</c> and <c>Targets</c> are
/// required; a null <c>Measurements</c> makes every target unknown, and a null <c>Recommended</c>, <c>Weights</c> or
/// <c>Gates</c> is empty.
/// </summary>
public sealed record ScoreInput(
    IReadOnlyList<ScoreStageResult> StageResults,
    IReadOnlyList<ScoreTarget> Targets,
    ScoreMeasurements? Measurements = null,
    IReadOnlyList<ScoreRecommendedModule>? Recommended = null,
    IReadOnlyDictionary<string, double>? Weights = null,
    IReadOnlyList<string>? Gates = null);

/// <summary>One component of a dimension: a module that ran, a recommended module that did not, or a target.</summary>
public sealed record ScoreComponent(string Kind, string Id, string? Stage, double Weight, double Coverage, double Score, bool Included);

/// <summary>One dimension of the result: its value after the cap and the rounding, and its components.</summary>
public sealed record ScoreDimensionResult(string Name, double Weight, double Value, bool Capped, IReadOnlyList<ScoreComponent> Components);

/// <summary>The cap of recoveryHealth: present whenever a verdict is missed, and applied when the uncapped value was above it.</summary>
public sealed record ScoreCap(string Dimension, double Cap, bool Applied);

/// <summary>The counts of the findings of a corroboration result by severity.</summary>
public sealed record ScoreFindingCounts(int Critical, int High, int Medium, int Low, int Info);

/// <summary>A corroboration result: listed and never counted.</summary>
public sealed record ScoreCorroboration(string Module, string Coverage, ScoreFindingCounts FindingCounts);

/// <summary>The result of ScoreV2: the members of <c>score-v2-result.schema.json</c>.</summary>
public sealed record ScoreResult(
    string ScoreVersion,
    double Overall,
    string Grade,
    bool Pass,
    string OverallResult,
    double DataHealth,
    double InfraHealth,
    double RecoveryHealth,
    double SecurityHealth,
    IReadOnlyList<ScoreDimensionResult> Dimensions,
    IReadOnlyList<ScoreCap> Caps,
    IReadOnlyList<string> Reasons,
    IReadOnlyList<ScoreCorroboration> Corroboration);
