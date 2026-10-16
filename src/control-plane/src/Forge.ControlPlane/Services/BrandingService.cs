using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Resolves the active portal brand from the partner catalog. Falls back to
/// the Forge default (<see cref="ForgeBrand"/>) when no partner brand is set
/// or when the partner omits branding fields.
/// </summary>
public sealed partial class BrandingService : IBrandingService
{
    private readonly ICatalogService _catalog;
    private readonly IPartnerBrandRepository _brandRepo;
    private readonly ILogger<BrandingService> _log;

    private ResolvedBrand _current;

    public BrandingService(
        ICatalogService catalog,
        IPartnerBrandRepository brandRepo,
        ILogger<BrandingService> log)
    {
        _catalog = catalog;
        _brandRepo = brandRepo;
        _log = log;
        _current = DefaultBrand();
    }

    public ResolvedBrand Current => _current;

    public event Action? OnBrandChanged;

    public async Task SetPartnerBrandAsync(string? partnerId, CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(partnerId))
        {
            ResetToDefault();
            return;
        }

        var partner = await _catalog.GetPartnerAsync(partnerId, cancellationToken);
        if (partner is null)
        {
            LogUnknownPartner(partnerId);
            return;
        }

        // Blob-stored brand override wins; catalog brand is the fallback.
        var blobBrand = await _brandRepo.GetBrandAsync(partnerId, cancellationToken);
        var brand = blobBrand ?? partner.Brand;

        if (brand is null)
        {
            LogPartnerWithoutBrand(partnerId);
            ResetToDefault();
            return;
        }

        _current = Resolve(partner.Id, brand);
        LogPartnerBrandActivated(_current.ProductName, partnerId, blobBrand is null ? "catalog" : "blob");

        OnBrandChanged?.Invoke();
    }

    public void ResetToDefault()
    {
        var wasPartner = _current.IsPartnerBrand;
        _current = DefaultBrand();

        if (wasPartner)
        {
            LogResetToDefault();
            OnBrandChanged?.Invoke();
        }
    }

    /// <summary>
    /// Merge a partner's <see cref="BrandPackage"/> with Forge defaults.
    /// Every null field in the partner package falls back to the default.
    /// </summary>
    private static ResolvedBrand Resolve(string partnerId, BrandPackage brand)
    {
        var palette = brand.Palette;
        return new ResolvedBrand
        {
            ProductName = brand.ProductName ?? ForgeBrand.FullName,
            ShortName = brand.ShortName ?? ForgeBrand.ShortName,
            Tagline = brand.Tagline ?? ForgeBrand.FullName,
            PortalName = brand.PortalName ?? ForgeBrand.PortalName,
            LogoUrl = brand.LogoUrl,
            IconUrl = brand.IconUrl,
            Primary = palette?.Primary ?? "#0078D4",
            Accent = palette?.Accent ?? "#00BCF2",
            HeaderBackground = palette?.HeaderBackground,
            HeaderForeground = palette?.HeaderForeground,
            NavBackground = palette?.NavBackground,
            StatusSuccess = palette?.StatusSuccess,
            StatusWarning = palette?.StatusWarning,
            StatusError = palette?.StatusError,
            IsPartnerBrand = true,
            PartnerId = partnerId,
        };
    }

    private static ResolvedBrand DefaultBrand() => new()
    {
        ProductName = ForgeBrand.FullName,
        ShortName = ForgeBrand.ShortName,
        Tagline = ForgeBrand.FullName,
        PortalName = ForgeBrand.PortalName,
        Primary = "#0078D4",     // Azure blue
        Accent = "#50E6FF",      // Azure cyan accent — pops on dark header
        // Dark header to match the partner brand presentation. The body follows the
        // user's light/dark mode, which MainLayout applies through Fluent's IThemeService.
        HeaderBackground = "#0B0F1A",
        HeaderForeground = "#FFFFFF",
        NavBackground = null,
        IsPartnerBrand = false,
    };

    [LoggerMessage(Level = LogLevel.Warning, Message = "Unknown partner {PartnerId} — keeping current brand")]
    private partial void LogUnknownPartner(string partnerId);

    [LoggerMessage(Level = LogLevel.Information, Message = "Partner {PartnerId} has no brand package — using Forge defaults")]
    private partial void LogPartnerWithoutBrand(string partnerId);

    [LoggerMessage(Level = LogLevel.Information, Message = "Activated partner brand: {ProductName} (partner: {PartnerId}, source: {Source})")]
    private partial void LogPartnerBrandActivated(string productName, string partnerId, string source);

    [LoggerMessage(Level = LogLevel.Information, Message = "Reset to default Forge brand")]
    private partial void LogResetToDefault();
}
