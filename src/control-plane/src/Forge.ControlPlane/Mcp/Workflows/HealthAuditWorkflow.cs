using System.ComponentModel;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>
/// Platform-wide health audit workflow:
/// scan all CELLs → compute health scores → identify degraded → generate recommendations.
/// Read-only workflow — no compensating actions needed. Per-CELL errors are captured
/// as degraded results rather than aborting the workflow.
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class HealthAuditWorkflow
{
    private const string WorkflowName = "workflow_health_audit";

    // What the audit reports for a CELL it could not assess; the other two statuses are PlatformHealthStatus.
    private const string Unreachable = "unreachable";

    [McpServerTool(Name = WorkflowName, ReadOnly = true)]
    [Description("Platform-wide health audit: scan all CELLs → compute health scores → identify degraded → generate recommendations")]
    public static async Task<WorkflowResult> Execute(
        ICellService cellService,
        IPluginService pluginService,
        IDrValidationService drService,
        ForgeEventHub eventHub,
        ILogger<HealthAuditWorkflow> logger,
        [Description("Filter by CELL status: Provisioning, Active, Degraded, Failed, Decommissioning or Decommissioned. Omit for every CELL.")] string? statusFilter = null,
        [Description("Minimum health score threshold for flagging (0-100)")] double threshold = 70.0,
        CancellationToken ct = default)
    {
        using var run = new WorkflowRun(WorkflowName, eventHub, logger);

        try
        {
            if (double.IsNaN(threshold) || threshold is < 0 or > 100)
            {
                throw new ArgumentOutOfRangeException(nameof(threshold), threshold, "threshold must be between 0 and 100.");
            }

            // Step 1: List all CELLs
            await run.BeginAsync(1, "list-cells");
            var cells = (await cellService.ListAsync(statusFilter, ct)).ToList();
            run.Record("list-cells", WorkflowStepStatus.Completed);

            // Step 2: Compute per-CELL health scores (partial failures continue)
            await run.BeginAsync(2, "compute-health");
            var healthResults = new List<object>();
            var degradedCells = new List<string>();

            foreach (var cell in cells)
            {
                try
                {
                    var health = await cellService.GetHealthAsync(cell.Id, ct);
                    var plugins = await pluginService.ListAsync(cell.Id, ct);
                    var pluginCount = plugins.Count();
                    var healthyPlugins = plugins.Count(p => p.Status == PluginStatus.Healthy);

                    healthResults.Add(new
                    {
                        cellId = cell.Id,
                        cellType = cell.Type.ToString(),
                        region = cell.Region,
                        overallHealth = health.Overall,
                        infrastructure = health.Infrastructure,
                        plugin = health.Plugin,
                        network = health.Network,
                        data = health.Data,
                        pluginCount,
                        healthyPlugins,
                        status = health.Overall >= threshold ? PlatformHealthStatus.Healthy : PlatformHealthStatus.Degraded
                    });

                    if (health.Overall < threshold)
                        degradedCells.Add(cell.Id);
                }
                catch (Exception ex) when (ex is not OperationCanceledException)
                {
                    var cellFailure = WorkflowSteps.DescribeFailure(logger, WorkflowName, ex);
                    healthResults.Add(new
                    {
                        cellId = cell.Id,
                        cellType = cell.Type.ToString(),
                        region = cell.Region,
                        overallHealth = 0.0,
                        infrastructure = 0.0,
                        plugin = 0.0,
                        network = 0.0,
                        data = 0.0,
                        pluginCount = 0,
                        healthyPlugins = 0,
                        status = Unreachable,
                        error = cellFailure.Message,
                        errorCode = cellFailure.Code
                    });
                    degradedCells.Add(cell.Id);
                }
            }
            run.Record("compute-health", WorkflowStepStatus.Completed);

            // Step 3: Identify degraded CELLs
            await run.BeginAsync(3, "identify-degraded");
            run.Record("identify-degraded", WorkflowStepStatus.Completed);

            // Step 4: Generate recommendations
            await run.BeginAsync(4, "generate-recommendations");
            var recommendations = degradedCells.Select(id =>
                $"CELL {id} is below threshold ({threshold}). Investigate health dimensions and plugin status.").ToList();
            run.Record("generate-recommendations", WorkflowStepStatus.Completed);

            return await run.SucceedAsync(
                new { totalCells = cells.Count, degradedCount = degradedCells.Count, threshold },
                new
                {
                    totalCells = cells.Count,
                    degradedCount = degradedCells.Count,
                    threshold,
                    cells = healthResults,
                    recommendations
                });
        }
        catch (Exception ex)
        {
            return await run.FailAsync(ex);
        }
    }
}
