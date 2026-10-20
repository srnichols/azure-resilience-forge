using Microsoft.AspNetCore.Components;

namespace Forge.ControlPlane.Components;

/// <summary>
/// Builds the page import map: the framework's fingerprinted module URLs, plus a build-versioned
/// URL for each JavaScript module the build does not fingerprint (such as a component library's JS
/// initializer, which Blazor imports by its plain URL).
/// </summary>
/// <remarks>
/// Releases served before <c>MapStaticAssets</c> sent no Cache-Control header, so browsers may hold
/// an older copy of those modules under heuristic freshness. Versioning the URL per build makes each
/// release fetch its own copy instead of pairing new components with stale JavaScript.
/// </remarks>
public static class CacheSafeImportMap
{
    private const string LabelProperty = "label";

    // Deterministic builds derive the module version ID from the compilation inputs, including the
    // referenced package assembly versions, so it changes whenever the build does.
    private static readonly string CurrentBuildVersion =
        typeof(CacheSafeImportMap).Assembly.ManifestModule.ModuleVersionId.ToString("N");

    public static ImportMapDefinition Build(ResourceAssetCollection assets) => Build(assets, CurrentBuildVersion);

    public static ImportMapDefinition Build(ResourceAssetCollection assets, string buildVersion)
    {
        ArgumentNullException.ThrowIfNull(assets);
        ArgumentException.ThrowIfNullOrWhiteSpace(buildVersion);

        var fingerprintedLabels = assets
            .Select(FindLabel)
            .OfType<string>()
            .ToHashSet(StringComparer.Ordinal);

        var versionedImports = assets
            .Where(asset => IsJavaScript(asset.Url)
                && FindLabel(asset) is null
                && !fingerprintedLabels.Contains(asset.Url))
            .Select(asset => asset.Url)
            .Distinct(StringComparer.Ordinal)
            .ToDictionary(
                url => $"./{url}",
                url => $"./{url}?v={Uri.EscapeDataString(buildVersion)}",
                StringComparer.Ordinal);

        return ImportMapDefinition.Combine(
            ImportMapDefinition.FromResourceCollection(assets),
            new ImportMapDefinition(versionedImports, scopes: null, integrity: null));
    }

    private static bool IsJavaScript(string url) =>
        url.EndsWith(".js", StringComparison.OrdinalIgnoreCase)
        || url.EndsWith(".mjs", StringComparison.OrdinalIgnoreCase);

    private static string? FindLabel(ResourceAsset asset) =>
        asset.Properties?.FirstOrDefault(p => p.Name.Equals(LabelProperty, StringComparison.OrdinalIgnoreCase))?.Value;
}
