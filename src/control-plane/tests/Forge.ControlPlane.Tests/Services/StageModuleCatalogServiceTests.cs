using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>The stage fixtures as the test project links them (<c>tests/stage-surfaces/fixtures</c>, Forge.ControlPlane.Tests.csproj).</summary>
internal static class StageFixtures
{
    public static string Root { get; } = Path.Combine(AppContext.BaseDirectory, "StageFixtures");

    /// <summary>The catalog root of the fixtures: <c>scan-engines</c> and <c>stage-modules</c> beside each other, as the PowerShell resolver reads them.</summary>
    public static string Catalog { get; } = Path.Combine(Root, "catalog");

    public static string StageModules { get; } = Path.Combine(Catalog, "stage-modules");

    public static string ScanEngines { get; } = Path.Combine(Catalog, "scan-engines");

    public static string Expected { get; } = Path.Combine(Root, "expected");

    public static string Manifests { get; } = Path.Combine(Root, "manifests");

    /// <summary>The stage-module descriptors of the fixture catalog read straight from their files, never through the service under test.</summary>
    public static IReadOnlyList<(string Stage, string Id, JsonElement Json)> StageDescriptors() =>
    [
        .. Directory.EnumerateDirectories(StageModules)
            .SelectMany(folder => Directory.EnumerateFiles(folder, "*.json").Select(file => (Stage: Path.GetFileName(folder), Id: Path.GetFileNameWithoutExtension(file), Json: ReadFile(file))))
            .OrderBy(descriptor => descriptor.Id, StringComparer.Ordinal),
    ];

    public static IReadOnlyList<(string Id, JsonElement Json)> ScanDescriptors() =>
    [
        .. Directory.EnumerateFiles(ScanEngines, "*.json").Select(file => (Id: Path.GetFileNameWithoutExtension(file), Json: ReadFile(file))).OrderBy(descriptor => descriptor.Id, StringComparer.Ordinal),
    ];

    public static StageModuleCatalogService Service() => new(StageModules, new ScanCatalogService(ScanEngines));

    public static JsonElement ReadFile(string file)
    {
        using var document = JsonDocument.Parse(File.ReadAllBytes(file));
        return document.RootElement.Clone();
    }
}

/// <summary>The descriptors of the repository's catalog, as the test project links them (Forge.ControlPlane.Tests.csproj).</summary>
internal static class StageSourceCatalog
{
    public static string Directory { get; } = Path.Combine(AppContext.BaseDirectory, "StageCatalog", "source");

    public static string StageModules { get; } = Path.Combine(Directory, "stage-modules");

    public static string Scenarios { get; } = Path.Combine(Directory, "scenarios");
}

/// <summary>A folder under the system temp folder that holds stage-module descriptors a test made, and is deleted with it.</summary>
internal sealed class TempStageCatalog : IDisposable
{
    public TempStageCatalog() => Path = System.IO.Directory.CreateTempSubdirectory("stage-catalog-").FullName;

    public string Path { get; }

    /// <summary>A valid descriptor of stage integrity to start from: the fixture's, so no test depends on what a later group changes in the real catalog.</summary>
    public static JsonObject Baseline() =>
        (JsonObject)JsonNode.Parse(File.ReadAllText(System.IO.Path.Combine(StageFixtures.StageModules, "integrity", "filesystem-check.json")))!;

    public string Write(string stage, string id, JsonNode descriptor)
    {
        var folder = System.IO.Path.Combine(Path, stage);
        System.IO.Directory.CreateDirectory(folder);
        var file = System.IO.Path.Combine(folder, id + ".json");
        File.WriteAllText(file, descriptor.ToJsonString());
        return file;
    }

    public void WriteText(string relativePath, string text)
    {
        var file = System.IO.Path.Combine(Path, relativePath);
        System.IO.Directory.CreateDirectory(System.IO.Path.GetDirectoryName(file)!);
        File.WriteAllText(file, text);
    }

    public void Dispose() => System.IO.Directory.Delete(Path, recursive: true);
}

/// <summary>
/// The stage-module catalog: the descriptors of <c>Catalog/stage-modules</c> plus the scan modules of the
/// scan catalog, read once and answered from memory. The expectations come from the descriptor files read with <see cref="JsonDocument"/> and
/// not through the service, so a service that loses or reorders a field fails.
/// </summary>
public sealed class StageModuleCatalogServiceTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static string[] Strings(JsonElement array) => [.. array.EnumerateArray().Select(item => item.GetString()!)];

    private static string[] ExpectedIds() =>
    [
        .. StageFixtures.StageDescriptors().Select(descriptor => descriptor.Id).Concat(StageFixtures.ScanDescriptors().Select(descriptor => descriptor.Id)).Order(StringComparer.Ordinal),
    ];

    // ----- Loading -----

    [Fact]
    public void Constructor_TheFixtureCatalog_HoldsEveryDescriptorOfItsFoldersAndEveryScanModule()
    {
        var catalog = StageFixtures.Service();

        Assert.Equal(ExpectedIds(), catalog.Modules.Select(module => module.Id));
        Assert.Equal(33, catalog.Modules.Count);
        Assert.Equal(4, catalog.Modules.Count(module => module.Stage == "scan"));
        Assert.Equal(["deploy", "functional", "integrity", "protect", "respond", "restore", "scan", "score"], catalog.Modules.Select(module => module.Stage).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal));
    }

    [Fact]
    public void Modules_AreOrderedByIdInOrdinalOrder_AcrossStages()
    {
        var ids = StageFixtures.Service().Modules.Select(module => module.Id).ToArray();

        Assert.Equal(ids.OrderBy(id => id, StringComparer.Ordinal), ids);
    }

    [Fact]
    public async Task ListAsync_NoFilter_ReturnsASummaryOfEveryModuleWithTheFieldsOfItsDescriptor()
    {
        var list = await StageFixtures.Service().ListAsync(ct: Ct);

        Assert.Equal(ExpectedIds(), list.Select(module => module.Id));
        Assert.All(list, module => Assert.IsNotType<StageModuleDetail>(module));
        foreach (var (stage, id, json) in StageFixtures.StageDescriptors())
        {
            var module = list.Single(item => item.Id == id);
            Assert.Equal(stage, module.Stage);
            Assert.Equal(json.GetProperty("displayName").GetString(), module.DisplayName);
            Assert.Equal(json.GetProperty("tier").GetString(), module.Tier);
            Assert.Equal(json.GetProperty("group").GetString(), module.Group);
            Assert.Equal(json.GetProperty("status").GetString(), module.Status);
            Assert.Equal(json.GetProperty("class").GetString(), module.Class);
            Assert.Equal(json.GetProperty("maturity").GetString(), module.Maturity);
            Assert.Equal(json.GetProperty("native").GetBoolean(), module.Native);
            Assert.Equal(Strings(json.GetProperty("appliesTo")), module.AppliesTo);
            Assert.Equal(json.GetProperty("billing").GetProperty("model").GetString(), module.BillingModel);
            Assert.Equal(json.GetProperty("prerequisites").EnumerateArray().Select(p => p.GetProperty("kind").GetString()!).Distinct(StringComparer.Ordinal), module.PrerequisiteKinds);
            foreach (var cellType in new[] { "validation-twin", "recovery-twin-ephemeral", "recovery-twin-persistent", "forensic", "analytics" })
            {
                var expected = json.GetProperty("defaults").GetProperty("byCellType").GetProperty(cellType);
                var actual = module.Defaults[cellType];
                Assert.Equal((expected.GetProperty("enabled").GetBoolean(), expected.GetProperty("mode").GetString(), expected.GetProperty("required").GetBoolean()), (actual.Enabled, actual.Mode, actual.Required));
            }
        }
    }

    [Fact]
    public async Task AScanModule_IsListedAsStageScan_WithTheMaturityTierAndNativeFlagOfThePowerShellCatalog()
    {
        var list = await StageFixtures.Service().ListAsync(stage: "scan", ct: Ct);

        Assert.Equal(StageFixtures.ScanDescriptors().Select(descriptor => descriptor.Id), list.Select(module => module.Id));
        foreach (var (id, json) in StageFixtures.ScanDescriptors())
        {
            var module = list.Single(item => item.Id == id);
            Assert.Equal("scan", module.Stage);
            Assert.Equal(json.GetProperty("priority").GetString(), module.Tier);
            Assert.Equal(json.GetProperty("status").GetString() == "available" ? "ga" : "planned", module.Maturity);
            Assert.True(module.Native);
        }
    }

    [Fact]
    public async Task ListAsync_FiltersByStageMaturityTierAndStatus_AloneAndTogether()
    {
        var catalog = StageFixtures.Service();
        var all = catalog.Modules;

        var protect = await catalog.ListAsync(stage: "protect", ct: Ct);
        Assert.Equal(all.Where(module => module.Stage == "protect").Select(module => module.Id), protect.Select(module => module.Id));
        Assert.NotEmpty(protect);

        foreach (var maturity in new[] { "ga", "preview", "oss", "planned" })
        {
            var listed = await catalog.ListAsync(maturity: maturity, ct: Ct);
            Assert.Equal(all.Where(module => module.Maturity == maturity).Select(module => module.Id), listed.Select(module => module.Id));
            Assert.NotEmpty(listed);
        }

        foreach (var status in new[] { "available", "in-development", "planned" })
        {
            var listed = await catalog.ListAsync(status: status, ct: Ct);
            Assert.Equal(all.Where(module => module.Status == status).Select(module => module.Id), listed.Select(module => module.Id));
            Assert.NotEmpty(listed);
        }

        var tier = await catalog.ListAsync(tier: "P1", ct: Ct);
        Assert.Equal(all.Where(module => module.Tier == "P1").Select(module => module.Id), tier.Select(module => module.Id));

        var combined = await catalog.ListAsync("score", "ga", "P1", "available", Ct);
        Assert.Equal(all.Where(module => module is { Stage: "score", Maturity: "ga", Tier: "P1", Status: "available" }).Select(module => module.Id), combined.Select(module => module.Id));

        // A filter is read as the constants are: any case, surrounding spaces ignored; blank means any.
        var spaced = await catalog.ListAsync(stage: " Protect ", maturity: "GA", tier: "p1", status: " Available", ct: Ct);
        Assert.Equal(all.Where(module => module is { Stage: "protect", Maturity: "ga", Tier: "P1", Status: "available" }).Select(module => module.Id), spaced.Select(module => module.Id));
        Assert.Equal(all.Count, (await catalog.ListAsync(stage: " ", maturity: string.Empty, ct: Ct)).Count);
    }

    [Theory]
    [InlineData("stage", "ninth")]
    [InlineData("maturity", "beta")]
    [InlineData("tier", "P5")]
    [InlineData("status", "retired")]
    public async Task ListAsync_AFilterValueThatIsNotOneOfItsSet_IsRefusedWithTheValidValues(string filter, string value)
    {
        var catalog = StageFixtures.Service();

        var error = await Assert.ThrowsAsync<ArgumentException>(() => catalog.ListAsync(
            stage: filter == "stage" ? value : null,
            maturity: filter == "maturity" ? value : null,
            tier: filter == "tier" ? value : null,
            status: filter == "status" ? value : null,
            ct: Ct));

        Assert.Contains("Valid values:", ServiceErrors.MessageOf(error), StringComparison.Ordinal);
        Assert.Contains(value, ServiceErrors.MessageOf(error), StringComparison.Ordinal);
    }

    [Fact]
    public async Task GetAsync_KnownId_ReturnsTheDescriptorWithEverythingItSays()
    {
        var (stage, id, json) = StageFixtures.StageDescriptors().First(descriptor => descriptor.Json.TryGetProperty("licence", out _));

        var detail = await StageFixtures.Service().GetAsync(id, Ct);

        Assert.Equal(stage, detail.Stage);
        Assert.Equal(json.GetProperty("verdictSource").GetString(), detail.VerdictSource);
        Assert.Equal(json.GetProperty("weight").GetDouble(), detail.Weight);
        Assert.Equal(json.GetProperty("billing").GetProperty("unit").GetString(), detail.Billing.Unit);
        Assert.Equal(json.GetProperty("prerequisites").GetArrayLength(), detail.Prerequisites.Count);
        Assert.Equal(Strings(json.GetProperty("egress")), detail.Egress);
        Assert.Equal(json.GetProperty("identityRoles").GetArrayLength(), detail.IdentityRoles.Count);
        Assert.Equal(Strings(json.GetProperty("docs")), detail.Docs);
        Assert.Equal(json.GetProperty("licence").GetProperty("class").GetString(), detail.Licence!.Class);
        Assert.Equal(json.GetProperty("licence").GetProperty("spdx").GetString(), detail.Licence.Spdx);
        Assert.Equal(json.GetProperty("options").GetProperty("defaults").GetRawText(), detail.Options.Defaults.GetRawText());
    }

    [Fact]
    public async Task GetAsync_ADescriptorWithoutALicence_HasNone_AndTheOptionalListsAreEmpty()
    {
        var (_, id, _) = StageFixtures.StageDescriptors().First(descriptor => !descriptor.Json.TryGetProperty("licence", out _) && !descriptor.Json.TryGetProperty("reasons", out _));

        var detail = await StageFixtures.Service().GetAsync(id, Ct);

        Assert.Null(detail.Licence);
        Assert.Empty(detail.Reasons);
        Assert.Empty(detail.Parity);
        Assert.Null(detail.Replaces);
    }

    [Fact]
    public async Task GetAsync_AScanModule_ReturnsItAsAStageModule()
    {
        var detail = await StageFixtures.Service().GetAsync("defender-storage-scan", Ct);

        Assert.Equal(("scan", "ga", "P1", true), (detail.Stage, detail.Maturity, detail.Tier, detail.Native));
        Assert.Equal(2.0, detail.Weight);
        Assert.Null(detail.Licence);
    }

    [Fact]
    public async Task GetAsync_AnUnknownId_ThrowsNotFound_AndABlankOneIsRefused()
    {
        var catalog = StageFixtures.Service();

        var missing = await Assert.ThrowsAsync<NotFoundException>(() => catalog.GetAsync("no-such-module", Ct));
        Assert.Equal("Stage module 'no-such-module' not found.", missing.Message);
        var unprintable = await Assert.ThrowsAsync<NotFoundException>(() => catalog.GetAsync("bad\u0001id", Ct));
        Assert.DoesNotContain('\u0001', unprintable.Message);
        await Assert.ThrowsAsync<ArgumentException>(() => catalog.GetAsync(" ", Ct));
        await Assert.ThrowsAsync<OperationCanceledException>(() => catalog.GetAsync("defender-ti", new CancellationToken(canceled: true)));
    }

    [Fact]
    public async Task TheInstance_IsImmutable_AndEveryThreadSeesTheSameCatalog()
    {
        var catalog = StageFixtures.Service();
        var expected = catalog.Modules.Select(module => module.Id).ToArray();

        Assert.True(((System.Collections.IList)catalog.Modules).IsReadOnly);
        var inProtect = catalog.Modules.Count(module => module.Stage == "protect");
        var results = await Task.WhenAll(Enumerable.Range(0, 64).Select(index => Task.Run(async () =>
        {
            var list = await catalog.ListAsync(stage: "protect", ct: Ct);
            var one = await catalog.GetAsync(expected[index % expected.Length], Ct);
            return (Count: list.Count, one.Id, Wanted: expected[index % expected.Length]);
        }, Ct)));

        Assert.All(results, result => Assert.Equal(result.Wanted, result.Id));
        Assert.All(results, result => Assert.Equal(inProtect, result.Count));
        Assert.Equal(expected, catalog.Modules.Select(module => module.Id));
    }

    // ----- The catalog the repository ships -----

    [Fact]
    public void FromDefaultDirectory_LoadsTheCopyThatShipsWithTheApp_AndTheScanModulesOfTheScanCatalog()
    {
        var scan = ScanCatalogService.FromDefaultDirectory();

        var shipped = StageModuleCatalogService.FromDefaultDirectory(scan);

        var expected = Directory.EnumerateDirectories(StageSourceCatalog.StageModules)
            .SelectMany(folder => Directory.EnumerateFiles(folder, "*.json")).Select(file => Path.GetFileNameWithoutExtension(file))
            .Concat(scan.Modules.Select(module => module.Id)).Order(StringComparer.Ordinal);
        Assert.Equal(expected, shipped.Modules.Select(module => module.Id));
        Assert.Equal(Path.Combine(AppContext.BaseDirectory, "Catalog", "stage-modules"), StageModuleCatalogService.DefaultDirectory);
    }

    [Fact]
    public void ARootLevelFile_OfTheCatalogFolder_IsNotADescriptor()
    {
        // The repository keeps the canonical registry beside the stage folders; it is copied with them and never read as a module.
        Assert.True(File.Exists(Path.Combine(StageSourceCatalog.StageModules, "canonical-registry.json")));

        using var catalog = new TempStageCatalog();
        catalog.Write("integrity", "filesystem-check", TempStageCatalog.Baseline());
        catalog.WriteText("canonical-registry.json", """{ "schemaVersion": 1 }""");
        catalog.WriteText("README.md", "not a descriptor");

        var service = new StageModuleCatalogService(catalog.Path, new ScanCatalogService(StageFixtures.ScanEngines));

        Assert.Contains(service.Modules, module => module.Id == "filesystem-check");
        Assert.DoesNotContain(service.Modules, module => module.Id == "canonical-registry");
    }

    // ----- A descriptor that is not valid stops the load, with the file's name -----

    public static TheoryData<string, Action<JsonObject>, string> InvalidDescriptors => new()
    {
        { "tier", d => d["tier"] = "P9", "tier must be one of" },
        { "status", d => d["status"] = "retired", "status must be one of" },
        { "maturity", d => d["maturity"] = "beta", "maturity must be one of" },
        { "class", d => d["class"] = "Not A Token", "class must be a lower-case token" },
        { "native", d => d["native"] = "yes", "native must be a boolean" },
        { "stage-member", d => d["stage"] = "respond", "has the stage 'respond', which must equal its folder" },
        { "id-member", d => d["id"] = "other-name", "has the id 'other-name', which must equal its file name" },
        { "displayName", d => d.Remove("displayName"), "displayName is missing" },
        { "weight", d => d["weight"] = -1, "weight must be a number of at least 0" },
        { "defaults", d => d["defaults"]!["byCellType"]!.AsObject().Remove("forensic"), "defaults.byCellType.forensic is missing" },
        { "mode", d => d["defaults"]!["byCellType"]!["analytics"]!["mode"] = "strict", "mode must be one of" },
        { "prerequisites", d => d["prerequisites"] = "none", "prerequisites must be an array" },
        { "licence", d => d["licence"] = new JsonObject { ["spdx"] = "MIT", ["class"] = "free", ["invocation"] = "container" }, "licence.class must be one of" },
    };

    [Theory]
    [MemberData(nameof(InvalidDescriptors))]
    public void Constructor_ADescriptorThatBreaksARule_StopsTheLoadAndNamesTheFile(string name, Action<JsonObject> break_, string expectedPart)
    {
        using var catalog = new TempStageCatalog();
        var descriptor = TempStageCatalog.Baseline();
        break_(descriptor);
        catalog.Write("integrity", "filesystem-check", descriptor);

        var error = Assert.Throws<InvalidOperationException>(() => new StageModuleCatalogService(catalog.Path, new ScanCatalogService(StageFixtures.ScanEngines)));

        Assert.Contains("filesystem-check.json", error.Message, StringComparison.Ordinal);
        Assert.Contains(expectedPart, error.Message, StringComparison.Ordinal);
        Assert.False(string.IsNullOrEmpty(name));
    }

    [Fact]
    public void Constructor_AFileThatIsNotJson_OrNotAnObject_StopsTheLoad()
    {
        using var catalog = new TempStageCatalog();
        catalog.WriteText(Path.Combine("integrity", "broken.json"), "{ not json");
        catalog.WriteText(Path.Combine("integrity", "list.json"), "[]");

        var error = Assert.Throws<InvalidOperationException>(() => new StageModuleCatalogService(catalog.Path, new ScanCatalogService(StageFixtures.ScanEngines)));

        Assert.Contains("'integrity/broken.json' is not valid JSON", error.Message, StringComparison.Ordinal);
        Assert.Contains("'integrity/list.json' must be a JSON object", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void Constructor_AFolderThatNamesNoStage_AnEmptyStageFolder_AndAMissingRoot_AreRefused()
    {
        using var catalog = new TempStageCatalog();
        catalog.Write("integrity", "filesystem-check", TempStageCatalog.Baseline());
        catalog.WriteText(Path.Combine("scan", "x.json"), "{}");
        catalog.WriteText(Path.Combine("elsewhere", "y.json"), "{}");
        Directory.CreateDirectory(Path.Combine(catalog.Path, "respond"));

        var error = Assert.Throws<InvalidOperationException>(() => new StageModuleCatalogService(catalog.Path, new ScanCatalogService(StageFixtures.ScanEngines)));

        Assert.Contains("Unknown stage folder 'scan'", error.Message, StringComparison.Ordinal);
        Assert.Contains("Unknown stage folder 'elsewhere'", error.Message, StringComparison.Ordinal);
        Assert.Contains("'respond' holds no descriptor", error.Message, StringComparison.Ordinal);
        Assert.Throws<InvalidOperationException>(() => new StageModuleCatalogService(Path.Combine(catalog.Path, "missing"), new ScanCatalogService(StageFixtures.ScanEngines)));
        Assert.Throws<ArgumentNullException>(() => new StageModuleCatalogService(catalog.Path, null!));
    }

    [Fact]
    public void Constructor_AnIdUsedTwice_OrByAScanModule_IsRefused()
    {
        using var catalog = new TempStageCatalog();
        var first = TempStageCatalog.Baseline();
        catalog.Write("integrity", "filesystem-check", first);
        var again = TempStageCatalog.Baseline();
        again["id"] = "filesystem-check";
        again["stage"] = "functional";
        catalog.Write("functional", "filesystem-check", again);
        var scanTwin = TempStageCatalog.Baseline();
        scanTwin["id"] = "defender-ti";
        catalog.Write("integrity", "defender-ti", scanTwin);

        var error = Assert.Throws<InvalidOperationException>(() => new StageModuleCatalogService(catalog.Path, new ScanCatalogService(StageFixtures.ScanEngines)));

        Assert.Contains("repeats the id 'filesystem-check'", error.Message, StringComparison.Ordinal);
        Assert.Contains("repeats the id 'defender-ti'", error.Message, StringComparison.Ordinal);
    }
}
