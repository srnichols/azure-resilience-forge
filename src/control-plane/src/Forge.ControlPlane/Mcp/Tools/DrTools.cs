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
    private const string EvidenceToolName = "dr_run_evidence";
    private const string RecoverabilityToolName = "dr_recoverability_list";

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

    [McpServerTool(Name = EvidenceToolName, ReadOnly = true), Description($"Get what one recorded DR validation run holds: its overall result, score, score version and measured RTO and RPO as the pipeline recorded them (nothing is recomputed), and its stage modules one page at a time, ordered by stage and then id (modules holds items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page). evidenceBundle is null because no evidence index is published yet, and message says so: {StageResultsMessages.EvidencePointer} A succeeded drill that the results source holds no stage results for answers with an empty modules page whose message says so, never with an error. dataSource says where the answer comes from ({ScanResultsSources.Demo}, {ScanResultsSources.Workspace} or {ScanResultsSources.Unconfigured}). Fails with NOT_FOUND when no operation has that id, with BUSINESS_RULE while the operation hasn't succeeded, with VALIDATION when operationId isn't an identifier, when limit is outside 1 to 100 or when cursor isn't a nextCursor, and with UNAVAILABLE when the workspace can't be read")]
    public static async Task<DrRunEvidenceReply> GetDrRunEvidence(
        IDrValidationService drService,
        IStageResultsService results,
        [Description("Operation identifier of the drill")] string operationId,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope(EvidenceToolName, operationId));
        return DrRunEvidenceReply.Of(await StageSurfaceEvidence.ReadAsync(drService, results, operationId, ct), request);
    }

    [McpServerTool(Name = RecoverabilityToolName, ReadOnly = true), Description($"List what the recorded drills say about recoverability one page at a time, ordered by id: one row for each CELL with its latest recorded drill and, in the demo only, one row for each sample protected workload. Each row says what it stands for ({RecoverabilityKinds.Names}), its state ({RecoverabilityStates.Names}), when it was last proven, its latest drill and that drill's overall result, score and score version, its measured RTO and RPO as recorded, and where it comes from (dataSource: {ScanResultsSources.Demo}, {ScanResultsSources.Workspace} or {ScanResultsSources.Unconfigured}). Optionally filter by customer or state. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page; a workspace answer says so when the reader stopped at its row limit. Fails with VALIDATION when customerId isn't an identifier, when state isn't one of its values, when limit is outside 1 to 100 or when cursor isn't a nextCursor, and with UNAVAILABLE when the workspace can't be read")]
    public static async Task<McpPage<RecoverabilityRow>> ListDrRecoverability(
        IStageResultsService results,
        [Description("Optional customer identifier. Omit for every customer.")] string? customerId = null,
        [Description("Optional state: " + RecoverabilityStates.Names + ". Omit for every state.")] string? state = null,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope(RecoverabilityToolName, customerId, state));
        var customer = string.IsNullOrWhiteSpace(customerId) ? null : StageSurfaceIds.Require(customerId, nameof(customerId));
        var page = await results.ListRecoverabilityAsync(customer, state, ct);
        return request.Of(
            page.Items.OrderBy(row => row.Id, StringComparer.Ordinal),
            page.Message ?? StageResultsMessages.NoRecordedDrills,
            page.HasMore ? "The reader stopped at its row limit, so older drills are not listed. Filter by customerId or state to narrow the list." : null);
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

/// <summary>
/// The answer of <c>dr_run_evidence</c>: what one recorded run holds, with its stage modules as a page. The pointer to the evidence bundle is always absent
/// (no evidence index is published yet) and <see cref="Message"/> says why. A succeeded drill that the results source holds no stage results for has no
/// overall result and an empty page whose own message says so.
/// </summary>
public sealed record DrRunEvidenceReply
{
    /// <summary>The drill's operation id.</summary>
    public required string OperationId { get; init; }

    /// <summary>The CELL it ran in.</summary>
    public string? CellId { get; init; }

    /// <summary>When the drill was recorded; absent when the source has no stage results for it.</summary>
    public DateTimeOffset? CompletedAt { get; init; }

    /// <summary>The overall result, as recorded; absent when the source has no stage results for the drill.</summary>
    public string? OverallResult { get; init; }

    /// <summary>The score, as recorded.</summary>
    public int? Score { get; init; }

    /// <summary>The version of the score definition, as recorded.</summary>
    public string? ScoreVersion { get; init; }

    /// <summary>The recorded RTO.</summary>
    public MeasuredRecoveryView? Rto { get; init; }

    /// <summary>The recorded RPO.</summary>
    public MeasuredRecoveryView? Rpo { get; init; }

    /// <summary>The stage modules of the run, ordered by stage and then by id.</summary>
    public required McpPage<StageModuleResultView> Modules { get; init; }

    /// <summary>The pointer to the evidence bundle; always absent, and <see cref="Message"/> says why.</summary>
    public string? EvidenceBundle { get; init; }

    /// <summary>Why there is no evidence pointer.</summary>
    public required string Message { get; init; }

    /// <summary>Where the answer comes from (<see cref="ScanResultsSources"/>).</summary>
    public required string DataSource { get; init; }

    /// <summary>The reply for a run, with the requested page of its modules.</summary>
    /// <param name="view">The run, as the results service holds it, or what is known of a drill it holds nothing for.</param>
    /// <param name="request">The page of modules the caller asked for.</param>
    internal static DrRunEvidenceReply Of(DrRunEvidenceView view, McpPageRequest request) => new()
    {
        OperationId = view.OperationId,
        CellId = view.CellId,
        CompletedAt = view.CompletedAt,
        OverallResult = view.OverallResult,
        Score = view.Score,
        ScoreVersion = view.ScoreVersion,
        Rto = view.Rto,
        Rpo = view.Rpo,
        Modules = request.Of(
            view.Modules.OrderBy(module => StageNames.OrderOf(module.Stage)).ThenBy(module => module.Id, StringComparer.Ordinal),
            view.ModulesMessage ?? DrRunEvidenceView.NoStageResultsMessage),
        EvidenceBundle = view.EvidenceBundle,
        Message = view.Message,
        DataSource = view.DataSource,
    };
}
