using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>What a caller supplies to register a partner.</summary>
internal sealed record PartnerRegistration(string Name, string Tier, string ContactEmail, string? Notes);

/// <summary>What a partner supplies to submit a module.</summary>
internal sealed record ModuleSubmission(
    string PartnerId,
    string Name,
    string Version,
    string Kind,
    IReadOnlyList<string> AttachmentPoints,
    string? AvmRef);

/// <summary>
/// The catalog's rules, in one place for <see cref="CatalogService"/> and <see cref="CosmosCatalogService"/>:
/// what a partner or module must have, who may submit, and which review changes are allowed. The two services add
/// only how they find and store an item, so the demo catalog can't enforce a rule the real one doesn't.
/// </summary>
internal static class CatalogRules
{
    /// <summary>Checks a registration and returns the active partner it creates.</summary>
    /// <exception cref="ArgumentException">The name, tier or contact email is blank.</exception>
    public static CapabilityPartner NewPartner(PartnerRegistration registration, DateTimeOffset now)
    {
        // The parameter names are the tool arguments' own, which is what a caller's error message should show.
        ArgumentException.ThrowIfNullOrWhiteSpace(registration.Name, "name");
        ArgumentException.ThrowIfNullOrWhiteSpace(registration.Tier, "tier");
        ArgumentException.ThrowIfNullOrWhiteSpace(registration.ContactEmail, "contactEmail");

        return new CapabilityPartner
        {
            Id = NewId("ptnr"),
            Name = registration.Name,
            Tier = registration.Tier,
            ContactEmail = registration.ContactEmail,
            Status = PartnerStatus.Active,
            Notes = registration.Notes,
            RegisteredAt = now,
        };
    }

    /// <summary>The partner with a new status; the same partner when it already has that status.</summary>
    public static CapabilityPartner WithStatus(CapabilityPartner partner, string status) =>
        partner.Status == status ? partner : partner with { Status = status };

    /// <summary>
    /// Checks the arguments of a submission. It runs before the partner is looked up, so a blank argument is
    /// reported whether or not the partner exists.
    /// </summary>
    /// <exception cref="ArgumentException">A required text argument is blank.</exception>
    /// <exception cref="ArgumentNullException">The attachment points are <see langword="null"/>.</exception>
    public static void Validate(ModuleSubmission submission)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(submission.PartnerId, "partnerId");
        ArgumentException.ThrowIfNullOrWhiteSpace(submission.Name, "name");
        ArgumentException.ThrowIfNullOrWhiteSpace(submission.Version, "version");
        ArgumentException.ThrowIfNullOrWhiteSpace(submission.Kind, "kind");
        ArgumentNullException.ThrowIfNull(submission.AttachmentPoints, "attachmentPoints");
    }

    /// <summary>Returns the module a partner submits, waiting for review.</summary>
    /// <exception cref="BusinessRuleException">The partner is suspended.</exception>
    public static CapabilityModule NewModule(CapabilityPartner partner, ModuleSubmission submission, DateTimeOffset now)
    {
        if (partner.Status != PartnerStatus.Active)
        {
            throw new BusinessRuleException($"Partner '{partner.Id}' is {partner.Status} and can't submit modules.");
        }

        return new CapabilityModule
        {
            Id = NewId("mod"),
            PartnerId = partner.Id,
            Name = submission.Name,
            Version = submission.Version,
            Kind = submission.Kind,
            AttachmentPoints = submission.AttachmentPoints,
            AvmRef = submission.AvmRef,
            ReviewStatus = ModuleReviewStatus.Submitted,
            SubmittedAt = now,
        };
    }

    /// <summary>
    /// Returns the module with a reviewer's decision. A module is decided once: the same decision again returns the
    /// module unchanged, so a retry can't overwrite the first reviewer's notes, and the opposite one is refused.
    /// </summary>
    /// <param name="module">The module as it is now.</param>
    /// <param name="decision">Either <see cref="ModuleReviewStatus.Approved"/> or <see cref="ModuleReviewStatus.Rejected"/>.</param>
    /// <param name="reviewNotes">The reviewer's notes.</param>
    /// <param name="now">When the decision is made.</param>
    /// <exception cref="ConflictException">The module was already decided the other way.</exception>
    public static CapabilityModule Decide(CapabilityModule module, string decision, string? reviewNotes, DateTimeOffset now)
    {
        if (module.ReviewStatus == decision)
        {
            return module;
        }

        if (ModuleReviewStatus.IsDecided(module.ReviewStatus))
        {
            throw new ConflictException($"Module '{module.Id}' was already {module.ReviewStatus}.");
        }

        return module with { ReviewStatus = decision, ReviewedAt = now, ReviewNotes = reviewNotes };
    }

    // 12 characters, such as ptnr-1a2b3c4: the format the catalog has always used.
    private static string NewId(string prefix) => $"{prefix}-{Guid.NewGuid():N}"[..12];
}
