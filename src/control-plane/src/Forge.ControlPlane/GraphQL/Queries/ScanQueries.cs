using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;
using HotChocolate.CostAnalysis.Types;

namespace Forge.ControlPlane.GraphQL.Queries;

/// <summary>
/// Read-only scan engine fields for authenticated GraphQL callers: the scan catalog, the scan profile of a
/// CELL type and what the scan station covered in a drill. A field only reads, and none of them calls Azure. A scan module is not a
/// partner capability module.
/// </summary>
[ExtendObjectType("Query")]
public class ScanQueries
{
    /// <summary>Returns the scan modules of the catalog, ordered by id. Requires an authenticated user; the list supports paging.</summary>
    /// <param name="catalog">Provides the scan catalog.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    public async Task<IEnumerable<ScanModuleSummary>> GetScanModules(
        IScanCatalogService catalog,
        CancellationToken ct = default)
    {
        return await catalog.ListAsync(ct: ct);
    }

    /// <summary>
    /// Returns one scan module with everything its descriptor says: its options and their schema, prerequisites, egress hosts, identity
    /// roles, billing and the ids of the documentation surfaces it affects. Requires an authenticated user.
    /// </summary>
    /// <param name="catalog">Provides the scan catalog.</param>
    /// <param name="id">Scan module id, written exactly.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="id"/> is blank.</exception>
    /// <exception cref="NotFoundException">No scan module has the id.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<ScanModuleDetail> GetScanModule(
        IScanCatalogService catalog,
        string id,
        CancellationToken ct = default)
    {
        return await catalog.GetAsync(id, ct);
    }

    /// <summary>
    /// Resolves the scan profile of a CELL type: one entry for every scan module with whether it is enabled, its mode, whether it is
    /// required, its options, where the entry comes from and whether it will run. A module will run when it is switched on and its
    /// descriptor names an implementation script; otherwise skipReason is disabled (switched off, which wins when both apply) or
    /// not-implemented (switched on, no script named). With a manifest id the scan entries of that manifest's <c>spec.modules</c> are
    /// laid over the defaults. Nothing says that a prerequisite is met: live prerequisites and the script file are checked when a drill
    /// runs, so a module that will run can still be skipped then. Requires an authenticated user.
    /// </summary>
    /// <param name="catalog">Provides the scan catalog.</param>
    /// <param name="manifestService">Reads the scan entries of a manifest.</param>
    /// <param name="cellType">CELL type, one of <see cref="ScanCellTypes"/> (any case).</param>
    /// <param name="manifestId">Optional manifest id whose <c>spec.modules</c> overrides are applied; blank resolves the defaults alone.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The CELL type isn't one of the CELL types, or the manifest's scan entries break a rule.</exception>
    /// <exception cref="NotFoundException">The manifest id does not exist.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [Cost(ManifestResolutionCost.Weight)]
    public async Task<ScanProfileResolution> GetScanProfile(
        IScanCatalogService catalog,
        IManifestService manifestService,
        string cellType,
        string? manifestId = null,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(manifestId))
        {
            return catalog.ResolveProfile(cellType);
        }

        return await manifestService.ResolveScanProfileAsync(manifestId, cellType, ct);
    }

    /// <summary>
    /// Returns what the scan station covered in a succeeded DR drill: the verdict, the security health and one row for each scan module
    /// that ran, or <see langword="null"/> when the drill ran without scan coverage. Requires an authenticated user.
    /// </summary>
    /// <param name="drService">Provides DR operation records.</param>
    /// <param name="operationId">Operation id of the drill.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="operationId"/> is blank.</exception>
    /// <exception cref="NotFoundException">No operation has the id.</exception>
    /// <exception cref="BusinessRuleException">The operation has not succeeded.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<DrScanCoverage?> GetDrScanCoverage(
        IDrValidationService drService,
        string operationId,
        CancellationToken ct = default)
    {
        return await drService.GetScanCoverageAsync(operationId, ct);
    }
}
