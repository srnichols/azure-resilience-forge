using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>
/// MCP tools for the stage-module catalog and for the profile of one stage: what each module of the eight stages of a drill is, what it
/// needs and what it does by default in each CELL type, and what the profile of a stage resolves to. They only read, and none of them calls Azure: the catalog
/// is the descriptors that ship with the app, and a manifest is read from the control plane's own store. A stage module is not a partner capability module
/// (<see cref="CatalogTools"/>), and the scan modules are the modules of stage scan (<see cref="ScanTools"/>).
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class StageTools
{
    private const string ListToolName = "stage_module_list";
    private const string ProfileToolName = "stage_profile_resolve";

    [McpServerTool(Name = ListToolName, ReadOnly = true), Description("List the stage modules of the catalog one page at a time, ordered by id, optionally filtered by stage, maturity, tier or status. A stage module is one step of a drill: the scan modules are the modules of stage scan, and every other stage has its own. Each item says what the module is, its stage, class, maturity, tier and status, whether Forge ships it on Azure services, and what it does by default in each CELL type. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when a filter isn't one of its values, when limit is outside 1 to 100 or when cursor isn't a nextCursor")]
    public static async Task<McpPage<StageModuleSummary>> ListStageModules(
        IStageModuleCatalogService catalog,
        [Description("Optional stage: " + StageNames.Names + ". Omit for every stage.")] string? stage = null,
        [Description("Optional maturity: " + StageMaturities.Names + ". Omit for every maturity.")] string? maturity = null,
        [Description("Optional tier: " + StageTiers.Names + ". Omit for every tier.")] string? tier = null,
        [Description("Optional status: " + ScanModuleStatuses.Names + ". Omit for every status.")] string? status = null,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope(ListToolName, stage, maturity, tier, status));
        var modules = await catalog.ListAsync(stage, maturity, tier, status, ct);
        return request.Of(
            modules.OrderBy(module => module.Id, StringComparer.Ordinal),
            modules.Count == 0 ? NoModulesMessage(stage, maturity, tier, status) : string.Empty);
    }

    [McpServerTool(Name = "stage_module_get", ReadOnly = true), Description("Get one stage module by id, with everything its descriptor says: its options and the schema each option is checked against, prerequisites, egress hosts, identity roles, billing, licence and the ids of the documentation surfaces it affects. Its options, prerequisites, egress hosts, identity roles and documentation links stop at a cap each, and the members that end in Omitted say how many the cap left out. Fails with NOT_FOUND when no stage module has that id, and with VALIDATION when stageModuleId isn't an identifier")]
    public static async Task<StageModuleView> GetStageModule(
        IStageModuleCatalogService catalog,
        [Description("Stage module id, written exactly. List the ids with stage_module_list.")] string stageModuleId,
        CancellationToken ct = default)
    {
        return StageModuleView.From(await catalog.GetAsync(StageSurfaceIds.Require(stageModuleId, nameof(stageModuleId)), ct));
    }

    [McpServerTool(Name = ProfileToolName, ReadOnly = true), Description("Resolve the profile of one stage for a CELL type one page at a time, ordered by module id: one row for every module of the stage with whether it is enabled, its mode (" + ScanModes.Names + "), whether incomplete coverage of it fails the stage (required), its options, which layer decided the row (source: " + StageProfileSources.Default + ", " + StageProfileSources.Manifest + " or " + StageProfileSources.Profile + "), why it will not run (reason: " + StageProfileReasons.Disabled + ", which wins when more than one applies, or " + StageProfileReasons.MaturityPlanned + "), its class, whether its descriptor recommends it, and its weight. Pass manifestId to lay the entries of that manifest over the defaults: its spec.modules, and for the stages integrity and functional its spec.validation too. The profile never says that a prerequisite is met: live prerequisites are checked when a drill runs. Nothing is sent to Azure. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when cellType or stage isn't one of its values, when manifestId isn't an identifier or the manifest breaks a rule, when limit is outside 1 to 100 or when cursor isn't a nextCursor, and with NOT_FOUND when no manifest has that id")]
    public static async Task<McpPage<StageProfileRow>> ResolveStageProfile(
        IScenarioService scenarios,
        [Description("CELL type: " + ScanCellTypes.Names + ".")] string cellType,
        [Description("Stage: " + StageNames.Names + ".")] string stage,
        [Description("Optional manifest id: the entries of its spec.modules (and spec.validation) are laid over the defaults. Omit to resolve the defaults alone.")] string? manifestId = null,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope(ProfileToolName, cellType, stage, manifestId));
        var rows = await scenarios.ResolveStageProfileAsync(cellType, stage, manifestId, ct);
        return request.Of(
            rows.OrderBy(row => row.Id, StringComparer.Ordinal),
            $"The stage '{StageNames.Normalize(stage)}' has no stage module in the catalog.");
    }

    // What the caller searched for, written from the canonical value of each filter (the service has already refused any that isn't one), so the message
    // never carries the caller's own text.
    private static string NoModulesMessage(string? stage, string? maturity, string? tier, string? status)
    {
        var searched = new List<string>();
        var omit = new List<string>();
        if (!string.IsNullOrWhiteSpace(stage))
        {
            searched.Add($"stage '{StageNames.Normalize(stage)}'");
            omit.Add(nameof(stage));
        }

        if (!string.IsNullOrWhiteSpace(maturity))
        {
            searched.Add($"maturity '{StageMaturities.Normalize(maturity)}'");
            omit.Add(nameof(maturity));
        }

        if (!string.IsNullOrWhiteSpace(tier))
        {
            searched.Add($"tier '{StageTiers.Normalize(tier)}'");
            omit.Add(nameof(tier));
        }

        if (!string.IsNullOrWhiteSpace(status))
        {
            searched.Add($"status '{ScanModuleStatuses.Normalize(status)}'");
            omit.Add(nameof(status));
        }

        return searched.Count == 0
            ? "There are no stage modules in the catalog."
            : $"There are no stage modules with {Join(searched, "and")}. Omit {Join(omit, "or")} to widen the search.";
    }

    // "a", "a and b", "a, b and c".
    private static string Join(List<string> items, string conjunction) =>
        items.Count == 1 ? items[0] : $"{string.Join(", ", items.Take(items.Count - 1))} {conjunction} {items[^1]}";
}
