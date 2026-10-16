using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for CELL lifecycle management and health monitoring.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class CellTools
{
    [McpServerTool(Name = "cell_list", ReadOnly = true), Description("List CELLs one page at a time, ordered by id, with an optional status filter. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when status isn't a CELL status, limit is outside 1 to 100, or cursor isn't a nextCursor")]
    public static async Task<McpPage<Cell>> ListCells(
        ICellService cellService,
        [Description("Filter by CELL status: Provisioning, Active, Degraded, Failed, Decommissioning or Decommissioned. Omit for every CELL.")] string? status = null,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope("cell_list", status));
        var cells = await cellService.ListAsync(status, ct);
        return request.Of(
            cells.OrderBy(cell => cell.Id, StringComparer.Ordinal),
            string.IsNullOrEmpty(status) ? "There are no CELLs yet." : $"There are no CELLs with status '{status}'. Omit status to list every CELL.");
    }

    [McpServerTool(Name = "cell_get", ReadOnly = true), Description("Get details of a specific CELL by its identifier. Fails with NOT_FOUND when no CELL has that id")]
    public static async Task<Cell> GetCell(
        ICellService cellService,
        [Description("Unique CELL identifier")] string cellId,
        CancellationToken ct = default)
    {
        return await cellService.GetByIdAsync(cellId, ct)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "cell_create", Destructive = false), Description("Create a new recovery CELL for a customer. Fails with NOT_FOUND when the customer doesn't exist, and with VALIDATION when the region or size isn't a listed one")]
    public static async Task<Cell> CreateCell(
        ICellService cellService,
        [Description("Customer identifier to own the CELL")] string customerId,
        [Description("Azure region for the CELL: " + CellRegions.Names)] string region,
        [Description("CELL type: RecoveryTwinPersistent, RecoveryTwinEphemeral, ValidationTwin, Forensic, Analytics")] CellType type,
        [Description("CELL size: " + CellSizes.Names)] string size,
        CancellationToken ct = default)
    {
        return await cellService.CreateAsync(customerId, region, type, size, ct);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "cell_delete", Destructive = true, Idempotent = true), Description("Delete/decommission a CELL")]
    public static async Task DeleteCell(
        ICellService cellService,
        [Description("CELL identifier to delete")] string cellId,
        CancellationToken ct = default)
    {
        await cellService.DeleteAsync(cellId, ct);
    }

    [McpServerTool(Name = "cell_health", ReadOnly = true), Description("Get the 4-dimension health score for a CELL as it stands now. Reads only: nothing is recorded on the CELL (use cell_assess_health to record an assessment)")]
    public static async Task<CellHealthScore> GetCellHealth(
        ICellService cellService,
        [Description("CELL identifier")] string cellId,
        CancellationToken ct = default)
    {
        return await cellService.GetHealthAsync(cellId, ct);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "cell_assess_health", Destructive = false), Description("Assess a CELL's health and record the score and the time of the check on the CELL, which the portal shows as its latest health check. Use cell_health to read the score without recording it")]
    public static async Task<CellHealthScore> AssessCellHealth(
        ICellService cellService,
        [Description("CELL identifier")] string cellId,
        CancellationToken ct = default)
    {
        return await cellService.AssessHealthAsync(cellId, ct);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "cell_assign", Destructive = false), Description("Assign a CELL to a customer in a given region and tier. Fails with NOT_FOUND when the customer doesn't exist, and with VALIDATION when the region isn't a listed one")]
    public static async Task<Cell> AssignCell(
        ICellService cellService,
        [Description("Customer identifier")] string customerId,
        [Description("Azure region for the assignment: " + CellRegions.Names)] string region,
        [Description("Recovery tier: gold, silver, bronze")] string tier,
        CancellationToken ct = default)
    {
        return await cellService.AssignAsync(customerId, region, tier, ct);
    }

    [McpServerTool(Name = "cell_capacity", ReadOnly = true), Description("Get available CELL capacity in a region. Fails with VALIDATION when the region isn't a listed one")]
    public static async Task<CellCapacity> GetCellCapacity(
        ICellService cellService,
        [Description("Azure region to check capacity for: " + CellRegions.Names)] string region,
        CancellationToken ct = default)
    {
        return await cellService.GetCapacityAsync(region, ct);
    }
}
