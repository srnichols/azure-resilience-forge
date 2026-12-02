using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>
/// MCP tools for the scenario templates: what each template is for, and what applying one to a CELL type and a manifest would do. They
/// only read: the templates ship with the app, a manifest is read from the control plane's own store and never written, applying a scenario is a snippet that a
/// person adds to a manifest, and nothing here calls Azure. A scenario template is not a manifest template (<see cref="ManifestTools"/>).
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class ScenarioTools
{
    private const string ListToolName = "scenario_list";
    private const string ResolveToolName = "scenario_resolve";

    [McpServerTool(Name = ListToolName, ReadOnly = true), Description("List the scenario templates one page at a time, ordered by id. A scenario template is a bounded overlay of module entries per stage for a named recovery or validation purpose. Each item says what the scenario is for, the CELL types it applies to, the stages it names and how many module entries it holds. Resolve one against a CELL type and a manifest with scenario_resolve. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when limit is outside 1 to 100 or when cursor isn't a nextCursor")]
    public static async Task<McpPage<ScenarioSummary>> ListScenarios(
        IScenarioService scenarios,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope(ListToolName));
        var list = await scenarios.ListAsync(ct);
        return request.Of(list.OrderBy(scenario => scenario.Id, StringComparer.Ordinal), ScenarioMessages.NoScenarios);
    }

    [McpServerTool(Name = ResolveToolName, ReadOnly = true), Description("Resolve a scenario template for a CELL type against a stored manifest, or against none, and say what applying it would do: a summary with the number of modules that will run, the number that will not, the prerequisites nobody has checked, the entries of the scenario that are not applied and the number of modules for each way a module is billed (the cost meters name what is metered and never a price), the suggestions of the scenario for the manifest (never applied) and what a person should know (warnings), with suggestionsOmitted and warningsOmitted saying how many a cap left out, and rows as a page ordered by stage and then id. A row is one module of the resolved plan: whether it will run and why not, its mode, maturity, tier, prerequisites and cost meters, and, for a module the scenario names, what the scenario does to it (change: " + ScenarioChanges.Names + ") and the row before and after. An explicit entry of the manifest always wins over the scenario, a module whose licence or prerequisite is unmet is never enabled, and a CELL type the scenario is not for makes every entry not applied (applicable is false). Nothing is written and nothing is sent to Azure. Fails with VALIDATION when scenarioId or manifestId isn't an identifier, when cellType isn't one of its values, when the manifest breaks a rule, when limit is outside 1 to 100 or when cursor isn't a nextCursor, and with NOT_FOUND when no scenario or manifest has that id")]
    public static async Task<ScenarioResolveReply> ResolveScenario(
        IScenarioService scenarios,
        [Description("Scenario id, written exactly. List the ids with scenario_list.")] string scenarioId,
        [Description("CELL type: " + ScanCellTypes.Names + ".")] string cellType,
        [Description("Optional manifest id: its explicit entries are read and win over the scenario. Omit to resolve the scenario against no manifest.")] string? manifestId = null,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope(ResolveToolName, scenarioId, cellType, manifestId));
        var resolution = await scenarios.ResolveAsync(scenarioId, cellType, manifestId, ct);
        return new ScenarioResolveReply(
            resolution.Scenario,
            resolution.CellType,
            resolution.Applicable,
            resolution.Plan.Summary,
            request.Of(ScenarioResolveRow.Merge(resolution), "The scenario resolved to no module row. Check the scenario with scenario_list."),
            [.. resolution.Suggestions.Take(StageViewLimits.Suggestions)],
            Math.Max(0, resolution.Suggestions.Count - StageViewLimits.Suggestions),
            [.. resolution.Warnings.Take(StageViewLimits.Warnings)],
            Math.Max(0, resolution.Warnings.Count - StageViewLimits.Warnings));
    }
}

/// <summary>
/// The answer of <c>scenario_resolve</c>: what applying a scenario to a CELL type and a manifest would do. The rows are a page, and the suggestions and the
/// warnings are cut at their caps, each with the number that the cap left out.
/// </summary>
/// <param name="Scenario">The scenario that was resolved.</param>
/// <param name="CellType">The CELL type it was resolved for.</param>
/// <param name="Applicable">Whether the scenario is for that CELL type.</param>
/// <param name="Summary">What the plan comes to: the modules that will run and those that will not, the unchecked prerequisites, the entries not applied and the cost meters.</param>
/// <param name="Rows">One row for each module of the resolved plan, ordered by stage and then by id.</param>
/// <param name="Suggestions">What the scenario suggests for the manifest, never applied; at most <see cref="StageViewLimits.Suggestions"/>.</param>
/// <param name="SuggestionsOmitted">The suggestions that the cap left out.</param>
/// <param name="Warnings">What a person should know about the plan; at most <see cref="StageViewLimits.Warnings"/>.</param>
/// <param name="WarningsOmitted">The warnings that the cap left out.</param>
public sealed record ScenarioResolveReply(
    ScenarioReference Scenario,
    string CellType,
    bool Applicable,
    ScenarioPlanSummary Summary,
    McpPage<ScenarioResolveRow> Rows,
    IReadOnlyList<ScenarioSuggestion> Suggestions,
    int SuggestionsOmitted,
    IReadOnlyList<string> Warnings,
    int WarningsOmitted);

/// <summary>
/// One module of a resolved scenario: the plan row (whether it will run, its mode, maturity, tier, prerequisites and cost meters) and, for a module the
/// scenario names, the diff row (what the scenario does to it, and the row before and after). A module the catalog has no descriptor for has only the diff
/// row, and says so in <see cref="SkipReason"/>.
/// </summary>
public sealed record ScenarioResolveRow
{
    /// <summary>The stage the module is in.</summary>
    public required string Stage { get; init; }

    /// <summary>The module id.</summary>
    public required string Id { get; init; }

    /// <summary>Whether it will run: switched on, available, with no unmet prerequisite.</summary>
    public required bool WillRun { get; init; }

    /// <summary>Why it will not run; absent when it will.</summary>
    public string? SkipReason { get; init; }

    /// <summary>Its mode; absent for a module the catalog does not have.</summary>
    public string? Mode { get; init; }

    /// <summary>Whether incomplete coverage of it fails the stage.</summary>
    public required bool Required { get; init; }

    /// <summary>How far it can be trusted; absent for a module the catalog does not have.</summary>
    public string? Maturity { get; init; }

    /// <summary>Its build-order tier; absent for a module the catalog does not have.</summary>
    public string? Tier { get; init; }

    /// <summary>Whether Forge ships it on Azure services; absent for a module the catalog does not have.</summary>
    public bool? Native { get; init; }

    /// <summary>What it needs, and what is known about each.</summary>
    public IReadOnlyList<ScenarioPrerequisite> Prerequisites { get; init; } = [];

    /// <summary>What it costs: the meters of its descriptor, never a price; absent for a module the catalog does not have.</summary>
    public ScenarioEstimatedCost? EstimatedCost { get; init; }

    /// <summary>What the scenario does to the module (<see cref="ScenarioChanges"/>); absent for a module the scenario does not name.</summary>
    public string? Change { get; init; }

    /// <summary>Why a row is a conflict or is not applied (<see cref="ScenarioReasons"/>); absent for any other change.</summary>
    public string? Reason { get; init; }

    /// <summary>The module's row for the manifest as it is; absent for a module the scenario does not name.</summary>
    public ScenarioRowState? Before { get; init; }

    /// <summary>The module's row once the scenario is applied; absent for a module the scenario does not name.</summary>
    public ScenarioRowState? After { get; init; }

    /// <summary>The rows of a resolution: every plan row with the diff row of its module, and the diff rows of modules the catalog has no descriptor for, ordered by stage and then by id.</summary>
    /// <param name="resolution">The resolution of a scenario.</param>
    internal static List<ScenarioResolveRow> Merge(ScenarioResolution resolution)
    {
        var diffs = new Dictionary<(string Stage, string Module), ScenarioDiffRow>();
        foreach (var diff in resolution.Diff)
        {
            diffs[(diff.Stage, diff.Module)] = diff;
        }

        var rows = new List<ScenarioResolveRow>();
        foreach (var plan in resolution.Plan.Rows)
        {
            diffs.Remove((plan.Stage, plan.Id), out var diff);
            rows.Add(new ScenarioResolveRow
            {
                Stage = plan.Stage,
                Id = plan.Id,
                WillRun = plan.WillRun,
                SkipReason = plan.SkipReason,
                Mode = plan.Mode,
                Required = plan.Required,
                Maturity = plan.Maturity,
                Tier = plan.Tier,
                Native = plan.Native,
                Prerequisites = plan.Prerequisites,
                EstimatedCost = plan.EstimatedCost,
                Change = diff?.Change,
                Reason = diff?.Reason,
                Before = diff?.Before,
                After = diff?.After,
            });
        }

        rows.AddRange(diffs.Values.Select(diff => new ScenarioResolveRow
        {
            Stage = diff.Stage,
            Id = diff.Module,
            WillRun = false,
            SkipReason = diff.Reason,
            Required = diff.After.Required,
            Change = diff.Change,
            Reason = diff.Reason,
            Before = diff.Before,
            After = diff.After,
        }));
        return [.. rows.OrderBy(row => StageNames.OrderOf(row.Stage)).ThenBy(row => row.Id, StringComparer.Ordinal)];
    }
}
