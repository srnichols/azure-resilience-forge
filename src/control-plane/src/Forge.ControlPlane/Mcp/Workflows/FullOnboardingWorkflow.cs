using System.ComponentModel;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Workflows;

/// <summary>
/// End-to-end customer onboarding workflow:
/// check capacity → create customer → onboard (one CELL) → configure plugins → test connection → smoke test → report.
/// On failure or cancellation it removes the plugin, CELL and customer it created.
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class FullOnboardingWorkflow
{
    private const string WorkflowName = "workflow_full_onboarding";

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = WorkflowName, Destructive = false)]
    [Description("End-to-end customer onboarding: check capacity → create customer → onboard with one CELL → configure plugins → test connection → smoke test → report. On failure it removes everything it created.")]
    public static async Task<WorkflowResult> Execute(
        ICustomerService customerService,
        ICellService cellService,
        IPluginService pluginService,
        ForgeEventHub eventHub,
        ILogger<FullOnboardingWorkflow> logger,
        [Description("Customer display name")] string name,
        [Description("Customer domain (e.g., contoso.com)")] string domain,
        [Description("Azure region for CELL placement: " + CellRegions.Names)] string region,
        [Description("Recovery tier (Gold, Silver, Bronze)")] string tier = "Silver",
        [Description("Data residency requirement (us, eu, uk, apac, au)")] string dataResidency = "us",
        [Description("Deployment model (standalone-otc, standalone-ctc, saas-managed)")] string deploymentModel = "saas-managed",
        [Description("Owner Entra ID UPN (login); defaults to admin@{domain}")] string ownerUpn = "",
        CancellationToken ct = default)
    {
        using var run = new WorkflowRun(WorkflowName, eventHub, logger, undoesOnFailure: true);

        try
        {
            // Step 1: Check regional capacity. A full region isn't fatal: the CELL then goes to the paired region.
            await run.BeginAsync(1, "check-capacity");
            var capacity = await cellService.GetCapacityAsync(region, ct);
            run.Record("check-capacity", capacity.Available > 0 ? WorkflowStepStatus.Completed : WorkflowStepStatus.RegionFull);

            // Step 2: Create customer
            await run.BeginAsync(2, "create-customer");
            var owner = string.IsNullOrWhiteSpace(ownerUpn) ? $"admin@{domain}" : ownerUpn;
            var customer = await customerService.CreateAsync(name, tier, dataResidency, deploymentModel, owner, ct);
            run.Undo($"delete customer {customer.Id}", c => customerService.DeleteAsync(customer.Id, c));
            run.Record("create-customer", WorkflowStepStatus.Completed);

            // Step 3: Onboard — assigns the customer's one CELL
            await run.BeginAsync(3, "provision-cell");
            var cell = (await customerService.OnboardAsync(customer.Id, region, ct)).Cell;
            run.Undo($"delete CELL {cell.Id}", c => cellService.DeleteAsync(cell.Id, c));
            run.Record("provision-cell", WorkflowStepStatus.Completed);

            // Step 4: Configure default plugin pipeline
            await run.BeginAsync(4, "configure-plugins");
            var plugin = await pluginService.RegisterAsync(cell.Id, PartnerKeys.Litware, PluginStage.Ingest, ct);
            run.Undo($"unregister plugin {plugin.Id}", c => pluginService.UnregisterAsync(plugin.Id, c));
            run.Record("configure-plugins", WorkflowStepStatus.Completed);

            // Step 5: Test plugin connection
            await run.BeginAsync(5, "test-connection");
            await pluginService.TestConnectionAsync(plugin.Id, ct);
            run.Record("test-connection", WorkflowStepStatus.Completed);

            // Step 6: Smoke test — verify CELL health
            await run.BeginAsync(6, "smoke-test");
            var health = await cellService.AssessHealthAsync(cell.Id, ct);
            run.Record("smoke-test", health.Overall >= 80.0 ? WorkflowStepStatus.Completed : WorkflowStepStatus.Degraded);

            // Step 7: Generate report
            run.Record("generate-report", WorkflowStepStatus.Completed);

            return await run.SucceedAsync(new { customerId = customer.Id, cellId = cell.Id, tier, region = cell.Region, healthScore = health.Overall });
        }
        catch (Exception ex)
        {
            return await run.FailAsync(ex);
        }
    }
}
