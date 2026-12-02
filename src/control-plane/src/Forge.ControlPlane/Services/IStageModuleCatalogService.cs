using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The stage-module catalog: every module of every stage of a drill, what it is, what it costs, what it needs and what it does by default in each
/// CELL type. It holds the descriptors that ship with the app and the scan modules of the scan catalog, which are the
/// modules of stage scan, and it never changes while the app runs, so every member is safe to call from any thread and none of them reaches Azure.
/// </summary>
public interface IStageModuleCatalogService
{
    /// <summary>Every module with everything its descriptor says, ordered by id in ordinal order. A plain read, for code that cannot await.</summary>
    IReadOnlyList<StageModuleDetail> Modules { get; }

    /// <summary>Lists the modules ordered by id, optionally only those of one stage, maturity, tier and status.</summary>
    /// <param name="stage">Optional stage (<see cref="StageNames"/>); blank means any.</param>
    /// <param name="maturity">Optional maturity (<see cref="StageMaturities"/>); blank means any.</param>
    /// <param name="tier">Optional tier (<see cref="StageTiers"/>); blank means any.</param>
    /// <param name="status">Optional status (<see cref="ScanModuleStatuses"/>); blank means any.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A filter that is not blank isn't one of the values of its set.</exception>
    Task<IReadOnlyList<StageModuleSummary>> ListAsync(string? stage = null, string? maturity = null, string? tier = null, string? status = null, CancellationToken ct = default);

    /// <summary>Returns one module with everything its descriptor says.</summary>
    /// <param name="moduleId">The module id, written exactly.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="moduleId"/> is blank.</exception>
    /// <exception cref="NotFoundException">No module has the id.</exception>
    Task<StageModuleDetail> GetAsync(string moduleId, CancellationToken ct = default);
}
