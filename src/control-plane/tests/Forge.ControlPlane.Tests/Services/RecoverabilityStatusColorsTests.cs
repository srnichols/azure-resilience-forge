using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Models;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Recoverability states and score verdicts get their colours from one status-colour rule, so a page never maps them independently.
/// </summary>
public sealed class RecoverabilityStatusColorsTests
{
    private static readonly IReadOnlyDictionary<string, string> RecoverabilityColors = new Dictionary<string, string>(StringComparer.Ordinal)
    {
        [RecoverabilityStates.Proven] = StatusColors.Success,
        [RecoverabilityStates.Partial] = StatusColors.Warning,
        [RecoverabilityStates.NeverProven] = StatusColors.Warning,
        [RecoverabilityStates.Failing] = StatusColors.Error,
    };

    private static readonly IReadOnlyDictionary<string, string> VerdictColors = new Dictionary<string, string>(StringComparer.Ordinal)
    {
        [ScoreVerdicts.Met] = StatusColors.Success,
        [ScoreVerdicts.Missed] = StatusColors.Error,
        [ScoreVerdicts.Unknown] = StatusColors.Neutral,
    };

    public static TheoryData<string, string> RecoverabilityRows => new(
        RecoverabilityStates.All.Select(state => (state, RecoverabilityColors[state])));

    public static TheoryData<string, string> VerdictRows => new(
        ScoreVerdicts.All.Select(verdict => (verdict, VerdictColors[verdict])));

    [Theory]
    [MemberData(nameof(RecoverabilityRows))]
    public void EveryRecoverabilityState_HasTheAcceptedColour(string state, string expected) =>
        Assert.Equal(expected, StatusColors.ForRecoverability(state));

    [Theory]
    [MemberData(nameof(VerdictRows))]
    public void EveryScoreVerdict_HasTheAcceptedColour(string verdict, string expected) =>
        Assert.Equal(expected, StatusColors.ForScoreVerdict(verdict));

    [Fact]
    public void NullAndUnknownWords_AreNeutral()
    {
        Assert.Equal(StatusColors.Neutral, StatusColors.ForRecoverability(null));
        Assert.Equal(StatusColors.Neutral, StatusColors.ForRecoverability("unrecognized"));
        Assert.Equal(StatusColors.Neutral, StatusColors.ForScoreVerdict(null));
        Assert.Equal(StatusColors.Neutral, StatusColors.ForScoreVerdict("unrecognized"));
    }

    [Fact]
    public void TheExpectedTables_CoverEveryConstant()
    {
        Assert.Equal(RecoverabilityStates.All.Order(StringComparer.Ordinal), RecoverabilityColors.Keys.Order(StringComparer.Ordinal));
        Assert.Equal(ScoreVerdicts.All.Order(StringComparer.Ordinal), VerdictColors.Keys.Order(StringComparer.Ordinal));
    }
}
