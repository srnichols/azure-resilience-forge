using System.ComponentModel;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>
/// End-to-end DR validation drill workflow:
/// select CELL → deploy ephemeral → restore → smoke test → chaos inject → score → destroy → report.
/// The ephemeral CELL is destroyed in a <c>finally</c>, so a failed or cancelled drill doesn't leave it behind.
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class DrValidationDrillWorkflow
{
    private const string WorkflowName = "workflow_dr_drill";

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = WorkflowName, Destructive = false)]
    [Description("End-to-end DR validation drill: select CELL → deploy ephemeral → restore → smoke test → chaos inject → score → destroy → report")]
    public static async Task<WorkflowResult> Execute(
        ICellService cellService,
        IDrValidationService drService,
        ForgeEventHub eventHub,
        ILogger<DrValidationDrillWorkflow> logger,
        [Description("Source CELL identifier to validate")] string cellId,
        [Description("Azure region for ephemeral CELL: " + CellRegions.Names)] string region,
        [Description("Customer identifier that owns the source CELL")] string customerId,
        [Description("Test profile: " + DrTestProfiles.Names + ". full and chaos include chaos injection.")] string testProfile = DrTestProfiles.Full,
        CancellationToken ct = default)
    {
        using var run = new WorkflowRun(WorkflowName, eventHub, logger);
        string? ephemeralCellId = null;

        try
        {
            // Step 1: Validate the profile and the source CELL before creating anything
            await run.BeginAsync(1, "select-cell");
            var profile = DrTestProfiles.Normalize(testProfile);
            var sourceCell = await cellService.GetByIdAsync(cellId, ct)
                ?? throw new NotFoundException($"Source CELL '{cellId}' not found.");
            if (sourceCell.CustomerId != customerId)
            {
                throw new BusinessRuleException(
                    $"Source CELL '{cellId}' belongs to customer '{sourceCell.CustomerId}', not '{customerId}'.");
            }

            run.Tag("cell.id", cellId);
            run.Record("select-cell", WorkflowStepStatus.Completed);

            // Step 2: Deploy ephemeral validation twin CELL
            await run.BeginAsync(2, "deploy-ephemeral");
            var ephemeralCell = await cellService.CreateAsync(
                customerId, region, CellType.ValidationTwin, CellSizes.Standard, ct);
            ephemeralCellId = ephemeralCell.Id;
            run.Record("deploy-ephemeral", WorkflowStepStatus.Completed);

            // Step 3: Trigger DR validation (restore into ephemeral)
            await run.BeginAsync(3, "restore");
            var drOperation = await drService.TriggerAsync(ephemeralCellId, profile, ct);
            run.Record("restore", drOperation.Status.ToString());

            // Step 4: Wait for operation and check status
            await run.BeginAsync(4, "smoke-test");
            var drStatus = await drService.GetStatusAsync(drOperation.Id, ct);
            var runSucceeded = drStatus?.Status == OperationStatus.Succeeded;
            run.Record("smoke-test", runSucceeded ? WorkflowStepStatus.Completed : WorkflowStepStatus.Failed);

            // Step 5: Chaos injection — a stage of the same run for profiles that include it
            if (DrTestProfiles.IncludesChaos(profile))
            {
                await run.BeginAsync(5, "chaos-inject");
                run.Record("chaos-inject", runSucceeded ? WorkflowStepStatus.Completed : WorkflowStepStatus.Failed);
            }
            else
            {
                run.Record("chaos-inject", WorkflowStepStatus.Skipped);
            }

            // Step 6: Compute confidence score
            await run.BeginAsync(6, "compute-score");
            var confidence = await drService.GetConfidenceAsync(drOperation.Id, ct);
            run.Record("compute-score", WorkflowStepStatus.Completed);

            // Step 7: Destroy ephemeral CELL
            await run.BeginAsync(7, "destroy-ephemeral");
            await cellService.DeleteAsync(ephemeralCellId, ct);
            ephemeralCellId = null;
            run.Record("destroy-ephemeral", WorkflowStepStatus.Completed);

            // Step 8: Generate report
            run.Record("generate-report", WorkflowStepStatus.Completed);

            return await run.SucceedAsync(
                new
                {
                    cellId,
                    confidenceScore = confidence?.ConfidenceScore,
                    testProfile = profile,
                    rtoMinutes = confidence?.RtoAchievedMinutes,
                    rpoMinutes = confidence?.RpoAchievedMinutes
                },
                new
                {
                    cellId,
                    confidenceScore = confidence?.ConfidenceScore,
                    testProfile = profile,
                    rtoAchievedMinutes = confidence?.RtoAchievedMinutes,
                    rpoAchievedMinutes = confidence?.RpoAchievedMinutes,
                    applicationsTested = confidence?.ApplicationsTested,
                    applicationsPassed = confidence?.ApplicationsPassed,
                    findings = confidence?.Findings
                });
        }
        catch (Exception ex)
        {
            return await run.FailAsync(ex);
        }
        finally
        {
            // Destroy the ephemeral CELL if the drill created it but didn't reach its destroy step.
            if (ephemeralCellId is not null)
            {
                var leftover = ephemeralCellId;
                await WorkflowSteps.TryUndoAsync(
                    new($"delete ephemeral CELL {leftover}", c => cellService.DeleteAsync(leftover, c)), logger, WorkflowName);
            }
        }
    }
}
