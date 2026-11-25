using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for DR validation drills and confidence scoring.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class DrTools
{
    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "dr_trigger", Destructive = false), Description("Trigger a DR validation drill on a CELL. Only a demo host runs one, and it is simulated; any other host fails with BUSINESS_RULE")]
    public static async Task<Operation> TriggerDr(
        IDrValidationService drService,
        [Description("CELL identifier to run the drill against")] string cellId,
        [Description("Test profile: " + DrTestProfiles.Names)] string testProfile,
        CancellationToken ct = default)
    {
        return await drService.TriggerAsync(cellId, testProfile, ct);
    }

    [McpServerTool(Name = "dr_status", ReadOnly = true), Description("Get status of a DR validation operation. Fails with NOT_FOUND when no operation has that id")]
    public static async Task<Operation> GetDrStatus(
        IDrValidationService drService,
        [Description("Operation identifier")] string operationId,
        CancellationToken ct = default)
    {
        return await drService.GetStatusAsync(operationId, ct)
            ?? throw new NotFoundException($"Operation '{operationId}' not found.");
    }

    [McpServerTool(Name = "dr_confidence", ReadOnly = true), Description("Get DR confidence score for a completed validation. Fails with NOT_FOUND when no operation has that id, and with BUSINESS_RULE while the operation hasn't succeeded")]
    public static async Task<DrConfidenceResult> GetDrConfidence(
        IDrValidationService drService,
        [Description("Operation identifier of the completed drill")] string operationId,
        CancellationToken ct = default)
    {
        var operation = await drService.GetStatusAsync(operationId, ct)
            ?? throw new NotFoundException($"Operation '{operationId}' not found.");
        return await drService.GetConfidenceAsync(operationId, ct)
            ?? throw new BusinessRuleException(
                $"Operation '{operationId}' has no confidence score: a score exists once the operation has succeeded, and its status is {operation.Status}.");
    }

    [McpServerTool(Name = "dr_scan_coverage", ReadOnly = true), Description("Get what the scan station covered in a succeeded DR validation: the verdict of its scan profile, the coverage-aware security health and, for each scan module that ran, its mode, coverage state, fraction, reason and finding counts, plus the recommended modules that did not run. Answers with a message instead of coverage when the drill ran without scan coverage. Fails with NOT_FOUND when no operation has that id, and with BUSINESS_RULE while the operation hasn't succeeded")]
    public static async Task<DrScanCoverageReply> GetDrScanCoverage(
        IDrValidationService drService,
        [Description("Operation identifier of the drill")] string operationId,
        CancellationToken ct = default)
    {
        var coverage = await drService.GetScanCoverageAsync(operationId, ct);
        return coverage is null
            ? new DrScanCoverageReply(null, DrScanCoverageReply.NoCoverageMessage)
            : new DrScanCoverageReply(coverage, null);
    }

    [McpServerTool(Name = "dr_history", ReadOnly = true), Description("Get the DR validation history of a CELL one page at a time, newest drill first, over the most recent 100 drills. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when limit is outside 1 to 100 or cursor isn't a nextCursor")]
    public static async Task<McpPage<Operation>> GetDrHistory(
        IDrValidationService drService,
        [Description("CELL identifier")] string cellId,
        [Description(McpPaging.LimitDescription + " Default 10.")] int limit = 10,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope("dr_history", cellId));
        var history = (await drService.GetHistoryAsync(cellId, IDrValidationService.MaxHistoryLimit, ct))
            .OrderByDescending(drill => drill.StartedAt)
            .ThenBy(drill => drill.Id, StringComparer.Ordinal)
            .ToList();
        return request.Of(
            history,
            $"No DR validation drills are recorded for CELL '{cellId}'. Check the CELL id with cell_list.",
            history.Count == IDrValidationService.MaxHistoryLimit ? $"History goes back at most {IDrValidationService.MaxHistoryLimit} drills; older ones aren't returned." : null);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "dr_schedule", Destructive = false), Description("Schedule a recurring DR validation drill. Fails with NOT_FOUND when the CELL doesn't exist, and with BUSINESS_RULE outside demo mode, where nothing runs a schedule")]
    public static async Task<Operation> ScheduleDr(
        IDrValidationService drService,
        [Description("CELL identifier")] string cellId,
        [Description("Cron expression for the schedule (e.g. '0 2 * * 0' for weekly at 2 AM)")] string cronExpression,
        [Description("Test profile: " + DrTestProfiles.Names)] string testProfile,
        CancellationToken ct = default)
    {
        return await drService.ScheduleAsync(cellId, cronExpression, testProfile, ct);
    }
}

/// <summary>
/// The answer of <c>dr_scan_coverage</c>: what the scan station covered in the drill or, for a drill that ran without scan coverage,
/// a message that says so and where to look next, because an empty answer reads as "nothing to report" to an agent.
/// </summary>
/// <param name="Coverage">What the scan station covered; absent when the drill has no recorded scan coverage.</param>
/// <param name="Message">Why there is no coverage and where to look next; absent when <paramref name="Coverage"/> is present.</param>
public sealed record DrScanCoverageReply(DrScanCoverage? Coverage, string? Message)
{
    /// <summary>
    /// What a drill that succeeded without scan coverage is answered with: a drill the control plane simulated, or one recorded before
    /// the scan engines existed. It names two tools, and a test holds each name to a registered tool.
    /// </summary>
    public const string NoCoverageMessage = "No scan coverage is recorded for this drill: it succeeded, but it was simulated or recorded before the scan engines existed. dr_history lists the drills of a CELL (a drill with scan coverage carries scanCoverage), and scan_profile_resolve shows which scan modules a CELL type runs.";
}
