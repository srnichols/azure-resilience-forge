using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;
using HotChocolate.CostAnalysis.Types;

namespace Forge.ControlPlane.GraphQL.Queries;

/// <summary>
/// Read-only stage, protection, evidence and scenario fields for authenticated GraphQL callers: the stage-module catalog, the profile of one
/// stage, the protection posture of a CELL, what one recorded run holds, the recoverability list and the scenario templates. A field only reads, none of them
/// calls Azure, and there is no field that resolves a scenario. A stage module is not a partner capability module. The four lists page with the Relay
/// arguments under the schema's paging options, and the nested lists of a single object stop at the same caps as the MCP tools.
/// </summary>
[ExtendObjectType("Query")]
public class StageQueries
{
    /// <summary>
    /// Returns the stage modules of the catalog, ordered by id, optionally only those of one stage, maturity, tier and status. Requires an authenticated user;
    /// the list supports paging.
    /// </summary>
    /// <param name="catalog">Provides the stage-module catalog.</param>
    /// <param name="stage">Optional stage, one of <see cref="StageNames"/> (any case); blank means any.</param>
    /// <param name="maturity">Optional maturity, one of <see cref="StageMaturities"/> (any case); blank means any.</param>
    /// <param name="tier">Optional tier, one of <see cref="StageTiers"/> (any case); blank means any.</param>
    /// <param name="status">Optional status, one of <see cref="ScanModuleStatuses"/> (any case); blank means any.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A filter that is not blank isn't one of the values of its set.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    public async Task<IEnumerable<StageModuleSummary>> GetStageModules(
        IStageModuleCatalogService catalog,
        string? stage = null,
        string? maturity = null,
        string? tier = null,
        string? status = null,
        CancellationToken ct = default)
    {
        return await catalog.ListAsync(stage, maturity, tier, status, ct);
    }

    /// <summary>
    /// Returns one stage module with everything its descriptor says: its options and their schema, prerequisites, egress hosts, identity roles, billing,
    /// licence and the ids of the documentation surfaces it affects. Its options, prerequisites, egress hosts, identity roles and documentation links stop at
    /// their caps, and the members that end in Omitted say how many the cap left out. Requires an authenticated user.
    /// </summary>
    /// <param name="catalog">Provides the stage-module catalog.</param>
    /// <param name="id">Stage module id, written exactly.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="id"/> is not an identifier.</exception>
    /// <exception cref="NotFoundException">No stage module has the id.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<StageModuleView> GetStageModule(
        IStageModuleCatalogService catalog,
        string id,
        CancellationToken ct = default)
    {
        return StageModuleView.From(await catalog.GetAsync(StageSurfaceIds.Require(id, nameof(id)), ct));
    }

    /// <summary>
    /// Resolves the profile of one stage for a CELL type, ordered by module id: one row for every module of the stage with whether it is enabled, its mode,
    /// whether it is required, its options, which layer decided the row (the default, an entry of the manifest or an entry of a profile) and why it will not
    /// run. With a manifest id the entries of that manifest are laid over the defaults. The profile never says that a prerequisite is met: live prerequisites
    /// are checked when a drill runs. Requires an authenticated user; the list supports paging.
    /// </summary>
    /// <param name="scenarios">Resolves a stage profile from a stored manifest.</param>
    /// <param name="cellType">CELL type, one of <see cref="ScanCellTypes"/> (any case).</param>
    /// <param name="stage">Stage, one of <see cref="StageNames"/> (any case).</param>
    /// <param name="manifestId">Optional manifest id whose entries are laid over the defaults; blank resolves the defaults alone.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The CELL type or the stage isn't one of its values, the manifest id is not an identifier, or the manifest breaks a rule.</exception>
    /// <exception cref="NotFoundException">The manifest id does not exist.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [Cost(ManifestResolutionCost.Weight)]
    [UsePaging(IncludeTotalCount = true)]
    public async Task<IEnumerable<StageProfileRow>> GetStageProfile(
        IScenarioService scenarios,
        string cellType,
        string stage,
        string? manifestId = null,
        CancellationToken ct = default)
    {
        return (await scenarios.ResolveStageProfileAsync(cellType, stage, manifestId, ct)).OrderBy(row => row.Id, StringComparer.Ordinal);
    }

    /// <summary>
    /// Returns the protection posture of a CELL: its vaults with their protection flags, the counts of protected items and of protected items that no drill
    /// ever restored, the findings and the gate decision. The vaults and the findings stop at their caps, and vaultsOmitted and findingsOmitted say how many
    /// the cap left out. In a workspace the posture is counts only, and only when the latest recorded drill of the CELL holds both posture measurements;
    /// otherwise the answer has no posture and its message says what is missing. dataSource says where the answer comes from. Requires an authenticated user.
    /// </summary>
    /// <param name="results">Provides the recorded results.</param>
    /// <param name="cellId">The CELL id.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> is not an identifier.</exception>
    /// <exception cref="DependencyUnavailableException">The workspace cannot be read.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<ProtectionPostureResult> GetProtectionPosture(
        IStageResultsService results,
        string cellId,
        CancellationToken ct = default)
    {
        return StageSurfaceViews.Cut(await results.GetProtectionPostureAsync(StageSurfaceIds.Require(cellId, nameof(cellId)), ct));
    }

    /// <summary>
    /// Returns what one recorded DR validation run holds: its overall result, score, score version and measured RTO and RPO as the pipeline recorded them, and
    /// its stage modules as a connection ordered by stage and then by id. The evidence pointer is always null, and the message says why:
    /// No evidence pointer is available: no evidence index is published yet. Verify a bundle offline with Test-EvidenceBundle.
    /// A succeeded drill that the results source holds no stage results for answers with an empty connection and a message, never with an error. dataSource
    /// says where the answer comes from. Requires an authenticated user.
    /// </summary>
    /// <param name="drService">Provides DR operation records.</param>
    /// <param name="results">Provides the recorded results.</param>
    /// <param name="operationId">Operation id of the drill.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="operationId"/> is not an identifier.</exception>
    /// <exception cref="NotFoundException">No operation has the id.</exception>
    /// <exception cref="BusinessRuleException">The operation has not succeeded.</exception>
    /// <exception cref="DependencyUnavailableException">The workspace cannot be read.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<DrRunEvidenceView> GetDrRunEvidence(
        IDrValidationService drService,
        IStageResultsService results,
        string operationId,
        CancellationToken ct = default)
    {
        return await StageSurfaceEvidence.ReadAsync(drService, results, operationId, ct);
    }

    /// <summary>
    /// Returns what the recorded drills say about recoverability, ordered by id: one row for each CELL with its latest recorded drill and, in the demo only,
    /// one row for each sample protected workload. Each row says where it comes from. Requires an authenticated user; the list supports paging.
    /// </summary>
    /// <param name="results">Provides the recorded results.</param>
    /// <param name="customerId">Optional customer id; blank means any.</param>
    /// <param name="state">Optional state, one of <see cref="RecoverabilityStates"/> (any case); blank means any.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">The customer id is not an identifier, or the state isn't one of its values.</exception>
    /// <exception cref="DependencyUnavailableException">The workspace cannot be read.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    public async Task<IEnumerable<RecoverabilityRow>> GetDrRecoverability(
        IStageResultsService results,
        string? customerId = null,
        string? state = null,
        CancellationToken ct = default)
    {
        var customer = string.IsNullOrWhiteSpace(customerId) ? null : StageSurfaceIds.Require(customerId, nameof(customerId));
        return (await results.ListRecoverabilityAsync(customer, state, ct)).Items.OrderBy(row => row.Id, StringComparer.Ordinal);
    }

    /// <summary>
    /// Returns the scenario templates, ordered by id: each says what the scenario is for, the CELL types it applies to, the stages it names and how many
    /// module entries it holds. Requires an authenticated user; the list supports paging.
    /// </summary>
    /// <param name="scenarios">Provides the scenario templates.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    public async Task<IEnumerable<ScenarioSummary>> GetScenarios(
        IScenarioService scenarios,
        CancellationToken ct = default)
    {
        return (await scenarios.ListAsync(ct)).OrderBy(scenario => scenario.Id, StringComparer.Ordinal);
    }
}

/// <summary>
/// Type extension for <see cref="DrRunEvidenceView"/>: the stage modules of a run are a connection, not a list, so a run that holds many modules is paged
/// under the schema's paging options.
/// </summary>
[ExtendObjectType(typeof(DrRunEvidenceView), IgnoreProperties = [nameof(DrRunEvidenceView.Modules)])]
public class DrRunEvidenceViewExtension
{
    /// <summary>Returns the stage modules of the run, ordered by stage and then by id. The list supports paging.</summary>
    /// <param name="run">The run the modules belong to.</param>
    [UsePaging(IncludeTotalCount = true)]
    public IEnumerable<StageModuleResultView> GetModules([Parent] DrRunEvidenceView run)
    {
        return run.Modules.OrderBy(module => StageNames.OrderOf(module.Stage)).ThenBy(module => module.Id, StringComparer.Ordinal);
    }
}

/// <summary>One option of a stage profile row: its name and its value, which is null when the option's value is JSON null.</summary>
/// <param name="Key">The option name.</param>
/// <param name="Value">The option's value, or <see langword="null"/> when it is JSON null.</param>
public sealed record StageProfileOption(string Key, JsonElement? Value);

/// <summary>
/// Type extension for <see cref="StageProfileRow"/>: an option whose default is JSON null is a null value here, so a query for the options of a row does not
/// fail on it, which a non-null value of the generic key and value pair would.
/// </summary>
[ExtendObjectType(typeof(StageProfileRow), IgnoreProperties = [nameof(StageProfileRow.Options)])]
public class StageProfileRowExtension
{
    /// <summary>Returns the options of the row after the layer that names it is applied, ordered by name.</summary>
    /// <param name="row">The row the options belong to.</param>
    public IEnumerable<StageProfileOption> GetOptions([Parent] StageProfileRow row)
    {
        return row.Options
            .OrderBy(option => option.Key, StringComparer.Ordinal)
            .Select(option => new StageProfileOption(option.Key, option.Value.ValueKind == JsonValueKind.Null ? null : option.Value));
    }
}
