using System.ComponentModel;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>
/// Staged plugin rollout workflow:
/// select targets → canary (1 CELL) → health check → staged rollout (10% → 50% → 100%) → verify → report.
/// CELLs that already run the plugin are skipped. Set dryRun=true to deploy the canary only. On failure or
/// cancellation every plugin the rollout deployed is unregistered.
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class PluginRolloutWorkflow
{
    private const string WorkflowName = "workflow_plugin_rollout";

    /// <summary>The <c>targetFilter</c> value that selects every CELL; anything else must be a CELL status.</summary>
    public const string AllCells = "all";

    private static readonly double[] StagePercentages = [0.10, 0.50, 1.00];

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = WorkflowName, Destructive = true)]
    [Description("Staged plugin rollout: select targets → canary (1 CELL) → health check → staged rollout → verify → report. Skips CELLs that already run the plugin. Set dryRun=true to stop after canary. On failure it unregisters the plugins it deployed.")]
    public static async Task<WorkflowResult> Execute(
        ICellService cellService,
        IPluginService pluginService,
        ForgeEventHub eventHub,
        ILogger<PluginRolloutWorkflow> logger,
        [Description("Partner plugin name to deploy (e.g., litware)")] string partnerName,
        [Description("Plugin pipeline stage (Ingest, Scan, Forensics, Validate, Recover)")] string stage,
        [Description("Target CELLs: a CELL status (Provisioning, Active, Degraded, Failed, Decommissioning, Decommissioned), or 'all' for every CELL")] string targetFilter = "Active",
        [Description("Dry run — deploy canary only, do not proceed to staged rollout")] bool dryRun = false,
        CancellationToken ct = default)
    {
        using var run = new WorkflowRun(WorkflowName, eventHub, logger, undoesOnFailure: true);
        var deployedPlugins = new List<string>();

        try
        {
            // Checked first, as every input is, and reported like any other refusal: logged, and announced to /ws/events.
            if (!EnumNames.TryParse<PluginStage>(stage, out var pluginStage))
            {
                // No parameter name, so the caller sees exactly this text.
                throw new ArgumentException($"Invalid plugin stage '{stage}'. Valid values: Ingest, Scan, Forensics, Validate, Recover");
            }

            // Step 1: Select target CELLs — those matching the filter that don't run the plugin yet
            await run.BeginAsync(1, "select-targets");
            var statusFilter = targetFilter.Equals(AllCells, StringComparison.OrdinalIgnoreCase) ? null : targetFilter;
            var matching = (await cellService.ListAsync(statusFilter, ct)).ToList();
            var alreadyRunning = (await pluginService.ListAsync(ct: ct))
                .Where(p => p.Stage == pluginStage && p.PartnerName.Equals(partnerName, StringComparison.OrdinalIgnoreCase))
                .Select(p => p.CellId)
                .ToHashSet();
            var targets = matching.Where(c => !alreadyRunning.Contains(c.Id)).ToList();
            var alreadyDeployed = matching.Count - targets.Count;
            run.Record("select-targets", WorkflowStepStatus.Completed);

            if (targets.Count == 0)
            {
                return await run.SucceedAsync(new
                {
                    partnerName,
                    stage,
                    deployed = 0,
                    alreadyDeployed,
                    total = matching.Count,
                    message = matching.Count == 0 ? "No matching CELLs found" : "Every matching CELL already runs the plugin"
                });
            }

            // Step 2: Canary deploy (1 CELL)
            var canaryCell = targets[0];
            await run.BeginAsync(2, "canary-deploy");
            await DeployAsync(canaryCell.Id, pluginStage);
            run.Record("canary-deploy", WorkflowStepStatus.Completed);

            // Step 3: Canary health check
            await run.BeginAsync(3, "canary-health-check");
            var canaryHealth = await pluginService.GetHealthAsync(deployedPlugins[0], ct);
            await pluginService.TestConnectionAsync(deployedPlugins[0], ct);
            var canaryPassed = canaryHealth?.Status == PluginStatus.Healthy;
            run.Record("canary-health-check", canaryPassed ? WorkflowStepStatus.Completed : WorkflowStepStatus.Failed);

            if (!canaryPassed)
                throw new BusinessRuleException(
                    $"Canary health check failed on CELL {canaryCell.Id}. Aborting rollout.");

            // Approval gate: if dry run, stop here and keep the canary
            if (dryRun)
            {
                run.Record("staged-rollout", WorkflowStepStatus.SkippedDryRun);
                return await run.SucceedAsync(
                    new { partnerName, stage, dryRun = true, canaryCellId = canaryCell.Id },
                    new { partnerName, stage, deployed = 1, alreadyDeployed, total = matching.Count, dryRun = true });
            }

            // Step 4: Staged rollout — each stage extends the rollout to the next share of the remaining CELLs
            var remaining = targets.Skip(1).ToList();
            var covered = 0;
            foreach (var (percentage, stageIndex) in StagePercentages.Select((p, i) => (p, i)))
            {
                var coveredAfterStage = (int)Math.Ceiling(remaining.Count * percentage);
                var batch = remaining.Skip(covered).Take(coveredAfterStage - covered).ToList();
                covered = coveredAfterStage;
                var stageName = $"rollout-{(int)(percentage * 100)}pct";

                await run.BeginAsync(4 + stageIndex, stageName);
                foreach (var cell in batch)
                {
                    await DeployAsync(cell.Id, pluginStage);
                }

                // Health check after each stage
                var stageHealthy = true;
                foreach (var pluginId in deployedPlugins)
                {
                    var health = await pluginService.GetHealthAsync(pluginId, ct);
                    if (health?.Status != PluginStatus.Healthy) stageHealthy = false;
                }

                run.Record(stageName, stageHealthy ? WorkflowStepStatus.Completed : WorkflowStepStatus.Degraded);

                if (!stageHealthy)
                    throw new BusinessRuleException(
                        $"Stage {stageName} health check failed. Aborting rollout.");
            }

            // Step 5: Final verification
            await run.BeginAsync(7, "verify-all");
            var allHealthy = true;
            foreach (var cell in targets)
            {
                var cellHealth = await cellService.AssessHealthAsync(cell.Id, ct);
                if (cellHealth.Overall < 80.0) allHealthy = false;
            }
            run.Record("verify-all", allHealthy ? WorkflowStepStatus.Completed : WorkflowStepStatus.Degraded);

            // Step 6: Generate report
            run.Record("generate-report", WorkflowStepStatus.Completed);

            return await run.SucceedAsync(
                new { partnerName, stage, deployed = deployedPlugins.Count, alreadyDeployed, allHealthy },
                new { partnerName, stage, deployed = deployedPlugins.Count, alreadyDeployed, total = matching.Count, allHealthy });
        }
        catch (Exception ex)
        {
            return await run.FailAsync(ex, ("partnerName", partnerName), ("deployedCount", deployedPlugins.Count));
        }

        // Registers the plugin on one CELL and records how to undo it.
        async Task DeployAsync(string cellId, PluginStage pluginStage)
        {
            var plugin = await pluginService.RegisterAsync(cellId, partnerName, pluginStage, ct);
            deployedPlugins.Add(plugin.Id);
            run.Undo($"unregister plugin {plugin.Id}", c => pluginService.UnregisterAsync(plugin.Id, c));
        }
    }
}
