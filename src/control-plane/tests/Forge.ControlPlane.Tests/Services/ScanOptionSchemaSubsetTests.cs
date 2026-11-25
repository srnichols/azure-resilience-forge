using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The guard behind the closed subset of <see cref="ScanOptionValidator"/>: every descriptor that ships with the app uses
/// only keywords of the subset in its <c>options.schema</c>, and its default options satisfy that schema. A descriptor that
/// needs a new keyword requires an explicit schema change, never a silent gap: without this test, an unknown keyword would simply
/// not be checked.
/// </summary>
public sealed class ScanOptionSchemaSubsetTests
{
    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();

    public static TheoryData<string> DescriptorIds => [.. Catalog.Modules.Select(module => module.Id)];

    [Fact]
    public void TheCatalogHasDescriptorsToCheck() =>
        Assert.NotEmpty(Catalog.Modules);

    [Theory]
    [MemberData(nameof(DescriptorIds))]
    public void Descriptor_UsesOnlyKeywordsOfTheSupportedSubset(string id)
    {
        var module = Catalog.Modules.Single(candidate => candidate.Id == id);

        var issues = ScanOptionValidator.UnsupportedKeywords(module.Options.Schema);

        Assert.True(
            issues.Count == 0,
            string.Join(" ", issues.Select(issue =>
                $"The descriptor '{id}.json' uses the keyword '{issue.Keyword}' at '{issue.Path}' in options.schema ({issue.Message}). ScanOptionValidator does not support it; expand the supported subset explicitly rather than treating the keyword as a silent gap.")));
    }

    [Theory]
    [MemberData(nameof(DescriptorIds))]
    public void Descriptor_DefaultOptionsSatisfyItsOwnSchema(string id)
    {
        var module = Catalog.Modules.Single(candidate => candidate.Id == id);

        var check = ScanOptionValidator.Check(module.Options.Schema, module.Options.Defaults, overrides: null);
        var invalid = module.Options.Defaults.EnumerateObject()
            .Where(option => module.Options.Schema.TryGetProperty("properties", out var properties)
                && properties.TryGetProperty(option.Name, out var schema)
                && ScanOptionValidator.Violation(schema, option.Value) is not null)
            .Select(option => option.Name)
            .ToList();

        Assert.Empty(check.Problems);
        Assert.Empty(invalid);
    }

    [Fact]
    public void ADescriptorThatUsesAKeywordOutsideTheSubset_IsCaughtByNameAndPath()
    {
        using var temp = TempCatalog.WithMutation(root => root["options"]!["schema"]!["properties"]!["maxScanGb"]!["format"] = "int32");
        var module = new ScanCatalogService(temp.Path).Modules.Single();

        var issue = Assert.Single(ScanOptionValidator.UnsupportedKeywords(module.Options.Schema));

        Assert.Equal(("properties.maxScanGb", "format"), (issue.Path, issue.Keyword));
    }
}
