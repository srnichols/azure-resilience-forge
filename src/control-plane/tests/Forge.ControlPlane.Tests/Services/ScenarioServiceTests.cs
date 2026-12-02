using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>A folder under the system temp folder that holds the scenario templates a test made, and is deleted with it.</summary>
internal sealed class TempScenarioCatalog : IDisposable
{
    public TempScenarioCatalog() => Path = Directory.CreateTempSubdirectory("scenario-catalog-").FullName;

    public string Path { get; }

    /// <summary>A valid template to start from, over modules of the fixture catalog, so no test depends on what a later group changes in the seeds.</summary>
    public static JsonObject Baseline() => (JsonObject)JsonNode.Parse("""
        {
          "id": "own-scenario",
          "title": "Own scenario",
          "purpose": "A scenario a test made.",
          "appliesTo": ["validation-twin"],
          "stages": { "protect": { "modules": { "restore-readiness": { "enabled": true, "mode": "advisory" } } } },
          "defaults": {},
          "docs": []
        }
        """)!;

    public string Write(string id, JsonNode template) => WriteText(id + ".json", template.ToJsonString());

    public string WriteText(string fileName, string text)
    {
        var file = System.IO.Path.Combine(Path, fileName);
        File.WriteAllText(file, text);
        return file;
    }

    public void Dispose() => Directory.Delete(Path, recursive: true);
}

/// <summary>
/// The scenario service: the templates that ship with the app, read once and checked against the schema rules and
/// the stage-module catalog, and the resolutions that need a stored manifest. The expectations come from the template files read with
/// <see cref="JsonDocument"/> and not through the service, and a resolution is compared with the golden of the PowerShell resolver.
/// </summary>
public sealed class ScenarioServiceTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static readonly JsonSerializerOptions Web = new(JsonSerializerDefaults.Web);

    private static ScenarioService Service(string? directory = null, Func<IManifestService>? manifests = null)
    {
        var catalog = StageFixtures.Service();
        var profiles = new StageProfileResolver(catalog, new ScanCatalogService(StageFixtures.ScanEngines));
        return new ScenarioService(
            directory ?? StageSourceCatalog.Scenarios,
            catalog,
            new ScenarioResolver(catalog, profiles),
            profiles,
            manifests ?? (() => throw new InvalidOperationException("No manifest service was supplied.")));
    }

    private static (Func<IManifestService> Factory, Mock<IManifestService> Mock) Manifests(string manifestId, string? yaml)
    {
        var mock = new Mock<IManifestService>(MockBehavior.Strict);
        mock.Setup(service => service.GetByIdAsync(manifestId, It.IsAny<CancellationToken>()))
            .ReturnsAsync(new Manifest { Id = manifestId, CustomerId = "cust-1", Name = "A manifest", Version = "1.0.0", TemplateType = "custom", YamlContent = yaml });
        mock.Setup(service => service.GetByIdAsync(It.Is<string>(id => id != manifestId), It.IsAny<CancellationToken>())).ReturnsAsync((Manifest?)null);
        return (() => mock.Object, mock);
    }

    // The manifests of the fixtures are JSON, and JSON is YAML, so the text of a fixture is a manifest the control plane's own store could hold.
    private static string ManifestText(string name) => File.ReadAllText(Path.Combine(StageFixtures.Manifests, name + ".json"));

    private static string[] SeedIds() => [.. Directory.EnumerateFiles(StageSourceCatalog.Scenarios, "*.json").Select(file => Path.GetFileNameWithoutExtension(file)).Order(StringComparer.Ordinal)];

    private static string Refusal(Exception exception) => ServiceErrors.MessageOf(exception);

    // ----- Listing and getting -----

    [Fact]
    public async Task ListAsync_ReturnsTheFiveSeedsOrderedById_WithWhatEachFileSays()
    {
        var list = await Service().ListAsync(Ct);

        Assert.Equal(SeedIds(), list.Select(item => item.Id));
        Assert.Equal(5, list.Count);
        foreach (var item in list)
        {
            var file = StageFixtures.ReadFile(Path.Combine(StageSourceCatalog.Scenarios, item.Id + ".json"));
            var stages = file.GetProperty("stages");
            Assert.Equal(file.GetProperty("title").GetString(), item.Title);
            Assert.Equal(file.GetProperty("purpose").GetString(), item.Purpose);
            Assert.Equal(file.GetProperty("appliesTo").EnumerateArray().Select(value => value.GetString()), item.AppliesTo);
            Assert.Equal(StageNames.All.Where(stage => stages.TryGetProperty(stage, out _)), item.Stages);
            Assert.Equal(stages.EnumerateObject().Sum(stage => stage.Value.GetProperty("modules").EnumerateObject().Count()), item.ModuleCount);
        }
    }

    [Fact]
    public async Task GetAsync_ReturnsEveryEntryOrderedByStageThenId_AndTheDefaultsAndDocs()
    {
        var template = await Service().GetAsync("ransomware-response", Ct);

        var file = StageFixtures.ReadFile(Path.Combine(StageSourceCatalog.Scenarios, "ransomware-response.json"));
        var expected = StageNames.All
            .Where(stage => file.GetProperty("stages").TryGetProperty(stage, out _))
            .SelectMany(stage => file.GetProperty("stages").GetProperty(stage).GetProperty("modules").EnumerateObject().OrderBy(module => module.Name, StringComparer.Ordinal).Select(module => (Stage: stage, module.Name, Entry: module.Value)))
            .ToArray();
        Assert.Equal(expected.Select(item => (item.Stage, item.Name)), template.Entries.Select(entry => (entry.Stage, entry.Id)));
        Assert.Equal(expected.Select(item => item.Entry.GetRawText()), template.Entries.Select(entry => entry.Entry.GetRawText()));
        Assert.Equal(("ransomware-response", "Ransomware response"), (template.Id, template.Title));
        Assert.Equal([ScanCellTypes.RecoveryTwinEphemeral, ScanCellTypes.Forensic], template.AppliesTo);
        Assert.Null(template.Defaults.ScheduleFrequency);
        Assert.Equal(ScenarioTierPreferences.Vault, template.Defaults.TierPreference);
        Assert.Equal(file.GetProperty("docs").EnumerateArray().Select(value => value.GetString()), template.Docs);
    }

    [Fact]
    public async Task GetAsync_AnUnknownIdIsNotFound_AndAnIdThatIsNoIdentifierIsRefusedByName()
    {
        var service = Service();

        var missing = await Assert.ThrowsAsync<NotFoundException>(() => service.GetAsync("no-such-scenario", Ct));
        Assert.Equal("Scenario 'no-such-scenario' not found.", missing.Message);
        var unprintable = await Assert.ThrowsAsync<ArgumentException>(() => service.GetAsync("bad\u0001id", Ct));
        Assert.Equal("scenarioId", unprintable.ParamName);
        var blank = await Assert.ThrowsAsync<ArgumentException>(() => service.GetAsync(" ", Ct));
        Assert.Equal("scenarioId", blank.ParamName);
        await Assert.ThrowsAsync<OperationCanceledException>(() => service.GetAsync("ransomware-response", new CancellationToken(canceled: true)));
    }

    [Fact]
    public async Task AnEmptyFolder_HoldsNoScenario_AndAMissingFolderStopsTheStart()
    {
        using var folder = new TempScenarioCatalog();

        Assert.Empty(await Service(folder.Path).ListAsync(Ct));
        var missing = Assert.Throws<InvalidOperationException>(() => Service(Path.Combine(folder.Path, "nowhere")));
        Assert.Contains("the folder", missing.Message, StringComparison.Ordinal);
        Assert.Contains("does not exist", missing.Message, StringComparison.Ordinal);
    }

    // ----- What a template must satisfy to be loaded -----

    private static readonly Dictionary<string, (Action<JsonObject> Mutate, string Fragment)> Invalid = new(StringComparer.Ordinal)
    {
        ["an unknown member of the template"] = (template => template["extra"] = 1, "unknown member 'extra'"),
        ["a missing purpose"] = (template => template.Remove("purpose"), "purpose is required"),
        ["an id that is no scenario id"] = (template => template["id"] = "Own Scenario", "id must be"),
        ["a title longer than 256 characters"] = (template => template["title"] = new string('t', 257), "title must be"),
        ["a title with a space at its start"] = (template => template["title"] = " Own scenario", "title must be"),
        ["a purpose with a control character"] = (template => template["purpose"] = "bell\u0007", "purpose must be"),
        ["a purpose longer than 1024 characters"] = (template => template["purpose"] = new string('p', 1025), "purpose must be"),
        ["no CELL type"] = (template => template["appliesTo"] = new JsonArray(), "appliesTo must list"),
        ["a CELL type twice"] = (template => template["appliesTo"] = new JsonArray("forensic", "forensic"), "appliesTo must list"),
        ["an unknown CELL type"] = (template => template["appliesTo"] = new JsonArray("mainframe"), "appliesTo[0] 'mainframe' is not a CELL type"),
        ["no stage"] = (template => template["stages"] = new JsonObject(), "stages must have 1 to 8 stages"),
        ["an unknown stage"] = (template => template["stages"] = new JsonObject { ["bogus"] = new JsonObject { ["modules"] = new JsonObject() } }, "unknown stage 'bogus'"),
        ["an unknown member of a stage"] = (template => template["stages"]!["protect"]!["extra"] = 1, "stages.protect: unknown member 'extra'"),
        ["a stage without modules"] = (template => template["stages"]!["protect"]!.AsObject().Remove("modules"), "stages.protect.modules is required"),
        ["a module id that is no module id"] = (template => template["stages"]!["protect"]!["modules"]!["Bad Id"] = new JsonObject { ["enabled"] = true }, "'Bad Id' is not a module id"),
        ["an unknown member of an entry"] = (template => template["stages"]!["protect"]!["modules"]!["restore-readiness"]!["bogus"] = 1, "unknown member 'bogus'"),
        ["an entry without enabled"] = (template => template["stages"]!["protect"]!["modules"]!["restore-readiness"]!.AsObject().Remove("enabled"), "restore-readiness.enabled is required"),
        ["an enabled that is no Boolean"] = (template => template["stages"]!["protect"]!["modules"]!["restore-readiness"]!["enabled"] = "yes", "enabled must be true or false"),
        ["a mode that is neither gate nor advisory"] = (template => template["stages"]!["protect"]!["modules"]!["restore-readiness"]!["mode"] = "strict", "mode must be 'gate' or 'advisory'"),
        ["a required that is no Boolean"] = (template => template["stages"]!["protect"]!["modules"]!["restore-readiness"]!["required"] = "yes", "required must be true or false"),
        ["required without a mode"] = (template =>
        {
            template["stages"]!["protect"]!["modules"]!["restore-readiness"]!.AsObject().Remove("mode");
            template["stages"]!["protect"]!["modules"]!["restore-readiness"]!["required"] = true;
        }, "required:true needs mode 'gate'"),
        ["required with the mode advisory"] = (template => template["stages"]!["protect"]!["modules"]!["restore-readiness"]!["required"] = true, "required:true needs mode 'gate'"),
        ["options that are no object"] = (template => template["stages"]!["protect"]!["modules"]!["restore-readiness"]!["options"] = 3, "options must be an object"),
        ["more than 32 options"] = (template => template["stages"]!["protect"]!["modules"]!["restore-readiness"]!["options"] = new JsonObject(Enumerable.Range(0, 33).Select(index => KeyValuePair.Create<string, JsonNode?>($"option{index}", index))), "options must be an object of at most 32"),
        ["an unknown member of the defaults"] = (template => template["defaults"] = new JsonObject { ["extra"] = 1 }, "defaults: unknown member 'extra'"),
        ["a frequency that is not allowed"] = (template => template["defaults"] = new JsonObject { ["schedule"] = new JsonObject { ["frequency"] = "daily" } }, "defaults.schedule.frequency must be"),
        ["a tier that is not allowed"] = (template => template["defaults"] = new JsonObject { ["restore"] = new JsonObject { ["recoveryPoint"] = new JsonObject { ["tierPreference"] = "cold" } } }, "tierPreference must be"),
        ["a documentation link that is not https"] = (template => template["docs"] = new JsonArray("http://learn.microsoft.com/azure"), "docs[0] must be an https link"),
        ["the same documentation link twice"] = (template => template["docs"] = new JsonArray("https://learn.microsoft.com/azure", "https://learn.microsoft.com/azure"), "docs must be"),
        ["more than 20 documentation links"] = (template => template["docs"] = Links(21), "docs must be"),
        ["more than 30 entries in a stage"] = (template => template["stages"]!["protect"]!["modules"] = Modules("a", 31), "stage 'protect' has 31 module entries, more than 30"),
        ["more than 60 entries in all"] = (template => template["stages"] = new JsonObject
        {
            ["protect"] = new JsonObject { ["modules"] = Modules("a", 21) },
            ["deploy"] = new JsonObject { ["modules"] = Modules("b", 21) },
            ["restore"] = new JsonObject { ["modules"] = Modules("c", 21) },
        }, "63 module entries, more than 60 in all"),
        ["a module in two stages"] = (template => template["stages"] = new JsonObject
        {
            ["protect"] = new JsonObject { ["modules"] = new JsonObject { ["restore-readiness"] = new JsonObject { ["enabled"] = true } } },
            ["integrity"] = new JsonObject { ["modules"] = new JsonObject { ["restore-readiness"] = new JsonObject { ["enabled"] = true } } },
        }, "'restore-readiness' appears in more than one stage"),
        ["a module under the stage of another"] = (template => template["stages"] = new JsonObject { ["integrity"] = new JsonObject { ["modules"] = new JsonObject { ["restore-readiness"] = new JsonObject { ["enabled"] = true } } } }, "'restore-readiness' belongs to the stage 'protect', not 'integrity'"),
        ["a preview module that is required"] = (template => template["stages"]!["protect"]!["modules"] = new JsonObject { ["asr-replication-health"] = new JsonObject { ["enabled"] = true, ["mode"] = "gate", ["required"] = true } }, "'asr-replication-health' is a preview module and cannot be required"),
    };

    private static JsonArray Links(int count)
    {
        var links = new JsonArray();
        foreach (var index in Enumerable.Range(0, count))
        {
            links.Add($"https://learn.microsoft.com/azure/{index}");
        }

        return links;
    }

    private static JsonObject Modules(string prefix, int count) => new(Enumerable.Range(0, count).Select(index => KeyValuePair.Create<string, JsonNode?>($"{prefix}-module-{index}", new JsonObject { ["enabled"] = false })));

    public static TheoryData<string> InvalidTemplates() => new(Invalid.Keys.Order(StringComparer.Ordinal));

    [Theory]
    [MemberData(nameof(InvalidTemplates))]
    public void ATemplateThatBreaksARule_StopsTheStart_WithTheFileAndTheRuleAndNoEcho(string name)
    {
        using var folder = new TempScenarioCatalog();
        var template = TempScenarioCatalog.Baseline();
        Invalid[name].Mutate(template);
        folder.Write("own-scenario", template);

        var stopped = Assert.Throws<InvalidOperationException>(() => Service(folder.Path));

        Assert.StartsWith("The scenario catalog can't be loaded: ", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("'own-scenario.json'", stopped.Message, StringComparison.Ordinal);
        Assert.Contains(Invalid[name].Fragment, stopped.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void TheInvalidCases_CoverTheRulesOfTheSchemaAndOfTheCatalog()
    {
        Assert.Equal(35, Invalid.Count);
    }

    [Fact]
    public void ADuplicateKeyInAStage_ANonJsonFile_ARootThatIsNoObject_AndAnIdThatIsNotTheFileName_AreAllRefused()
    {
        using var folder = new TempScenarioCatalog();
        var duplicate = TempScenarioCatalog.Baseline().ToJsonString().Replace(
            "\"restore-readiness\":{\"enabled\":true,\"mode\":\"advisory\"}",
            "\"restore-readiness\":{\"enabled\":true,\"mode\":\"advisory\"},\"restore-readiness\":{\"enabled\":false}",
            StringComparison.Ordinal);
        folder.WriteText("own-scenario.json", duplicate);
        folder.WriteText("not-json.json", "{ not json");
        folder.WriteText("an-array.json", "[1, 2]");
        folder.Write("other-name", TempScenarioCatalog.Baseline());

        var stopped = Assert.Throws<InvalidOperationException>(() => Service(folder.Path));

        Assert.Contains("'own-scenario.json'", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("restore-readiness", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("repeats", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("Scenario 'not-json.json' is not valid JSON", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("Scenario 'an-array.json' must be a JSON object", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("Scenario 'other-name.json' has the id 'own-scenario', which must equal its file name", stopped.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task AModuleThatTheCatalogHasNoDescriptorFor_IsAllowed_AndAByteOrderMarkIsRead()
    {
        using var folder = new TempScenarioCatalog();
        var template = TempScenarioCatalog.Baseline();
        template["stages"]!["protect"]!["modules"]!["a-module-nobody-has-yet"] = new JsonObject { ["enabled"] = true };
        File.WriteAllBytes(Path.Combine(folder.Path, "own-scenario.json"), [.. new byte[] { 0xEF, 0xBB, 0xBF }, .. System.Text.Encoding.UTF8.GetBytes(template.ToJsonString())]);
        File.WriteAllText(Path.Combine(folder.Path, "README.md"), "Not a scenario.");

        var service = Service(folder.Path);

        var loaded = await service.GetAsync("own-scenario", Ct);
        Assert.Equal(["a-module-nobody-has-yet", "restore-readiness"], loaded.Entries.Select(entry => entry.Id));
        Assert.Single(await service.ListAsync(Ct));
    }

    [Fact]
    public void EveryProblemOfEveryFile_IsInOneMessage()
    {
        using var folder = new TempScenarioCatalog();
        var first = TempScenarioCatalog.Baseline();
        first["extra"] = 1;
        first["title"] = " ";
        folder.Write("own-scenario", first);
        var second = TempScenarioCatalog.Baseline();
        second["id"] = "second-scenario";
        second["docs"] = new JsonArray("ftp://example.org");
        folder.Write("second-scenario", second);

        var stopped = Assert.Throws<InvalidOperationException>(() => Service(folder.Path));

        Assert.Contains("unknown member 'extra'", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("title must be", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("'second-scenario.json'", stopped.Message, StringComparison.Ordinal);
        Assert.Contains("docs[0] must be an https link", stopped.Message, StringComparison.Ordinal);
    }

    // ----- Resolving a scenario -----

    [Fact]
    public async Task ResolveAsync_WithNoManifest_EqualsTheGoldenOfThePowerShellResolver()
    {
        var resolution = await Service().ResolveAsync("ransomware-response", "forensic", ct: Ct);

        var golden = StageFixtures.ReadFile(Path.Combine(StageFixtures.Expected, "scenario.ransomware-response.forensic.empty.json"));
        var difference = ScenarioResolverParityTests.FirstDifference(golden, JsonSerializer.SerializeToElement(resolution, Web), "$");
        Assert.True(difference is null, difference);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public async Task ResolveAsync_ABlankManifestId_ReadsNoManifest_AndTouchesNoManifestService(string? manifestId)
    {
        var resolution = await Service(manifests: () => throw new InvalidOperationException("The manifest service must not be asked.")).ResolveAsync("ransomware-response", "forensic", manifestId, Ct);

        Assert.Equal("ransomware-response", resolution.Scenario.Id);
        Assert.Equal(ScanCellTypes.Forensic, resolution.CellType);
    }

    [Fact]
    public async Task ResolveAsync_AStoredManifest_ItsEntriesComeFromTheExtractionOfItsYaml_AndEqualTheGolden()
    {
        var (factory, mock) = Manifests("mfst-1", ManifestText("explicit-entries"));

        var resolution = await Service(manifests: factory).ResolveAsync("ransomware-response", "forensic", "mfst-1", Ct);

        var golden = StageFixtures.ReadFile(Path.Combine(StageFixtures.Expected, "scenario.ransomware-response.forensic.explicit-entries.json"));
        var difference = ScenarioResolverParityTests.FirstDifference(golden, JsonSerializer.SerializeToElement(resolution, Web), "$");
        Assert.True(difference is null, difference);
        mock.Verify(service => service.GetByIdAsync("mfst-1", It.IsAny<CancellationToken>()), Times.Once);
        mock.VerifyNoOtherCalls();
    }

    [Fact]
    public async Task ResolveAsync_TheCellTypeIsReadAnyCase_AndTheScenarioIsLookedUpByItsId()
    {
        var resolution = await Service().ResolveAsync("compliance-audit-drill", " Validation-Twin ", ct: Ct);

        Assert.Equal(ScanCellTypes.ValidationTwin, resolution.CellType);
        Assert.True(resolution.Applicable);
    }

    [Fact]
    public async Task ResolveAsync_AnUnknownScenarioIsNotFound_AnUnknownManifestIsNotFound_AndEachBadArgumentIsRefusedByName()
    {
        var (factory, _) = Manifests("mfst-1", ManifestText("empty"));
        var service = Service(manifests: factory);

        var noScenario = await Assert.ThrowsAsync<NotFoundException>(() => service.ResolveAsync("no-such-scenario", "forensic", ct: Ct));
        Assert.Equal("Scenario 'no-such-scenario' not found.", noScenario.Message);
        var noManifest = await Assert.ThrowsAsync<NotFoundException>(() => service.ResolveAsync("ransomware-response", "forensic", "mfst-none", Ct));
        Assert.Equal("Manifest 'mfst-none' not found.", noManifest.Message);
        var cell = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveAsync("no-such-scenario", "mainframe", "mfst-none", Ct));
        Assert.Equal("cellType", cell.ParamName);
        Assert.Contains("Unknown CELL type 'mainframe'", Refusal(cell), StringComparison.Ordinal);
        var scenarioId = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveAsync("bad id", "forensic", ct: Ct));
        Assert.Equal("scenarioId", scenarioId.ParamName);
        var manifestId = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveAsync("ransomware-response", "forensic", "bad id", Ct));
        Assert.Equal("manifestId", manifestId.ParamName);
        await Assert.ThrowsAsync<OperationCanceledException>(() => service.ResolveAsync("ransomware-response", "forensic", ct: new CancellationToken(canceled: true)));
    }

    [Fact]
    public async Task ResolveAsync_AManifestWhoseYamlIsRefused_OrBreaksARule_IsAValidationErrorThatDoesNotEchoTheYaml()
    {
        var anchored = Manifests("mfst-anchor", "spec:\n  modules: &anchor\n    restore-readiness: { enabled: true }\n");
        var broken = Manifests("mfst-broken", "spec:\n  modules:\n    restore-readiness: { enabled: true, bogus: 1 }\n");

        var refused = await Assert.ThrowsAsync<ArgumentException>(() => Service(manifests: anchored.Factory).ResolveAsync("ransomware-response", "forensic", "mfst-anchor", Ct));
        var rule = await Assert.ThrowsAsync<ArgumentException>(() => Service(manifests: broken.Factory).ResolveAsync("ransomware-response", "forensic", "mfst-broken", Ct));

        Assert.Equal("manifestId", refused.ParamName);
        Assert.DoesNotContain("anchor:", Refusal(refused), StringComparison.Ordinal);
        Assert.Contains("unknown key 'bogus'", Refusal(rule), StringComparison.Ordinal);
    }

    // ----- Resolving the profile of one stage -----

    [Fact]
    public async Task ResolveStageProfileAsync_WithNoManifest_IsTheDefaultsOfTheStage_AsTheStageProfileResolverGivesThem()
    {
        var catalog = StageFixtures.Service();
        var resolver = new StageProfileResolver(catalog, new ScanCatalogService(StageFixtures.ScanEngines));

        foreach (var stage in StageNames.All)
        {
            var rows = await Service().ResolveStageProfileAsync(ScanCellTypes.ValidationTwin, stage, ct: Ct);

            var expected = resolver.Resolve(ScanCellTypes.ValidationTwin, stage);
            Assert.Equal(expected.Select(row => (row.Id, row.Enabled, row.Mode, row.Required, row.Source, row.Reason)), rows.Select(row => (row.Id, row.Enabled, row.Mode, row.Required, row.Source, row.Reason)));
            Assert.NotEmpty(rows);
        }
    }

    [Fact]
    public async Task ResolveStageProfileAsync_AStoredManifest_LaysItsEntriesOverTheDefaults_AndTheScanStageIgnoresTheOtherStagesEntries()
    {
        var (factory, _) = Manifests("mfst-1", ManifestText("explicit-entries"));
        var service = Service(manifests: factory);

        var protect = await service.ResolveStageProfileAsync(ScanCellTypes.ValidationTwin, " PROTECT ", "mfst-1", Ct);
        var scan = await service.ResolveStageProfileAsync(ScanCellTypes.ValidationTwin, ScoreStages.Scan, "mfst-1", Ct);

        var immutability = protect.Single(row => row.Id == "vault-immutability");
        Assert.Equal((true, ScanModes.Advisory, StageProfileSources.Manifest), (immutability.Enabled, immutability.Mode, immutability.Source));
        var golden = StageFixtures.ReadFile(Path.Combine(StageFixtures.Expected, "profile.scan.validation-twin.explicit-entries.json"));
        Assert.Equal(golden.EnumerateArray().Select(row => row.GetProperty("id").GetString()), scan.Select(row => row.Id));
        Assert.Equal(golden.EnumerateArray().Select(row => row.GetProperty("source").GetString()), scan.Select(row => row.Source));
    }

    [Fact]
    public async Task ResolveStageProfileAsync_TheScanEntriesOfAManifest_AreTheEntriesOfItsScanProfile()
    {
        var (factory, _) = Manifests("mfst-1", "spec:\n  modules:\n    defender-ti: { enabled: true, mode: advisory }\n    restore-readiness: { enabled: false }\n");

        var scan = await Service(manifests: factory).ResolveStageProfileAsync(ScanCellTypes.ValidationTwin, "scan", "mfst-1", Ct);

        var row = scan.Single(candidate => candidate.Id == "defender-ti");
        Assert.True(row.Enabled);
        Assert.Equal(StageProfileSources.Profile, row.Source);
    }

    [Fact]
    public async Task ResolveStageProfileAsync_BadArgumentsAreRefusedByName_BeforeAnythingIsLookedUp()
    {
        var (factory, mock) = Manifests("mfst-1", ManifestText("empty"));
        var service = Service(manifests: factory);

        var stage = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveStageProfileAsync(ScanCellTypes.ValidationTwin, "nowhere", "mfst-none", Ct));
        Assert.Equal("stage", stage.ParamName);
        var cell = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveStageProfileAsync("mainframe", "protect", "mfst-none", Ct));
        Assert.Equal("cellType", cell.ParamName);
        var manifestId = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveStageProfileAsync(ScanCellTypes.ValidationTwin, "protect", "bad id", Ct));
        Assert.Equal("manifestId", manifestId.ParamName);
        var missing = await Assert.ThrowsAsync<NotFoundException>(() => service.ResolveStageProfileAsync(ScanCellTypes.ValidationTwin, "protect", "mfst-none", Ct));
        Assert.Equal("Manifest 'mfst-none' not found.", missing.Message);
        mock.Verify(manifests => manifests.GetByIdAsync("mfst-none", It.IsAny<CancellationToken>()), Times.Once);
    }
}
