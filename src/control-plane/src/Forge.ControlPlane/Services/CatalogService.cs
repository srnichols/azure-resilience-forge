using System.Collections.Concurrent;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// In-memory implementation of <see cref="ICatalogService"/> seeded with the four
/// canonical Forge backup partners and a small set of sample modules. The Cosmos-backed implementation is selected
/// outside demo mode and stores the same contract in the `catalogs` container (PK <c>/type</c>).
/// </summary>
public sealed class CatalogService : ICatalogService
{
    private readonly ConcurrentDictionary<string, CapabilityPartner> _partners = new();
    private readonly ConcurrentDictionary<string, CapabilityModule> _modules = new();
    private readonly TimeProvider _time;
    private readonly IPartnerAcrProvisioner _partnerRegistry;

    public CatalogService(TimeProvider timeProvider, IPartnerAcrProvisioner partnerRegistry)
    {
        _time = timeProvider;
        _partnerRegistry = partnerRegistry;
        Seed();
    }

    // ----- Partners -----

    public Task<IEnumerable<CapabilityPartner>> ListPartnersAsync(CancellationToken ct = default)
        => Task.FromResult<IEnumerable<CapabilityPartner>>(_partners.Values
            .OrderBy(p => p.Name)
            .ToList());

    public Task<CapabilityPartner?> GetPartnerAsync(string partnerId, CancellationToken ct = default)
        => Task.FromResult<CapabilityPartner?>(_partners.GetValueOrDefault(partnerId));

    public async Task<CapabilityPartner> RegisterPartnerAsync(string name, string tier, string contactEmail, string? notes, CancellationToken ct = default)
    {
        var partner = CatalogRules.NewPartner(new PartnerRegistration(name, tier, contactEmail, notes), _time.GetUtcNow());

        // Registry access comes first, so a registry that can't take the partner leaves nothing stored.
        await _partnerRegistry.EnsureScopeMapAsync(partner.Id, ct);
        _partners[partner.Id] = partner;
        return partner;
    }

    public Task<CapabilityPartner> SuspendPartnerAsync(string partnerId, CancellationToken ct = default)
        => Task.FromResult(SetPartnerStatus(partnerId, PartnerStatus.Suspended));

    public Task<CapabilityPartner> ReactivatePartnerAsync(string partnerId, CancellationToken ct = default)
        => Task.FromResult(SetPartnerStatus(partnerId, PartnerStatus.Active));

    private CapabilityPartner SetPartnerStatus(string partnerId, string status)
        => _partners.Update(partnerId, p => CatalogRules.WithStatus(p, status), $"Partner '{partnerId}' not found.");

    // ----- Modules -----

    public Task<IEnumerable<CapabilityModule>> ListModulesAsync(string? partnerId = null, CancellationToken ct = default)
    {
        IEnumerable<CapabilityModule> q = _modules.Values;
        if (!string.IsNullOrWhiteSpace(partnerId))
        {
            q = q.Where(m => string.Equals(m.PartnerId, partnerId, StringComparison.Ordinal));
        }
        return Task.FromResult(q
            .OrderByDescending(m => m.SubmittedAt)
            .ToList()
            .AsEnumerable());
    }

    public Task<CapabilityModule?> GetModuleAsync(string moduleId, CancellationToken ct = default)
        => Task.FromResult<CapabilityModule?>(_modules.GetValueOrDefault(moduleId));

    public Task<CapabilityModule> SubmitModuleAsync(
        string partnerId,
        string name,
        string version,
        string kind,
        IReadOnlyList<string> attachmentPoints,
        string? avmRef,
        CancellationToken ct = default)
    {
        var submission = new ModuleSubmission(partnerId, name, version, kind, attachmentPoints, avmRef);
        CatalogRules.Validate(submission);

        if (!_partners.TryGetValue(partnerId, out var partner))
        {
            throw new NotFoundException($"Partner '{partnerId}' not found.");
        }

        var module = CatalogRules.NewModule(partner, submission, _time.GetUtcNow());
        _modules[module.Id] = module;
        return Task.FromResult(module);
    }

    public Task<CapabilityModule> ApproveModuleAsync(string moduleId, string? reviewNotes, CancellationToken ct = default)
        => Task.FromResult(Decide(moduleId, ModuleReviewStatus.Approved, reviewNotes));

    public Task<CapabilityModule> RejectModuleAsync(string moduleId, string reviewNotes, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(reviewNotes);
        return Task.FromResult(Decide(moduleId, ModuleReviewStatus.Rejected, reviewNotes));
    }

    // Two reviewers deciding one module end with one decision, as they do in Cosmos (see CosmosCatalogService):
    // Update repeats the change from whatever another caller stored first, so the second sees the first's decision.
    private CapabilityModule Decide(string moduleId, string decision, string? reviewNotes)
        => _modules.Update(moduleId, m => CatalogRules.Decide(m, decision, reviewNotes, _time.GetUtcNow()), $"Module '{moduleId}' not found.");

    // ----- Seed -----

    private void Seed()
    {
        var litware = new CapabilityPartner
        {
            Id = "ptnr-litware",
            Name = "Litware",
            Tier = "preferred",
            ContactEmail = "partners@litware.com",
            Status = PartnerStatus.Active,
            RegisteredAt = _time.GetUtcNow().AddDays(-120),
            Notes = "Sample backup partner for demos and tests.",
            Brand = new BrandPackage
            {
                ProductName = "Litware Backup",
                ShortName = "Litware",
                PortalName = "Recovery Console",
                Tagline = "Powered by Azure Resilience Forge",
                LogoUrl = "img/partners/litware-logo.svg",
                Palette = new BrandPalette
                {
                    Primary = "#00DD68",
                    Accent = "#00B854",
                    HeaderBackground = "#0D1B14",
                    HeaderForeground = "#FFFFFF",
                    NavBackground = "#0F231A",
                    StatusSuccess = "#00DD68",
                },
            },
        };
        var tailspin = new CapabilityPartner
        {
            Id = "ptnr-tailspin",
            Name = "Tailspin",
            Tier = "preferred",
            ContactEmail = "alliances@tailspin.com",
            Status = PartnerStatus.Active,
            RegisteredAt = _time.GetUtcNow().AddDays(-90),
            Notes = "Sample cyber-recovery partner for demos and tests.",
            Brand = new BrandPackage
            {
                ProductName = "Tailspin Backup",
                ShortName = "Tailspin",
                PortalName = "Cyber Recovery Console",
                Tagline = "Powered by Azure Resilience Forge",
                LogoUrl = "img/partners/tailspin-logo.svg",
                Palette = new BrandPalette
                {
                    Primary = "#00B0F0",        // Tailspin cyan
                    Accent = "#0089BD",         // darker cyan for nav icons
                    HeaderBackground = "#0B0F1F", // near-black indigo
                    HeaderForeground = "#FFFFFF",
                    NavBackground = "#121931",
                    StatusSuccess = "#00C879",
                },
            },
        };
        var proseware = new CapabilityPartner
        {
            Id = "ptnr-proseware",
            Name = "Proseware",
            Tier = "standard",
            ContactEmail = "partners@proseware.com",
            Status = PartnerStatus.Active,
            RegisteredAt = _time.GetUtcNow().AddDays(-60),
            Notes = "Sample multi-cloud backup partner for demos and tests.",
            Brand = new BrandPackage
            {
                ProductName = "Proseware Cloud",
                ShortName = "Proseware",
                PortalName = "Recovery Operations",
                Tagline = "Powered by Azure Resilience Forge",
                LogoUrl = "img/partners/proseware-logo.svg",
                Palette = new BrandPalette
                {
                    Primary = "#00A8B5",        // Proseware teal
                    Accent = "#00858F",         // darker teal
                    HeaderBackground = "#001A2E", // deep navy
                    HeaderForeground = "#FFFFFF",
                    NavBackground = "#002B47",
                    StatusSuccess = "#2FB573",
                },
            },
        };
        var wingtip = new CapabilityPartner
        {
            Id = "ptnr-wingtip",
            Name = "Wingtip",
            Tier = "standard",
            ContactEmail = "alliances@wingtip.com",
            Status = PartnerStatus.Active,
            RegisteredAt = _time.GetUtcNow().AddDays(-45),
            Notes = "Sample backup partner for demos and tests.",
            Brand = new BrandPackage
            {
                ProductName = "Wingtip Backup & Recovery",
                ShortName = "Wingtip",
                PortalName = "Backup & Recovery Console",
                Tagline = "Powered by Azure Resilience Forge",
                LogoUrl = "img/partners/wingtip-logo.svg",
                Palette = new BrandPalette
                {
                    Primary = "#00B336",        // Wingtip green (deeper than Litware neon)
                    Accent = "#008F2A",         // darker forest green
                    HeaderBackground = "#0F1A0F", // near-black with green tint
                    HeaderForeground = "#FFFFFF",
                    NavBackground = "#142918",
                    StatusSuccess = "#00B336",
                },
            },
        };

        foreach (var p in new[] { litware, tailspin, proseware, wingtip })
        {
            _partners[p.Id] = p;
        }

        SeedModule("mod-lit-dataplane", litware.Id, "litware-dataplane", "2.4.1", "data-plane",
            ["onIngest", "onScan", "onRecover"], ModuleReviewStatus.Approved, reviewNotes: "Approved 2026-03-14 — passed reviewer-litware audit.");
        SeedModule("mod-lit-scan", litware.Id, "litware-threatscan", "1.7.0", "scan",
            ["onScan"], ModuleReviewStatus.Approved);
        SeedModule("mod-tai-dataplane", tailspin.Id, "tailspin-dataplane", "1.9.3", "data-plane",
            ["onIngest", "onRecover"], ModuleReviewStatus.Approved);
        SeedModule("mod-tai-runbook", tailspin.Id, "tailspin-runbook-pack", "0.6.2", "runbook",
            ["onRecover"], ModuleReviewStatus.InReview);
        SeedModule("mod-pro-forensic", proseware.Id, "proseware-forensic", "0.4.0", "forensics",
            ["onForensics"], ModuleReviewStatus.Submitted);
        SeedModule("mod-win-dataplane", wingtip.Id, "wingtip-dataplane", "0.9.1", "data-plane",
            ["onIngest"], ModuleReviewStatus.Submitted);
        SeedModule("mod-avm-network", litware.Id, "avm-recovery-network", "0.2.0", "avm",
            ["onProvision"], ModuleReviewStatus.Approved, avmRef: "avm/res/network/virtual-network:0.2.0");
    }

    private void SeedModule(
        string id,
        string partnerId,
        string name,
        string version,
        string kind,
        IReadOnlyList<string> attachmentPoints,
        string status,
        string? avmRef = null,
        string? reviewNotes = null)
    {
        var submittedAt = _time.GetUtcNow().AddDays(-Random.Shared.Next(1, 60));
        DateTimeOffset? reviewedAt = status != ModuleReviewStatus.Submitted ? submittedAt.AddDays(2) : null;
        _modules[id] = new CapabilityModule
        {
            Id = id,
            PartnerId = partnerId,
            Name = name,
            Version = version,
            Kind = kind,
            AttachmentPoints = attachmentPoints,
            AvmRef = avmRef,
            ReviewStatus = status,
            SubmittedAt = submittedAt,
            ReviewedAt = reviewedAt,
            ReviewNotes = reviewNotes,
        };
    }
}
