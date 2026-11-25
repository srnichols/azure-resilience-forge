using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The score input of a simulated drill. It draws from a generator seeded by the operation's id, with the same draws in the
/// same order as the interim formula (<c>DrValidationService.ComputeConfidenceScore</c>), so the measured RTO and RPO and the
/// application counts agree with the interim ones and only the score and the findings differ between the two engines. A
/// simulated drill ran every stage, so each of protect, deploy, restore, integrity and scan holds one complete module without
/// a finding, and the stage functional holds one gate-mode module for each application tested, of which the ones that failed
/// validation carry a high finding. The RTO and the RPO are measurements of a Forge timer (confidence medium, bound exact)
/// against the targets of 60 and 15 minutes for the workload <c>drill</c>, and each verdict follows CL-1: above the target is
/// missed, otherwise met. The input source always supplies a measurement, so the value of an unknown measurement never reaches
/// a page from here.
/// </summary>
public sealed class SimulatedScoreInputSource : IScoreInputSource
{
    private const int RtoTargetMinutes = 60;
    private const int RpoTargetMinutes = 15;
    private const double SecondsPerMinute = 60.0;

    private static readonly string[] AllClearStages =
        [ScoreStages.Protect, ScoreStages.Deploy, ScoreStages.Restore, ScoreStages.Integrity, ScoreStages.Scan];

    /// <inheritdoc />
    public ScoreInput GetInput(Operation operation)
    {
        ArgumentNullException.ThrowIfNull(operation);

        // The draws of the interim formula, in its order: the RTO, the RPO, the applications tested and the applications passed.
        var random = new Random(BitConverter.ToInt32(SHA256.HashData(Encoding.UTF8.GetBytes(operation.Id))));
        var rtoAchieved = 42.0 + random.NextDouble() * 20;
        var rpoAchieved = 10.0 + random.NextDouble() * 8;
        var applicationsTested = 12 + random.Next(0, 5);
        var applicationsPassed = applicationsTested - random.Next(0, 2);

        var results = AllClearStages.Select(stage => Module(stage, $"simulated-{stage}", ScoreModes.Advisory, [])).ToList();
        var failed = applicationsTested - applicationsPassed;
        for (var number = 1; number <= applicationsTested; number++)
        {
            var findings = number <= failed ? [new ScoreFinding(ScoreSeverities.High)] : Array.Empty<ScoreFinding>();
            results.Add(Module(ScoreStages.Functional, string.Create(CultureInfo.InvariantCulture, $"simulated-app-{number:D2}"), ScoreModes.Gate, findings));
        }

        var rpo = Measured(ScoreMetrics.Rpo, rpoAchieved, RpoTargetMinutes);
        var rto = Measured(ScoreMetrics.Rto, rtoAchieved, RtoTargetMinutes);
        return new ScoreInput(
            results,
            [new ScoreTarget(ScoreConstants.DrillWorkload, Minutes(RtoTargetMinutes), Minutes(RpoTargetMinutes))],
            new ScoreMeasurements([rpo, rto], DrillRto: rto, DrillRpo: rpo));
    }

    private static string Minutes(int minutes) => string.Create(CultureInfo.InvariantCulture, $"{minutes}m");

    private static ScoreStageResult Module(string stage, string id, string mode, IReadOnlyList<ScoreFinding> findings) => new()
    {
        Stage = stage,
        ModuleId = id,
        Mode = mode,
        Required = false,
        Coverage = new ScoreCoverage(ScoreCoverageStates.Complete),
        Findings = findings,
    };

    // Internal, not private, so that a test can pin the verdict at the target: the draws never land exactly on it.
    internal static ScoreComparisonRow Measured(string metric, double achievedMinutes, int targetMinutes)
    {
        var value = achievedMinutes * SecondsPerMinute;
        var target = targetMinutes * SecondsPerMinute;
        return new ScoreComparisonRow(
            ScoreConstants.DrillWorkload,
            metric,
            value > target ? ScoreVerdicts.Missed : ScoreVerdicts.Met,
            Reason: null,
            ValueSeconds: value,
            TargetSeconds: target,
            Source: ScoreSources.ForgeTimer,
            Confidence: ScoreConfidences.Medium,
            Bound: ScoreBounds.Exact);
    }
}
