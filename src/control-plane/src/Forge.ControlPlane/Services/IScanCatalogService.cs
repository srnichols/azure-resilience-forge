using System.Text.Json;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The scan catalog: what each scan module is, what it costs, what it needs and what it does by default in each CELL type
///. It is read from the descriptors that ship with the app, once, and never changes while the app
/// runs, so every member is safe to call from any thread and none of them reaches Azure.
/// </summary>
public interface IScanCatalogService
{
    /// <summary>Every module with everything its descriptor says, ordered by id. A plain read, for code that cannot await.</summary>
    IReadOnlyList<ScanModuleDetail> Modules { get; }

    /// <summary>Lists the modules ordered by id, optionally only those of one priority, class and status.</summary>
    /// <param name="priority">Optional priority (<see cref="ScanPriorities"/>); blank means any.</param>
    /// <param name="moduleClass">Optional class (<see cref="ScanModuleClasses"/>); blank means any.</param>
    /// <param name="status">Optional status (<see cref="ScanModuleStatuses"/>); blank means any.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A filter that is not blank isn't one of the values of its set.</exception>
    Task<IReadOnlyList<ScanModuleSummary>> ListAsync(string? priority = null, string? moduleClass = null, string? status = null, CancellationToken ct = default);

    /// <summary>Returns one module with everything its descriptor says.</summary>
    /// <param name="scanModuleId">The module id, written exactly.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="scanModuleId"/> is blank.</exception>
    /// <exception cref="NotFoundException">No module has the id.</exception>
    Task<ScanModuleDetail> GetAsync(string scanModuleId, CancellationToken ct = default);

    /// <summary>What every module does by default in a CELL type, keyed by module id and ordered by it.</summary>
    /// <param name="cellType">The CELL type (<see cref="ScanCellTypes"/>); any case, and surrounding spaces are ignored.</param>
    /// <exception cref="ArgumentException"><paramref name="cellType"/> is blank or isn't one of the CELL types.</exception>
    IReadOnlyDictionary<string, ScanCellDefault> GetDefaults(string cellType);

    /// <summary>
    /// Resolves the scan profile of a CELL type: the defaults of the catalog with the overrides applied. It makes no Azure call. A row says
    /// whether the module will run, as far as the profile and the descriptor tell (it is switched on and its descriptor names an
    /// implementation script; the script file and live prerequisites are checked when a drill runs.
    /// </summary>
    /// <param name="cellType">The CELL type (<see cref="ScanCellTypes"/>); any case, and surrounding spaces are ignored.</param>
    /// <param name="moduleOverrides">The <c>spec.modules</c> mapping of a manifest, by key, or <see langword="null"/> for the defaults alone.</param>
    /// <exception cref="ArgumentException"><paramref name="cellType"/> is blank or isn't one of the CELL types.</exception>
    ScanProfileResolution ResolveProfile(string cellType, IReadOnlyDictionary<string, JsonElement>? moduleOverrides = null);
}
