using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for customer lifecycle management and onboarding.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class CustomerTools
{
    [McpServerTool(Name = "customer_list", ReadOnly = true), Description("List customers one page at a time, ordered by id. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when limit is outside 1 to 100 or cursor isn't a nextCursor")]
    public static async Task<McpPage<Customer>> ListCustomers(
        ICustomerService customerService,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope("customer_list"));
        var customers = await customerService.ListAsync(ct);
        return request.Of(customers.OrderBy(customer => customer.Id, StringComparer.Ordinal), "There are no customers yet.");
    }

    [McpServerTool(Name = "customer_get", ReadOnly = true), Description("Get details of a specific customer. Fails with NOT_FOUND when no customer has that id")]
    public static async Task<Customer> GetCustomer(
        ICustomerService customerService,
        [Description("Customer identifier")] string customerId,
        CancellationToken ct = default)
    {
        return await customerService.GetByIdAsync(customerId, ct)
            ?? throw new NotFoundException($"Customer '{customerId}' not found.");
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "customer_create", Destructive = false), Description("Create a new customer record")]
    public static async Task<Customer> CreateCustomer(
        ICustomerService customerService,
        [Description("Customer display name")] string name,
        [Description("Recovery tier: gold, silver, bronze")] string tier,
        [Description("Data residency region: us, eu, uk, apac, au")] string dataResidency,
        [Description("Deployment model: standalone-otc, standalone-ctc, saas-managed")] string deploymentModel,
        [Description("Owner Entra ID user principal name (login), e.g. jane.doe@contoso.com")] string ownerUpn,
        CancellationToken ct = default)
    {
        return await customerService.CreateAsync(name, tier, dataResidency, deploymentModel, ownerUpn, ct);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "customer_onboard", Destructive = false, Idempotent = true), Description("Complete onboarding for an existing customer: assign its CELL and mark it onboarded")]
    public static async Task<Customer> OnboardCustomer(
        ICustomerService customerService,
        [Description("Customer identifier to onboard")] string customerId,
        [Description("Azure region for the customer's CELL. Omit to use the region of the customer's data residency.")] string? region = null,
        CancellationToken ct = default)
    {
        var onboarding = await customerService.OnboardAsync(customerId, region, ct);
        return onboarding.Customer;
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "customer_update", Destructive = true, Idempotent = true), Description("Update customer details (name and/or tier)")]
    public static async Task<Customer> UpdateCustomer(
        ICustomerService customerService,
        [Description("Customer identifier")] string customerId,
        [Description("New customer name (null to keep current)")] string? name = null,
        [Description("New recovery tier (null to keep current)")] string? tier = null,
        CancellationToken ct = default)
    {
        return await customerService.UpdateAsync(customerId, name, tier, ct);
    }
}
