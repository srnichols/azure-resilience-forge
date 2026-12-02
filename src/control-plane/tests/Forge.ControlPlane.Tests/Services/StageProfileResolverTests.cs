using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The stage profile resolver: the precedence of the PowerShell <c>Resolve-StageProfile</c>, which is the
/// descriptor's default, then the manifest, then a profile file, with an entry never merged with the entry of a lower layer. Every golden
/// <c>profile.*.json</c> that was exported from the PowerShell resolver must equal what this one gives for the same stage, CELL type and manifest.
/// </summary>
public sealed class StageProfileResolverTests
{
    private static StageProfileResolver Resolver() => new(StageFixtures.Service(), new ScanCatalogService(StageFixtures.ScanEngines));

    private static JsonElement Manifest(string name) => StageFixtures.ReadFile(Path.Combine(StageFixtures.Manifests, name + ".json"));

    private static StageEntries EntriesOf(string json)
    {
        using var document = JsonDocument.Parse(json);
        return StageEntries.FromDocument(document.RootElement);
    }

    private static IReadOnlyList<StageProfileRow> Resolve(string cellType, string stage, string? manifest = null, string? profile = null) =>
        Resolver().Resolve(cellType, stage, manifest is null ? null : EntriesOf(manifest), profile is null ? null : EntriesOf(profile));

    private static string Refusal(Action action) => ServiceErrors.MessageOf(Assert.Throws<ArgumentException>(action));

    // A catalog of one folder, for the rules that the fixture catalog has no module for.
    private static (TempStageCatalog Catalog, StageProfileResolver Resolver) Own(Action<JsonObject> shape, string stage = "integrity", string id = "own-module")
    {
        var catalog = new TempStageCatalog();
        var descriptor = TempStageCatalog.Baseline();
        descriptor["id"] = id;
        descriptor["stage"] = stage;
        shape(descriptor);
        catalog.Write(stage, id, descriptor);
        var scan = new ScanCatalogService(StageFixtures.ScanEngines);
        return (catalog, new StageProfileResolver(new StageModuleCatalogService(catalog.Path, scan), scan));
    }

    private static void SetDefault(JsonObject descriptor, string cellType, bool enabled, string mode, bool required) =>
        descriptor["defaults"]!["byCellType"]![cellType] = new JsonObject { ["enabled"] = enabled, ["mode"] = mode, ["required"] = required };

    // ----- The goldens of the PowerShell resolver -----

    private static (string Stage, string CellType, string Manifest)[] GoldenKeys() =>
    [
        .. Directory.EnumerateFiles(StageFixtures.Expected, "profile.*.json").Order(StringComparer.Ordinal)
            .Select(file => Path.GetFileNameWithoutExtension(file).Split('.'))
            .Select(parts => (Stage: parts[1], CellType: parts[2], Manifest: parts[3])),
    ];

    public static TheoryData<string, string, string> Goldens()
    {
        var data = new TheoryData<string, string, string>();
        foreach (var (stage, cellType, manifest) in GoldenKeys())
        {
            data.Add(stage, cellType, manifest);
        }

        return data;
    }

    [Fact]
    public void TheGoldens_CoverEveryStageAndCellTypeForTheTwoManifests()
    {
        var names = GoldenKeys();

        Assert.Equal(80, names.Length);
        Assert.Equal(8 * 5 * 2, names.Distinct().Count());
        Assert.Equal(["empty", "explicit-entries"], names.Select(name => name.Item3).Distinct().Order(StringComparer.Ordinal));
    }

    [Theory]
    [MemberData(nameof(Goldens))]
    public void EveryRow_EqualsTheRowOfThePowerShellResolver(string stage, string cellType, string manifest)
    {
        var golden = StageFixtures.ReadFile(Path.Combine(StageFixtures.Expected, $"profile.{stage}.{cellType}.{manifest}.json"));

        var rows = Resolver().Resolve(cellType, stage, StageEntries.FromDocument(Manifest(manifest)));

        var expected = golden.EnumerateArray().ToArray();
        Assert.Equal(expected.Select(row => row.GetProperty("id").GetString()), rows.Select(row => row.Id));
        for (var index = 0; index < expected.Length; index++)
        {
            var want = expected[index];
            var got = rows[index];
            Assert.Equal(want.GetProperty("stage").GetString(), got.Stage);
            Assert.Equal(want.GetProperty("enabled").GetBoolean(), got.Enabled);
            Assert.Equal(want.GetProperty("mode").GetString(), got.Mode);
            Assert.Equal(want.GetProperty("required").GetBoolean(), got.Required);
            Assert.Equal(Canonical(want.GetProperty("options")), Canonical(got.Options));
            Assert.Equal(want.GetProperty("source").GetString(), got.Source);
            Assert.Equal(want.GetProperty("reason").ValueKind == JsonValueKind.Null ? null : want.GetProperty("reason").GetString(), got.Reason);
            Assert.Equal(want.GetProperty("class").GetString(), got.Class);
            Assert.Equal(want.GetProperty("recommended").GetBoolean(), got.Recommended);
            Assert.Equal(want.GetProperty("weight").GetDouble(), got.Weight);
        }
    }

    private static string Canonical(JsonElement element) => Canonical(JsonNode.Parse(element.GetRawText()));

    private static string Canonical(IReadOnlyDictionary<string, JsonElement> options) =>
        Canonical(new JsonObject(options.Select(pair => KeyValuePair.Create(pair.Key, JsonNode.Parse(pair.Value.GetRawText())))));

    // The text of a value with the members of every object in ordinal order, so two spellings of one value compare equal.
    private static string Canonical(JsonNode? node) => node switch
    {
        JsonObject obj => "{" + string.Join(",", obj.OrderBy(pair => pair.Key, StringComparer.Ordinal).Select(pair => JsonSerializer.Serialize(pair.Key) + ":" + Canonical(pair.Value))) + "}",
        JsonArray array => "[" + string.Join(",", array.Select(Canonical)) + "]",
        null => "null",
        _ => node.ToJsonString(),
    };

    // ----- Precedence and sources -----

    [Fact]
    public void WithNoManifest_EveryRowComesFromTheDescriptorsDefault()
    {
        var rows = Resolve("validation-twin", "protect");

        Assert.NotEmpty(rows);
        Assert.All(rows, row => Assert.Equal("default", row.Source));
        Assert.Equal(rows.Select(row => row.Id).Order(StringComparer.Ordinal), rows.Select(row => row.Id));
    }

    [Fact]
    public void AManifestEntry_BeatsTheDefault_AndAProfileEntry_BeatsTheManifest_WholeAndNeverMerged()
    {
        var manifest = """{ "spec": { "modules": { "vault-immutability": { "enabled": true, "mode": "gate", "options": { "timeoutMinutes": 20 } } } } }""";
        var profile = """{ "vault-immutability": { "enabled": true } }""";

        var fromManifest = Resolve("validation-twin", "protect", manifest).Single(row => row.Id == "vault-immutability");
        var fromProfile = Resolve("validation-twin", "protect", manifest, profile).Single(row => row.Id == "vault-immutability");

        Assert.Equal(("manifest", "gate"), (fromManifest.Source, fromManifest.Mode));
        Assert.Equal(20, fromManifest.Options["timeoutMinutes"].GetInt32());
        Assert.Equal("profile", fromProfile.Source);
        Assert.Equal("advisory", fromProfile.Mode);
        Assert.Equal(15, fromProfile.Options["timeoutMinutes"].GetInt32());
    }

    [Fact]
    public void AnEntryOfTheIntegrityOrFunctionalSection_IsReadOnlyForItsOwnStage()
    {
        var manifest = """
            { "spec": { "modules": { "vault-immutability": { "enabled": true } },
                        "validation": { "integrity": { "recovery-consistency": { "enabled": true } }, "functional": { "smoke-test-runner": { "enabled": true } } } } }
            """;

        var integrity = Resolve("validation-twin", "integrity", manifest);
        var functional = Resolve("validation-twin", "functional", manifest);
        var protect = Resolve("validation-twin", "protect", manifest);

        Assert.Equal("manifest", integrity.Single(row => row.Id == "recovery-consistency").Source);
        Assert.Equal("manifest", functional.Single(row => row.Id == "smoke-test-runner").Source);
        Assert.Equal("manifest", protect.Single(row => row.Id == "vault-immutability").Source);
        Assert.All(integrity.Where(row => row.Id != "recovery-consistency"), row => Assert.Equal("default", row.Source));
    }

    [Fact]
    public void AnEntryThatIsDisabled_KeepsTheDefaultModeAndRequiredFlagOfTheDescriptor()
    {
        var (catalog, resolver) = Own(descriptor =>
        {
            SetDefault(descriptor, "forensic", enabled: true, mode: "gate", required: true);
            descriptor["options"]!["defaults"] = new JsonObject { ["timeoutMinutes"] = 15 };
        });
        using (catalog)
        {
            var row = Assert.Single(resolver.Resolve("forensic", "integrity", EntriesOf("""{ "spec": { "modules": { "own-module": { "enabled": false, "mode": "advisory" } } } }""")));

            Assert.Equal((false, "gate", true, "manifest", "disabled"), (row.Enabled, row.Mode, row.Required, row.Source, row.Reason));
            Assert.Equal(15, row.Options["timeoutMinutes"].GetInt32());
        }
    }

    [Fact]
    public void AnEnabledModuleWhoseMaturityIsPlanned_HasTheReasonMaturityPlanned_AndDisabledWins()
    {
        var (catalog, resolver) = Own(descriptor =>
        {
            descriptor["maturity"] = "planned";
            SetDefault(descriptor, "validation-twin", enabled: true, mode: "advisory", required: false);
            SetDefault(descriptor, "forensic", enabled: false, mode: "advisory", required: false);
        });
        using (catalog)
        {
            Assert.Equal("maturity-planned", Assert.Single(resolver.Resolve("validation-twin", "integrity")).Reason);
            Assert.Equal("disabled", Assert.Single(resolver.Resolve("forensic", "integrity")).Reason);
        }
    }

    [Fact]
    public void RecommendedAndWeight_AreReadFromTheDescriptorAndNeverFromAManifest()
    {
        var rows = Resolve("analytics", "integrity", """{ "spec": { "validation": { "integrity": { "filesystem-check": { "enabled": true } } } } }""");

        var row = rows.Single(item => item.Id == "filesystem-check");
        Assert.True(row.Enabled);
        Assert.False(row.Recommended);
        Assert.Equal(1.0, row.Weight);
        Assert.Equal("integrity-check", row.Class);
    }

    // ----- The scan stage -----

    [Fact]
    public void TheScanStage_IsTheScanProfileOfThePlanOfPhase12_AndReadsTheProfileAloneNeverTheManifest()
    {
        var manifest = """{ "spec": { "modules": { "defender-ti": { "enabled": true, "mode": "advisory" } } } }""";
        var profile = """{ "spec": { "modules": { "defender-posture": { "enabled": false } } } }""";

        var byManifest = Resolve("validation-twin", "scan", manifest);
        var byProfile = Resolve("validation-twin", "scan", manifest, profile);

        Assert.All(byManifest, row => Assert.Equal("default", row.Source));
        Assert.False(byManifest.Single(row => row.Id == "defender-ti").Enabled);
        var posture = byProfile.Single(row => row.Id == "defender-posture");
        Assert.Equal(("profile", false, "disabled", "posture"), (posture.Source, posture.Enabled, posture.Reason, posture.Class));
        Assert.All(byProfile.Where(row => row.Id != "defender-posture"), row => Assert.Equal("default", row.Source));
        Assert.Equal(["backup-threat-verdict", "defender-posture", "defender-storage-scan", "defender-ti"], byProfile.Select(row => row.Id));
    }

    [Fact]
    public void AScanProfileThatBreaksARule_IsRefusedAsTheScanResolverRefusesIt()
    {
        var message = Refusal(() => Resolve("validation-twin", "scan", profile: """{ "defender-posture": { "enabled": true, "mode": "loud" }, "restore-readiness": { "enabled": true, "mode": "advisory" } }"""));

        Assert.Contains("Module 'defender-posture': mode must be 'gate' or 'advisory'", message, StringComparison.Ordinal);
        Assert.Contains("Unknown scan module 'restore-readiness'", message, StringComparison.Ordinal);
    }

    // ----- What a document can get wrong -----

    [Fact]
    public void AModuleInTwoPlacesOfOneDocument_IsRefused()
    {
        var message = Refusal(() => Resolve("validation-twin", "integrity", """
            { "spec": { "modules": { "filesystem-check": { "enabled": true } }, "validation": { "integrity": { "filesystem-check": { "enabled": false } } } } }
            """));

        Assert.Contains("Module 'filesystem-check' is set in two places: spec.modules and spec.validation.integrity", message, StringComparison.Ordinal);
    }

    [Fact]
    public void AModuleOfAnotherStageUnderValidation_IsRefused()
    {
        var message = Refusal(() => Resolve("validation-twin", "functional", """{ "spec": { "validation": { "functional": { "filesystem-check": { "enabled": true } } } } }"""));

        Assert.Contains("Module 'filesystem-check' belongs to the stage 'integrity', not to 'functional'", message, StringComparison.Ordinal);
    }

    [Fact]
    public void AKeyThatLooksLikeAnEntryButNamesNoModule_IsAnUnknownModule_WhileOtherKeysPassThrough()
    {
        var message = Refusal(() => Resolve("validation-twin", "protect", """{ "spec": { "modules": { "no-such-module": { "enabled": true, "mode": "advisory" } } } }"""));

        Assert.StartsWith("Unknown stage module 'no-such-module'. Known: ", message, StringComparison.Ordinal);
        Assert.Contains("filesystem-check, ", message, StringComparison.Ordinal);
        Assert.Contains("defender-ti", message, StringComparison.Ordinal);

        var rows = Resolve("validation-twin", "protect", """{ "spec": { "modules": { "settings": { "retention": 3 }, "other": "text" } } }""");
        Assert.All(rows, row => Assert.Equal("default", row.Source));
    }

    [Theory]
    [InlineData("""{ "enabled": true, "colour": "red" }""", "Module 'vault-immutability': unknown key 'colour'")]
    [InlineData("""{ "mode": "advisory" }""", "Module 'vault-immutability': enabled must be true or false")]
    [InlineData("""{ "enabled": "yes" }""", "Module 'vault-immutability': enabled must be true or false")]
    [InlineData("""{ "enabled": true, "mode": "loud" }""", "Module 'vault-immutability': mode must be 'gate' or 'advisory'")]
    [InlineData("""{ "enabled": true, "required": "yes" }""", "Module 'vault-immutability': required must be true or false")]
    [InlineData("""{ "enabled": true, "options": [] }""", "Module 'vault-immutability': options must be an object")]
    [InlineData("""{ "enabled": true, "required": true }""", "Module 'vault-immutability': required:true needs mode 'gate'")]
    [InlineData("""5""", "Module 'vault-immutability': entry must be an object")]
    public void AnEntryThatBreaksARule_IsRefusedWithTheMessageOfThePowerShellResolver(string entry, string expected)
    {
        var message = Refusal(() => Resolve("validation-twin", "protect", $$"""{ "spec": { "modules": { "vault-immutability": {{entry}} } } }"""));

        Assert.Equal(expected, message);
    }

    [Fact]
    public void TheOptionsOfAnEntry_AreMergedOverTheDefaults_AndCheckedAgainstTheSchemaOfTheDescriptor()
    {
        var merged = Resolve("validation-twin", "protect", """{ "spec": { "modules": { "vault-immutability": { "enabled": true, "options": { "timeoutMinutes": 30 } } } } }""");
        Assert.Equal(30, merged.Single(row => row.Id == "vault-immutability").Options["timeoutMinutes"].GetInt32());

        var unknown = Refusal(() => Resolve("validation-twin", "protect", """{ "spec": { "modules": { "vault-immutability": { "enabled": true, "options": { "nope": 1 } } } } }"""));
        Assert.Equal("Module 'vault-immutability': unknown option 'nope'", unknown);

        var invalid = Refusal(() => Resolve("validation-twin", "protect", """{ "spec": { "modules": { "vault-immutability": { "enabled": true, "options": { "timeoutMinutes": "soon" } } } } }"""));
        Assert.StartsWith("Module 'vault-immutability': option 'timeoutMinutes' is invalid: ", invalid, StringComparison.Ordinal);

        var offTheRange = Refusal(() => Resolve("validation-twin", "protect", """{ "spec": { "modules": { "vault-immutability": { "enabled": true, "options": { "timeoutMinutes": 1441 } } } } }"""));
        Assert.Contains("timeoutMinutes", offTheRange, StringComparison.Ordinal);
    }

    [Fact]
    public void EveryProblemIsReportedAtOnce_TheDocumentsFirstAndThenTheEntriesInIdOrder()
    {
        var message = Refusal(() => Resolve("validation-twin", "integrity", """
            { "spec": { "modules": { "filesystem-check": { "enabled": true, "mode": "loud" }, "vm-boot-health": { "enabled": 1 }, "ghost": { "mode": "gate" } },
                        "validation": { "integrity": { "filesystem-check": { "enabled": true } } } } }
            """));

        var parts = message.Split("; ");
        Assert.StartsWith("Unknown stage module 'ghost'", parts[0], StringComparison.Ordinal);
        Assert.Equal("Module 'filesystem-check' is set in two places: spec.modules and spec.validation.integrity", parts[1]);

        // The module in two places is still judged by the entry of its first place, as the PowerShell resolver judges it.
        Assert.Equal("Module 'filesystem-check': mode must be 'gate' or 'advisory'", parts[2]);
        Assert.Equal("Module 'vm-boot-health': enabled must be true or false", parts[3]);
        Assert.Equal(4, parts.Length);
    }

    [Fact]
    public void AClassThatIsAdvisoryOnly_NeverTakesTheGateModeOrRequired_AndAPreviewModuleCannotBeRequired()
    {
        var (advisory, advisoryResolver) = Own(descriptor => descriptor["class"] = "ai-triage");
        using (advisory)
        {
            var gate = Refusal(() => advisoryResolver.Resolve("validation-twin", "integrity", EntriesOf("""{ "own-module": { "enabled": true, "mode": "gate" } }""")));
            Assert.Equal("Module 'own-module': class ai-triage is advisory only: mode 'gate' is not allowed", gate);
            var required = Refusal(() => advisoryResolver.Resolve("validation-twin", "integrity", EntriesOf("""{ "own-module": { "enabled": true, "required": true } }""")));
            Assert.Equal("Module 'own-module': class ai-triage is advisory only: required:true is not allowed", required);
        }

        var (preview, previewResolver) = Own(descriptor => descriptor["maturity"] = "preview");
        using (preview)
        {
            var refusal = Refusal(() => previewResolver.Resolve("validation-twin", "integrity", EntriesOf("""{ "own-module": { "enabled": true, "mode": "gate", "required": true } }""")));
            Assert.Equal("Module 'own-module': a preview module cannot be required", refusal);
        }
    }

    [Fact]
    public void AStageThatHasNoModule_GivesNoRow_AndAnUnknownStageOrCellTypeIsRefused()
    {
        var (catalog, resolver) = Own(_ => { });
        using (catalog)
        {
            Assert.Empty(resolver.Resolve("validation-twin", "restore"));
        }

        Assert.Contains("Unknown stage 'ninth'. Valid values: protect, deploy, restore, integrity, scan, functional, score, respond", Refusal(() => Resolve("validation-twin", "ninth")), StringComparison.Ordinal);
        Assert.Contains("Unknown CELL type 'moon'. Valid values: validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic, analytics", Refusal(() => Resolve("moon", "protect")), StringComparison.Ordinal);
    }

    [Fact]
    public void AProblemOfTheDocumentItself_IsReported()
    {
        var spec = Refusal(() => Resolver().Resolve("validation-twin", "protect", EntriesOf("""{ "spec": 5 }""")));
        var section = Refusal(() => Resolver().Resolve("validation-twin", "protect", EntriesOf("""{ "spec": { "modules": [], "validation": { "integrity": 1 } } }""")));
        var notAnObject = Refusal(() => Resolver().Resolve("validation-twin", "protect", EntriesOf("[1]")));

        Assert.Equal("spec must be an object", spec);
        Assert.Equal("spec.modules must be an object; spec.validation.integrity must be an object", section);
        Assert.Equal("The document must be a JSON object that maps module ids to entries, or a manifest with a spec member", notAnObject);
    }

    [Fact]
    public void ABareMapOfEntries_IsReadAsSpecModules_LikeAProfileFile()
    {
        var bare = Resolve("validation-twin", "protect", profile: """{ "vault-immutability": { "enabled": true, "mode": "gate" } }""");
        var wrapped = Resolve("validation-twin", "protect", profile: """{ "spec": { "modules": { "vault-immutability": { "enabled": true, "mode": "gate" } } } }""");

        Assert.Equal(wrapped.Select(row => (row.Id, row.Source, row.Mode)), bare.Select(row => (row.Id, row.Source, row.Mode)));
        Assert.Equal("profile", bare.Single(row => row.Id == "vault-immutability").Source);
    }

    // ----- The YAML of a manifest (the additive extraction of ScanModuleYaml) -----

    private const string ExplicitEntriesYaml = """
        spec:
          modules:
            vault-immutability: { enabled: true, mode: advisory }
            restore-readiness: { enabled: false }
            evidence-export: { enabled: true, mode: advisory }
          validation:
            integrity:
              recovery-consistency: { enabled: true, mode: advisory }
            functional:
              smoke-test-runner: { enabled: true, mode: advisory }
          schedule:
            frequency: monthly
        """;

    [Theory]
    [InlineData("protect")]
    [InlineData("integrity")]
    [InlineData("functional")]
    [InlineData("score")]
    [InlineData("scan")]
    public void TheEntriesOfAManifestYaml_ResolveToTheRowsOfTheSameManifestAsJson(string stage)
    {
        var section = ScanModuleYaml.ExtractStageEntries(ExplicitEntriesYaml);

        Assert.Null(section.Error);
        var fromYaml = Resolver().Resolve("validation-twin", stage, section.Entries);
        var fromJson = Resolver().Resolve("validation-twin", stage, StageEntries.FromDocument(Manifest("explicit-entries")));
        Assert.Equal(fromJson.Select(Describe), fromYaml.Select(Describe));
    }

    private static string Describe(StageProfileRow row) =>
        string.Join("|", row.Id, row.Stage, row.Enabled, row.Mode, row.Required, Canonical(row.Options), row.Source, row.Reason, row.Class, row.Recommended, row.Weight);

    [Fact]
    public void AManifestYamlWithOnlyAValidationSection_IsReadAndOneWithNoModuleSectionIsLeftAlone()
    {
        var onlyValidation = ScanModuleYaml.ExtractStageEntries("spec:\n  validation:\n    integrity:\n      filesystem-check: { enabled: true }\n");
        Assert.Null(onlyValidation.Error);
        Assert.Equal("filesystem-check", Assert.Single(onlyValidation.Entries!.Integrity).Key);
        Assert.Empty(onlyValidation.Entries.Modules);
        Assert.Empty(onlyValidation.Entries.Functional);

        foreach (var text in new[] { null, string.Empty, "  ", "spec:\n  source:\n    kind: vm\n", "spec:\n  validation:\n    smokeTests: []\n" })
        {
            var none = ScanModuleYaml.ExtractStageEntries(text);
            Assert.Null(none.Error);
            Assert.True(none.Entries is null or { Modules.Count: 0, Integrity.Count: 0, Functional.Count: 0 });
        }
    }

    [Fact]
    public void AManifestYaml_WithAnAnchorAnAliasOrATag_IsRefusedWhenItHasEntries_AndLeftAloneWhenItHasNone()
    {
        var anchored = ScanModuleYaml.ExtractStageEntries("spec:\n  modules:\n    a: &x { enabled: true }\n    b: *x\n");
        Assert.Equal(ScanModuleYaml.AnchorsRefused, anchored.Error);
        Assert.Null(anchored.Entries);

        var tagged = ScanModuleYaml.ExtractStageEntries("spec:\n  validation:\n    functional:\n      a: !!map { enabled: true }\n");
        Assert.Equal(ScanModuleYaml.AnchorsRefused, tagged.Error);

        // The text mentions modules, so it is read, but it has no entry section: nothing is judged, anchors or not.
        var elsewhere = ScanModuleYaml.ExtractStageEntries("spec:\n  description: modules are described elsewhere\n  source: &s { kind: vm }\n  copy: *s\n");
        Assert.Null(elsewhere.Error);
        Assert.True(elsewhere.Entries is null or { Modules.Count: 0, Integrity.Count: 0, Functional.Count: 0 });
    }

    [Fact]
    public void AManifestYamlThatCannotBeParsedOrIsTooDeep_IsRefusedWithTheFixedMessages()
    {
        Assert.Equal(ScanModuleYaml.Unparsable, ScanModuleYaml.ExtractStageEntries("spec:\n  modules: [unclosed\n").Error);
        var deep = string.Concat(Enumerable.Range(0, 20).Select(level => new string(' ', level * 2) + $"k{level}:\n")) + new string(' ', 40) + "modules: {}\n";
        Assert.Equal(ScanModuleYaml.TooDeep, ScanModuleYaml.ExtractStageEntries("spec:\n  modules: {}\n" + deep).Error);
    }
}
