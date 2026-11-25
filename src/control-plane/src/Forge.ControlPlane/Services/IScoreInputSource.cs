using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Where the control plane gets the input that ScoreV2 scores an operation with. It serves simulated demo operations only
/// (public contract): a recorded drill's score and its measured RTO and RPO are shown as recorded, and nothing recomputes a score from
/// the workspace, so no implementation here reads the results reader and none is connected to it.
/// </summary>
public interface IScoreInputSource
{
    /// <summary>
    /// The input of <paramref name="operation"/>: its stage results, its measurements and its targets. The method is pure: it
    /// reads no clock, no store and no network, and gives the same input for the same operation id.
    /// </summary>
    /// <param name="operation">The operation to score.</param>
    /// <exception cref="ArgumentNullException"><paramref name="operation"/> is <see langword="null"/>.</exception>
    ScoreInput GetInput(Operation operation);
}
