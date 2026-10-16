namespace Forge.ControlPlane.Models;

/// <summary>
/// The states of a catalog partner. Both catalog services, the <c>catalog_*</c> tools and the partner pages use
/// exactly these, so a status typed by hand can't drift from what the rules check.
/// </summary>
public static class PartnerStatus
{
    /// <summary>The partner can submit modules.</summary>
    public const string Active = "active";

    /// <summary>The partner can't submit new modules. Modules it already submitted can still be reviewed.</summary>
    public const string Suspended = "suspended";
}

/// <summary>
/// Where a capability module is in review. A module is decided once: <see cref="Approved"/> and
/// <see cref="Rejected"/> are final, and a rejected module is replaced by submitting a new one.
/// </summary>
public static class ModuleReviewStatus
{
    /// <summary>Submitted by the partner and waiting for a reviewer.</summary>
    public const string Submitted = "submitted";

    /// <summary>A reviewer has picked it up but not decided yet.</summary>
    public const string InReview = "in-review";

    /// <summary>A reviewer approved it; final.</summary>
    public const string Approved = "approved";

    /// <summary>A reviewer rejected it; final.</summary>
    public const string Rejected = "rejected";

    /// <summary>Whether a reviewer has already decided a module in this state.</summary>
    public static bool IsDecided(string status) => status is Approved or Rejected;
}
