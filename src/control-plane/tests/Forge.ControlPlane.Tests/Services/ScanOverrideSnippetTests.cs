using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The snippet the Manifest Designer shows: the part of <c>spec.modules</c> that turns the defaults of a CELL
/// type into the profile on the screen. It lists only what differs from the defaults, and what it lists must read back: the
/// snippet is parsed with the extractor of the manifest validation, judged by its rules and resolved again, and the
/// answer has to be the profile the Designer showed. The expectations are written out in the tests, not computed by the class
/// under test, so a change of the format fails them.
/// </summary>
public sealed class ScanOverrideSnippetTests
{
    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();
    private static readonly string Profiles = Path.Combine(AppContext.BaseDirectory, "ScanFixtures", "profiles");

    public static TheoryData<string> CellTypes => [.. ScanCellTypes.All];

    private static IReadOnlyList<string> FixtureNames() =>
        [.. Directory.EnumerateFiles(Profiles, "valid-*.json").Select(file => Path.GetFileNameWithoutExtension(file)).Order(StringComparer.Ordinal)];

    public static TheoryData<string> ValidFixtures => [.. FixtureNames()];

    private static string Header(string cellType) =>
        $"# Scan module overrides, written against the defaults of CELL type '{cellType}'.\n# Only the settings that differ from those defaults are listed.\n";

    private static string Nothing(string cellType) =>
        $"# Nothing needs to be added: this profile matches the defaults of CELL type '{cellType}'.\n";

    private static JsonElement Json(string text)
    {
        using var document = JsonDocument.Parse(text);
        return document.RootElement.Clone();
    }

    private static Dictionary<string, JsonElement> Overrides(params (string Id, string Json)[] entries) =>
        entries.ToDictionary(entry => entry.Id, entry => Json(entry.Json), StringComparer.Ordinal);

    /// <summary>The profile of a CELL type with the overrides applied by the catalog, and the snippet the class writes for it.</summary>
    private static (ScanProfileResolution Defaults, ScanProfileResolution Shown, string Snippet) Written(string cellType, params (string Id, string Json)[] entries)
    {
        var defaults = Catalog.ResolveProfile(cellType);
        var shown = Catalog.ResolveProfile(cellType, Overrides(entries));
        return (defaults, shown, ScanOverrideSnippet.Build(defaults, shown));
    }

    private static List<string> Lines(string snippet) => [.. snippet.Split('\n').SkipLast(1)];

    private static ScanProfileResolution Extracted(ScanCatalogService catalog, string cellType, string snippet)
    {
        var section = ScanModuleYaml.Extract(snippet);
        Assert.Null(section.Error);
        return catalog.ResolveProfile(cellType, section.Modules);
    }

    private static List<string> ModulesIn(string snippet) => [.. ScanModuleYaml.Extract(snippet).Modules?.Keys ?? []];

    private static void AssertSameProfile(ScanProfileResolution expected, ScanProfileResolution actual, string where)
    {
        Assert.Equal(expected.CellType, actual.CellType);
        Assert.Equal(expected.Entries.Select(entry => entry.Id), actual.Entries.Select(entry => entry.Id));
        foreach (var (wanted, got) in expected.Entries.Zip(actual.Entries))
        {
            var at = $"{where}/{wanted.Id}";
            Assert.True(wanted.Enabled == got.Enabled, $"{at}: enabled");
            Assert.True(string.Equals(wanted.Mode, got.Mode, StringComparison.Ordinal), $"{at}: mode {wanted.Mode} vs {got.Mode}");
            Assert.True(wanted.Required == got.Required, $"{at}: required");
            Assert.True(wanted.WillRun == got.WillRun, $"{at}: will run");
            Assert.True(string.Equals(wanted.SkipReason, got.SkipReason, StringComparison.Ordinal), $"{at}: skip reason");
            Assert.Equal(wanted.Options.Keys, got.Options.Keys);
            foreach (var name in wanted.Options.Keys)
            {
                Assert.True(JsonElement.DeepEquals(wanted.Options[name], got.Options[name]), $"{at}: option {name} is {got.Options[name].GetRawText()}, not {wanted.Options[name].GetRawText()}");
            }
        }
    }

    // ----- What is listed -----

    [Theory]
    [MemberData(nameof(CellTypes))]
    public void Build_OfAProfileThatMatchesTheDefaults_IsACommentOnlyBlock_ThatSaysNothingNeedsToBeAdded(string cellType)
    {
        var defaults = Catalog.ResolveProfile(cellType);

        var snippet = ScanOverrideSnippet.Build(defaults, defaults);

        Assert.Equal(Nothing(cellType), snippet);
        Assert.All(Lines(snippet), line => Assert.StartsWith("#", line, StringComparison.Ordinal));
        var section = ScanModuleYaml.Extract(snippet);
        Assert.Null(section.Error);
        Assert.Null(section.Modules);
    }

    [Theory]
    [MemberData(nameof(CellTypes))]
    public void Build_ListsOnlyTheModulesThatDifferFromTheDefault_EachOnce_InIdOrder(string cellType)
    {
        var defaults = Catalog.ResolveProfile(cellType);
        var flipped = new[] { "purview", "defender-ti", "backup-threat-verdict", "defender-storage-scan" };
        var (_, _, snippet) = Written(cellType, [.. flipped.Select(id => (id, $$"""{ "enabled": {{(!defaults.Entries.Single(entry => entry.Id == id).Enabled).ToString().ToLowerInvariant()}} }"""))]);

        Assert.Equal(flipped.Order(StringComparer.Ordinal), ModulesIn(snippet));
        foreach (var id in flipped)
        {
            Assert.Equal(1, Lines(snippet).Count(line => line == $"    {id}:"));
        }

        Assert.Equal(Header(cellType), string.Join("", Lines(snippet).Take(2).Select(line => line + "\n")));
    }

    [Fact]
    public void Build_ADisabledRecommendedModule_IsWrittenAsEnabledFalse_AndNothingElse()
    {
        var (_, _, snippet) = Written(ScanCellTypes.ValidationTwin, ("defender-storage-scan", """{ "enabled": false }"""));

        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: false\n", snippet);
    }

    [Fact]
    public void Build_ADisabledModuleThatIsOffByDefault_IsNotListed()
    {
        // Switched off in the manifest as it is by default: nothing to add. Its other settings are ignored when it is off.
        var (_, shown, snippet) = Written(ScanCellTypes.ValidationTwin, ("purview", """{ "enabled": false, "mode": "advisory", "options": { "timeoutMinutes": 60 } }"""));

        Assert.Equal(Nothing("validation-twin"), snippet);
        Assert.Equal("override", shown.Entries.Single(entry => entry.Id == "purview").Source);
    }

    [Fact]
    public void Build_AModuleSwitchedOnThatIsOffByDefault_IsWrittenAsEnabledTrue_AndNothingElse()
    {
        var (_, _, snippet) = Written(ScanCellTypes.ValidationTwin, ("purview", """{ "enabled": true }"""));

        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    purview:\n      enabled: true\n", snippet);
    }

    [Fact]
    public void Build_AnEntryThatSaysWhatTheDefaultSays_IsNotListed_EvenWhenItIsSpelledOut()
    {
        // Spelled out in full, and equal to the defaults of the validation twin (enabled, gate, not required, default options).
        var (_, shown, snippet) = Written(
            ScanCellTypes.ValidationTwin,
            ("defender-storage-scan", """{ "enabled": true, "mode": "gate", "required": false, "options": { "maxScanGb": 500, "timeoutMinutes": 30, "remediation": "none" } }"""));

        Assert.Equal(Nothing("validation-twin"), snippet);
        Assert.Equal("override", shown.Entries.Single(entry => entry.Id == "defender-storage-scan").Source);
    }

    public static TheoryData<string, string, string, string> SettingsThatDiffer => new()
    {
        // A mode that differs, and nothing else.
        { ScanCellTypes.Forensic, "defender-posture", """{ "enabled": true, "mode": "gate" }""", "      enabled: true\n      mode: gate\n" },
        // A required flag that differs from a gate module that is required by default.
        { ScanCellTypes.Forensic, "defender-storage-scan", """{ "enabled": true, "required": false }""", "      enabled: true\n      required: false\n" },
        // The mode of a gate module that is not required by default.
        { ScanCellTypes.ValidationTwin, "defender-storage-scan", """{ "enabled": true, "mode": "advisory" }""", "      enabled: true\n      mode: advisory\n" },
        // Both differ, and the required flag has to say so, because a required module must be a gate.
        { ScanCellTypes.RecoveryTwinPersistent, "defender-storage-scan", """{ "enabled": true, "mode": "advisory", "required": false }""", "      enabled: true\n      mode: advisory\n      required: false\n" },
        // A required flag that is true where the default is false.
        { ScanCellTypes.ValidationTwin, "defender-storage-scan", """{ "enabled": true, "required": true }""", "      enabled: true\n      required: true\n" },
    };

    [Theory]
    [MemberData(nameof(SettingsThatDiffer))]
    public void Build_WritesTheModeAndTheRequiredFlag_OnlyWhenTheyDiffer(string cellType, string id, string entry, string body)
    {
        var (_, _, snippet) = Written(cellType, (id, entry));

        Assert.Equal(Header(cellType) + $"spec:\n  modules:\n    {id}:\n" + body, snippet);
    }

    [Fact]
    public void Build_AnOption_IsWrittenOnlyWhenItsValueChanged()
    {
        var (_, _, snippet) = Written(ScanCellTypes.ValidationTwin, ("defender-storage-scan", """{ "enabled": true, "options": { "maxScanGb": 100, "timeoutMinutes": 30, "remediation": "none" } }"""));

        // timeoutMinutes and remediation are given, but equal to the descriptor's defaults.
        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    defender-storage-scan:\n      enabled: true\n      options:\n        maxScanGb: 100\n", snippet);
    }

    [Fact]
    public void Build_SeveralOptionsAndModules_AreWrittenInOrdinalOrder()
    {
        var (_, _, snippet) = Written(
            ScanCellTypes.Forensic,
            ("defender-storage-scan", """{ "enabled": true, "options": { "timeoutMinutes": 45, "maxScanGb": 100.5 } }"""),
            ("defender-posture", """{ "enabled": false }"""));

        Assert.Equal(
            Header("forensic") + "spec:\n  modules:\n    defender-posture:\n      enabled: false\n    defender-storage-scan:\n      enabled: true\n      options:\n        maxScanGb: 100.5\n        timeoutMinutes: 45\n",
            snippet);
    }

    [Fact]
    public void Build_AnOptionOfAModuleThatIsSwitchedOff_IsNotWritten()
    {
        var (_, _, snippet) = Written(ScanCellTypes.ValidationTwin, ("defender-posture", """{ "enabled": false, "options": { "timeoutMinutes": 99 } }"""));

        Assert.Equal(Header("validation-twin") + "spec:\n  modules:\n    defender-posture:\n      enabled: false\n", snippet);
    }

    [Theory]
    [InlineData("valid-passthrough")]
    [InlineData("valid-typo-warning")]
    public void Build_NeverWritesAKeyThatIsNotAScanModule(string fixture)
    {
        var defaults = Catalog.ResolveProfile(ScanCellTypes.Forensic);
        var shown = Catalog.ResolveProfile(ScanCellTypes.Forensic, ModulesOf(fixture));

        var written = ScanOverrideSnippet.Build(defaults, shown);

        // The profile of these fixtures differs from the defaults in no scan module, and what they carry besides stays out.
        Assert.Equal(Nothing("forensic"), written);
        Assert.DoesNotContain("partner-scan", written, StringComparison.Ordinal);
        Assert.DoesNotContain("cell-networking", written, StringComparison.Ordinal);
        Assert.DoesNotContain("defender-storage-scn", written, StringComparison.Ordinal);
        Assert.NotEmpty(shown.PassThroughKeys.Concat(shown.Warnings));
    }

    private static IReadOnlyDictionary<string, JsonElement> ModulesOf(string fixture)
    {
        // A flow mapping on one line: the lines of a multi-line one would have to be indented under their key.
        var compact = JsonSerializer.Serialize(Json(File.ReadAllText(Path.Combine(Profiles, fixture + ".json"))));
        var section = ScanModuleYaml.Extract("spec:\n  modules: " + compact + "\n");
        Assert.Null(section.Error);
        return section.Modules!;
    }

    // ----- Differs and OverrideOf -----

    [Theory]
    [MemberData(nameof(CellTypes))]
    public void Differs_IsFalseForEveryModuleOfTheDefaults_AndTrueForEachSettingThatIsChanged(string cellType)
    {
        var defaults = Catalog.ResolveProfile(cellType);

        foreach (var entry in defaults.Entries)
        {
            Assert.False(ScanOverrideSnippet.Differs(entry, entry), entry.Id);
            Assert.True(ScanOverrideSnippet.Differs(entry, entry with { Enabled = !entry.Enabled }), $"{entry.Id}: enabled");
            if (entry.Enabled)
            {
                Assert.True(ScanOverrideSnippet.Differs(entry, entry with { Mode = entry.Mode == ScanModes.Gate ? ScanModes.Advisory : ScanModes.Gate }), $"{entry.Id}: mode");
                Assert.True(ScanOverrideSnippet.Differs(entry, entry with { Required = !entry.Required }), $"{entry.Id}: required");
                Assert.True(ScanOverrideSnippet.Differs(entry, entry with { Options = entry.Options.ToDictionary(option => option.Key, option => option.Key == "timeoutMinutes" ? Json("481") : option.Value) }), $"{entry.Id}: option");
            }
            else
            {
                // A module that is off ignores the rest of its entry, so a changed mode of an off module is no difference.
                Assert.False(ScanOverrideSnippet.Differs(entry, entry with { Mode = entry.Mode == ScanModes.Gate ? ScanModes.Advisory : ScanModes.Gate }), $"{entry.Id}: mode of an off module");
            }
        }
    }

    [Fact]
    public void Differs_ComparesNumbersByValue()
    {
        var entry = Catalog.ResolveProfile(ScanCellTypes.ValidationTwin).Entries.Single(candidate => candidate.Id == "defender-storage-scan");
        var sameValue = entry with { Options = entry.Options.ToDictionary(option => option.Key, option => option.Key == "maxScanGb" ? Json("5E2") : option.Value) };

        Assert.False(ScanOverrideSnippet.Differs(entry, sameValue));
        Assert.Equal("""{"enabled":true}""", ScanOverrideSnippet.OverrideOf(entry, sameValue).GetRawText());
    }

    [Fact]
    public void OverrideOf_IsTheSmallestEntryThatGivesTheValues()
    {
        var defaults = Catalog.ResolveProfile(ScanCellTypes.Forensic).Entries.Single(entry => entry.Id == "defender-storage-scan");
        var changed = Catalog.ResolveProfile(ScanCellTypes.Forensic, Overrides(("defender-storage-scan", """{ "enabled": true, "mode": "advisory", "required": false, "options": { "maxScanGb": 7 } }"""))).Entries.Single(entry => entry.Id == "defender-storage-scan");

        Assert.Equal("""{"enabled":true,"mode":"advisory","required":false,"options":{"maxScanGb":7}}""", ScanOverrideSnippet.OverrideOf(defaults, changed).GetRawText());
        Assert.Equal("""{"enabled":true}""", ScanOverrideSnippet.OverrideOf(defaults, defaults).GetRawText());
        Assert.Equal("""{"enabled":false}""", ScanOverrideSnippet.OverrideOf(defaults, defaults with { Enabled = false, Mode = ScanModes.Advisory }).GetRawText());
    }

    // ----- Reading it back -----

    private static void AssertRoundTrips(ScanCatalogService catalog, string cellType, ScanProfileResolution defaults, ScanProfileResolution shown, string snippet, string where)
    {
        // The manifest rules accept it as the scan section of a manifest.
        Assert.Empty(ScanModuleValidation.ValidateManifest(catalog.Modules, snippet));

        var again = Extracted(catalog, cellType, snippet);
        AssertSameProfile(shown, again, where);

        // What is written is exactly what differs from the defaults, and it comes back as an override; the rest comes back as a default.
        var differing = shown.Entries.Where(entry => ScanOverrideSnippet.Differs(defaults.Entries.Single(candidate => candidate.Id == entry.Id), entry)).Select(entry => entry.Id).ToList();
        Assert.Equal(differing, ModulesIn(snippet));
        Assert.Equal(differing, again.Entries.Where(entry => entry.Source == ScanEntrySources.Override).Select(entry => entry.Id));
        Assert.All(again.Entries.Where(entry => !differing.Contains(entry.Id)), entry => Assert.Equal(ScanEntrySources.Default, entry.Source));

        // Writing the profile that was read back gives the same snippet.
        Assert.Equal(snippet, ScanOverrideSnippet.Build(defaults, again));
    }

    [Theory]
    [MemberData(nameof(ValidFixtures))]
    public void Build_RoundTrips_EveryValidSharedFixtureProfile_InEveryCellType(string fixture)
    {
        var modules = ModulesOf(fixture);
        foreach (var cellType in ScanCellTypes.All)
        {
            var defaults = Catalog.ResolveProfile(cellType);
            var shown = Catalog.ResolveProfile(cellType, modules);

            AssertRoundTrips(Catalog, cellType, defaults, shown, ScanOverrideSnippet.Build(defaults, shown), $"{fixture}/{cellType}");
        }
    }

    [Fact]
    public void TheSharedFixtures_ThatWereRead_AreTheValidOnesAndThereAreSome()
    {
        // A theory over an empty folder passes with no case, so the set is held to a floor and to the names that matter.
        var names = FixtureNames();

        Assert.True(names.Count >= 8, $"Only {names.Count} valid fixtures were found under {Profiles}.");
        Assert.Contains("valid-override-all-fields", names);
        Assert.Contains("valid-disable-recommended", names);
    }

    [Fact]
    public void Build_IsTheSame_WhateverTheOrderOfTheKeysInTheManifest()
    {
        var one = ScanOverrideSnippet.Build(Catalog.ResolveProfile(ScanCellTypes.Forensic), Catalog.ResolveProfile(ScanCellTypes.Forensic, ModulesOf("valid-ordering-a")));
        var other = ScanOverrideSnippet.Build(Catalog.ResolveProfile(ScanCellTypes.Forensic), Catalog.ResolveProfile(ScanCellTypes.Forensic, ModulesOf("valid-ordering-b")));

        Assert.Equal(one, other);
    }

    [Fact]
    public void Build_RoundTripsProfilesOfEveryKind_ThatTheCatalogAccepts()
    {
        // A seeded walk over the valid settings of every module: on or off, either mode where the class allows it, required where the
        // mode allows it, and the options that have bounds. The catalog accepts each profile or the test fails before it asks the snippet.
        var random = new Random(20261102);
        var checkedProfiles = 0;
        for (var round = 0; round < 60; round++)
        {
            foreach (var cellType in ScanCellTypes.All)
            {
                var defaults = Catalog.ResolveProfile(cellType);
                var overrides = RandomOverrides(random, defaults);
                var shown = Catalog.ResolveProfile(cellType, overrides.ToDictionary(pair => pair.Key, pair => JsonSerializer.SerializeToElement(pair.Value), StringComparer.Ordinal));

                AssertRoundTrips(Catalog, cellType, defaults, shown, ScanOverrideSnippet.Build(defaults, shown), $"round {round}/{cellType}");
                checkedProfiles++;
            }
        }

        Assert.Equal(300, checkedProfiles);
    }

    private static Dictionary<string, JsonObject> RandomOverrides(Random random, ScanProfileResolution defaults)
    {
        var overrides = new Dictionary<string, JsonObject>(StringComparer.Ordinal);
        foreach (var module in Catalog.Modules)
        {
            if (random.Next(3) != 0)
            {
                continue;
            }

            var baseline = defaults.Entries.Single(entry => entry.Id == module.Id);
            var advisoryOnly = ScanModuleClasses.IsAdvisoryOnly(module.Class);
            var entry = new JsonObject();
            var enabled = random.Next(4) != 0;
            entry["enabled"] = enabled;
            if (enabled)
            {
                string? mode = null;
                bool? required = null;
                if (random.Next(2) == 0)
                {
                    mode = advisoryOnly || random.Next(2) == 0 ? ScanModes.Advisory : ScanModes.Gate;
                    entry["mode"] = mode;
                }

                var effectiveMode = mode ?? baseline.Mode;
                if (random.Next(2) == 0)
                {
                    required = effectiveMode == ScanModes.Gate && !advisoryOnly && random.Next(2) == 0;
                    entry["required"] = required;
                }

                // A required flag that the defaults give stays with the entry, and needs the gate mode.
                if ((required ?? baseline.Required) && effectiveMode != ScanModes.Gate)
                {
                    entry["required"] = false;
                }

                var options = new JsonObject();
                if (random.Next(2) == 0)
                {
                    options["timeoutMinutes"] = random.Next(1, 481);
                }

                if (module.Id == "defender-storage-scan" && random.Next(2) == 0)
                {
                    options["maxScanGb"] = random.Next(2) == 0 ? random.Next(1, 10001) : Math.Round((random.NextDouble() * 9998) + 1, 2);
                }

                if (options.Count > 0)
                {
                    entry["options"] = options;
                }
            }

            overrides[module.Id] = entry;
        }

        return overrides;
    }

    // ----- Text in options -----

    private static TempCatalog RichCatalog(out ScanCatalogService catalog)
    {
        var temp = new TempCatalog();
        var root = TempCatalog.BaselineDescriptor();
        root["id"] = "rich-options";
        var options = (JsonObject)root["options"]!;
        options["defaults"] = JsonNode.Parse("""{ "label": "plain", "paths": ["a", "b"], "flag": false, "ratio": 0.5, "nested": { "k": "v", "list": [1, 2] }, "remediation": "none" }""");
        options["schema"] = JsonNode.Parse(
            """{ "type": "object", "additionalProperties": false, "properties": { "label": { "type": "string", "maxLength": 5000 }, "paths": { "type": "array", "items": { "type": "string" }, "maxItems": 20 }, "flag": { "type": "boolean" }, "ratio": { "type": "number" }, "nested": { "type": "object" }, "remediation": { "enum": ["none"] } } }""");
        temp.Write("rich-options.json", root.ToJsonString());
        catalog = new ScanCatalogService(temp.Path);
        return temp;
    }

    public static TheoryData<string> TrickyStrings =>
    [
        "true", "false", "null", "Null", "NULL", "~", "yes", "No", "on", "OFF", "y", "123", "-5", "1e3", "0x1F", "0o17", ".inf", ".nan", "<<", "=",
        "a: b", "a #b", "# not a comment", "- dash", "? q", "[bracket]", "{brace}", "*star", "&anchor", "!tag", "%percent", "@at", "`tick", "|pipe", ">fold",
        " leading space", "trailing space ", "line one\nline two", "tab\there", "return\r\nnewline", "say \"hello\"", "back\\slash", "\\n is not a newline",
        "ünïcödé ✓", "emoji 😀 pair", "nbsp\u00A0here", "invisible\u200Bspace", "bom\uFEFFhere", "next\u0085line", "sep\u2028arator", "para\u2029graph", "bell\u0001", "del\u007F",
        "", "Plain", "kebab-case-token", "snake_case_token", "dotted.token", new string('x', 1500),
    ];

    [Theory]
    [MemberData(nameof(TrickyStrings))]
    public void Build_WritesATextOption_ThatReadsBackAsTheSameText(string text)
    {
        using var temp = RichCatalog(out var catalog);
        var defaults = catalog.ResolveProfile(ScanCellTypes.Forensic);
        var entry = new JsonObject { ["enabled"] = true, ["options"] = new JsonObject { ["label"] = text } };
        var shown = catalog.ResolveProfile(ScanCellTypes.Forensic, new Dictionary<string, JsonElement> { ["rich-options"] = JsonSerializer.SerializeToElement(entry) });

        var snippet = ScanOverrideSnippet.Build(defaults, shown);

        AssertRoundTrips(catalog, ScanCellTypes.Forensic, defaults, shown, snippet, "text");
        Assert.Equal(text, Extracted(catalog, ScanCellTypes.Forensic, snippet).Entries.Single(candidate => candidate.Id == "rich-options").Options["label"].GetString());
    }

    [Fact]
    public void Build_WritesOptionsOfEveryKind_ThatReadBackAsTheSameValues()
    {
        using var temp = RichCatalog(out var catalog);
        var defaults = catalog.ResolveProfile(ScanCellTypes.Forensic);
        var entry = JsonNode.Parse(
            """{ "enabled": true, "options": { "label": "x", "paths": ["with \"quote\"", "", "true", "line\nbreak"], "flag": true, "ratio": -2.5, "nested": { "<<": 1, "a b": [ { "deep": [null, true, 1e2, "s"] }, [], {} ], "": "empty key" } } }""")!;
        var shown = catalog.ResolveProfile(ScanCellTypes.Forensic, new Dictionary<string, JsonElement> { ["rich-options"] = JsonSerializer.SerializeToElement(entry) });

        var snippet = ScanOverrideSnippet.Build(defaults, shown);

        AssertRoundTrips(catalog, ScanCellTypes.Forensic, defaults, shown, snippet, "kinds");
        Assert.Contains("        flag: true\n", snippet, StringComparison.Ordinal);
        Assert.Contains("        ratio: -2.5\n", snippet, StringComparison.Ordinal);

        // Inside a flow collection every string is quoted and every key too, and numbers are the ones the manifest reader makes.
        Assert.Contains("        paths: [ \"with \\\"quote\\\"\", \"\", \"true\", \"line\\nbreak\" ]\n", snippet, StringComparison.Ordinal);
        Assert.Contains("        nested: { \"<<\": 1, \"a b\": [ { \"deep\": [ null, true, 100, \"s\" ] }, [], {} ], \"\": \"empty key\" }\n", snippet, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("a\u200Bb\u0085c\u2028d", "label: \"a\\u200Bb\\x85c\\u2028d\"\n")]
    [InlineData("a\u00A0b\u2003c", "label: \"a\\xA0b\\u2003c\"\n")]
    [InlineData("a\U000E0001b", "label: \"a\\U000E0001b\"\n")]
    [InlineData("a\uE000b", "label: \"a\\uE000b\"\n")]
    [InlineData("a\u0001b\u007Fc", "label: \"a\\x01b\\x7Fc\"\n")]
    public void Build_WritesAnInvisibleCharacterInATextOption_AsAnEscapeSoItCanBeSeen(string text, string expected)
    {
        using var temp = RichCatalog(out var catalog);
        var defaults = catalog.ResolveProfile(ScanCellTypes.Forensic);
        var entry = new JsonObject { ["enabled"] = true, ["options"] = new JsonObject { ["label"] = text } };
        var shown = catalog.ResolveProfile(ScanCellTypes.Forensic, new Dictionary<string, JsonElement> { ["rich-options"] = JsonSerializer.SerializeToElement(entry) });

        var snippet = ScanOverrideSnippet.Build(defaults, shown);

        Assert.Contains("        " + expected, snippet, StringComparison.Ordinal);
        foreach (var rune in text.EnumerateRunes().Where(rune => !Rune.IsLetterOrDigit(rune)))
        {
            Assert.False(snippet.Contains(rune.ToString(), StringComparison.Ordinal), $"U+{rune.Value:X4} is written raw");
        }

        AssertRoundTrips(catalog, ScanCellTypes.Forensic, defaults, shown, snippet, "invisible");
    }

    [Theory]
    [InlineData("other-plain", "label: other-plain\n")]
    [InlineData("kebab-case", "label: kebab-case\n")]
    [InlineData("none", "label: none\n")]
    [InlineData("true", "label: \"true\"\n")]
    [InlineData("no", "label: \"no\"\n")]
    [InlineData("123", "label: \"123\"\n")]
    [InlineData("two words", "label: \"two words\"\n")]
    [InlineData("a: b", "label: \"a: b\"\n")]
    [InlineData("", "label: \"\"\n")]
    public void Build_WritesATextPlain_OnlyWhenNoReaderCouldTakeItForAnotherKindOfValue(string text, string expected)
    {
        using var temp = RichCatalog(out var catalog);
        var defaults = catalog.ResolveProfile(ScanCellTypes.Forensic);
        var entry = new JsonObject { ["enabled"] = true, ["options"] = new JsonObject { ["label"] = text } };
        var shown = catalog.ResolveProfile(ScanCellTypes.Forensic, new Dictionary<string, JsonElement> { ["rich-options"] = JsonSerializer.SerializeToElement(entry) });

        var snippet = ScanOverrideSnippet.Build(defaults, shown);

        Assert.Contains("        " + expected, snippet, StringComparison.Ordinal);
    }

    // ----- Order, culture and refusals -----

    private static ScanProfileEntry Entry(string id, bool enabled) => new()
    {
        Id = id,
        Enabled = enabled,
        Mode = ScanModes.Advisory,
        Required = false,
        Options = new Dictionary<string, JsonElement>(),
        Source = enabled ? ScanEntrySources.Default : ScanEntrySources.Override,
        // The entries of these tests belong to no catalog, so none names a script: a module that is on is not implemented, and one that is off is disabled.
        WillRun = false,
        SkipReason = enabled ? ScanSkipReasons.NotImplemented : ScanSkipReasons.Disabled,
    };

    private static ScanProfileResolution Resolution(string cellType, params ScanProfileEntry[] entries) => new()
    {
        CellType = cellType,
        Source = ScanProfileSources.Overrides,
        Entries = entries,
        PassThroughKeys = [],
        Warnings = [],
    };

    [Fact]
    public void Build_WritesTheModulesInOrdinalOrder_UnderAnyCulture_WhateverOrderTheProfileHasThem()
    {
        // In Lithuanian "y" sorts between "i" and "j"; an ordinal order does not care which culture is current.
        Assert.True(new CultureInfo("lt-LT").CompareInfo.Compare("y-x", "j-x", CompareOptions.None) < 0, "This machine does not collate Lithuanian differently from an ordinal order, so the test would prove nothing.");
        var defaults = Resolution(ScanCellTypes.Forensic, Entry("y-x", true), Entry("j-x", true), Entry("i-x", true));
        var shown = Resolution(ScanCellTypes.Forensic, Entry("y-x", false), Entry("i-x", false), Entry("j-x", false));
        var before = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = new CultureInfo("lt-LT");

            var snippet = ScanOverrideSnippet.Build(defaults, shown);

            Assert.Equal(["    i-x:", "    j-x:", "    y-x:"], Lines(snippet).Where(line => line.StartsWith("    ", StringComparison.Ordinal) && line.EndsWith(':')));
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Fact]
    public void Build_WritesOptionsInOrdinalOrder_UnderAnyCulture()
    {
        // Names that are plain words in every YAML reader, so only the order is under test; "y" alone would be quoted as a flag.
        Assert.True(new CultureInfo("lt-LT").CompareInfo.Compare("ya", "ja", CompareOptions.None) < 0);
        var baseline = Entry("m-x", true) with { Options = new Dictionary<string, JsonElement> { ["ia"] = Json("1"), ["ja"] = Json("1"), ["ya"] = Json("1") } };
        var changed = baseline with { Options = new Dictionary<string, JsonElement> { ["ya"] = Json("2"), ["ja"] = Json("2"), ["ia"] = Json("2") } };
        var before = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = new CultureInfo("lt-LT");

            var snippet = ScanOverrideSnippet.Build(Resolution(ScanCellTypes.Forensic, baseline), Resolution(ScanCellTypes.Forensic, changed));

            Assert.Equal(["        ia: 2", "        ja: 2", "        ya: 2"], Lines(snippet).Where(line => line.StartsWith("        ", StringComparison.Ordinal)));
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Fact]
    public void Build_NumbersAreWrittenWithTheInvariantCulture()
    {
        var before = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = new CultureInfo("de-DE");
            var (_, _, snippet) = Written(ScanCellTypes.Forensic, ("defender-storage-scan", """{ "enabled": true, "options": { "maxScanGb": 100.5 } }"""));

            Assert.Contains("maxScanGb: 100.5\n", snippet, StringComparison.Ordinal);
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Fact]
    public void Build_Refuses_ProfilesOfDifferentCellTypes()
    {
        var failure = Assert.Throws<ArgumentException>(() => ScanOverrideSnippet.Build(Catalog.ResolveProfile(ScanCellTypes.Forensic), Catalog.ResolveProfile(ScanCellTypes.Analytics)));

        Assert.Equal("The profile and the defaults are for different CELL types.", ServiceErrors.MessageOf(failure));
    }

    [Fact]
    public void Build_Refuses_AModuleThatTheDefaultsDoNotHave_WithoutEchoingItRaw()
    {
        var defaults = Resolution(ScanCellTypes.Forensic, Entry("i-x", true));
        var shown = Resolution(ScanCellTypes.Forensic, Entry("i-x", true), Entry("evil\nmodule", false));

        var failure = Assert.Throws<ArgumentException>(() => ScanOverrideSnippet.Build(defaults, shown));

        Assert.Equal("The defaults have no module 'evil?module'.", ServiceErrors.MessageOf(failure));
    }

    [Fact]
    public void Build_AndTheOtherMembers_RefuseNull()
    {
        var defaults = Catalog.ResolveProfile(ScanCellTypes.Forensic);

        Assert.Throws<ArgumentNullException>(() => ScanOverrideSnippet.Build(null!, defaults));
        Assert.Throws<ArgumentNullException>(() => ScanOverrideSnippet.Build(defaults, null!));
        Assert.Throws<ArgumentNullException>(() => ScanOverrideSnippet.Differs(null!, defaults.Entries[0]));
        Assert.Throws<ArgumentNullException>(() => ScanOverrideSnippet.Differs(defaults.Entries[0], null!));
        Assert.Throws<ArgumentNullException>(() => ScanOverrideSnippet.OverrideOf(null!, defaults.Entries[0]));
        Assert.Throws<ArgumentNullException>(() => ScanOverrideSnippet.OverrideOf(defaults.Entries[0], null!));
    }

    [Theory]
    [InlineData("y", "\"y\"")]
    [InlineData("N", "\"N\"")]
    [InlineData("on", "\"on\"")]
    [InlineData("Null", "\"Null\"")]
    [InlineData("1a", "\"1a\"")]
    [InlineData("a b", "\"a b\"")]
    [InlineData("a:b", "\"a:b\"")]
    [InlineData("ok_name.v-2", "ok_name.v-2")]
    [InlineData("maxScanGb", "maxScanGb")]
    public void Build_QuotesAnOptionNameUnlessItIsAPlainWord_AndTheNameReadsBackAsItWas(string name, string written)
    {
        var baseline = Entry("m-x", true) with { Options = new Dictionary<string, JsonElement> { [name] = Json("1") } };
        var changed = baseline with { Options = new Dictionary<string, JsonElement> { [name] = Json("2") } };

        var snippet = ScanOverrideSnippet.Build(Resolution(ScanCellTypes.Forensic, baseline), Resolution(ScanCellTypes.Forensic, changed));

        Assert.Contains($"        {written}: 2\n", snippet, StringComparison.Ordinal);
        var read = ScanModuleYaml.Extract(snippet);
        Assert.Null(read.Error);
        Assert.Equal(name, read.Modules!["m-x"].GetProperty("options").EnumerateObject().Single().Name);
    }

    [Theory]
    [InlineData("1e2", "100")]
    [InlineData("5E2", "500")]
    [InlineData("100.50", "100.5")]
    [InlineData("0.10", "0.1")]
    [InlineData("-0", "0")]
    [InlineData("-0.0", "0")]
    [InlineData("2.50E+3", "2500")]
    [InlineData("1.5e-7", "1.5E-07")]
    [InlineData("12345678901234567890", "12345678901234567890")]
    [InlineData("-2.5", "-2.5")]
    public void Build_WritesANumberTheWayTheManifestReaderSpellsIt_SoReadingTheSnippetAndWritingItAgainChangesNothing(string given, string written)
    {
        using var temp = RichCatalog(out var catalog);
        var defaults = catalog.ResolveProfile(ScanCellTypes.Forensic);
        var entry = JsonNode.Parse($$"""{ "enabled": true, "options": { "ratio": {{given}} } }""")!;
        var shown = catalog.ResolveProfile(ScanCellTypes.Forensic, new Dictionary<string, JsonElement> { ["rich-options"] = JsonSerializer.SerializeToElement(entry) });

        var snippet = ScanOverrideSnippet.Build(defaults, shown);

        Assert.Contains($"        ratio: {written}\n", snippet, StringComparison.Ordinal);
        AssertRoundTrips(catalog, ScanCellTypes.Forensic, defaults, shown, snippet, "number");
    }

    [Fact]
    public void TheSnippet_UsesLineFeedsOnly_AndEndsWithOne()
    {
        var (_, _, snippet) = Written(ScanCellTypes.Forensic, ("defender-posture", """{ "enabled": false }"""), ("purview", """{ "enabled": false }"""));

        Assert.DoesNotContain('\r', snippet);
        Assert.EndsWith("\n", snippet, StringComparison.Ordinal);
        Assert.DoesNotContain("\n\n", snippet, StringComparison.Ordinal);
    }

    // ----- Words that another reader takes for a flag, the header comment, and a culture with another minus sign -----

    // The words that a YAML reader can take for a flag or a null (1.1 and 1.2), spelled out here and not read from the class under
    // test. Each is tried in three spellings, because a reader that folds case takes every one of them for the same value.
    private static readonly string[] WordsTakenForAFlagOrANull = ["true", "false", "null", "yes", "no", "on", "off", "y", "n"];

    public static TheoryData<string> ReservedSpellings =>
        [.. WordsTakenForAFlagOrANull
            .SelectMany(word => new[] { word, word.ToUpperInvariant(), char.ToUpperInvariant(word[0]) + word[1..] })
            .Distinct(StringComparer.Ordinal)];

    [Theory]
    [MemberData(nameof(ReservedSpellings))]
    public void Build_QuotesATextOptionThatAnotherReaderTakesForAFlagOrANull_InEverySpelling_AndItReadsBackAsTheText(string word)
    {
        var baseline = Entry("m-x", true) with { Options = new Dictionary<string, JsonElement> { ["label"] = Json("\"other-plain\"") } };
        var changed = baseline with { Options = new Dictionary<string, JsonElement> { ["label"] = JsonSerializer.SerializeToElement(word) } };

        var snippet = ScanOverrideSnippet.Build(Resolution(ScanCellTypes.Forensic, baseline), Resolution(ScanCellTypes.Forensic, changed));

        Assert.Equal(Header(ScanCellTypes.Forensic) + $"spec:\n  modules:\n    m-x:\n      enabled: true\n      options:\n        label: \"{word}\"\n", snippet);
        var read = ScanModuleYaml.Extract(snippet);
        Assert.Null(read.Error);
        Assert.Equal(word, read.Modules!["m-x"].GetProperty("options").GetProperty("label").GetString());
    }

    [Theory]
    [MemberData(nameof(ReservedSpellings))]
    public void Build_QuotesAnOptionNameThatAnotherReaderTakesForAFlagOrANull_InEverySpelling_AndTheNameReadsBackAsItWas(string word)
    {
        var baseline = Entry("m-x", true) with { Options = new Dictionary<string, JsonElement> { [word] = Json("1") } };
        var changed = baseline with { Options = new Dictionary<string, JsonElement> { [word] = Json("2") } };

        var snippet = ScanOverrideSnippet.Build(Resolution(ScanCellTypes.Forensic, baseline), Resolution(ScanCellTypes.Forensic, changed));

        Assert.Equal(Header(ScanCellTypes.Forensic) + $"spec:\n  modules:\n    m-x:\n      enabled: true\n      options:\n        \"{word}\": 2\n", snippet);
        var read = ScanModuleYaml.Extract(snippet);
        Assert.Null(read.Error);
        Assert.Equal(word, read.Modules!["m-x"].GetProperty("options").EnumerateObject().Single().Name);
    }

    // A CELL type is one of five known words, but a profile carries it as a string, and the header comment has to keep whatever it
    // is on its own line: a line break in it would end the comment and start a line of the manifest the person pastes this into.
    // The class writes it as the scan messages do, each control, separator or line break as "?" and at most 64 characters.
    public static TheoryData<string, string> CellTypesThatCouldBreakTheComment => new()
    {
        { "forensic\nspec:\n  modules:\n    evil:\n      enabled: false", "forensic?spec:?  modules:?    evil:?      enabled: false" },
        { "forensic\r\nspec:\r\n  modules:\r\n    evil:\r\n", "forensic??spec:??  modules:??    evil:??" },
        { "forensic\rspec:\r  modules:\r    evil:", "forensic?spec:?  modules:?    evil:" },
        { "forensic\u0085spec:\u0085  modules:\u0085    evil:", "forensic?spec:?  modules:?    evil:" },
        { "forensic\u2028spec:\u2028  modules:\u2028    evil:", "forensic?spec:?  modules:?    evil:" },
        { "forensic\u2029spec:\u2029  modules:\u2029    evil:", "forensic?spec:?  modules:?    evil:" },
        { new string('x', 100), new string('x', 64) + "..." },
    };

    [Theory]
    [MemberData(nameof(CellTypesThatCouldBreakTheComment))]
    public void Build_OfAProfileThatMatchesTheDefaults_KeepsTheCellTypeOnOneCommentLine_WhateverItHolds(string cellType, string safe)
    {
        var defaults = Resolution(cellType, Entry("m-x", true));

        var snippet = ScanOverrideSnippet.Build(defaults, defaults);

        Assert.Equal($"# Nothing needs to be added: this profile matches the defaults of CELL type '{safe}'.\n", snippet);
        Assert.All(Lines(snippet), line => Assert.StartsWith("#", line, StringComparison.Ordinal));
        var section = ScanModuleYaml.Extract(snippet);
        Assert.Null(section.Error);
        Assert.Empty(ModulesIn(snippet));
    }

    [Theory]
    [MemberData(nameof(CellTypesThatCouldBreakTheComment))]
    public void Build_OfAProfileThatDiffers_KeepsTheCellTypeOnOneCommentLine_WhateverItHolds(string cellType, string safe)
    {
        var defaults = Resolution(cellType, Entry("m-x", true));
        var shown = Resolution(cellType, Entry("m-x", false));
        string[] content = ["spec:", "  modules:", "    m-x:", "      enabled: false"];

        var snippet = ScanOverrideSnippet.Build(defaults, shown);

        Assert.Equal(
            [$"# Scan module overrides, written against the defaults of CELL type '{safe}'.", "# Only the settings that differ from those defaults are listed.", .. content],
            Lines(snippet));
        Assert.All(Lines(snippet), line => Assert.True(line.StartsWith('#') || content.Contains(line, StringComparer.Ordinal), $"'{line}' is neither a comment nor a line of the block"));
        var section = ScanModuleYaml.Extract(snippet);
        Assert.Null(section.Error);
        Assert.Equal(["m-x"], ModulesIn(snippet));
    }

    public static TheoryData<string, string> NegativeNumbers => new()
    {
        { "-5", "-5" },
        { "-123456789012345678901234567890", "-123456789012345678901234567890" },
        { "-1e2", "-100" },
        { "-100.5", "-100.5" },
    };

    // The snippet is written and read back by a server that runs under whatever culture it was started with. A number in it is JSON's:
    // the ASCII hyphen-minus and the digits, nothing the culture would spell differently (Swedish writes the minus sign as U+2212).
    private static void AssertANegativeNumberIsWrittenAsJsonSpellsIt(CultureInfo culture, string given, string written)
    {
        var baseline = Entry("m-x", true) with { Options = new Dictionary<string, JsonElement> { ["ratio"] = Json("1") } };
        var changed = baseline with { Options = new Dictionary<string, JsonElement> { ["ratio"] = Json(given) } };
        var before = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = culture;

            var snippet = ScanOverrideSnippet.Build(Resolution(ScanCellTypes.Forensic, baseline), Resolution(ScanCellTypes.Forensic, changed));

            Assert.Equal(Header(ScanCellTypes.Forensic) + $"spec:\n  modules:\n    m-x:\n      enabled: true\n      options:\n        ratio: {written}\n", snippet);
            Assert.All(snippet, character => Assert.True(char.IsAscii(character), $"U+{(int)character:X4} is not ASCII"));
            var read = ScanModuleYaml.Extract(snippet);
            Assert.Null(read.Error);
            Assert.Equal(written, read.Modules!["m-x"].GetProperty("options").GetProperty("ratio").GetRawText());
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Theory]
    [MemberData(nameof(NegativeNumbers))]
    public void Build_WritesANegativeNumberWithTheAsciiHyphenMinus_UnderSwedish(string given, string written)
    {
        var swedish = new CultureInfo("sv-SE");
        Assert.True(swedish.NumberFormat.NegativeSign != "-", "This machine writes the minus sign of Swedish as a hyphen, so the test would prove nothing.");

        AssertANegativeNumberIsWrittenAsJsonSpellsIt(swedish, given, written);
    }

    [Theory]
    [MemberData(nameof(NegativeNumbers))]
    public void Build_WritesANegativeNumberWithTheAsciiHyphenMinus_UnderACultureWhoseMinusSignIsAWord(string given, string written)
    {
        // Made here, so the test does not rest on the culture data of the machine, and with a sign that .NET does not take for a
        // hyphen when it parses, so a number that is parsed with the current culture instead of the invariant one fails as well.
        var culture = (CultureInfo)CultureInfo.InvariantCulture.Clone();
        culture.NumberFormat.NegativeSign = "minus ";
        Assert.Equal("minus 5", (-5).ToString(culture));
        Assert.False(long.TryParse("-5", NumberStyles.AllowLeadingSign, culture, out _), "The culture still reads a hyphen as its minus sign, so the test would prove less than it says.");

        AssertANegativeNumberIsWrittenAsJsonSpellsIt(culture, given, written);
    }

    // ----- Which characters are written as they are, and an option that the defaults lack -----

    // U+FFFF and U+1FFFF are noncharacters, which no version of Unicode will ever assign; U+1F600 is a visible symbol outside the
    // Basic Multilingual Plane, which is written as it is.
    [Theory]
    [InlineData("a\uFFFFb", "label: \"a\\uFFFFb\"\n")]
    [InlineData("a\U0001FFFFb", "label: \"a\\U0001FFFFb\"\n")]
    [InlineData("a\U0001F600b", "label: \"a\U0001F600b\"\n")]
    public void Build_WritesAnUnassignedCodePointAsAnEscape_AndAVisibleOneBeyondTheBasicPlaneAsItIs(string text, string expected)
    {
        var baseline = Entry("m-x", true) with { Options = new Dictionary<string, JsonElement> { ["label"] = Json("\"other-plain\"") } };
        var changed = baseline with { Options = new Dictionary<string, JsonElement> { ["label"] = JsonSerializer.SerializeToElement(text) } };

        var snippet = ScanOverrideSnippet.Build(Resolution(ScanCellTypes.Forensic, baseline), Resolution(ScanCellTypes.Forensic, changed));

        Assert.Equal(Header(ScanCellTypes.Forensic) + "spec:\n  modules:\n    m-x:\n      enabled: true\n      options:\n        " + expected, snippet);
        var read = ScanModuleYaml.Extract(snippet);
        Assert.Null(read.Error);
        Assert.Equal(text, read.Modules!["m-x"].GetProperty("options").GetProperty("label").GetString());
    }

    [Fact]
    public void Build_WritesAHalfOfASurrogatePairInAnOptionNameAsAnEscape_NeverAsACharacter()
    {
        // No JSON string can hold one, but an option name is a .NET string, so the writer does not rely on that.
        var baseline = Entry("m-x", true) with { Options = new Dictionary<string, JsonElement> { ["a\uD800b"] = Json("1"), ["c\uDC00d"] = Json("1") } };
        var changed = baseline with { Options = new Dictionary<string, JsonElement> { ["a\uD800b"] = Json("2"), ["c\uDC00d"] = Json("2") } };

        var snippet = ScanOverrideSnippet.Build(Resolution(ScanCellTypes.Forensic, baseline), Resolution(ScanCellTypes.Forensic, changed));

        Assert.Equal(Header(ScanCellTypes.Forensic) + "spec:\n  modules:\n    m-x:\n      enabled: true\n      options:\n        \"a\\uD800b\": 2\n        \"c\\uDC00d\": 2\n", snippet);
    }

    [Fact]
    public void Build_AnOptionThatTheDefaultsDoNotHave_IsWritten_AndAnUnchangedOneIsNot()
    {
        var baseline = Entry("m-x", true) with { Options = new Dictionary<string, JsonElement> { ["known"] = Json("1") } };
        var changed = baseline with { Options = new Dictionary<string, JsonElement> { ["known"] = Json("1"), ["extra"] = Json("5") } };

        var snippet = ScanOverrideSnippet.Build(Resolution(ScanCellTypes.Forensic, baseline), Resolution(ScanCellTypes.Forensic, changed));

        Assert.Equal(Header(ScanCellTypes.Forensic) + "spec:\n  modules:\n    m-x:\n      enabled: true\n      options:\n        extra: 5\n", snippet);
        Assert.True(ScanOverrideSnippet.Differs(baseline, changed));
        Assert.Equal("""{"enabled":true,"options":{"extra":5}}""", ScanOverrideSnippet.OverrideOf(baseline, changed).GetRawText());
    }
}
