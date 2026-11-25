using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>
/// MCP tools for the scan catalog and for scan profiles: what each scan module is, what it needs and what it
/// does by default in each CELL type, and what the scan profile of a CELL type resolves to. They only read, and none of them calls
/// Azure: the catalog is the descriptors that ship with the app, and a manifest is read from the control plane's own store. A scan
/// module is not a partner capability module (<see cref="CatalogTools"/>).
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class ScanTools
{
    private const string ListToolName = "scan_module_list";

    [McpServerTool(Name = ListToolName, ReadOnly = true), Description("List the scan modules of the catalog one page at a time, ordered by id, optionally filtered by priority, class or status. Each item says what the module is, its priority, class and status, and what it does by default in each CELL type. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when a filter isn't one of its values, when limit is outside 1 to 100 or when cursor isn't a nextCursor")]
    public static async Task<McpPage<ScanModuleSummary>> ListScanModules(
        IScanCatalogService catalog,
        [Description("Optional priority: " + ScanPriorities.Names + ". Omit for every priority.")] string? priority = null,
        [Description("Optional module class: " + ScanModuleClasses.Names + ". Omit for every class.")] string? moduleClass = null,
        [Description("Optional status: " + ScanModuleStatuses.Names + ". Omit for every status.")] string? status = null,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope(ListToolName, priority, moduleClass, status));
        var modules = await catalog.ListAsync(priority, moduleClass, status, ct);
        return request.Of(
            modules.OrderBy(module => module.Id, StringComparer.Ordinal),
            modules.Count == 0 ? NoModulesMessage(priority, moduleClass, status) : string.Empty);
    }

    [McpServerTool(Name = "scan_module_get", ReadOnly = true), Description("Get one scan module by id, with everything its descriptor says: its options and the schema each option is checked against, prerequisites, egress hosts, identity roles, billing and the ids of the documentation surfaces it affects. Fails with NOT_FOUND when no scan module has that id")]
    public static async Task<ScanModuleDetail> GetScanModule(
        IScanCatalogService catalog,
        [Description("Scan module id, written exactly. List the ids with scan_module_list.")] string scanModuleId,
        CancellationToken ct = default)
    {
        return await catalog.GetAsync(scanModuleId, ct);
    }

    [McpServerTool(Name = "scan_profile_resolve", ReadOnly = true), Description("Resolve the scan profile of a CELL type: one entry for every scan module with whether it is enabled, its mode (" + ScanModes.Names + "), whether incomplete coverage of it fails the stage (required), its options, whether the entry is a default or an override, and whether it will run. A module will run when it is switched on and its descriptor names an implementation script; otherwise skipReason is " + ScanSkipReasons.Disabled + " (switched off, which wins when both apply) or " + ScanSkipReasons.NotImplemented + " (switched on, no script named). Pass manifestId to lay the scan entries of that manifest's spec.modules over the defaults. The profile never says that a prerequisite is met: live prerequisites and the script file are checked when a drill runs, so a module that will run can still be skipped then. Nothing is sent to Azure. Fails with VALIDATION when cellType isn't one of the CELL types or the manifest's spec.modules breaks a rule, and with NOT_FOUND when no manifest has that id")]
    public static async Task<ScanProfileResolution> ResolveScanProfile(
        IScanCatalogService catalog,
        IManifestService manifests,
        [Description("CELL type: " + ScanCellTypes.Names + ".")] string cellType,
        [Description("Optional manifest id: the scan entries of its spec.modules are laid over the defaults. Omit to resolve the catalog's defaults alone.")] string? manifestId = null,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(manifestId))
        {
            return catalog.ResolveProfile(cellType);
        }

        return await manifests.ResolveScanProfileAsync(manifestId, cellType, ct);
    }

    // What the caller searched for, written from the canonical value of each filter (the service has already refused any that isn't
    // one), so the message never carries the caller's own text.
    private static string NoModulesMessage(string? priority, string? moduleClass, string? status)
    {
        var searched = new List<string>();
        var omit = new List<string>();
        if (!string.IsNullOrWhiteSpace(priority))
        {
            searched.Add($"priority '{ScanPriorities.Normalize(priority)}'");
            omit.Add(nameof(priority));
        }

        if (!string.IsNullOrWhiteSpace(moduleClass))
        {
            searched.Add($"class '{ScanModuleClasses.Normalize(moduleClass)}'");
            omit.Add(nameof(moduleClass));
        }

        if (!string.IsNullOrWhiteSpace(status))
        {
            searched.Add($"status '{ScanModuleStatuses.Normalize(status)}'");
            omit.Add(nameof(status));
        }

        return searched.Count == 0
            ? "There are no scan modules in the catalog."
            : $"There are no scan modules with {Join(searched, "and")}. Omit {Join(omit, "or")} to widen the search.";
    }

    // "a", "a and b", "a, b and c".
    private static string Join(List<string> items, string conjunction) =>
        items.Count == 1 ? items[0] : $"{string.Join(", ", items.Take(items.Count - 1))} {conjunction} {items[^1]}";
}
