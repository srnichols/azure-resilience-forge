using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>
/// MCP tools for the partner + capability-module catalog.
/// Backed by <see cref="ICatalogService"/> — Cosmos in production, in-memory in development.
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class CatalogTools
{
    // ----- Partners -----

    [McpServerTool(Name = "catalog_list_partners", ReadOnly = true), Description("List registered capability partners (Litware, Tailspin, Proseware, Wingtip, etc.) one page at a time, ordered by id. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when limit is outside 1 to 100 or cursor isn't a nextCursor.")]
    public static async Task<McpPage<CapabilityPartner>> ListPartners(
        ICatalogService catalogService,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope("catalog_list_partners"));
        var partners = await catalogService.ListPartnersAsync(ct);
        return request.Of(partners.OrderBy(partner => partner.Id, StringComparer.Ordinal), "There are no registered partners yet.");
    }

    [McpServerTool(Name = "catalog_get_partner", ReadOnly = true), Description("Get a single capability partner by id (e.g. ptnr-litware). Fails with NOT_FOUND when no partner has that id.")]
    public static async Task<CapabilityPartner> GetPartner(
        ICatalogService catalogService,
        [Description("Partner id (e.g. ptnr-litware).")] string partnerId,
        CancellationToken ct = default)
    {
        return await catalogService.GetPartnerAsync(partnerId, ct)
            ?? throw new NotFoundException($"Partner '{partnerId}' not found.");
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "catalog_register_partner", Destructive = false), Description("Register a new capability partner and create its per-partner container registry scope map. Fails with BUSINESS_RULE when the environment has no Premium container registry configured for partner scope maps (nothing is registered then). Requires platform.admin role.")]
    public static async Task<CapabilityPartner> RegisterPartner(
        ICatalogService catalogService,
        [Description("Partner display name.")] string name,
        [Description("Tier — 'preferred' or 'standard'.")] string tier,
        [Description("Primary partnerships contact email.")] string contactEmail,
        [Description("Optional notes for the registration record. Omit for none.")] string? notes = null,
        CancellationToken ct = default)
    {
        return await catalogService.RegisterPartnerAsync(name, tier, contactEmail, notes, ct);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "catalog_suspend_partner", Destructive = true, Idempotent = true), Description("Suspend a partner. A suspended partner can't submit new modules (catalog_submit_module fails with BUSINESS_RULE); modules it already submitted can still be reviewed. Suspending a suspended partner changes nothing. Fails with NOT_FOUND when no partner has that id. Requires platform.admin role.")]
    public static async Task<CapabilityPartner> SuspendPartner(
        ICatalogService catalogService,
        [Description("Partner id to suspend.")] string partnerId,
        CancellationToken ct = default)
    {
        return await catalogService.SuspendPartnerAsync(partnerId, ct);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "catalog_reactivate_partner", Destructive = false, Idempotent = true), Description("Reactivate a previously suspended partner. Reactivating an active partner changes nothing. Fails with NOT_FOUND when no partner has that id. Requires platform.admin role.")]
    public static async Task<CapabilityPartner> ReactivatePartner(
        ICatalogService catalogService,
        [Description("Partner id to reactivate.")] string partnerId,
        CancellationToken ct = default)
    {
        return await catalogService.ReactivatePartnerAsync(partnerId, ct);
    }

    // ----- Modules -----

    [McpServerTool(Name = "catalog_list_modules", ReadOnly = true), Description("List capability modules one page at a time, ordered by id, optionally only those of one partner. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when limit is outside 1 to 100 or cursor isn't a nextCursor.")]
    public static async Task<McpPage<CapabilityModule>> ListModules(
        ICatalogService catalogService,
        [Description("Optional partner id to filter (null = all modules).")] string? partnerId = null,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope("catalog_list_modules", partnerId));
        var modules = await catalogService.ListModulesAsync(partnerId, ct);
        return request.Of(
            modules.OrderBy(module => module.Id, StringComparer.Ordinal),
            string.IsNullOrEmpty(partnerId) ? "There are no modules yet." : $"There are no modules for partner '{partnerId}'. Omit partnerId to list every module.");
    }

    [McpServerTool(Name = "catalog_get_module", ReadOnly = true), Description("Get a single capability module by id (e.g. mod-lit-dataplane). Fails with NOT_FOUND when no module has that id.")]
    public static async Task<CapabilityModule> GetModule(
        ICatalogService catalogService,
        [Description("Module id (e.g. mod-lit-dataplane).")] string moduleId,
        CancellationToken ct = default)
    {
        return await catalogService.GetModuleAsync(moduleId, ct)
            ?? throw new NotFoundException($"Module '{moduleId}' not found.");
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "catalog_submit_module", Destructive = false), Description("Submit a new capability module for review. Module starts in 'submitted' status. Fails with NOT_FOUND when the partner doesn't exist and with BUSINESS_RULE when the partner is suspended.")]
    public static async Task<CapabilityModule> SubmitModule(
        ICatalogService catalogService,
        [Description("Owning partner id (must be active).")] string partnerId,
        [Description("Module name (e.g. litware-dataplane).")] string name,
        [Description("SemVer version (e.g. 2.4.1).")] string version,
        [Description("Module kind — data-plane | scan | forensics | runbook | avm.")] string kind,
        [Description("Attachment points (e.g. ['onIngest','onScan','onRecover']).")] string[] attachmentPoints,
        [Description("Optional Azure Verified Module reference (e.g. avm/res/network/virtual-network:0.2.0). Omit for none.")] string? avmRef = null,
        CancellationToken ct = default)
    {
        return await catalogService.SubmitModuleAsync(partnerId, name, version, kind, attachmentPoints, avmRef, ct);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "catalog_approve_module", Destructive = false, Idempotent = true), Description("Approve a submitted capability module after reviewer agent sign-off. A module is decided once: approving one that is already approved returns it unchanged, and approving a rejected one fails with CONFLICT. Fails with NOT_FOUND when no module has that id. Requires platform.admin role.")]
    public static async Task<CapabilityModule> ApproveModule(
        ICatalogService catalogService,
        [Description("Module id to approve.")] string moduleId,
        [Description("Optional reviewer notes captured on the audit trail. Omit for none.")] string? reviewNotes = null,
        CancellationToken ct = default)
    {
        return await catalogService.ApproveModuleAsync(moduleId, reviewNotes, ct);
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "catalog_reject_module", Destructive = true, Idempotent = true), Description("Reject a submitted capability module. Reviewer notes are required for the audit trail. A module is decided once: rejecting one that is already rejected returns it unchanged, and rejecting an approved one fails with CONFLICT. Fails with NOT_FOUND when no module has that id.")]
    public static async Task<CapabilityModule> RejectModule(
        ICatalogService catalogService,
        [Description("Module id to reject.")] string moduleId,
        [Description("Reviewer notes (required) — captured on the audit trail.")] string reviewNotes,
        CancellationToken ct = default)
    {
        return await catalogService.RejectModuleAsync(moduleId, reviewNotes, ct);
    }
}
