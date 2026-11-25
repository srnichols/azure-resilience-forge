using System.Collections.Frozen;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// ScoreV2, the evidence-derived score of a drill, in C#. <see cref="Compute"/> is a
/// pure function: it reads what the caller hands over (the stage results, the measured verdicts, the targets, the
/// recommended modules, the weights and the failed stage gates), reads no file, no clock and no random number, and returns
/// the four dimensions, the overall, the grade, the verdict and the reasons. It follows the PowerShell engine
/// (<c>Get-ScoreV2</c>, <c>src/scripts/dr-pipeline/lib/ScoreV2.psm1</c>) rule by rule, and the shared fixtures prove the two
/// agree (<c>ScoreV2ParityTests</c>).
/// </summary>
/// <remarks>
/// No stage supplies its own dimension score: a scores object in any item is ignored and listed. A recommended module that
/// did not run, a module that ran without full coverage and a target whose verdict is unknown never raise a score; a missed
/// target caps recoveryHealth at one half and fails the drill. Every collection is sorted with ordinal comparisons (stage
/// order, then module id; then workload, then metric) and every sum accumulates in that order in <see cref="double"/>, with
/// no LINQ sum, so that the doubles are the ones the PowerShell engine computes: the dimensions are rounded to 4 decimals
/// after the cap, and the overall is the sum of value times weight in the order data, infra, recovery, security, times 100,
/// rounded to one decimal, the midpoint to even. Invalid input is an <see cref="ArgumentException"/> whose message names the
/// member and the 1-based index of the item and never a value or an id.
/// </remarks>
public static class ScoreV2
{
    private static readonly FrozenDictionary<string, int> StageIndex =
        ScoreStages.All.Select((stage, position) => (stage, position)).ToFrozenDictionary(pair => pair.stage, pair => pair.position, StringComparer.Ordinal);

    /// <summary>Scores a drill: four dimensions from the coverage, the findings and the measured verdicts of every stage.</summary>
    /// <param name="input">The stage results, the targets and what goes with them.</param>
    /// <returns>The result, whose members are those of <c>score-v2-result.schema.json</c>; the verdict is never <see cref="ScoreOverallResults.Error"/>.</returns>
    /// <exception cref="ArgumentException">The input is null or invalid (an unknown stage, a negative weight, a repeated module id and so on).</exception>
    public static ScoreResult Compute(ScoreInput input)
    {
        ArgumentNullException.ThrowIfNull(input);
        var weights = ReadWeights(input.Weights);
        var stages = ReadStageResults(input.StageResults, weights);
        var recommended = ReadRecommended(input.Recommended, weights, stages.Seen);
        var targets = ReadTargets(input.Targets);
        var comparison = ReadComparison(input.Measurements);
        var gates = ReadGates(input.Gates);

        var reasons = new ReasonSet();
        foreach (var stage in stages.Ignored)
        {
            reasons.Other.Add(ScoreReasonCodes.Format(ScoreReasonCodes.IgnoredSelfReportedScores, stage));
        }

        var components = BuildComponents(stages, recommended, targets, comparison, reasons, out var anyMissed);
        var dimensions = ComputeDimensions(components, anyMissed, reasons);
        var overall = ComputeOverall(dimensions.Values);
        var grade = ScoreConstants.Grades.First(step => overall >= step.From).Name;
        var pass = overall >= ScoreConstants.PassThreshold;
        if (!pass)
        {
            reasons.Fail.Add(ScoreReasonCodes.BelowThreshold);
        }

        AddComponentReasons(components, reasons);
        AddGateReasons(stages, gates, reasons);

        var overallResult = reasons.Fail.Count > 0 ? ScoreOverallResults.Fail
            : reasons.Partial.Count > 0 ? ScoreOverallResults.Partial
            : ScoreOverallResults.Pass;

        return new ScoreResult(
            ScoreConstants.Version,
            overall,
            grade,
            pass,
            overallResult,
            dimensions.Values[ScoreDimensions.Data],
            dimensions.Values[ScoreDimensions.Infra],
            dimensions.Values[ScoreDimensions.Recovery],
            dimensions.Values[ScoreDimensions.Security],
            ScoreDimensions.All
                .Select(name => new ScoreDimensionResult(
                    name,
                    ScoreConstants.DimensionWeights[name],
                    dimensions.Values[name],
                    dimensions.Capped[name],
                    components[name].Select(item => new ScoreComponent(item.Kind, item.Id, item.Stage, item.Weight, item.Coverage, item.Score, item.Included)).ToList()))
                .ToList(),
            anyMissed ? [new ScoreCap(ScoreDimensions.Recovery, ScoreConstants.RecoveryCap, dimensions.Capped[ScoreDimensions.Recovery])] : [],
            ReasonList(reasons),
            stages.Corroboration
                .OrderBy(fact => fact.Id, StringComparer.Ordinal)
                .Select(fact => new ScoreCorroboration(fact.Id, fact.State, new ScoreFindingCounts(fact.Counts[0], fact.Counts[1], fact.Counts[2], fact.Counts[3], fact.Counts[4])))
                .ToList());
    }

    // ---- reading the input ------------------------------------------------------------------------------------

    private static ArgumentException Invalid(string message) => new(message);

    private static bool IsValidWeight(double value) => double.IsFinite(value) && value >= 0.0;

    private static bool IsModuleId([NotNullWhen(true)] string? id)
    {
        if (id is null || id.Length == 0 || id.Length > ScoreConstants.MaxModuleIdLength)
        {
            return false;
        }

        for (var position = 0; position < id.Length; position++)
        {
            var character = id[position];
            var alphanumeric = character is >= 'a' and <= 'z' or >= '0' and <= '9';
            if (!alphanumeric && !(position > 0 && character == '-'))
            {
                return false;
            }
        }

        return true;
    }

    private static bool IsLabel([NotNullWhen(true)] string? value) =>
        value is not null && value.Length > 0 && value.Length <= ScoreConstants.MaxLabelLength && !value.Contains('/');

    private static bool IsIn(IReadOnlyList<string> allowed, [NotNullWhen(true)] string? value) => IndexOf(allowed, value) >= 0;

    private static int IndexOf(IReadOnlyList<string> allowed, string? value)
    {
        for (var position = 0; value is not null && position < allowed.Count; position++)
        {
            if (string.Equals(allowed[position], value, StringComparison.Ordinal))
            {
                return position;
            }
        }

        return -1;
    }

    private static Dictionary<string, double> ReadWeights(IReadOnlyDictionary<string, double>? weights)
    {
        var map = new Dictionary<string, double>(StringComparer.Ordinal);
        if (weights is null)
        {
            return map;
        }

        foreach (var (key, value) in weights)
        {
            if (key is null || !IsValidWeight(value))
            {
                throw Invalid("Weights holds a key that is not text or a weight that is not a finite number of 0 or more.");
            }

            map[key] = value;
        }

        return map;
    }

    private static StageRead ReadStageResults(IReadOnlyList<ScoreStageResult>? results, Dictionary<string, double> weights)
    {
        if (results is null)
        {
            throw Invalid("StageResults is not a list.");
        }

        var read = new StageRead();
        var index = 0;
        foreach (var item in results)
        {
            index++;
            var where = $"StageResults item {index}";
            if (item is null)
            {
                throw Invalid($"{where} is not an object.");
            }

            var stage = item.Stage;
            if (!IsIn(ScoreStages.All, stage))
            {
                throw Invalid($"{where}: the member 'Stage' is not one of the eight stages.");
            }

            if (item.HasSelfReportedScores)
            {
                read.Ignored.Add(stage);
            }

            if (item.ModuleId is null && item.Coverage is null && item.Findings is null)
            {
                if (!item.HasSelfReportedScores)
                {
                    throw Invalid($"{where}: has neither module data nor a scores member.");
                }

                continue;
            }

            var id = item.ModuleId;
            var isScoreStage = stage == ScoreStages.Score;
            var isCorroboration = isScoreStage && IsIn(ScoreCorroborationModules.All, id);
            if (isScoreStage && !isCorroboration)
            {
                continue;
            }

            if (!IsModuleId(id))
            {
                throw Invalid($"{where}: the member 'ModuleId' is not a module id.");
            }

            if (!read.Seen.Add(id))
            {
                throw Invalid($"{where}: repeats the module id of an earlier item.");
            }

            var fact = ReadFact(item, stage, id, where, readGate: !isCorroboration);
            if (weights.TryGetValue(id, out var weight))
            {
                fact.Weight = weight;
            }

            (isCorroboration ? read.Corroboration : read.Module).Add(fact);
        }

        return read;
    }

    private static ModuleFact ReadFact(ScoreStageResult item, string stage, string id, string where, bool readGate)
    {
        var mode = ScoreModes.Advisory;
        var required = false;
        if (readGate)
        {
            mode = item.Mode;
            if (!IsIn(ScoreModes.All, mode))
            {
                throw Invalid($"{where}: the member 'Mode' is not gate or advisory.");
            }

            required = item.Required;
            if (required && mode == ScoreModes.Advisory)
            {
                throw Invalid($"{where}: the member 'Required' is true for a module in advisory mode.");
            }
        }

        var coverage = item.Coverage ?? throw Invalid($"{where}: the member 'Coverage' is not an object.");
        if (!IsIn(ScoreCoverageStates.All, coverage.State))
        {
            throw Invalid($"{where}: the member 'Coverage' has no state that public contract names.");
        }

        double factor;
        if (coverage.State == ScoreCoverageStates.Complete)
        {
            factor = 1.0;
        }
        else if (coverage.State == ScoreCoverageStates.Partial)
        {
            if (coverage.Fraction is not { } fraction)
            {
                throw Invalid($"{where}: a partial coverage has no numeric fraction.");
            }

            factor = Math.Min(1.0, Math.Max(0.0, fraction));
        }
        else
        {
            factor = 0.0;
        }

        if (double.IsNaN(factor))
        {
            throw Invalid($"{where}: the member 'Coverage' has no usable state or fraction.");
        }

        var score = 1.0;
        var blocking = false;
        var counts = new int[ScoreSeverities.All.Count];
        foreach (var finding in item.Findings ?? [])
        {
            if (finding is null)
            {
                continue;
            }

            var position = IndexOf(ScoreSeverities.All, finding.Severity);
            if (position < 0)
            {
                throw Invalid($"{where}: the member 'Findings' holds an item with no usable severity.");
            }

            counts[position]++;
            score = Math.Min(score, ScoreConstants.SeverityScore[finding.Severity]);
            if (finding.Severity is ScoreSeverities.Critical or ScoreSeverities.High)
            {
                blocking = true;
            }
        }

        return new ModuleFact(id, stage, mode, required, coverage.State, factor, score, blocking, counts);
    }

    private static List<RecommendedRow> ReadRecommended(IReadOnlyList<ScoreRecommendedModule>? rows, Dictionary<string, double> weights, HashSet<string> seen)
    {
        var list = new List<RecommendedRow>();
        if (rows is null)
        {
            return list;
        }

        var named = new HashSet<string>(StringComparer.Ordinal);
        var index = 0;
        foreach (var item in rows)
        {
            index++;
            var where = $"Recommended item {index}";
            if (item is null)
            {
                throw Invalid($"{where} is not an object.");
            }

            if (!IsIn(ScoreStages.All, item.Stage))
            {
                throw Invalid($"{where}: the member 'Stage' is not one of the eight stages.");
            }

            if (!IsModuleId(item.Module))
            {
                throw Invalid($"{where}: the member 'Module' is not a module id.");
            }

            if (seen.Contains(item.Module))
            {
                throw Invalid($"{where}: names a module that also has a result.");
            }

            if (!named.Add(item.Module))
            {
                throw Invalid($"{where}: repeats the module of an earlier item.");
            }

            var weight = weights.TryGetValue(item.Module, out var mapped) ? mapped : ScoreConstants.DefaultWeight;
            if (item.Weight is { } given)
            {
                if (!IsValidWeight(given))
                {
                    throw Invalid($"{where}: the member 'Weight' is not a finite number of 0 or more.");
                }

                weight = given;
            }

            list.Add(new RecommendedRow(item.Stage, item.Module, weight));
        }

        return list;
    }

    private static List<TargetPair> ReadTargets(IReadOnlyList<ScoreTarget>? targets)
    {
        if (targets is null)
        {
            throw Invalid("Targets is not a list.");
        }

        var pairs = new List<TargetPair>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var index = 0;
        foreach (var row in targets)
        {
            index++;
            var where = $"Targets item {index}";
            if (row is null)
            {
                throw Invalid($"{where} is not an object.");
            }

            var label = row.Workload;
            if (string.IsNullOrEmpty(label))
            {
                label = ScoreConstants.DrillWorkload;
            }
            else if (!IsLabel(label))
            {
                throw Invalid($"{where}: the member 'Workload' is not a label (text of at most 128 characters without a slash).");
            }

            foreach (var metric in ScoreMetrics.All)
            {
                if ((metric == ScoreMetrics.Rpo ? row.Rpo : row.Rto) is null)
                {
                    continue;
                }

                if (!seen.Add($"{label}/{metric}"))
                {
                    throw Invalid($"{where}: repeats a workload and metric pair of an earlier item.");
                }

                pairs.Add(new TargetPair(label, metric));
            }
        }

        pairs.Sort((left, right) =>
        {
            var order = string.CompareOrdinal(left.Workload, right.Workload);
            return order != 0 ? order : string.CompareOrdinal(left.Metric, right.Metric);
        });
        return pairs;
    }

    private static Dictionary<string, Verdict> ReadComparison(ScoreMeasurements? measurements)
    {
        var map = new Dictionary<string, Verdict>(StringComparer.Ordinal);
        if (measurements is null)
        {
            return map;
        }

        if (measurements.Comparison is null)
        {
            throw Invalid("Measurements : the member 'Comparison' is not a list.");
        }

        var index = 0;
        foreach (var row in measurements.Comparison)
        {
            index++;
            var where = $"Measurements comparison item {index}";
            if (row is null)
            {
                throw Invalid($"{where} is not an object.");
            }

            if (!IsLabel(row.Workload))
            {
                throw Invalid($"{where}: the member 'Workload' is not a label.");
            }

            if (!IsIn(ScoreMetrics.All, row.Metric))
            {
                throw Invalid($"{where}: the member 'Metric' is not rto or rpo.");
            }

            if (!IsIn(ScoreVerdicts.All, row.Verdict))
            {
                throw Invalid($"{where}: the member 'Verdict' is not met, missed or unknown.");
            }

            if (row.Verdict == ScoreVerdicts.Unknown && !IsIn(ScoreComparisonReasons.All, row.Reason))
            {
                throw Invalid($"{where}: the member 'Reason' of an unknown row is not one of the reasons of public contract.");
            }

            if (!map.TryAdd($"{row.Workload}/{row.Metric}", new Verdict(row.Verdict, row.Reason)))
            {
                throw Invalid($"{where}: repeats the workload and metric of an earlier item.");
            }
        }

        return map;
    }

    private static HashSet<string> ReadGates(IReadOnlyList<string>? gates)
    {
        var set = new HashSet<string>(StringComparer.Ordinal);
        if (gates is null)
        {
            return set;
        }

        var index = 0;
        foreach (var name in gates)
        {
            index++;
            if (!IsIn(ScoreStages.All, name))
            {
                throw Invalid($"Gates item {index} : is not one of the eight stage names.");
            }

            set.Add(name);
        }

        return set;
    }

    // ---- the computation --------------------------------------------------------------------------------------

    /// <summary>
    /// The components of every dimension: the modules that ran and the recommended modules that did not, by stage order and
    /// module id, then the target components by workload and metric. A component is in D (included) unless its module is
    /// not applicable or its weight is 0; the verdict of a target comes from its comparison row, and a missing row is unknown.
    /// </summary>
    private static Dictionary<string, List<Component>> BuildComponents(
        StageRead stages,
        List<RecommendedRow> recommended,
        List<TargetPair> targets,
        Dictionary<string, Verdict> comparison,
        ReasonSet reasons,
        out bool anyMissed)
    {
        var components = ScoreDimensions.All.ToDictionary(name => name, _ => new List<Component>(), StringComparer.Ordinal);
        foreach (var fact in stages.Module)
        {
            if (!ScoreConstants.StageDimension.TryGetValue(fact.Stage, out var dimension))
            {
                continue;
            }

            var included = fact.State != ScoreCoverageStates.NotApplicable && fact.Weight > 0.0;
            components[dimension].Add(new Component(ScoreComponentKinds.Module, fact.Id, fact.Stage, StageIndex[fact.Stage], fact.Weight, fact.Coverage, fact.Score, included, fact.State));
        }

        foreach (var row in recommended)
        {
            if (!ScoreConstants.StageDimension.TryGetValue(row.Stage, out var dimension))
            {
                continue;
            }

            components[dimension].Add(new Component(ScoreComponentKinds.Recommended, row.Module, row.Stage, StageIndex[row.Stage], row.Weight, 0.0, 0.0, row.Weight > 0.0, string.Empty));
        }

        foreach (var name in ScoreDimensions.All)
        {
            components[name].Sort((left, right) =>
            {
                var order = left.StageIndex.CompareTo(right.StageIndex);
                return order != 0 ? order : string.CompareOrdinal(left.Id, right.Id);
            });
        }

        anyMissed = false;
        foreach (var pair in targets)
        {
            var verdict = comparison.TryGetValue($"{pair.Workload}/{pair.Metric}", out var row) ? row : new Verdict(ScoreVerdicts.Unknown, ScoreComparisonReasons.NotMeasured);
            var (coverage, score) = verdict.Word switch
            {
                ScoreVerdicts.Met => (1.0, 1.0),
                ScoreVerdicts.Missed => (1.0, 0.0),
                _ => (0.0, 0.0),
            };
            components[ScoreDimensions.Recovery].Add(new Component(
                ScoreComponentKinds.Target, $"{pair.Workload}:{pair.Metric}", null, ScoreStages.All.Count, ScoreConstants.TargetWeight, coverage, score, true, string.Empty));
            if (verdict.Word == ScoreVerdicts.Missed)
            {
                anyMissed = true;
                reasons.Fail.Add(ScoreReasonCodes.Format(ScoreReasonCodes.TargetMissed, pair.Workload, pair.Metric));
            }
            else if (verdict.Word == ScoreVerdicts.Unknown)
            {
                reasons.Partial.Add(ScoreReasonCodes.Format(ScoreReasonCodes.TargetUnknown, pair.Workload, pair.Metric, verdict.Reason ?? ScoreComparisonReasons.NotMeasured));
            }
        }

        return components;
    }

    /// <summary>
    /// The value of each dimension: the sum of weight x coverage x score over D divided by the sum of the weights (an empty D
    /// is 0 and a reason), the cap of recoveryHealth when any verdict is missed, then the rounding to 4 decimals.
    /// </summary>
    private static DimensionValues ComputeDimensions(Dictionary<string, List<Component>> components, bool anyMissed, ReasonSet reasons)
    {
        var values = new Dictionary<string, double>(StringComparer.Ordinal);
        var capped = new Dictionary<string, bool>(StringComparer.Ordinal);
        foreach (var name in ScoreDimensions.All)
        {
            var numerator = 0.0;
            var denominator = 0.0;
            var count = 0;
            foreach (var item in components[name])
            {
                if (!item.Included)
                {
                    continue;
                }

                count++;
                denominator += item.Weight;
                numerator += item.Weight * item.Coverage * item.Score;
            }

            var uncapped = 0.0;
            if (count == 0)
            {
                reasons.Partial.Add(ScoreReasonCodes.Format(ScoreReasonCodes.EmptyDimension, name));
            }
            else if (double.IsInfinity(denominator) || double.IsInfinity(numerator))
            {
                throw Invalid("Weights are too large to add up.");
            }
            else
            {
                uncapped = numerator / denominator;
            }

            var capApplied = anyMissed && name == ScoreDimensions.Recovery && uncapped > ScoreConstants.RecoveryCap;
            var final = capApplied ? ScoreConstants.RecoveryCap : uncapped;
            values[name] = Math.Round(final, ScoreConstants.DimensionDecimals, ScoreConstants.Rounding);
            capped[name] = capApplied;
        }

        return new DimensionValues(values, capped);
    }

    private static double ComputeOverall(Dictionary<string, double> values)
    {
        var overall = 0.0;
        foreach (var name in ScoreDimensions.All)
        {
            overall += values[name] * ScoreConstants.DimensionWeights[name];
        }

        return Math.Round(overall * 100, ScoreConstants.OverallDecimals, ScoreConstants.Rounding);
    }

    private static void AddComponentReasons(Dictionary<string, List<Component>> components, ReasonSet reasons)
    {
        foreach (var name in ScoreDimensions.All)
        {
            foreach (var item in components[name])
            {
                if (!item.Included)
                {
                    continue;
                }

                if (item.Kind == ScoreComponentKinds.Recommended)
                {
                    reasons.Partial.Add(ScoreReasonCodes.Format(ScoreReasonCodes.RecommendedNotRun, item.Id));
                }
                else if (item.Kind == ScoreComponentKinds.Module && item.State != ScoreCoverageStates.Complete)
                {
                    reasons.Partial.Add(ScoreReasonCodes.Format(ScoreReasonCodes.Incomplete, item.Id));
                }
            }
        }
    }

    /// <summary>
    /// The gate rules of the pipeline over the results of every stage but score: a gate-mode module with a high or critical
    /// finding, and a gate-mode required module that is partial, skipped or unavailable. A not-applicable module and an
    /// advisory module never block, and the weight is irrelevant. A failed stage gate of the caller fails the drill too.
    /// </summary>
    private static void AddGateReasons(StageRead stages, HashSet<string> gates, ReasonSet reasons)
    {
        foreach (var fact in stages.Module)
        {
            if (fact.Mode != ScoreModes.Gate)
            {
                continue;
            }

            if (fact.Blocking)
            {
                reasons.Fail.Add(ScoreReasonCodes.Format(ScoreReasonCodes.GateFinding, fact.Id));
            }

            if (fact.Required && fact.State is ScoreCoverageStates.Partial or ScoreCoverageStates.Skipped or ScoreCoverageStates.Unavailable)
            {
                reasons.Fail.Add(ScoreReasonCodes.Format(ScoreReasonCodes.RequiredIncomplete, fact.Id));
            }
        }

        foreach (var stage in gates)
        {
            reasons.Fail.Add(ScoreReasonCodes.Format(ScoreReasonCodes.StageGateFailed, stage));
        }
    }

    /// <summary>The reasons: distinct, sorted ordinally over the whole code, the first 25 and, when more were produced, one entry that counts the rest.</summary>
    private static List<string> ReasonList(ReasonSet reasons)
    {
        var distinct = new HashSet<string>(StringComparer.Ordinal);
        foreach (var list in new[] { reasons.Fail, reasons.Partial, reasons.Other })
        {
            foreach (var code in list)
            {
                distinct.Add(code);
            }
        }

        var text = distinct.ToArray();
        Array.Sort(text, StringComparer.Ordinal);
        var output = new List<string>();
        for (var position = 0; position < text.Length && position < ScoreConstants.ReasonLimit; position++)
        {
            output.Add(text[position]);
        }

        if (text.Length > ScoreConstants.ReasonLimit)
        {
            output.Add(ScoreReasonCodes.Format(ScoreReasonCodes.Truncated, (text.Length - ScoreConstants.ReasonLimit).ToString(CultureInfo.InvariantCulture)));
        }

        return output;
    }

    // ---- working types ----------------------------------------------------------------------------------------

    private sealed record Verdict(string Word, string? Reason);

    private sealed record TargetPair(string Workload, string Metric);

    private sealed record RecommendedRow(string Stage, string Module, double Weight);

    private sealed record Component(string Kind, string Id, string? Stage, int StageIndex, double Weight, double Coverage, double Score, bool Included, string State);

    private sealed record DimensionValues(Dictionary<string, double> Values, Dictionary<string, bool> Capped);

    private sealed class ReasonSet
    {
        public List<string> Fail { get; } = [];

        public List<string> Partial { get; } = [];

        public List<string> Other { get; } = [];
    }

    private sealed class ModuleFact(string id, string stage, string mode, bool required, string state, double coverage, double score, bool blocking, int[] counts)
    {
        public string Id { get; } = id;

        public string Stage { get; } = stage;

        public string Mode { get; } = mode;

        public bool Required { get; } = required;

        public string State { get; } = state;

        public double Coverage { get; } = coverage;

        public double Score { get; } = score;

        public bool Blocking { get; } = blocking;

        public int[] Counts { get; } = counts;

        public double Weight { get; set; } = ScoreConstants.DefaultWeight;
    }

    private sealed class StageRead
    {
        public List<ModuleFact> Module { get; } = [];

        public List<ModuleFact> Corroboration { get; } = [];

        public HashSet<string> Ignored { get; } = new(StringComparer.Ordinal);

        public HashSet<string> Seen { get; } = new(StringComparer.Ordinal);
    }
}

/// <summary>
/// Maps a ScoreV2 result into the eight members of <see cref="DrConfidenceResult"/> (CL-4), which keep their names, their
/// types and their order: the overall is the confidence score, the measured RTO and RPO are in minutes, the application
/// counts are those of the functional modules that ran, and the reasons become sentences. The members cannot say unknown, so
/// a metric that was not measured is written as <see cref="ScoreConstants.UnknownMeasuredMinutes"/> with a finding that names
/// it; the verdict stays in the ScoreV2 result.
/// </summary>
public static class ScoreV2Mapper
{
    private const double SecondsPerMinute = 60.0;
    private const int MeasuredMinutesDecimals = 1;

    /// <summary>Builds the <see cref="DrConfidenceResult"/> of an operation from the input that was scored and its result.</summary>
    /// <param name="operationId">The operation that was scored.</param>
    /// <param name="assessedAt">When the drill was assessed.</param>
    /// <param name="input">The input that <paramref name="result"/> was computed from.</param>
    /// <param name="result">The ScoreV2 result.</param>
    public static DrConfidenceResult ToConfidenceResult(string operationId, DateTimeOffset assessedAt, ScoreInput input, ScoreResult result)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(operationId);
        ArgumentNullException.ThrowIfNull(input);
        ArgumentNullException.ThrowIfNull(result);

        var rto = MeasuredMinutes(input.Measurements?.DrillRto);
        var rpo = MeasuredMinutes(input.Measurements?.DrillRpo);
        var findings = new List<string>();
        if (rto is null)
        {
            findings.Add(NotMeasuredSentence(ScoreMetrics.Rto));
        }

        if (rpo is null)
        {
            findings.Add(NotMeasuredSentence(ScoreMetrics.Rpo));
        }

        foreach (var code in result.Reasons)
        {
            findings.Add(Sentence(code, input));
        }

        var tested = 0;
        var passed = 0;
        foreach (var item in input.StageResults)
        {
            if (item is null || item.Stage != ScoreStages.Functional || item.ModuleId is null || item.Coverage is null
                || item.Coverage.State is not (ScoreCoverageStates.Complete or ScoreCoverageStates.Partial))
            {
                continue;
            }

            tested++;
            if (!(item.Findings ?? []).Any(finding => finding is { Severity: ScoreSeverities.Critical or ScoreSeverities.High }))
            {
                passed++;
            }
        }

        if (passed < tested)
        {
            findings.Add(string.Create(CultureInfo.InvariantCulture, $"{tested - passed} application(s) failed validation"));
        }

        return new DrConfidenceResult(
            operationId,
            result.Overall,
            rto ?? ScoreConstants.UnknownMeasuredMinutes,
            rpo ?? ScoreConstants.UnknownMeasuredMinutes,
            tested,
            passed,
            assessedAt,
            findings);
    }

    private static double? MeasuredMinutes(ScoreComparisonRow? row) =>
        row?.ValueSeconds is { } seconds && double.IsFinite(seconds)
            ? Math.Round(seconds / SecondsPerMinute, MeasuredMinutesDecimals)
            : null;

    private static string NotMeasuredSentence(string metric) =>
        string.Create(CultureInfo.InvariantCulture, $"{Name(metric)} was not measured; its value is reported as {ScoreConstants.UnknownMeasuredMinutes:F0}.");

    private static string Name(string metric) => metric.ToUpperInvariant();

    private static string Minutes(double seconds) => (seconds / SecondsPerMinute).ToString("F0", CultureInfo.InvariantCulture);

    /// <summary>One sentence for a reason code; a code that no template knows becomes a fixed sentence and is never shown.</summary>
    private static string Sentence(string code, ScoreInput input)
    {
        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.TargetMissed, code, out var missed))
        {
            return MissedSentence(missed[0], missed[1], input);
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.TargetUnknown, code, out var unknown))
        {
            return $"The {Name(unknown[1])} target of workload {unknown[0]} could not be judged ({unknown[2]}).";
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.IgnoredSelfReportedScores, code, out var ignored))
        {
            return $"The scores that stage {ignored[0]} reported about itself were ignored.";
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.Incomplete, code, out var incomplete))
        {
            return $"Module {incomplete[0]} did not cover all of its scope.";
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.RecommendedNotRun, code, out var notRun))
        {
            return $"Recommended module {notRun[0]} did not run.";
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.RequiredIncomplete, code, out var required))
        {
            return $"Required module {required[0]} is not complete.";
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.GateFinding, code, out var gate))
        {
            return $"Module {gate[0]} reported a high or critical finding in gate mode.";
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.StageGateFailed, code, out var stage))
        {
            return $"The gate of stage {stage[0]} failed.";
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.EmptyDimension, code, out var empty))
        {
            return $"No module counts toward {empty[0]}, so it scores 0.";
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.BelowThreshold, code, out _))
        {
            return string.Create(CultureInfo.InvariantCulture, $"The overall score is below the pass threshold of {ScoreConstants.PassThreshold:F0}.");
        }

        if (ScoreReasonCodes.TryParse(ScoreReasonCodes.Truncated, code, out var truncated))
        {
            return $"{truncated[0]} more reasons were left out.";
        }

        return "The score has a reason that this version does not describe.";
    }

    /// <summary>A missed target keeps the wording of the interim formula, in whole minutes.</summary>
    private static string MissedSentence(string workload, string metric, ScoreInput input)
    {
        var row = input.Measurements?.Comparison.FirstOrDefault(candidate => candidate.Workload == workload && candidate.Metric == metric);
        var suffix = workload == ScoreConstants.DrillWorkload ? string.Empty : $" for workload {workload}";
        return row is { ValueSeconds: { } value, TargetSeconds: { } target }
            ? $"{Name(metric)} exceeded target ({Minutes(value)}m vs {Minutes(target)}m target){suffix}"
            : $"{Name(metric)} exceeded its target{suffix}";
    }
}
