using System.ComponentModel;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>
/// End-to-end incident response workflow:
/// triage → recovery CELL → clean room → restore point → attest → post-recovery attestation → staging gate → report.
/// On failure or cancellation it closes the clean room and deletes a recovery CELL it created; a CELL the
/// caller supplied is never deleted.
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class IncidentResponseWorkflow
{
    private const string WorkflowName = "workflow_incident_response";

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = WorkflowName, Destructive = false)]
    [Description("End-to-end incident response: triage → recovery CELL → activate clean room → select restore point → attest → post-recovery attestation → staging gate → report. Provisions a recovery CELL in `region`, or uses the customer's CELL `cellId`. On failure it closes the clean room and deletes only a CELL it created.")]
    public static async Task<WorkflowResult> Execute(
        ICustomerService customerService,
        ICellService cellService,
        IRecoveryService recoveryService,
        ForgeEventHub eventHub,
        ILogger<IncidentResponseWorkflow> logger,
        [Description("Incident identifier from Sentinel or DART")] string incidentId,
        [Description("Customer identifier")] string customerId,
        [Description("Azure region for a new recovery CELL to host the clean room (" + CellRegions.Names + "). Required unless cellId is given.")] string? region = null,
        [Description("An existing CELL of the customer to host the clean room instead of a new one")] string? cellId = null,
        CancellationToken ct = default)
    {
        using var run = new WorkflowRun(WorkflowName, eventHub, logger, undoesOnFailure: true);
        run.Tag("incident.id", incidentId);

        try
        {
            // Step 1: Triage alert — the incident must belong to a known customer
            await run.BeginAsync(1, "triage-alert");
            _ = await customerService.GetByIdAsync(customerId, ct)
                ?? throw new NotFoundException($"Customer '{customerId}' not found.");
            run.Record("triage-alert", WorkflowStepStatus.Completed);

            // Step 2: Recovery CELL — the caller's CELL, or a new ephemeral recovery CELL in the region
            await run.BeginAsync(2, "prepare-recovery-cell");
            var cell = await PrepareRecoveryCellAsync();
            run.Record("prepare-recovery-cell", cellId is null ? WorkflowStepStatus.Completed : WorkflowStepStatus.ExistingCell);

            // Step 3: Activate clean room
            await run.BeginAsync(3, "activate-clean-room");
            var cleanRoom = await recoveryService.ActivateCleanRoomAsync(
                cell.Id, $"Incident response: {incidentId}", ct);
            run.Undo($"close clean room {cleanRoom.Id}", c => recoveryService.AbortAsync(cleanRoom.Id, c));
            run.Record("activate-clean-room", WorkflowStepStatus.Completed);

            // Step 4: Select restore point
            await run.BeginAsync(4, "select-restore-point");
            await recoveryService.SelectRestorePointAsync(cell.Id, null, ct);
            run.Record("select-restore-point", WorkflowStepStatus.Completed);

            // Step 5: Attest clean room integrity
            await run.BeginAsync(5, "attest");
            await recoveryService.AttestAsync(cleanRoom.Id, ct);
            run.Record("attest", WorkflowStepStatus.Completed);

            // Step 6: Post-recovery attestation (completes the session)
            await run.BeginAsync(6, "post-recovery-attestation");
            await recoveryService.PostRecoveryAttestationAsync(cleanRoom.Id, ct);
            run.Record("post-recovery-attestation", WorkflowStepStatus.Completed);

            // Step 7: Staging gate — verify CELL health
            await run.BeginAsync(7, "staging-gate");
            var health = await cellService.AssessHealthAsync(cell.Id, ct);
            var stagingPassed = health.Overall >= 80.0;
            run.Record("staging-gate", stagingPassed ? WorkflowStepStatus.Completed : WorkflowStepStatus.Failed);

            // Step 8: Generate report
            run.Record("generate-report", WorkflowStepStatus.Completed);

            return await run.SucceedAsync(
                new { incidentId, customerId, cellId = cell.Id, stagingPassed },
                new
                {
                    incidentId,
                    customerId,
                    cellId = cell.Id,
                    cellCreated = cellId is null,
                    sessionId = cleanRoom.Id,
                    stagingPassed,
                    healthScore = health.Overall
                });
        }
        catch (Exception ex)
        {
            return await run.FailAsync(ex, ("incidentId", incidentId));
        }

        // The caller's CELL (which must be the customer's), or a new recovery CELL that rollback deletes.
        async Task<Cell> PrepareRecoveryCellAsync()
        {
            if (cellId is not null)
            {
                var existing = await cellService.GetByIdAsync(cellId, ct)
                    ?? throw new NotFoundException($"Cell '{cellId}' not found.");
                return existing.CustomerId == customerId
                    ? existing
                    : throw new BusinessRuleException($"Cell '{cellId}' belongs to customer '{existing.CustomerId}', not '{customerId}'.");
            }

            if (string.IsNullOrWhiteSpace(region))
            {
                throw new ArgumentException("Give either region (for a new recovery CELL) or cellId (an existing CELL).", nameof(region));
            }

            var created = await cellService.CreateAsync(customerId, region, CellType.RecoveryTwinEphemeral, CellSizes.Standard, ct);
            run.Undo($"delete CELL {created.Id}", c => cellService.DeleteAsync(created.Id, c));
            return created;
        }
    }
}
