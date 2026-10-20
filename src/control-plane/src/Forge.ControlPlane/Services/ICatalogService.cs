using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Partner and capability-module catalog. Real deployments use <see cref="CosmosCatalogService"/>
/// with the <c>catalogs</c> Cosmos container; demo mode uses <see cref="CatalogService"/>, an
/// in-memory catalog seeded with the four canonical backup partners.
/// </summary>
public interface ICatalogService
{
    /// <summary>Returns every registered partner ordered by partner name.</summary>
    /// <param name="ct">Cancels the request.</param>
    Task<IEnumerable<CapabilityPartner>> ListPartnersAsync(CancellationToken ct = default);

    /// <summary>Returns a partner by id, or <see langword="null"/> when none exists.</summary>
    /// <param name="partnerId">The partner id, such as <c>ptnr-litware</c>.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<CapabilityPartner?> GetPartnerAsync(string partnerId, CancellationToken ct = default);

    /// <summary>Registers an active partner and returns the persisted catalog entry.</summary>
    /// <param name="name">Partner display name.</param>
    /// <param name="tier">Partner tier label.</param>
    /// <param name="contactEmail">Operational contact email for the partner.</param>
    /// <param name="notes">Optional reviewer or onboarding notes.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank.</exception>
    Task<CapabilityPartner> RegisterPartnerAsync(string name, string tier, string contactEmail, string? notes, CancellationToken ct = default);

    /// <summary>
    /// Marks a partner as <c>suspended</c> and returns the updated entry. A suspended partner can't submit new modules;
    /// modules it already submitted can still be reviewed. A partner that is already suspended is returned unchanged.
    /// </summary>
    /// <param name="partnerId">The partner id to suspend.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The partner id does not exist.</exception>
    Task<CapabilityPartner> SuspendPartnerAsync(string partnerId, CancellationToken ct = default);

    /// <summary>Marks a partner as <c>active</c> and returns the updated entry; a partner that is already active is returned unchanged.</summary>
    /// <param name="partnerId">The partner id to reactivate.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The partner id does not exist.</exception>
    Task<CapabilityPartner> ReactivatePartnerAsync(string partnerId, CancellationToken ct = default);

    /// <summary>Returns modules ordered from newest submission to oldest, optionally scoped to one partner.</summary>
    /// <param name="partnerId">Optional partner id to filter by.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<IEnumerable<CapabilityModule>> ListModulesAsync(string? partnerId = null, CancellationToken ct = default);

    /// <summary>Returns a module by id, or <see langword="null"/> when none exists.</summary>
    /// <param name="moduleId">The module id.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<CapabilityModule?> GetModuleAsync(string moduleId, CancellationToken ct = default);

    /// <summary>Submits a module for partner review with status <c>submitted</c>.</summary>
    /// <param name="partnerId">The partner that owns the module.</param>
    /// <param name="name">Module name.</param>
    /// <param name="version">Module version string.</param>
    /// <param name="kind">Module kind, such as <c>data-plane</c>, <c>scan</c>, or <c>avm</c>.</param>
    /// <param name="attachmentPoints">Workflow attachment points where the module can run.</param>
    /// <param name="avmRef">Optional Azure Verified Module reference.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank.</exception>
    /// <exception cref="ArgumentNullException"><paramref name="attachmentPoints"/> is <see langword="null"/>.</exception>
    /// <exception cref="NotFoundException">The partner id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The partner is suspended.</exception>
    Task<CapabilityModule> SubmitModuleAsync(
        string partnerId,
        string name,
        string version,
        string kind,
        IReadOnlyList<string> attachmentPoints,
        string? avmRef,
        CancellationToken ct = default);

    /// <summary>
    /// Approves a module and records optional review notes. A module is decided once: approving one that is already
    /// approved returns it unchanged (the first reviewer's notes stay), and approving a rejected one is refused.
    /// </summary>
    /// <param name="moduleId">The module id to approve.</param>
    /// <param name="reviewNotes">Optional review notes to persist with the decision.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The module id does not exist.</exception>
    /// <exception cref="ConflictException">The module was already rejected, or another reviewer kept changing it.</exception>
    Task<CapabilityModule> ApproveModuleAsync(string moduleId, string? reviewNotes, CancellationToken ct = default);

    /// <summary>
    /// Rejects a module and records required review notes. A module is decided once: rejecting one that is already
    /// rejected returns it unchanged (the first reviewer's notes stay), and rejecting an approved one is refused.
    /// </summary>
    /// <param name="moduleId">The module id to reject.</param>
    /// <param name="reviewNotes">Reviewer notes explaining why the module was rejected.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="reviewNotes"/> is blank.</exception>
    /// <exception cref="NotFoundException">The module id does not exist.</exception>
    /// <exception cref="ConflictException">The module was already approved, or another reviewer kept changing it.</exception>
    Task<CapabilityModule> RejectModuleAsync(string moduleId, string reviewNotes, CancellationToken ct = default);
}
