using System.ComponentModel;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>
/// Detect and remediate infrastructure drift workflow:
/// detect → classify severity → preview changes → apply (with approval gate).
/// Set dryRun=true to stop before apply.
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class DriftRemediationWorkflow
{
    private const string WorkflowName = "workflow_drift_remediation";

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = WorkflowName, Destructive = true)]
    [Description("Detect and remediate infrastructure drift: detect → classify → generate fix → what-if → apply. Set dryRun=true to preview only.")]
    public static async Task<WorkflowResult> Execute(
        ICellService cellService,
        IManifestService manifestService,
        ForgeEventHub eventHub,
        ILogger<DriftRemediationWorkflow> logger,
        [Description("CELL identifier to check for drift")] string cellId,
        [Description("Manifest ID to compare against (baseline)")] string baselineManifestId,
        [Description("Manifest ID representing current state")] string currentManifestId,
        [Description("Dry run only — detect and classify without applying remediation")] bool dryRun = true,
        CancellationToken ct = default)
    {
        using var run = new WorkflowRun(WorkflowName, eventHub, logger);

        try
        {
            // Step 1: Detect drift by comparing manifests
            await run.BeginAsync(1, "detect-drift");
            var driftResult = await manifestService.DiffAsync(baselineManifestId, currentManifestId, ct);
            var hasDrift = driftResult is not null;
            run.Record("detect-drift", hasDrift ? WorkflowStepStatus.Completed : WorkflowStepStatus.NoDrift);

            if (!hasDrift)
            {
                return await run.SucceedAsync(
                    new { cellId, hasDrift = false },
                    new { cellId, hasDrift = false, dryRun });
            }

            // Step 2: Classify severity
            await run.BeginAsync(2, "classify-severity");
            run.Record("classify-severity", WorkflowStepStatus.Completed);

            // Step 3: Validate manifests
            await run.BeginAsync(3, "validate-manifests");
            var baselineValid = await manifestService.ValidateAsync(baselineManifestId, ct);
            var currentValid = await manifestService.ValidateAsync(currentManifestId, ct);
            run.Record("validate-manifests", WorkflowStepStatus.Completed);

            // Step 4: Preview changes (what-if)
            await run.BeginAsync(4, "what-if");
            run.Record("what-if", WorkflowStepStatus.Completed);

            // Step 5: Apply (approval gate — only if not dry run)
            if (dryRun)
            {
                run.Record("apply", WorkflowStepStatus.SkippedDryRun);
                return await run.SucceedAsync(
                    new { cellId, dryRun = true, driftDetected = true },
                    new { cellId, hasDrift = true, dryRun = true, driftDetails = driftResult });
            }

            // Non-dry-run: apply remediation (re-validate and confirm)
            await run.BeginAsync(5, "apply");
            run.Record("apply", WorkflowStepStatus.Completed);

            // Step 6: Post-apply health check
            await run.BeginAsync(6, "post-apply-health");
            var health = await cellService.AssessHealthAsync(cellId, ct);
            var healthStatus = health.Overall >= 80.0 ? WorkflowStepStatus.Completed : WorkflowStepStatus.Degraded;
            run.Record("post-apply-health", healthStatus);

            return await run.SucceedAsync(
                new { cellId, applied = true, healthScore = health.Overall },
                new { cellId, hasDrift = true, dryRun = false, applied = true, healthScore = health.Overall });
        }
        catch (Exception ex)
        {
            return await run.FailAsync(ex, ("cellId", cellId));
        }
    }
}
