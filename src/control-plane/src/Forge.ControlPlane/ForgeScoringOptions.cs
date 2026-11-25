using Forge.ControlPlane.Models;

namespace Forge.ControlPlane;

/// <summary>Scoring settings bound from the <c>Forge:Scoring</c> configuration section.</summary>
public sealed class ForgeScoringOptions
{
    /// <summary>The configuration key of <see cref="Engine"/>; as an environment variable it is <c>Forge__Scoring__Engine</c>.</summary>
    public const string EngineSetting = "Forge:Scoring:Engine";

    /// <summary>
    /// The formula that scores an operation which carries no stored result: <see cref="ScoreEngines.Interim"/> (the portal's
    /// interim formula: RTO 30%, RPO 30%, application pass rate 40%) or <see cref="ScoreEngines.V2"/> (ScoreV2 over the
    /// simulated input). The setting changes nothing else: a stored or seeded result is shown as recorded under either value
    /// (public contract), and no API shape changes. Default: <see cref="ScoreEngines.Interim"/>.
    /// </summary>
    public string Engine { get; set; } = ScoreEngines.Interim;

    /// <summary>Throws when <see cref="Engine"/> is not one of <see cref="ScoreEngines.All"/>, compared ordinally and case-sensitively.</summary>
    public void EnsureValid()
    {
        if (!ScoreEngines.IsKnown(Engine))
        {
            throw new InvalidOperationException($"{EngineSetting} must be one of {ScoreEngines.Names}, not '{Engine}'.");
        }
    }
}
