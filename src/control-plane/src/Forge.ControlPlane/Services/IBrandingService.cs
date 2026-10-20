using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Resolves the active brand for the portal. When a partner provides a
/// <see cref="BrandPackage"/> as part of their plugin registration, the
/// portal skins itself accordingly. Partners that omit branding get the
/// default Forge brand.
/// </summary>
public interface IBrandingService
{
    /// <summary>The currently active resolved brand.</summary>
    ResolvedBrand Current { get; }

    /// <summary>
    /// Switch the active brand to the given partner's brand. A null or blank id resets to the
    /// default; an unknown partner leaves the current brand in place.
    /// </summary>
    /// <param name="partnerId">The partner whose brand should be activated, or <see langword="null"/> to reset.</param>
    /// <param name="cancellationToken">Cancels catalog and brand package lookups.</param>
    Task SetPartnerBrandAsync(string? partnerId, CancellationToken cancellationToken = default);

    /// <summary>Reset to the Forge default brand.</summary>
    void ResetToDefault();

    /// <summary>Raised when the active brand changes.</summary>
    event Action? OnBrandChanged;
}

/// <summary>
/// Fully resolved brand with no nulls — every field has a value, either from
/// the partner's <see cref="BrandPackage"/> or from the Forge defaults.
/// </summary>
public record ResolvedBrand
{
    /// <summary>Display name shown in product-level headings.</summary>
    public required string ProductName { get; init; }

    /// <summary>Short product label for compact UI surfaces.</summary>
    public required string ShortName { get; init; }

    /// <summary>Brand tagline shown where a secondary label is useful.</summary>
    public required string Tagline { get; init; }

    /// <summary>Name displayed in the portal shell.</summary>
    public required string PortalName { get; init; }

    /// <summary>Optional logo image URL supplied by the partner brand.</summary>
    public string? LogoUrl { get; init; }

    /// <summary>Optional icon image URL supplied by the partner brand.</summary>
    public string? IconUrl { get; init; }

    /// <summary>Primary brand color as a CSS color value.</summary>
    public required string Primary { get; init; }

    /// <summary>Accent brand color as a CSS color value.</summary>
    public required string Accent { get; init; }

    /// <summary>Optional header background color as a CSS color value.</summary>
    public string? HeaderBackground { get; init; }

    /// <summary>Optional header foreground color as a CSS color value.</summary>
    public string? HeaderForeground { get; init; }

    /// <summary>Optional navigation background color as a CSS color value.</summary>
    public string? NavBackground { get; init; }

    /// <summary>Optional success status color as a CSS color value.</summary>
    public string? StatusSuccess { get; init; }

    /// <summary>Optional warning status color as a CSS color value.</summary>
    public string? StatusWarning { get; init; }

    /// <summary>Optional error status color as a CSS color value.</summary>
    public string? StatusError { get; init; }

    /// <summary>True when a partner brand is active (not the Forge default).</summary>
    public bool IsPartnerBrand { get; init; }

    /// <summary>Partner id when a partner brand is active.</summary>
    public string? PartnerId { get; init; }
}
