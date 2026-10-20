using Forge.ControlPlane.Components;
using Microsoft.AspNetCore.Components;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// Verifies <see cref="CacheSafeImportMap"/> versions only the JavaScript modules the build
/// does not fingerprint, and keeps the framework's fingerprinted mappings.
/// </summary>
public class CacheSafeImportMapTests
{
    private const string Initializer = "_content/Lib/Lib.lib.module.js";

    private static ResourceAsset Asset(string url, params (string Name, string Value)[] properties) =>
        new(url, properties.Select(p => new ResourceAssetProperty(p.Name, p.Value)).ToList());

    private static IReadOnlyDictionary<string, string> Imports(ImportMapDefinition map) =>
        map.Imports ?? throw new InvalidOperationException("Import map has no imports.");

    private static IReadOnlyDictionary<string, string> ImportsFor(string buildVersion, params ResourceAsset[] assets) =>
        Imports(CacheSafeImportMap.Build(new ResourceAssetCollection(assets), buildVersion));

    [Fact]
    public void Build_VersionsUnfingerprintedModuleByBuild()
    {
        var imports = ImportsFor("build1", Asset(Initializer));

        Assert.Equal($"./{Initializer}?v=build1", imports[$"./{Initializer}"]);
    }

    [Fact]
    public void Build_NewBuildProducesNewUrl()
    {
        var before = ImportsFor("build1", Asset(Initializer));
        var after = ImportsFor("build2", Asset(Initializer));

        Assert.NotEqual(before[$"./{Initializer}"], after[$"./{Initializer}"]);
    }

    [Fact]
    public void Build_DefaultBuildVersionIsStableWithinABuild()
    {
        var assets = new ResourceAssetCollection([Asset(Initializer)]);

        var first = Imports(CacheSafeImportMap.Build(assets))[$"./{Initializer}"];
        var second = Imports(CacheSafeImportMap.Build(assets))[$"./{Initializer}"];

        Assert.Equal(first, second);
        Assert.StartsWith($"./{Initializer}?v=", first);
    }

    [Fact]
    public void Build_KeepsFingerprintedMappingForModuleWithFingerprintedTwin()
    {
        var imports = ImportsFor(
            "build1",
            Asset("_framework/blazor.web.abc123.js", ("label", "_framework/blazor.web.js")),
            Asset("_framework/blazor.web.js"));

        Assert.Equal("./_framework/blazor.web.abc123.js", imports["./_framework/blazor.web.js"]);
    }

    [Fact]
    public void Build_SkipsNonScriptAssets()
    {
        var imports = ImportsFor("build1", Asset("css/site.css"), Asset($"{Initializer}.gz"));

        Assert.Empty(imports);
    }
}
