using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The scenario templates that ship with the app and the resolutions that need a stored manifest: what a scenario would do
/// to a manifest's resolved profile, and the profile of one stage with a manifest's entries laid over the defaults. A manifest is read from the control
/// plane's own store and is never written, nothing here reaches Azure, and a resolution is pure: the same scenario, CELL type and manifest give the same
/// answer, with no timestamp.
/// </summary>
public interface IScenarioService
{
    /// <summary>Lists the scenarios ordered by id in ordinal order. It reads files that ship with the app and never changes while the app runs.</summary>
    /// <param name="ct">Cancels the request.</param>
    Task<IReadOnlyList<ScenarioSummary>> ListAsync(CancellationToken ct = default);

    /// <summary>Returns one scenario with every entry it holds.</summary>
    /// <param name="scenarioId">The scenario id, written exactly.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="scenarioId"/> is not an identifier.</exception>
    /// <exception cref="NotFoundException">No scenario has the id.</exception>
    Task<ScenarioTemplate> GetAsync(string scenarioId, CancellationToken ct = default);

    /// <summary>
    /// Resolves a scenario for a CELL type against a stored manifest, or against none: the diff the scenario would make, the resolved plan with its cost
    /// meters, the suggestions and the warnings. An explicit entry of the manifest always wins, and a module whose licence or prerequisite is unmet is never enabled.
    /// </summary>
    /// <param name="scenarioId">The scenario id.</param>
    /// <param name="cellType">The CELL type (<see cref="ScanCellTypes"/>); any case, and surrounding spaces are ignored.</param>
    /// <param name="manifestId">The id of a stored manifest whose module entries are read; blank resolves the scenario against no manifest.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">An id is not an identifier, the CELL type is not one of the CELL types, or the manifest or the scenario breaks a rule.</exception>
    /// <exception cref="NotFoundException">No scenario or manifest has the id.</exception>
    Task<ScenarioResolution> ResolveAsync(string scenarioId, string cellType, string? manifestId = null, CancellationToken ct = default);

    /// <summary>
    /// Resolves the profile of one stage for a CELL type: one row for each module of the stage, from the default of its descriptor and the entries of a
    /// stored manifest. For stage scan the manifest's <c>spec.modules</c> are the scan entries, as they are for the scan profile.
    /// </summary>
    /// <param name="cellType">The CELL type (<see cref="ScanCellTypes"/>); any case, and surrounding spaces are ignored.</param>
    /// <param name="stage">The stage (<see cref="StageNames"/>); any case, and surrounding spaces are ignored.</param>
    /// <param name="manifestId">The id of a stored manifest whose module entries are read; blank resolves the defaults alone.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The manifest id is not an identifier, the CELL type or the stage is not one of its values, or the manifest breaks a rule.</exception>
    /// <exception cref="NotFoundException">No manifest has the id.</exception>
    Task<IReadOnlyList<StageProfileRow>> ResolveStageProfileAsync(string cellType, string stage, string? manifestId = null, CancellationToken ct = default);
}
