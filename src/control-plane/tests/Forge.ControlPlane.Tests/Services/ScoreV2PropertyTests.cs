using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The properties of ScoreV2 (CL-3, P1 to P6) over 200 generated inputs, drawn from <c>new Random(20261020)</c> (the seed
/// of the PowerShell properties) by a generator written for this file and independent of the PowerShell one. Each
/// property first proves that its antecedent occurred often enough (a property over inputs that never trigger it proves
/// nothing), then checks every input. The checks use their own plain arithmetic, not the engine's helpers.
/// </summary>
public sealed class ScoreV2PropertyTests
{
    private const int Seed = 20261020;
    private const int InputCount = 200;

    private static readonly string[] DimensionedStages =
        [ScoreStages.Protect, ScoreStages.Deploy, ScoreStages.Restore, ScoreStages.Integrity, ScoreStages.Scan, ScoreStages.Functional];

    private static readonly string[] Workloads = ["drill", "web", "api"];

    private static readonly double[] Fractions = [0.25, 0.5, 0.75];

    private static readonly IReadOnlyList<ScoreInput> Inputs = Generate();

    // P1: removing or uncovering a recommended module never raises a dimension or the overall.

    [Fact]
    public void P1_MovingARanModuleToRecommended_NeverRaisesADimensionOrTheOverall()
    {
        var checkedCount = 0;
        foreach (var input in Inputs)
        {
            var module = input.StageResults.FirstOrDefault(r => IsCounted(input, r));
            if (module is null)
            {
                continue;
            }

            var before = ScoreV2.Compute(input);
            var moved = input with
            {
                StageResults = input.StageResults.Where(r => !ReferenceEquals(r, module)).ToList(),
                Recommended = (input.Recommended ?? []).Append(new ScoreRecommendedModule(module.Stage, module.ModuleId!, EffectiveWeight(input, module.ModuleId!))).ToList(),
            };

            AssertNotHigher(before, ScoreV2.Compute(moved));
            checkedCount++;
        }

        Assert.True(checkedCount >= 100, $"Only {checkedCount} inputs had a module that counts.");
    }

    [Fact]
    public void P1_LoweringTheCoverageOfAModule_NeverRaisesADimensionOrTheOverall()
    {
        var checkedCount = 0;
        foreach (var input in Inputs)
        {
            var module = input.StageResults.FirstOrDefault(r => IsCounted(input, r) && r.Coverage!.State is ScoreCoverageStates.Complete or ScoreCoverageStates.Partial);
            if (module is null)
            {
                continue;
            }

            var before = ScoreV2.Compute(input);
            var current = module.Coverage!.State == ScoreCoverageStates.Complete ? 1.0 : module.Coverage.Fraction!.Value;
            var lowered = module with { Coverage = new ScoreCoverage(ScoreCoverageStates.Partial, current / 2) };
            var changed = input with { StageResults = input.StageResults.Select(r => ReferenceEquals(r, module) ? lowered : r).ToList() };

            AssertNotHigher(before, ScoreV2.Compute(changed));
            checkedCount++;
        }

        Assert.True(checkedCount >= 100, $"Only {checkedCount} inputs had a module with coverage to lower.");
    }

    // P2: pass implies that every module in D is complete, every required module is complete, no gate-mode module has a high or
    // critical finding and every targeted verdict is met.

    [Fact]
    public void P2_APassHasNothingAgainstIt()
    {
        var passes = 0;
        foreach (var input in Inputs)
        {
            var result = ScoreV2.Compute(input);
            if (result.OverallResult != ScoreOverallResults.Pass)
            {
                continue;
            }

            passes++;
            Assert.True(result.Overall >= ScoreConstants.PassThreshold, "A pass below the threshold.");
            Assert.DoesNotContain(result.Reasons, r => r.StartsWith("empty-dimension:", StringComparison.Ordinal));
            Assert.True((input.Gates ?? []).Count == 0, "A pass with a failed stage gate.");
            Assert.True(!(input.Recommended ?? []).Any(r => ScoreStages.All.Contains(r.Stage) && ScoreConstants.StageDimension.ContainsKey(r.Stage) && RowWeight(input, r) > 0), "A pass with a recommended module that did not run.");
            foreach (var module in input.StageResults.Where(r => r.Stage != ScoreStages.Score && r.ModuleId is not null && r.Coverage is not null))
            {
                var applicable = module.Coverage!.State != ScoreCoverageStates.NotApplicable;
                if (applicable && ScoreConstants.StageDimension.ContainsKey(module.Stage) && EffectiveWeight(input, module.ModuleId!) > 0)
                {
                    Assert.Equal(ScoreCoverageStates.Complete, module.Coverage.State);
                }

                if (applicable && module.Mode == ScoreModes.Gate && module.Required)
                {
                    Assert.Equal(ScoreCoverageStates.Complete, module.Coverage.State);
                }

                if (module.Mode == ScoreModes.Gate)
                {
                    Assert.DoesNotContain(module.Findings ?? [], f => f.Severity is ScoreSeverities.High or ScoreSeverities.Critical);
                }
            }

            foreach (var pair in TargetedPairs(input))
            {
                Assert.Equal(ScoreVerdicts.Met, VerdictOf(input, pair.Workload, pair.Metric));
            }
        }

        Assert.True(passes >= 10, $"Only {passes} of {InputCount} inputs passed.");
    }

    // P3: adding a module with score 1 and coverage 1 never lowers its dimension.

    [Fact]
    public void P3_AddingAPerfectModule_NeverLowersItsDimension()
    {
        var random = new Random(Seed + 3);
        var checkedCount = 0;
        foreach (var input in Inputs)
        {
            var stage = DimensionedStages[random.Next(DimensionedStages.Length)];
            var before = ScoreV2.Compute(input);
            var added = input with { StageResults = input.StageResults.Append(Module(stage, "p3-added", ScoreCoverageStates.Complete, null, [])).ToList() };

            var after = ScoreV2.Compute(added);

            var dimension = ScoreConstants.StageDimension[stage];
            Assert.True(Value(after, dimension) >= Value(before, dimension), $"{dimension} fell from {Value(before, dimension)} to {Value(after, dimension)}.");
            checkedCount++;
        }

        Assert.Equal(InputCount, checkedCount);
    }

    // P4: identical inputs give identical outputs, in any input order.

    [Fact]
    public void P4_TheOrderOfTheInputChangesNothing()
    {
        var random = new Random(Seed + 4);
        foreach (var input in Inputs)
        {
            var shuffled = new ScoreInput(
                Shuffle(random, input.StageResults),
                Shuffle(random, input.Targets),
                input.Measurements is null ? null : input.Measurements with { Comparison = Shuffle(random, input.Measurements.Comparison) },
                input.Recommended is null ? null : Shuffle(random, input.Recommended),
                input.Weights is null ? null : Shuffle(random, input.Weights.ToList()).ToDictionary(p => p.Key, p => p.Value, StringComparer.Ordinal),
                input.Gates is null ? null : Shuffle(random, input.Gates));

            Assert.Equal(Json(ScoreV2.Compute(input)), Json(ScoreV2.Compute(shuffled)));
            Assert.Equal(Json(ScoreV2.Compute(input)), Json(ScoreV2.Compute(input)));
        }
    }

    // P5: corroboration never changes a number.

    [Fact]
    public void P5_CorroborationResults_ChangeNothingButTheirOwnList()
    {
        var random = new Random(Seed + 5);
        foreach (var input in Inputs)
        {
            var added = new List<ScoreStageResult>();
            foreach (var module in ScoreConstants.CorroborationModules)
            {
                if (random.Next(0, 3) > 0)
                {
                    added.Add(DrawModule(random, ScoreStages.Score, module) with { Mode = random.Next(2) == 0 ? ScoreModes.Gate : ScoreModes.Advisory, Required = false });
                }
            }

            added.Add(DrawModule(random, ScoreStages.Score, "rto-collector"));
            var before = ScoreV2.Compute(input);

            var after = ScoreV2.Compute(input with { StageResults = input.StageResults.Concat(added).ToList() });

            Assert.Equal(Json(before), Json(after with { Corroboration = [] }));
            Assert.Equal(added.Count(m => m.ModuleId != "rto-collector"), after.Corroboration.Count);
            Assert.DoesNotContain(after.Corroboration, c => c.Module == "rto-collector");
        }
    }

    [Fact]
    public void P5_AGateModeCorroborationResultWithAHighFinding_ChangesNoVerdict()
    {
        foreach (var input in Inputs.Take(60))
        {
            var before = ScoreV2.Compute(input);
            var added = Module(ScoreStages.Score, ScoreCorroborationModules.WaraBenchmark, ScoreCoverageStates.Unavailable, null, [ScoreSeverities.Critical]) with { Mode = ScoreModes.Gate, Required = true };

            var after = ScoreV2.Compute(input with { StageResults = input.StageResults.Append(added).ToList() });

            Assert.Equal(before.OverallResult, after.OverallResult);
            Assert.Equal(before.Reasons, after.Reasons);
        }
    }

    // P6: missed is never pass and always caps recoveryHealth; unknown is never pass.

    [Fact]
    public void P6_AMissedVerdict_IsNeverAPass_AndAlwaysCapsRecoveryHealth()
    {
        var missed = 0;
        foreach (var input in Inputs)
        {
            if (!TargetedPairs(input).Any(pair => VerdictOf(input, pair.Workload, pair.Metric) == ScoreVerdicts.Missed))
            {
                continue;
            }

            missed++;
            var result = ScoreV2.Compute(input);
            Assert.Equal(ScoreOverallResults.Fail, result.OverallResult);
            Assert.True(result.RecoveryHealth <= ScoreConstants.RecoveryCap, $"recoveryHealth is {result.RecoveryHealth} with a missed verdict.");
            var cap = Assert.Single(result.Caps);
            Assert.Equal(ScoreDimensions.Recovery, cap.Dimension);
            Assert.Equal(ScoreConstants.RecoveryCap, cap.Cap);
            Assert.Contains(result.Reasons, r => r.StartsWith("target-missed:", StringComparison.Ordinal));
        }

        Assert.True(missed >= 30, $"Only {missed} inputs had a missed verdict.");
    }

    [Fact]
    public void P6_AnUnknownVerdict_IsNeverAPass()
    {
        var unknown = 0;
        foreach (var input in Inputs)
        {
            if (!TargetedPairs(input).Any(pair => VerdictOf(input, pair.Workload, pair.Metric) == ScoreVerdicts.Unknown))
            {
                continue;
            }

            unknown++;
            Assert.NotEqual(ScoreOverallResults.Pass, ScoreV2.Compute(input).OverallResult);
        }

        Assert.True(unknown >= 30, $"Only {unknown} inputs had an unknown verdict.");
    }

    [Fact]
    public void P6_WithNoMissedVerdict_TheCapNeverShowsUp()
    {
        var clean = 0;
        foreach (var input in Inputs)
        {
            if (TargetedPairs(input).Any(pair => VerdictOf(input, pair.Workload, pair.Metric) == ScoreVerdicts.Missed))
            {
                continue;
            }

            clean++;
            var result = ScoreV2.Compute(input);
            Assert.Empty(result.Caps);
            Assert.DoesNotContain(result.Dimensions, d => d.Capped);
        }

        Assert.True(clean >= 30, $"Only {clean} inputs had no missed verdict.");
    }

    // The overall is the formula applied to the four dimension values of the result.

    [Fact]
    public void TheOverall_IsTheFormulaOverTheFourDimensionValues_AndTheGradeAndPassFollowIt()
    {
        foreach (var input in Inputs)
        {
            var result = ScoreV2.Compute(input);

            var sum = 0.0;
            sum += result.DataHealth * 0.30;
            sum += result.InfraHealth * 0.20;
            sum += result.RecoveryHealth * 0.30;
            sum += result.SecurityHealth * 0.20;
            Assert.Equal(Math.Round(sum * 100, 1, MidpointRounding.ToEven), result.Overall);
            Assert.Equal(result.Overall >= 70.0, result.Pass);
            Assert.Equal(result.Overall >= 85.0 ? "Excellent" : result.Overall >= 70.0 ? "Good" : result.Overall >= 50.0 ? "Fair" : "Poor", result.Grade);
            Assert.InRange(result.Overall, 0.0, 100.0);
            Assert.All(new[] { result.DataHealth, result.InfraHealth, result.RecoveryHealth, result.SecurityHealth }, v => Assert.InRange(v, 0.0, 1.0));
        }
    }

    [Fact]
    public void TheReasons_AreDistinct_SortedAndAtMostTwentySixEntries()
    {
        foreach (var input in Inputs)
        {
            var reasons = ScoreV2.Compute(input).Reasons;

            Assert.True(reasons.Count <= 26);
            var head = reasons.Where(r => !r.StartsWith("reasons-truncated:", StringComparison.Ordinal)).ToList();
            Assert.Equal(head.Distinct(StringComparer.Ordinal).Count(), head.Count);
            Assert.Equal(head.Order(StringComparer.Ordinal), head);
        }
    }

    // Scan only: securityHealth is the plain weighted mean over the scan modules in D.

    [Fact]
    public void ForScanOnlyInput_SecurityHealthIsTheWeightedMeanOverTheModulesInD()
    {
        var random = new Random(Seed + 7);
        var compared = 0;
        for (var n = 0; n < InputCount; n++)
        {
            var modules = new List<ScoreStageResult>();
            var weights = new Dictionary<string, double>(StringComparer.Ordinal);
            var count = random.Next(1, 5);
            for (var k = 0; k < count; k++)
            {
                var id = $"scan-{k}";
                modules.Add(DrawModule(random, ScoreStages.Scan, id));
                weights[id] = random.Next(1, 4);
            }

            var recommended = random.Next(2) == 0 ? new List<ScoreRecommendedModule> { new(ScoreStages.Scan, "scan-extra", random.Next(1, 4)) } : [];
            var input = new ScoreInput(modules, [], null, recommended, weights, null);

            var numerator = 0.0;
            var denominator = 0.0;
            foreach (var module in modules.Where(m => m.Coverage!.State != ScoreCoverageStates.NotApplicable).OrderBy(m => m.ModuleId, StringComparer.Ordinal))
            {
                var coverage = module.Coverage!.State switch
                {
                    ScoreCoverageStates.Complete => 1.0,
                    ScoreCoverageStates.Partial => module.Coverage.Fraction!.Value,
                    _ => 0.0,
                };
                var score = (module.Findings ?? []).Select(f => ScoreConstants.SeverityScore[f.Severity]).DefaultIfEmpty(1.0).Min();
                numerator += weights[module.ModuleId!] * coverage * score;
                denominator += weights[module.ModuleId!];
            }

            foreach (var row in recommended)
            {
                denominator += row.Weight!.Value;
            }

            if (denominator == 0)
            {
                continue;
            }

            var result = ScoreV2.Compute(input);
            Assert.InRange(Math.Abs(result.SecurityHealth - numerator / denominator), 0.0, 5e-5 + 1e-9);
            compared++;
        }

        Assert.True(compared >= 150, $"Only {compared} scan-only inputs were compared.");
    }

    // ---- the generator and the helpers ------------------------------------------------------------------------

    private static List<ScoreInput> Generate()
    {
        var random = new Random(Seed);
        var list = new List<ScoreInput>(InputCount);
        for (var n = 0; n < InputCount; n++)
        {
            list.Add(Draw(random));
        }

        return list;
    }

    private static ScoreInput Draw(Random random)
    {
        // One input in four is a clean drill (every dimension has complete modules, every target is met, no gate failed),
        // so that the property about a pass has inputs that pass; the others are drawn without such care.
        if (random.Next(0, 4) == 0)
        {
            return DrawClean(random);
        }

        var results = new List<ScoreStageResult>();
        var weights = new Dictionary<string, double>(StringComparer.Ordinal);
        foreach (var stage in DimensionedStages)
        {
            var count = random.Next(0, 3);
            for (var k = 0; k < count; k++)
            {
                var id = $"m-{stage}-{k}";
                results.Add(DrawModule(random, stage, id));
                if (random.Next(0, 10) < 3)
                {
                    weights[id] = random.Next(0, 4);
                }
            }
        }

        if (random.Next(0, 10) == 0)
        {
            results.Add(DrawModule(random, ScoreStages.Respond, "m-respond"));
        }

        var recommended = new List<ScoreRecommendedModule>();
        for (var k = 0; k < random.Next(0, 3); k++)
        {
            double? rowWeight = random.Next(0, 3) == 0 ? random.Next(0, 3) : null;
            recommended.Add(new ScoreRecommendedModule(DimensionedStages[random.Next(DimensionedStages.Length)], $"r-{k}", rowWeight));
        }

        var targets = new List<ScoreTarget>();
        var rows = new List<ScoreComparisonRow>();
        foreach (var workload in Workloads)
        {
            if (random.Next(0, 10) >= 4)
            {
                continue;
            }

            var hasRto = random.Next(0, 10) < 7;
            var hasRpo = !hasRto || random.Next(0, 10) < 7;
            targets.Add(new ScoreTarget(workload == "drill" && random.Next(2) == 0 ? null : workload, hasRto ? "1h" : null, hasRpo ? "15m" : null));
            foreach (var (metric, present) in new[] { (ScoreMetrics.Rpo, hasRpo), (ScoreMetrics.Rto, hasRto) })
            {
                if (present && random.Next(0, 10) < 9)
                {
                    rows.Add(DrawRow(random, workload, metric));
                }
            }
        }

        var measurements = rows.Count > 0 || random.Next(2) == 0 ? new ScoreMeasurements(rows) : null;
        var gates = random.Next(0, 10) == 0 ? new List<string> { ScoreStages.All[random.Next(ScoreStages.All.Count)] } : [];
        return new ScoreInput(results, targets, measurements, recommended, weights, gates);
    }

    private static ScoreInput DrawClean(Random random)
    {
        var results = new List<ScoreStageResult>();
        var weights = new Dictionary<string, double>(StringComparer.Ordinal);
        foreach (var stage in DimensionedStages)
        {
            var count = random.Next(1, 3);
            for (var k = 0; k < count; k++)
            {
                var id = $"m-{stage}-{k}";
                var gate = random.Next(0, 10) < 3;
                var findings = new List<ScoreFinding>();
                for (var f = 0; f < random.Next(0, 3); f++)
                {
                    findings.Add(new ScoreFinding(random.Next(2) == 0 ? ScoreSeverities.Low : ScoreSeverities.Info));
                }

                results.Add(new ScoreStageResult
                {
                    Stage = stage,
                    ModuleId = id,
                    Mode = gate ? ScoreModes.Gate : ScoreModes.Advisory,
                    Required = gate && random.Next(2) == 0,
                    Coverage = new ScoreCoverage(ScoreCoverageStates.Complete),
                    Findings = findings,
                });
                weights[id] = random.Next(1, 4);
            }
        }

        var targets = new List<ScoreTarget>();
        var rows = new List<ScoreComparisonRow>();
        foreach (var workload in Workloads)
        {
            if (random.Next(0, 10) >= 4)
            {
                continue;
            }

            targets.Add(new ScoreTarget(workload, "1h", "15m"));
            rows.Add(new ScoreComparisonRow(workload, ScoreMetrics.Rpo, ScoreVerdicts.Met));
            rows.Add(new ScoreComparisonRow(workload, ScoreMetrics.Rto, ScoreVerdicts.Met));
        }

        return new ScoreInput(results, targets, new ScoreMeasurements(rows), [], weights, []);
    }

    private static ScoreComparisonRow DrawRow(Random random, string workload, string metric)
    {
        var roll = random.Next(0, 100);
        var verdict = roll < 45 ? ScoreVerdicts.Met : roll < 70 ? ScoreVerdicts.Missed : ScoreVerdicts.Unknown;
        var reason = verdict == ScoreVerdicts.Unknown ? ScoreComparisonReasons.All[random.Next(ScoreComparisonReasons.All.Count)] : null;
        return new ScoreComparisonRow(workload, metric, verdict, reason);
    }

    private static ScoreStageResult DrawModule(Random random, string stage, string id)
    {
        var roll = random.Next(0, 100);
        var state = roll < 55 ? ScoreCoverageStates.Complete
            : roll < 70 ? ScoreCoverageStates.Partial
            : roll < 80 ? ScoreCoverageStates.Skipped
            : roll < 90 ? ScoreCoverageStates.Unavailable
            : ScoreCoverageStates.NotApplicable;
        double? fraction = state == ScoreCoverageStates.Partial ? Fractions[random.Next(Fractions.Length)] : null;
        var gate = random.Next(0, 10) < 3;
        var findings = new List<string>();
        for (var k = 0; k < random.Next(0, 3); k++)
        {
            findings.Add(ScoreSeverities.All[random.Next(ScoreSeverities.All.Count)]);
        }

        return new ScoreStageResult
        {
            Stage = stage,
            ModuleId = id,
            Mode = gate ? ScoreModes.Gate : ScoreModes.Advisory,
            Required = gate && random.Next(2) == 0,
            Coverage = new ScoreCoverage(state, fraction),
            Findings = findings.Select(severity => new ScoreFinding(severity)).ToList(),
        };
    }

    private static ScoreStageResult Module(string stage, string id, string state, double? fraction, IReadOnlyList<string> severities) => new()
    {
        Stage = stage,
        ModuleId = id,
        Coverage = new ScoreCoverage(state, fraction),
        Findings = severities.Select(severity => new ScoreFinding(severity)).ToList(),
    };

    /// <summary>A module that is in D: it has a dimension, is not not-applicable and has a weight above zero.</summary>
    private static bool IsCounted(ScoreInput input, ScoreStageResult result) =>
        result.ModuleId is not null
        && result.Coverage is not null
        && ScoreConstants.StageDimension.ContainsKey(result.Stage)
        && result.Coverage.State != ScoreCoverageStates.NotApplicable
        && EffectiveWeight(input, result.ModuleId) > 0;

    private static double EffectiveWeight(ScoreInput input, string id) =>
        input.Weights is not null && input.Weights.TryGetValue(id, out var weight) ? weight : 1.0;

    private static double RowWeight(ScoreInput input, ScoreRecommendedModule row) => row.Weight ?? EffectiveWeight(input, row.Module);

    private static IEnumerable<(string Workload, string Metric)> TargetedPairs(ScoreInput input) =>
        input.Targets.SelectMany(target => new[]
        {
            (Workload: string.IsNullOrEmpty(target.Workload) ? ScoreConstants.DrillWorkload : target.Workload, Metric: ScoreMetrics.Rpo, Present: target.Rpo is not null),
            (Workload: string.IsNullOrEmpty(target.Workload) ? ScoreConstants.DrillWorkload : target.Workload, Metric: ScoreMetrics.Rto, Present: target.Rto is not null),
        }).Where(pair => pair.Present).Select(pair => (pair.Workload, pair.Metric));

    private static string VerdictOf(ScoreInput input, string workload, string metric) =>
        input.Measurements?.Comparison.FirstOrDefault(row => row.Workload == workload && row.Metric == metric)?.Verdict ?? ScoreVerdicts.Unknown;

    private static double Value(ScoreResult result, string dimension) => result.Dimensions.Single(d => d.Name == dimension).Value;

    private static void AssertNotHigher(ScoreResult before, ScoreResult after)
    {
        foreach (var dimension in ScoreDimensions.All)
        {
            Assert.True(Value(after, dimension) <= Value(before, dimension), $"{dimension} rose from {Value(before, dimension)} to {Value(after, dimension)}.");
        }

        Assert.True(after.Overall <= before.Overall, $"The overall rose from {before.Overall} to {after.Overall}.");
    }

    private static List<T> Shuffle<T>(Random random, IEnumerable<T> items)
    {
        var list = items.ToList();
        for (var i = list.Count - 1; i > 0; i--)
        {
            var j = random.Next(i + 1);
            (list[i], list[j]) = (list[j], list[i]);
        }

        return list;
    }

    private static string Json<T>(T value) => JsonSerializer.Serialize(value);
}
