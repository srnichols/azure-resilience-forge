using System.Collections.Immutable;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Mcp;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Validation of the scan entries of a manifest's <c>spec.modules</c>: the extraction of
/// the mapping from YAML with its safety refusals, the rules and their exact messages (shared with the
/// PowerShell resolver), the resolution of a profile for a CELL type, and the hook in <see cref="ManifestService"/>
///. The expectations are written here from the plan and the contract, not read back from the code.
/// </summary>
public sealed class ScanModuleValidationTests(McpErrorContractTests.DemoHost demo) : IClassFixture<McpErrorContractTests.DemoHost>
{
    private const string AnchorsRefused = "YAML anchors, aliases and tags are not allowed in a manifest.";
    private const string Unparsable = "Manifest YAML can't be parsed.";
    private const string TooDeep = "Manifest YAML is nested too deeply (the most is 16 levels).";

    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static string Yaml(params ReadOnlySpan<string> lines) => string.Join('\n', lines);

    private static string Known => string.Join(", ", Catalog.Modules.Select(module => module.Id));

    private static string FirstOfClass(string moduleClass) => Catalog.Modules.First(module => module.Class == moduleClass).Id;

    private static ImmutableSortedDictionary<string, JsonElement> Modules(string json)
    {
        using var document = JsonDocument.Parse(json);
        return document.RootElement.EnumerateObject().ToImmutableSortedDictionary(property => property.Name, property => property.Value.Clone(), StringComparer.Ordinal);
    }

    private static ScanModuleValidationResult Validate(string json, string? cellType = null) =>
        ScanModuleValidation.Validate(Catalog.Modules, Modules(json), cellType);

    private static IReadOnlyList<string> Errors(string json, string? cellType = null) => Validate(json, cellType).Errors;

    private static string One(string key, string entryJson) => "{" + JsonSerializer.Serialize(key) + ":" + entryJson + "}";

    /// <summary>A resolution flattened to text, because the options of an entry are a new dictionary on every resolve.</summary>
    private static List<string> Flat(ScanProfileResolution resolution)
    {
        var lines = new List<string> { $"{resolution.CellType}|{resolution.Source}|{string.Join(',', resolution.PassThroughKeys)}|{string.Join(';', resolution.Warnings)}" };
        lines.AddRange(resolution.Entries.Select(Flat));
        return lines;
    }

    private static string Flat(ScanProfileEntry entry) =>
        $"{entry.Id}|{entry.Enabled}|{entry.Mode}|{entry.Required}|{entry.Source}|{entry.WillRun}|{entry.SkipReason}|{string.Join(',', entry.Options.Select(option => option.Key + '=' + option.Value.GetRawText()))}";

    private static IReadOnlyList<ScanModuleDetail> CatalogOf(params ReadOnlySpan<string> ids)
    {
        using var temp = new TempCatalog();
        foreach (var id in ids)
        {
            var root = TempCatalog.BaselineDescriptor();
            root["id"] = id;
            temp.Write(id + ".json", root.ToJsonString());
        }

        return new ScanCatalogService(temp.Path).Modules;
    }

    /// <summary>A manifest with a block-style <c>spec.modules</c> holding the given lines.</summary>
    private static string Manifest(params ReadOnlySpan<string> moduleLines)
    {
        var lines = new List<string> { "spec:", "  modules:" };
        foreach (var line in moduleLines)
        {
            lines.Add("    " + line);
        }

        return string.Join('\n', lines);
    }

    // ----- Extraction: a manifest without a spec.modules mapping is untouched -----

    [Theory]
    [InlineData("recovery:\n  mode: basic\n  regions: [primary]\n  vms: standard\n  retention: 30d")]
    [InlineData("recovery:\n  mode: basic\n  broken: [unclosed")]
    [InlineData("recovery:\n  mode: basic\n  a: &x 1\n  b: *x\n  c: !!str 3")]
    [InlineData("spec:\n  region: eastus2\n  other: [1, 2]")]
    [InlineData("")]
    [InlineData("   \n  ")]
    public void Extract_NoModulesLine_IsUntouchedAndTheTextIsNotParsed(string yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);

        Assert.Null(section.Modules);
        Assert.Null(section.Error);
    }

    [Fact]
    public void Extract_NullContent_IsUntouched()
    {
        var section = ScanModuleYaml.Extract(null);

        Assert.Null(section.Modules);
        Assert.Null(section.Error);
    }

    [Theory]
    [InlineData("recovery:\n  mode: basic\nmodules:\n  a: &x { enabled: true }\n  b: *x")] // modules at the root, not under spec
    [InlineData("spec:\n  other: &x 1\n  same: *x\n  modules: [1, 2]")] // a sequence, not a mapping
    [InlineData("spec:\n  other: &x 1\n  same: *x\n  modules:")] // empty
    [InlineData("spec:\n  other: &x 1\n  same: *x\n  modules: plain text")] // a scalar
    [InlineData("other:\n  modules:\n    a: &x { enabled: true }\n    b: *x")] // under another key than spec
    [InlineData("other:\n  spec:\n    modules:\n      a: &x { enabled: true }\n      b: *x")] // under a spec that is not at the root
    [InlineData("spec:\n  nested:\n    modules:\n      a: &x { enabled: true }\n      b: *x")] // too deep in the tree
    public void Extract_AModulesLineThatIsNotSpecModules_StaysUntouched_EvenWithAnAliasInTheDocument(string yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);

        Assert.Null(section.Modules);
        Assert.Null(section.Error);
    }

    [Fact]
    public void Extract_ASpecModulesMappingThatIsEmpty_IsFoundAndHasNoEntries()
    {
        var section = ScanModuleYaml.Extract("spec:\n  modules: {}");

        Assert.NotNull(section.Modules);
        Assert.Empty(section.Modules);
        Assert.Null(section.Error);
    }

    [Theory]
    [InlineData("modules:")]
    [InlineData("  modules  :")]
    [InlineData("\tmodules:")]
    public void Extract_TheGateAcceptsBlanksBeforeTheKeyAndBeforeTheColon(string line)
    {
        var section = ScanModuleYaml.Extract("recovery:\n  mode: basic\n" + line + "\n  a: [unclosed");

        // The gate opened (a modules line exists), so the text was parsed and its syntax error is reported.
        Assert.Equal(Unparsable, section.Error);
    }

    [Fact]
    public void Extract_TheGateSeesEveryKindOfLineBreak()
    {
        // A lone carriage return, and a next line, line separator or paragraph separator, end a line for the parser too.
        foreach (var lineBreak in new[] { "\r", "\r\n", "\u0085", "\u2028", "\u2029" })
        {
            var yaml = string.Join(lineBreak, "recovery:", "  mode: basic", "spec:", "  modules:", "    a: { enabled: true }");

            Assert.Equal(["a"], ScanModuleYaml.Extract(yaml).Modules!.Keys);
        }
    }

    [Fact]
    public void Extract_TheGateSeesAModulesLineThatIsTheLastLineAndEndsWithNoLineBreak()
    {
        Assert.Equal(Unparsable, ScanModuleYaml.Extract("spec:\n  modules: {").Error);
    }

    // The gate looks for the exact key "modules": a longer name does not open it. Flow spellings, comments, and quoted keys are
    // covered by ScanModuleYamlBoundsTests.
    [Theory]
    [InlineData("my-modules:\n  a: [unclosed")]
    [InlineData("modulesX:\n  a: [unclosed")]
    public void Extract_TheGateDoesNotOpenForOtherLines(string yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);

        Assert.Null(section.Error);
        Assert.Null(section.Modules);
    }

    // ----- Extraction: reading the mapping -----

    [Fact]
    public void Extract_ReadsSpecModulesInFlowStyle_KeyedAndOrderedByKey()
    {
        const string documented = """
            spec:
              modules:
                defender-ti:           { enabled: true }
                defender-storage-scan: { enabled: true, mode: gate, required: true }
                guest-av-scan:         { enabled: false }
                partner-scan:          { enabled: true, partner: litware }
                cell-networking:       { enabled: true }
            """;

        var section = ScanModuleYaml.Extract(documented);

        Assert.Null(section.Error);
        Assert.Equal(["cell-networking", "defender-storage-scan", "defender-ti", "guest-av-scan", "partner-scan"], section.Modules!.Keys);
        Assert.Equal("""{"enabled":true,"mode":"gate","required":true}""", section.Modules["defender-storage-scan"].GetRawText());
        Assert.Equal("""{"enabled":true,"partner":"litware"}""", section.Modules["partner-scan"].GetRawText());
        Assert.Equal("""{"enabled":false}""", section.Modules["guest-av-scan"].GetRawText());
    }

    [Fact]
    public void Extract_KeysAreInOrdinalOrder_NotInTheOrderOfTheCulture()
    {
        var section = ScanModuleYaml.Extract(Manifest("b: { enabled: true }", "B: { enabled: true }", "a: { enabled: true }", "A: { enabled: true }", "_x: { enabled: true }", "1: { enabled: true }"));

        Assert.Equal(["1", "A", "B", "_x", "a", "b"], section.Modules!.Keys);
    }

    [Fact]
    public void Extract_SpecAndModulesAreMatchedExactly_ACaseVariantIsNotTheMapping()
    {
        var spec = ScanModuleYaml.Extract(Yaml("SPEC:", "  modules:", "    a: { enabled: false }", "spec:", "  modules:", "    b: { enabled: true }"));
        var modules = ScanModuleYaml.Extract(Yaml("spec:", "  Modules:", "    a: { enabled: false }", "  modules:", "    b: { enabled: true }"));

        Assert.Equal(["b"], spec.Modules!.Keys);
        Assert.Equal(["b"], modules.Modules!.Keys);
    }

    [Fact]
    public void Extract_ReadsBlockStyleLikeFlowStyle()
    {
        var block = Yaml(
            "recovery:",
            "  mode: basic",
            "spec:",
            "  modules:",
            "    defender-storage-scan:",
            "      enabled: true",
            "      options:",
            "        maxScanGb: 100",
            "        tags: [a, b]");

        var section = ScanModuleYaml.Extract(block);

        Assert.Equal("""{"enabled":true,"options":{"maxScanGb":100,"tags":["a","b"]}}""", section.Modules!["defender-storage-scan"].GetRawText());
    }

    [Theory]
    [InlineData("true", "true")]
    [InlineData("True", "true")]
    [InlineData("TRUE", "true")]
    [InlineData("false", "false")]
    [InlineData("False", "false")]
    [InlineData("yes", "\"yes\"")]
    [InlineData("on", "\"on\"")]
    [InlineData("no", "\"no\"")]
    [InlineData("off", "\"off\"")]
    [InlineData("y", "\"y\"")]
    [InlineData("tRuE", "\"tRuE\"")]
    [InlineData("~", "null")]
    [InlineData("null", "null")]
    [InlineData("Null", "null")]
    [InlineData("NULL", "null")]
    [InlineData("30", "30")]
    [InlineData("-30", "-30")]
    [InlineData("+30", "30")]
    [InlineData("007", "7")]
    [InlineData("0o17", "15")]
    [InlineData("0o8", "\"0o8\"")]
    [InlineData("0x1F", "31")]
    [InlineData("0xG1", "\"0xG1\"")]
    [InlineData("99999999999999999999", "99999999999999999999")]
    [InlineData("-99999999999999999999", "-99999999999999999999")]
    [InlineData("30.5", "30.5")]
    [InlineData(".5", "0.5")]
    [InlineData("5.", "5")]
    [InlineData("1e3", "1000")]
    [InlineData("-1.5e-3", "-0.0015")]
    [InlineData(".inf", "\".inf\"")]
    [InlineData("-.inf", "\"-.inf\"")]
    [InlineData(".nan", "\".nan\"")]
    [InlineData("1e999", "\"1e999\"")]
    [InlineData("1_000", "\"1_000\"")]
    [InlineData("0b11", "\"0b11\"")]
    [InlineData("12abc", "\"12abc\"")]
    [InlineData("1.2.3", "\"1.2.3\"")]
    [InlineData("\"30\"", "\"30\"")]
    [InlineData("'30'", "\"30\"")]
    [InlineData("\"true\"", "\"true\"")]
    [InlineData("'null'", "\"null\"")]
    [InlineData("\"~\"", "\"~\"")]
    [InlineData("\"\"", "\"\"")]
    [InlineData("text", "\"text\"")]
    public void Extract_ScalarsAreTypedByTheYaml12CoreSchema_AndQuotedScalarsAreStrings(string scalar, string expectedJson)
    {
        var section = ScanModuleYaml.Extract(Manifest("x: { enabled: true, options: { v: " + scalar + " } }"));

        Assert.Null(section.Error);
        Assert.Equal(expectedJson, section.Modules!["x"].GetProperty("options").GetProperty("v").GetRawText());
    }

    [Fact]
    public void Extract_AnEmptyValue_IsNull()
    {
        var section = ScanModuleYaml.Extract(Yaml("spec:", "  modules:", "    x:", "      enabled: true", "      options:", "        v:"));

        Assert.Equal("null", section.Modules!["x"].GetProperty("options").GetProperty("v").GetRawText());
    }

    [Fact]
    public void Extract_BlockAndFoldedScalarsAreStrings()
    {
        var yaml = Yaml("spec:", "  modules:", "    x:", "      enabled: true", "      options:", "        literal: |", "          true", "        folded: >", "          30");

        var options = ScanModuleYaml.Extract(yaml).Modules!["x"].GetProperty("options");

        Assert.Equal(JsonValueKind.String, options.GetProperty("literal").ValueKind);
        Assert.Equal("true\n", options.GetProperty("literal").GetString());
        Assert.Equal(JsonValueKind.String, options.GetProperty("folded").ValueKind);
    }

    [Fact]
    public void Extract_ScalarKeysBecomeTheirText_AndAComplexKeyIsRefused()
    {
        var scalars = ScanModuleYaml.Extract(Manifest("1: { enabled: true }", "true: { enabled: false }", "\"quoted\": { enabled: true }"));
        Assert.Equal(["1", "quoted", "true"], scalars.Modules!.Keys);

        var complex = ScanModuleYaml.Extract(Yaml("spec:", "  modules:", "    ? [a, b]", "    : { enabled: true }"));
        Assert.Equal(Unparsable, complex.Error);
    }

    [Theory]
    [InlineData("x: { enabled: true }", "x: { enabled: false }")]
    [InlineData("1: { enabled: true }", "\"1\": { enabled: false }")] // the same text in two styles
    [InlineData("a: { enabled: true }", "'a': { enabled: false }")]
    [InlineData("\"true\": { enabled: true }", "true: { enabled: false }")]
    public void Extract_ADuplicateKey_IsRefusedAsUnparsable(string first, string second)
    {
        var section = ScanModuleYaml.Extract(Manifest(first, second));

        Assert.Equal(Unparsable, section.Error);
        Assert.Null(section.Modules);
    }

    [Fact]
    public void Extract_ReadsTheFirstDocumentOnly()
    {
        var section = ScanModuleYaml.Extract(Yaml("spec:", "  modules:", "    a: { enabled: true }", "---", "spec:", "  modules:", "    b: { enabled: true }"));

        Assert.Equal(["a"], section.Modules!.Keys);
    }

    [Fact]
    public void Extract_ASpecModulesInASecondDocumentOnly_IsUntouched_EvenWithAnAliasInIt()
    {
        var section = ScanModuleYaml.Extract(Yaml("recovery:", "  mode: basic", "---", "spec:", "  modules:", "    a: &x { enabled: true }", "    b: *x"));

        Assert.Null(section.Modules);
        Assert.Null(section.Error);
    }

    [Fact]
    public void Extract_ASecondDocumentWithAnAlias_IsRefusedWhenTheFirstHasSpecModules()
    {
        var section = ScanModuleYaml.Extract(Yaml("spec:", "  modules:", "    a: { enabled: true }", "---", "x: &a 1", "y: *a"));

        Assert.Equal(AnchorsRefused, section.Error);
    }

    // ----- Extraction: refusals when the document has a spec.modules mapping -----

    [Theory]
    [InlineData("base: &base { enabled: true }\nspec:\n  modules:\n    a: { enabled: false }")] // an anchor anywhere
    [InlineData("spec:\n  modules:\n    a: &a { enabled: true }")]
    [InlineData("spec:\n  modules:\n    a: &a { enabled: true }\n    b: *a")] // an alias
    [InlineData("spec:\n  modules:\n    a: { enabled: true }\nafter: *a")]
    [InlineData("spec:\n  modules: { a: &x { enabled: true }, b: *x }")]
    [InlineData("base: &base { enabled: true }\nspec:\n  modules:\n    <<: *base")] // a merge key with an alias
    [InlineData("spec:\n  modules:\n    <<: { enabled: true }\n    a: { enabled: false }")] // a merge key without an alias
    [InlineData("spec:\n  modules:\n    a: { enabled: true, <<: { mode: gate } }")]
    [InlineData("spec:\n  modules:\n    a: !!map { enabled: true }")] // a tag
    [InlineData("spec:\n  modules:\n    a: { enabled: !!bool true }")]
    [InlineData("spec:\n  modules:\n    a: { enabled: true, options: { v: !!str 30 } }")]
    [InlineData("spec:\n  modules:\n    a: { enabled: true, options: { v: !custom 30 } }")]
    [InlineData("spec:\n  modules:\n    !!str a: { enabled: true }")] // a tag on a key
    [InlineData("spec:\n  modules:\n    a: { enabled: true, options: { v: !<tag:yaml.org,2002:str> x } }")] // a verbatim tag
    [InlineData("x: !!str y\nspec:\n  modules:\n    a: { enabled: true }")] // a tag outside spec.modules
    [InlineData("spec:\n  modules:\n    a: { enabled: true, options: { v: &v 30 } }")] // an anchor on a scalar, never used
    [InlineData("spec:\n  modules:\n    &k a: { enabled: true }")] // an anchor on a key
    [InlineData("spec:\n  modules:\n    a: { enabled: true, options: { v: &s [1, 2] } }")] // an anchor on a sequence
    [InlineData("spec:\n  modules:\n    a: { enabled: true, options: { v: !!seq [1, 2] } }")] // a tag on a sequence
    public void Extract_AnchorsAliasesMergeKeysAndTags_AreRefusedAnywhereInADocumentWithSpecModules(string yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(AnchorsRefused, section.Error);
        Assert.Null(section.Modules);
    }

    [Fact]
    public void Extract_AQuotedMergeKeyAndAnAmpersandInText_AreOrdinaryText()
    {
        var section = ScanModuleYaml.Extract(Manifest("\"<<\": { enabled: true }", "a: { enabled: true, options: { v: \"&x *y !z\", w: R&D } }"));

        Assert.Null(section.Error);
        Assert.Equal(["<<", "a"], section.Modules!.Keys);
        Assert.Equal("R&D", section.Modules["a"].GetProperty("options").GetProperty("w").GetString());
    }

    [Fact]
    public void Extract_APlainScalarThatLooksLikeAMergeKey_AsAValue_IsOrdinaryText()
    {
        var section = ScanModuleYaml.Extract(Manifest("a: { enabled: true, options: { merge: << } }"));

        Assert.Null(section.Error);
        Assert.Equal("<<", section.Modules!["a"].GetProperty("options").GetProperty("merge").GetString());
    }

    [Theory]
    [InlineData(11, true)]
    [InlineData(12, false)]
    public void Extract_DepthBeyondSixteen_IsRefused(int sequenceLevels, bool accepted)
    {
        // root, spec, modules, the entry and its options are five levels; each sequence adds one, so 11 makes 16 and 12 makes 17.
        var yaml = Manifest("a: { enabled: true, options: { v: " + new string('[', sequenceLevels) + "1" + new string(']', sequenceLevels) + " } }");

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(accepted ? null : TooDeep, section.Error);
        Assert.Equal(accepted, section.Modules is not null);
    }

    [Fact]
    public void Extract_AVeryDeepDocument_IsRefusedWithoutExhaustingTheStack()
    {
        const int levels = 60_000;
        var yaml = Manifest("a: { enabled: true, options: { v: " + new string('[', levels) + new string(']', levels) + " } }");
        Assert.True(yaml.Length < ManifestService.MaxYamlContentLength);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(TooDeep, section.Error);
    }

    [Fact]
    public void Extract_AVeryDeepDocumentWithAModulesKeyButNoSpecModules_IsRefusedAsTooDeep()
    {
        // The parse stops at the seventeenth level, before it can tell that spec.modules is missing; the key is enough to refuse it.
        const int levels = 60_000;
        var yaml = "modules:\n  a: " + new string('[', levels) + new string(']', levels);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(TooDeep, section.Error);
        Assert.Null(section.Modules);
    }

    [Fact]
    public void Extract_ContentBeyondTheCap_IsRefusedBeforeItIsParsed()
    {
        // Not valid YAML: if it were parsed the answer would be the syntax message.
        var yaml = "spec:\n  modules:\n    a: [unclosed\n" + new string('x', ManifestService.MaxYamlContentLength);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(
            FormattableString.Invariant($"Manifest content is too long ({yaml.Length:N0} characters; the most is {ManifestService.MaxYamlContentLength:N0})."),
            section.Error);
    }

    [Fact]
    public void Extract_ContentAtTheCap_IsParsed()
    {
        var head = "spec:\n  modules:\n    a: { enabled: true }\n# ";
        var yaml = head + new string('x', ManifestService.MaxYamlContentLength - head.Length);
        Assert.Equal(ManifestService.MaxYamlContentLength, yaml.Length);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Null(section.Error);
        Assert.Equal(["a"], section.Modules!.Keys);
    }

    [Fact]
    public void Extract_ALongContentWithoutAModulesLine_IsUntouchedLikeToday()
    {
        var yaml = "recovery:\n  mode: basic\n# " + new string('x', ManifestService.MaxYamlContentLength);

        var section = ScanModuleYaml.Extract(yaml);

        Assert.Null(section.Error);
        Assert.Null(section.Modules);
    }

    [Theory]
    [InlineData("spec:\n  modules:\n    a: [unclosed")]
    [InlineData("spec:\n  modules:\n    a: { enabled: true\n")]
    [InlineData("spec:\n  modules:\n\ta: { enabled: true }")] // a tab for indentation
    [InlineData("spec:\n  modules:\n    a: \"unterminated")]
    [InlineData("modules:\n  a: [unclosed")] // a modules line but no spec: a syntax error still counts
    [InlineData("spec:\n  modules:\n    a: [\nt")] // the scanner of YamlDotNet 18.1.0 throws InvalidOperationException, not YamlException, for these
    [InlineData("spec:\n  modules:\n    a: {\nx")]
    [InlineData("spec:\n  modules:\n    a: [\n1")]
    [InlineData("spec:\n  modules:\n    a: [\nt: 1")]
    public void Extract_ASyntaxErrorInADocumentWithAModulesLine_IsOneFixedMessageThatNeverEchoesTheYaml(string yaml)
    {
        var section = ScanModuleYaml.Extract(yaml);

        Assert.Equal(Unparsable, section.Error);
        Assert.Null(section.Modules);
        Assert.DoesNotContain("unclosed", section.Error, StringComparison.Ordinal);
        Assert.DoesNotContain("unterminated", section.Error, StringComparison.Ordinal);
    }

    // ----- Extraction: whatever the text, it answers and never throws -----

    private static readonly string[] FuzzBases =
    [
        Manifest("defender-ti: { enabled: true }", "defender-storage-scan: { enabled: true, mode: gate, required: true, options: { timeoutMinutes: 60 } }", "partner-scan: { enabled: true, partner: litware }"),
        "recovery:\n  mode: basic\nspec:\n  modules:\n    purview: { enabled: false }\n    sql: \"quoted: text\"\n    list: [1, 2.5, ~, true]\n# comment\n",
        "spec: { modules: { defender-ti: { enabled: true } } }\nmodules: x",
        Manifest("a: &x { enabled: true }", "b: *x", "c: !!str 3", "<<: *x"),
        "spec:\n  modules:\n    a: |\n      block text\n    b: >-\n      folded\n    c: 0x1F\n    d: 0o17\n    e: .inf\n    f: 1e400\n    g: 123456789012345678901234567890\n",
    ];

    private static readonly string[] FuzzPieces =
    [
        ":", "-", "{", "}", "[", "]", ",", "\"", "'", "&", "*", "!", "|", ">", "#", "\\", "%", "?", "\t", "\0", "\uFEFF", "\u2028", "\u0085", "\u007F",
        "\uFFFE", "\uD800", "\uDC00", "\U0001F600", "\r", "\n", "\r\n", "&a ", "*a", "!!str ", "<<", "modules:", "spec:", "---", "...", "\\u0000",
        "\\U00110000", "\\xZZ", "  ", "? ", ": ", "- ", "{{", "]]", "%YAML 1.2\n", "%TAG ! tag:x,2000:\n", "0x", "1e999", "-.inf",
    ];

    private static string Mutate(string text, Random random)
    {
        var builder = new System.Text.StringBuilder(text);
        for (var edits = random.Next(1, 5); edits > 0; edits--)
        {
            var at = random.Next(builder.Length + 1);
            switch (random.Next(5))
            {
                case 0:
                    builder.Insert(at, FuzzPieces[random.Next(FuzzPieces.Length)]);
                    break;
                case 1:
                    builder.Remove(at, Math.Min(random.Next(1, 9), builder.Length - at));
                    break;
                case 2:
                    builder.Length = at;
                    break;
                case 3:
                    builder.Insert(at, new string(' ', random.Next(1, 4)));
                    break;
                default:
                    var from = random.Next(builder.Length + 1);
                    builder.Insert(at, builder.ToString(from, Math.Min(random.Next(1, 40), builder.Length - from)));
                    break;
            }
        }

        return builder.ToString();
    }

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    public void Extract_WhateverTheText_NeverThrows_AndRefusesOnlyWithAFixedMessage(int seed)
    {
        var random = new Random(seed);
        var fixedMessages = new[] { AnchorsRefused, Unparsable, TooDeep };
        for (var iteration = 0; iteration < 1500; iteration++)
        {
            var text = Mutate(FuzzBases[random.Next(FuzzBases.Length)], random);
            ScanModulesSection section;
            IReadOnlyList<string> errors;
            try
            {
                section = ScanModuleYaml.Extract(text);
                errors = ScanModuleValidation.ValidateManifest(Catalog.Modules, text);
            }
            catch (Exception thrown)
            {
                Assert.Fail($"{thrown} escaped for {JsonSerializer.Serialize(text)}");
                throw;
            }

            Assert.True(section.Error is null || section.Modules is null, $"both an error and modules for {JsonSerializer.Serialize(text)}");
            if (section.Error is not null)
            {
                Assert.Contains(section.Error, fixedMessages);
                Assert.Equal([section.Error], errors);
            }
            else if (section.Modules is not null)
            {
                Assert.All(section.Modules.Values, value => Assert.NotEqual(JsonValueKind.Undefined, value.ValueKind));
            }
        }
    }

    // ----- Rules (public contract): the exact messages -----

    [Fact]
    public void Validate_TheDocumentedSample_HasNoErrorAndPassesTheOthersThrough()
    {
        const string json = """
            {"defender-ti":{"enabled":true},"defender-storage-scan":{"enabled":true,"mode":"gate","required":true},
             "guest-av-scan":{"enabled":false},"partner-scan":{"enabled":true,"partner":"litware"},"cell-networking":{"enabled":true}}
            """;

        foreach (var cellType in (string?[])[null, .. ScanCellTypes.All])
        {
            var result = Validate(json, cellType);

            Assert.Empty(result.Errors);
            Assert.Empty(result.Warnings);
            Assert.Equal(["cell-networking", "partner-scan"], result.PassThroughKeys);
        }
    }

    [Theory]
    [InlineData("""{"cell-networking":true}""")]
    [InlineData("""{"cell-networking":[1,2]}""")]
    [InlineData("""{"cell-networking":"text"}""")]
    [InlineData("""{"cell-networking":null}""")]
    [InlineData("""{"cell-networking":{"enabled":true,"partner":"litware"}}""")]
    [InlineData("""{"cell-networking":{"anything":{"nested":[1]}}}""")]
    public void Validate_AKeyThatIsNotAScanEntry_PassesThroughUntouched(string json)
    {
        var result = Validate(json, ScanCellTypes.Forensic);

        Assert.Empty(result.Errors);
        Assert.Equal(["cell-networking"], result.PassThroughKeys);
    }

    [Theory]
    [InlineData("""{"unknown-engine":{"enabled":true,"mode":"gate"}}""", "unknown-engine")]
    [InlineData("""{"unknown-engine":{"enabled":true,"required":false}}""", "unknown-engine")]
    [InlineData("""{"unknown-engine":{"enabled":true,"options":{}}}""", "unknown-engine")]
    [InlineData("""{"unknown-engine":{"options":null}}""", "unknown-engine")]
    [InlineData("""{"partner-scan":{"enabled":true,"mode":"gate"}}""", "partner-scan")]
    public void Validate_AScanEntryWithAnUnknownKey_IsRefusedNamingTheKnownModules(string json, string key)
    {
        var errors = Errors(json);

        Assert.Equal([$"Unknown scan module '{key}'. Known: {Known}"], errors);
    }

    [Fact]
    public void Validate_TheKnownList_IsEveryCatalogIdInOrdinalOrder_SeparatedByCommaAndSpace()
    {
        var error = Assert.Single(Errors("""{"zzz":{"enabled":true,"mode":"gate"}}"""));

        Assert.StartsWith("Unknown scan module 'zzz'. Known: ai-content-guard, backup-threat-verdict, ", error, StringComparison.Ordinal);
        Assert.EndsWith(", purview, security-copilot, sql-classification", error, StringComparison.Ordinal);
    }

    [Fact]
    public void Validate_EveryKeyIsJudgedInOrdinalKeyOrder_WhateverTheOrderOfTheMapping()
    {
        using var document = JsonDocument.Parse("""
            {"zzz-engine":{"enabled":true,"mode":"gate"},
             "defender-posture":{"enabled":true,"mode":"advisory","required":true},
             "defender-sql":{"enabled":true,"options":{"nope":1}},
             "Mmm-engine":{"mode":"gate"}}
            """);
        // A plain dictionary keeps the order of insertion, as the mapping of a caller may; ordinal order puts an upper-case key first.
        var mapping = document.RootElement.EnumerateObject().ToDictionary(property => property.Name, property => property.Value, StringComparer.Ordinal);

        var errors = ScanModuleValidation.Validate(Catalog.Modules, mapping, cellType: null).Errors;

        Assert.Equal(
            [
                $"Unknown scan module 'Mmm-engine'. Known: {Known}",
                "Module 'defender-posture': required:true needs mode 'gate'",
                "Module 'defender-sql': unknown option 'nope'",
                $"Unknown scan module 'zzz-engine'. Known: {Known}",
            ],
            errors);
    }

    [Theory]
    [InlineData("""{"defender-ti":true}""")]
    [InlineData("""{"defender-ti":"yes"}""")]
    [InlineData("""{"defender-ti":[1]}""")]
    [InlineData("""{"defender-ti":null}""")]
    [InlineData("""{"defender-ti":1}""")]
    public void Validate_ACatalogKeyWhoseValueIsNotAnObject_IsRefused(string json) =>
        Assert.Equal(["Module 'defender-ti': entry must be an object"], Errors(json));

    [Fact]
    public void Validate_UnknownKeysInAnEntry_AreRefusedByNameInOrdinalOrder()
    {
        var errors = Errors("""{"defender-ti":{"enabled":true,"zebra":1,"alpha":2,"colour":"red","Zulu":3}}""");

        Assert.Equal(
            ["Module 'defender-ti': unknown key 'Zulu'", "Module 'defender-ti': unknown key 'alpha'", "Module 'defender-ti': unknown key 'colour'", "Module 'defender-ti': unknown key 'zebra'"],
            errors);
    }

    [Theory]
    [InlineData("""{"defender-ti":{"mode":"gate"}}""")]
    [InlineData("""{"defender-ti":{"enabled":"yes"}}""")]
    [InlineData("""{"defender-ti":{"enabled":1}}""")]
    [InlineData("""{"defender-ti":{"enabled":null}}""")]
    [InlineData("""{"defender-ti":{"enabled":"true"}}""")]
    [InlineData("""{"defender-ti":{"enabled":[true]}}""")]
    public void Validate_EnabledMissingOrNotABoolean_IsRefused(string json) =>
        Assert.Equal(["Module 'defender-ti': enabled must be true or false"], Errors(json));

    [Theory]
    [InlineData("\"block\"")]
    [InlineData("\"Gate\"")]
    [InlineData("\"GATE\"")]
    [InlineData("\" gate\"")]
    [InlineData("\"\"")]
    [InlineData("1")]
    [InlineData("true")]
    [InlineData("null")]
    [InlineData("[\"gate\"]")]
    public void Validate_AModeThatIsNotGateOrAdvisory_IsRefused(string mode) =>
        Assert.Equal(["Module 'defender-ti': mode must be 'gate' or 'advisory'"], Errors(One("defender-ti", "{\"enabled\":true,\"mode\":" + mode + "}")));

    [Theory]
    [InlineData("\"true\"")]
    [InlineData("1")]
    [InlineData("null")]
    [InlineData("[true]")]
    public void Validate_RequiredThatIsNotABoolean_IsRefused(string required) =>
        Assert.Equal(["Module 'defender-ti': required must be true or false"], Errors(One("defender-ti", "{\"enabled\":true,\"required\":" + required + "}")));

    [Theory]
    [InlineData("[1]")]
    [InlineData("\"x\"")]
    [InlineData("null")]
    [InlineData("1")]
    public void Validate_OptionsThatAreNotAnObject_IsRefused(string options) =>
        Assert.Equal(["Module 'defender-ti': options must be an object"], Errors(One("defender-ti", "{\"enabled\":true,\"options\":" + options + "}")));

    [Fact]
    public void Validate_ShapeProblemsAreReportedTogether_InAFixedOrder_AndTheRulesAreNotAppliedToABadShape()
    {
        var errors = Errors("""{"defender-posture":{"zebra":1,"mode":"block","required":"yes","options":[1]}}""");

        Assert.Equal(
            [
                "Module 'defender-posture': unknown key 'zebra'",
                "Module 'defender-posture': enabled must be true or false",
                "Module 'defender-posture': mode must be 'gate' or 'advisory'",
                "Module 'defender-posture': required must be true or false",
                "Module 'defender-posture': options must be an object",
            ],
            errors);
    }

    [Fact]
    public void Validate_ABadShapeHidesTheRules_SoAModeProblemIsNotFollowedByTheRequiredRule() =>
        Assert.Equal(
            ["Module 'defender-posture': mode must be 'gate' or 'advisory'"],
            Errors("""{"defender-posture":{"enabled":true,"mode":"block","required":true}}"""));

    [Theory]
    [InlineData(null)]
    [InlineData(ScanCellTypes.ValidationTwin)]
    [InlineData(ScanCellTypes.RecoveryTwinEphemeral)]
    [InlineData(ScanCellTypes.RecoveryTwinPersistent)]
    [InlineData(ScanCellTypes.Forensic)]
    [InlineData(ScanCellTypes.Analytics)]
    public void Validate_RequiredWithAnAdvisoryMode_IsRefusedInEveryCellType(string? cellType) =>
        Assert.Equal(
            ["Module 'defender-posture': required:true needs mode 'gate'"],
            Errors("""{"defender-posture":{"enabled":true,"mode":"advisory","required":true}}""", cellType));

    [Fact]
    public void Validate_RequiredWithAGateMode_IsValid() =>
        Assert.Empty(Errors("""{"defender-posture":{"enabled":true,"mode":"gate","required":true}}""", ScanCellTypes.Forensic));

    [Fact]
    public void Validate_RequiredWithoutAMode_IsJudgedAgainstTheDefaultModeOfTheCellType()
    {
        // defender-posture is advisory by default, defender-storage-scan is a gate by default, in every CELL type.
        foreach (var cellType in ScanCellTypes.All)
        {
            Assert.Equal(["Module 'defender-posture': required:true needs mode 'gate'"], Errors("""{"defender-posture":{"enabled":true,"required":true}}""", cellType));
            Assert.Empty(Errors("""{"defender-storage-scan":{"enabled":true,"required":true}}""", cellType));
        }
    }

    [Fact]
    public void Validate_RequiredWithoutAMode_IsNotJudgedWhenNoCellTypeIsKnown()
    {
        // A manifest belongs to no CELL type yet, so the mode that the descriptor would supply is unknown: nothing is claimed.
        Assert.Empty(Errors("""{"defender-posture":{"enabled":true,"required":true}}""", cellType: null));
    }

    [Fact]
    public void Validate_ADefaultModeThatDiffersByCellType_DecidesWhetherRequiredIsValid()
    {
        using var temp = TempCatalog.WithMutation(root => root["defaults"]!["byCellType"]!["analytics"]!["mode"] = ScanModes.Advisory);
        var modules = new ScanCatalogService(temp.Path).Modules;
        var entry = Modules("""{"defender-storage-scan":{"enabled":true,"required":true}}""");

        Assert.Equal(
            ["Module 'defender-storage-scan': required:true needs mode 'gate'"],
            ScanModuleValidation.Validate(modules, entry, ScanCellTypes.Analytics).Errors);
        Assert.Empty(ScanModuleValidation.Validate(modules, entry, ScanCellTypes.Forensic).Errors);
    }

    [Fact]
    public void Validate_ADisabledEntryIgnoresTheRest_ButItsShapeIsStillChecked()
    {
        Assert.Empty(Errors("""{"defender-posture":{"enabled":false,"mode":"advisory","required":true,"options":{"nope":1}}}""", ScanCellTypes.Forensic));
        Assert.Equal(
            ["Module 'defender-posture': unknown key 'colour'"],
            Errors("""{"defender-posture":{"enabled":false,"colour":"red"}}""", ScanCellTypes.Forensic));
        Assert.Equal(
            ["Module 'defender-posture': mode must be 'gate' or 'advisory'"],
            Errors("""{"defender-posture":{"enabled":false,"mode":"block"}}""", ScanCellTypes.Forensic));
    }

    [Fact]
    public void Validate_AdvisoryOnlyClasses_NeverTakeTheGateMode()
    {
        foreach (var moduleClass in new[] { ScanModuleClasses.Classification, ScanModuleClasses.AiTriage })
        {
            var id = FirstOfClass(moduleClass);

            Assert.Equal(
                [$"Module '{id}': class {moduleClass} is advisory only: mode 'gate' is not allowed"],
                Errors(One(id, """{"enabled":true,"mode":"gate"}"""), ScanCellTypes.Forensic));
        }
    }

    [Fact]
    public void Validate_AdvisoryOnlyClasses_NeverTakeRequired()
    {
        foreach (var moduleClass in new[] { ScanModuleClasses.Classification, ScanModuleClasses.AiTriage })
        {
            var id = FirstOfClass(moduleClass);

            Assert.Equal(
                [$"Module '{id}': class {moduleClass} is advisory only: required:true is not allowed"],
                Errors(One(id, """{"enabled":true,"required":true}"""), ScanCellTypes.Forensic));
        }
    }

    [Fact]
    public void Validate_AdvisoryOnlyClasses_BothRefusalsAreReported_ModeFirst()
    {
        foreach (var moduleClass in new[] { ScanModuleClasses.Classification, ScanModuleClasses.AiTriage })
        {
            var id = FirstOfClass(moduleClass);

            Assert.Equal(
                [$"Module '{id}': class {moduleClass} is advisory only: mode 'gate' is not allowed", $"Module '{id}': class {moduleClass} is advisory only: required:true is not allowed"],
                Errors(One(id, """{"enabled":true,"mode":"gate","required":true}"""), ScanCellTypes.Forensic));
        }
    }

    [Fact]
    public void Validate_AdvisoryOnlyClasses_ARequiredFlagWithTheAdvisoryMode_IsRefusedAsAdvisoryOnlyAndNotAlsoAsNeedingTheGate()
    {
        foreach (var moduleClass in new[] { ScanModuleClasses.Classification, ScanModuleClasses.AiTriage })
        {
            var id = FirstOfClass(moduleClass);

            Assert.Equal(
                [$"Module '{id}': class {moduleClass} is advisory only: required:true is not allowed"],
                Errors(One(id, """{"enabled":true,"mode":"advisory","required":true}"""), ScanCellTypes.Forensic));
        }
    }

    [Fact]
    public void Validate_AdvisoryOnlyClasses_TheAdvisoryModeAndADisabledEntryAreValid()
    {
        foreach (var moduleClass in new[] { ScanModuleClasses.Classification, ScanModuleClasses.AiTriage })
        {
            var id = FirstOfClass(moduleClass);

            Assert.Empty(Errors(One(id, """{"enabled":true,"mode":"advisory","required":false}"""), ScanCellTypes.Forensic));
            Assert.Empty(Errors(One(id, """{"enabled":false,"mode":"gate","required":true}"""), ScanCellTypes.Forensic));
        }
    }

    [Fact]
    public void Validate_AdvisoryOnlyClasses_AreRefusedWithoutACellTypeToo()
    {
        var id = FirstOfClass(ScanModuleClasses.AiTriage);

        Assert.Equal(
            [$"Module '{id}': class {ScanModuleClasses.AiTriage} is advisory only: mode 'gate' is not allowed"],
            Errors(One(id, """{"enabled":true,"mode":"gate"}""")));
    }

    [Theory]
    [InlineData("""{"nope":1}""", "Module 'defender-storage-scan': unknown option 'nope'")]
    [InlineData("""{"maxScanGb":0}""", "Module 'defender-storage-scan': option 'maxScanGb' is invalid: must be at least 1")]
    [InlineData("""{"maxScanGb":10001}""", "Module 'defender-storage-scan': option 'maxScanGb' is invalid: must be at most 10000")]
    [InlineData("""{"maxScanGb":"big"}""", "Module 'defender-storage-scan': option 'maxScanGb' is invalid: must be of type number")]
    [InlineData("""{"timeoutMinutes":45.5}""", "Module 'defender-storage-scan': option 'timeoutMinutes' is invalid: must be of type integer")]
    [InlineData("""{"timeoutMinutes":"45"}""", "Module 'defender-storage-scan': option 'timeoutMinutes' is invalid: must be of type integer")]
    [InlineData("""{"timeoutMinutes":481}""", "Module 'defender-storage-scan': option 'timeoutMinutes' is invalid: must be at most 480")]
    [InlineData("""{"remediation":"fix"}""", "Module 'defender-storage-scan': option 'remediation' is invalid: must be one of: none")]
    [InlineData("""{"MaxScanGb":5}""", "Module 'defender-storage-scan': unknown option 'MaxScanGb'")]
    public void Validate_AnOptionThatBreaksTheDescriptorSchema_IsRefusedWithItsRule(string options, string expected) =>
        Assert.Equal([expected], Errors(One("defender-storage-scan", "{\"enabled\":true,\"options\":" + options + "}"), ScanCellTypes.Forensic));

    [Fact]
    public void Validate_OptionProblemsOfAnEntryAreInOrdinalOptionOrder()
    {
        var errors = Errors("""{"defender-storage-scan":{"enabled":true,"options":{"zzz":1,"timeoutMinutes":0,"Zzz":1,"maxScanGb":0}}}""");

        Assert.Equal(
            [
                "Module 'defender-storage-scan': unknown option 'Zzz'",
                "Module 'defender-storage-scan': option 'maxScanGb' is invalid: must be at least 1",
                "Module 'defender-storage-scan': option 'timeoutMinutes' is invalid: must be at least 1",
                "Module 'defender-storage-scan': unknown option 'zzz'",
            ],
            errors);
    }

    [Fact]
    public void Validate_AnOptionThatTheSchemaRequiresAndNobodySet_IsRefused()
    {
        using var temp = TempCatalog.WithMutation(root =>
        {
            root["options"]!["schema"]!["required"] = new JsonArray("maxScanGb");
            root["options"]!["defaults"]!.AsObject().Remove("maxScanGb");
        });
        var modules = new ScanCatalogService(temp.Path).Modules;

        Assert.Equal(
            ["Module 'defender-storage-scan': option 'maxScanGb' is required"],
            ScanModuleValidation.Validate(modules, Modules("""{"defender-storage-scan":{"enabled":true}}"""), ScanCellTypes.Forensic).Errors);
        Assert.Empty(ScanModuleValidation.Validate(modules, Modules("""{"defender-storage-scan":{"enabled":true,"options":{"maxScanGb":50}}}"""), ScanCellTypes.Forensic).Errors);
    }

    [Fact]
    public void Validate_NamesInAMessageAreMadeSafe_NoInvisibleCharacterAndAtMost64Characters()
    {
        var hidden = Errors("{\"evil\\u200bkey\":{\"enabled\":true,\"mode\":\"gate\"},\"defender-ti\":{\"enabled\":true,\"col\\u00adour\":1}}");
        var longKey = new string('k', 100);
        var shortened = Errors(One(longKey, """{"enabled":true,"mode":"gate"}"""));

        Assert.Equal(
            ["Module 'defender-ti': unknown key 'col?our'", $"Unknown scan module 'evil?key'. Known: {Known}"],
            hidden);
        Assert.Equal([$"Unknown scan module '{new string('k', 64)}...'. Known: {Known}"], shortened);
    }

    // ----- Rules: the messages are bounded -----

    private static string Unknown(string key) => $"Unknown scan module '{key}'. Known: {Known}";

    private static string UnknownEntry(int number) => Unknown(FormattableString.Invariant($"k{number:D5}"));

    private static string NotListed(int count) =>
        count == 1 ? "And 1 more problem is not listed." : FormattableString.Invariant($"And {count:N0} more problems are not listed.");

    // The first twenty messages of the entries k00001, k00002 and so on, and the sentence about the others.
    private static List<string> TwentyMessagesAndTheTrailer(int totalEntries) =>
        [.. Enumerable.Range(1, 20).Select(UnknownEntry), NotListed(totalEntries - 20)];

    private static string BadEntriesJson(int count) =>
        "{" + string.Join(',', Enumerable.Range(1, count).Select(number => FormattableString.Invariant($"\"k{number:D5}\":{{\"mode\":\"gate\"}}"))) + "}";

    private static string BadEntriesYaml(int count) =>
        "spec:\n  modules:\n" + string.Concat(Enumerable.Range(1, count).Select(number => FormattableString.Invariant($"    k{number:D5}: {{mode: gate}}\n")));

    [Theory]
    [InlineData(1)]
    [InlineData(19)]
    [InlineData(20)]
    public void Validate_UpToTwentyProblems_AreAllListed_WithNoTrailer(int count)
    {
        var errors = Errors(BadEntriesJson(count));

        Assert.Equal(Enumerable.Range(1, count).Select(UnknownEntry), errors);
    }

    [Theory]
    [InlineData(21, "And 1 more problem is not listed.")]
    [InlineData(22, "And 2 more problems are not listed.")]
    [InlineData(1_000, "And 980 more problems are not listed.")]
    public void Validate_MoreThanTwentyProblems_ListTwentyInOrder_AndThenSayHowManyAreLeftOut(int count, string trailer)
    {
        var errors = Errors(BadEntriesJson(count));

        Assert.Equal(21, errors.Count);
        Assert.Equal(Enumerable.Range(1, 20).Select(UnknownEntry), errors.Take(20));
        Assert.Equal(trailer, errors[20]);
    }

    [Fact]
    public void Validate_TheCapCountsMessages_NotEntries()
    {
        // Six entries with four shape problems each make 24 messages: the first five entries fill the twenty, and four are left out.
        var ids = Catalog.Modules.Take(6).Select(module => module.Id).ToList();
        var json = "{" + string.Join(',', ids.Select(id => FormattableString.Invariant($"\"{id}\":{{\"enabled\":\"yes\",\"mode\":\"bogus\",\"required\":1,\"options\":5}}"))) + "}";

        var errors = Errors(json);

        var expected = ids.Take(5).SelectMany(id => new[]
        {
            $"Module '{id}': enabled must be true or false",
            $"Module '{id}': mode must be 'gate' or 'advisory'",
            $"Module '{id}': required must be true or false",
            $"Module '{id}': options must be an object",
        }).Append(NotListed(4));
        Assert.Equal(expected, errors);
    }

    [Fact]
    public void ExtractAndValidate_TenThousandBadEntries_GiveAMessageOfAFewKilobytes()
    {
        var yaml = BadEntriesYaml(10_000);
        Assert.InRange(yaml.Length, 249_000, ManifestService.MaxYamlContentLength);

        // A budget of minutes: the 5 seconds of the app can run out over 250 KB on a test machine that is under heavy load.
        var section = ScanModuleYaml.Extract(yaml, TimeSpan.FromMinutes(5));
        var errors = ScanModuleValidation.Validate(Catalog.Modules, section.Modules!, cellType: null).Errors;

        Assert.Equal(TwentyMessagesAndTheTrailer(10_000), errors);
        Assert.Equal("And 9,980 more problems are not listed.", errors[20]);
        Assert.True(string.Join("; ", errors).Length <= 8_000);
    }

    [Fact]
    public void ResolveProfile_TenThousandBadEntries_AreAValidationErrorWithAMessageOfAFewKilobytes()
    {
        var error = Assert.Throws<ArgumentException>(() => Catalog.ResolveProfile(ScanCellTypes.Forensic, Modules(BadEntriesJson(10_000))));

        Assert.Equal(string.Join("; ", TwentyMessagesAndTheTrailer(10_000)), ServiceErrors.MessageOf(error));
        Assert.True(ServiceErrors.MessageOf(error).Length <= 8_000);
    }

    // ----- Warnings and pass-through keys -----

    [Theory]
    [InlineData("defender-storage-scn", "defender-storage-scan")]
    [InlineData("defender-ti2", "defender-ti")]
    [InlineData("defendr-ti", "defender-ti")]
    [InlineData("Defender-ti", "defender-ti")]
    [InlineData("purviw", "purview")]
    [InlineData("purviewww", "purview")]
    [InlineData("purxxew", "purview")]
    [InlineData("defender-sq", "defender-sql")]
    public void Validate_APassThroughKeyWithinTwoEditsOfAScanId_GetsATypoWarning(string key, string hint)
    {
        var result = Validate(One(key, """{"enabled":true}"""), ScanCellTypes.Forensic);

        Assert.Empty(result.Errors);
        Assert.Equal([key], result.PassThroughKeys);
        Assert.Equal([$"Module key '{key}' is not a scan module and passes through unchanged; did you mean '{hint}'?"], result.Warnings);
    }

    [Theory]
    [InlineData("cell-networking")]
    [InlineData("partner-scan")]
    [InlineData("chaos-studio")]
    [InlineData("purv")] // three characters shorter than purview: too far, whatever the letters
    [InlineData("DEFENDER-TI")] // three edits from defender-ti
    public void Validate_APassThroughKeyFarFromEveryScanId_GetsNoWarning(string key)
    {
        var result = Validate(One(key, """{"enabled":true}"""));

        Assert.Empty(result.Errors);
        Assert.Equal([key], result.PassThroughKeys);
        Assert.Empty(result.Warnings);
    }

    [Fact]
    public void Validate_TheHintIsTheScanIdWithTheSmallestDistance_AndATieKeepsTheFirstInOrdinalOrder()
    {
        var tie = ScanModuleValidation.Validate(CatalogOf("ab-cde", "ab-cdf"), Modules(One("ab-cdx", """{"enabled":true}""")), cellType: null);
        var laterIsCloser = ScanModuleValidation.Validate(CatalogOf("ab-cde", "ab-cdfg"), Modules(One("ab-cdfx", """{"enabled":true}""")), cellType: null);

        Assert.Equal(["Module key 'ab-cdx' is not a scan module and passes through unchanged; did you mean 'ab-cde'?"], tie.Warnings);
        Assert.Equal(["Module key 'ab-cdfx' is not a scan module and passes through unchanged; did you mean 'ab-cdfg'?"], laterIsCloser.Warnings);
    }

    [Fact]
    public void Validate_AScanIdItselfIsNeverAPassThroughKey() =>
        Assert.Empty(Validate("""{"defender-ti":{"enabled":true}}""").PassThroughKeys);

    [Fact]
    public void Validate_WarningsAndPassThroughKeys_AreInOrdinalKeyOrder()
    {
        var result = Validate("""{"zz-extra":{"enabled":true},"defender-storage-scn":{"enabled":true},"Aa-extra":{"enabled":true},"defender-ti2":{"enabled":true}}""");

        Assert.Equal(["Aa-extra", "defender-storage-scn", "defender-ti2", "zz-extra"], result.PassThroughKeys);
        Assert.Equal(2, result.Warnings.Count);
        Assert.Contains("'defender-storage-scn'", result.Warnings[0], StringComparison.Ordinal);
        Assert.Contains("'defender-ti2'", result.Warnings[1], StringComparison.Ordinal);
    }

    // ----- Warnings: the hints are bounded the same way as the messages -----

    private const string Letters = "abcdefghijklmnopqrstuvwxyz";

    // An id of the catalog with two letters after it is two insertions away from the id, so the key passes through with a hint: the 16 ids and
    // the 676 pairs of letters make 10,816 distinct keys. The first count of them with the id each one misspells, in ordinal key order.
    private static List<(string Key, string Id)> NearMissKeys(int count) =>
    [
        .. Catalog.Modules
            .SelectMany(module => from first in Letters from second in Letters select (Key: module.Id + first + second, Id: module.Id))
            .Take(count)
            .OrderBy(pair => pair.Key, StringComparer.Ordinal),
    ];

    private static string Hint(string key, string id) => $"Module key '{key}' is not a scan module and passes through unchanged; did you mean '{id}'?";

    private static string NoMoreHints(int count) =>
        count == 1 ? "And 1 more hint is not listed." : FormattableString.Invariant($"And {count:N0} more hints are not listed.");

    private static string NearMissEntries(IEnumerable<string> keys) => string.Join(',', keys.Select(key => JsonSerializer.Serialize(key) + ":1"));

    private static string BadEntryProperties(int count) =>
        string.Join(',', Enumerable.Range(1, count).Select(number => FormattableString.Invariant($"\"k{number:D5}\":{{\"mode\":\"gate\"}}")));

    // Twenty hints in the order of the keys, then the sentence about the others, a short answer; the keys that pass through are data and all stay.
    private static void AssertTwentyHintsAndTheTrailer(IReadOnlyList<string> warnings, IReadOnlyList<string> passThroughKeys, List<(string Key, string Id)> keys)
    {
        Assert.Equal(21, warnings.Count);
        Assert.Equal(keys.Take(20).Select(pair => Hint(pair.Key, pair.Id)), warnings.Take(20));
        Assert.Equal(NoMoreHints(keys.Count - 20), warnings[20]);
        Assert.True(warnings.Sum(warning => warning.Length) < 10_000);
        Assert.Equal(keys.Select(pair => pair.Key), passThroughKeys);
    }

    [Theory]
    [InlineData(1)]
    [InlineData(19)]
    [InlineData(20)]
    public void Validate_UpToTwentyHints_AreAllListed_WithNoTrailer(int count)
    {
        var keys = NearMissKeys(count);

        var result = Validate("{" + NearMissEntries(keys.Select(pair => pair.Key)) + "}");

        Assert.Equal(keys.Select(pair => Hint(pair.Key, pair.Id)), result.Warnings);
        Assert.Equal(keys.Select(pair => pair.Key), result.PassThroughKeys);
    }

    [Theory]
    [InlineData(21, "And 1 more hint is not listed.")]
    [InlineData(22, "And 2 more hints are not listed.")]
    [InlineData(1_000, "And 980 more hints are not listed.")]
    public void Validate_MoreThanTwentyHints_ListTwentyInOrder_AndThenSayHowManyAreLeftOut(int count, string trailer)
    {
        var keys = NearMissKeys(count);

        var result = Validate("{" + NearMissEntries(keys.Select(pair => pair.Key)) + "}");

        Assert.Equal(21, result.Warnings.Count);
        Assert.Equal(keys.Take(20).Select(pair => Hint(pair.Key, pair.Id)), result.Warnings.Take(20));
        Assert.Equal(trailer, result.Warnings[20]);
        Assert.Equal(keys.Select(pair => pair.Key), result.PassThroughKeys);
    }

    [Fact]
    public void Validate_TheProblemsAndTheHints_AreEachBoundedOnTheirOwn()
    {
        var keys = NearMissKeys(25);

        var result = Validate("{" + BadEntryProperties(25) + "," + NearMissEntries(keys.Select(pair => pair.Key)) + "}");

        Assert.Equal(Enumerable.Range(1, 20).Select(UnknownEntry).Append(NotListed(5)), result.Errors);
        Assert.Equal(keys.Take(20).Select(pair => Hint(pair.Key, pair.Id)).Append(NoMoreHints(5)), result.Warnings);
        Assert.Equal(keys.Select(pair => pair.Key), result.PassThroughKeys);
    }

    [Fact]
    public void ExtractAndValidate_ANearMissKeyForEveryIdAndPairOfLetters_GiveTwentyHintsAndTheTrailer()
    {
        var keys = NearMissKeys(10_816);
        // A flow mapping, because 10,816 keys do not fit the length cap in block style (that needs about 280 KB).
        var yaml = "spec: {modules: {" + string.Join(", ", keys.Select(pair => pair.Key + ": 1")) + "}}";
        Assert.InRange(yaml.Length, 240_000, ManifestService.MaxYamlContentLength);

        // A budget of minutes: the 5 seconds of the app can run out over 250 KB on a test machine that is under heavy load.
        var section = ScanModuleYaml.Extract(yaml, TimeSpan.FromMinutes(5));
        var result = ScanModuleValidation.Validate(Catalog.Modules, section.Modules!, cellType: null);

        Assert.Empty(result.Errors);
        AssertTwentyHintsAndTheTrailer(result.Warnings, result.PassThroughKeys, keys);
        Assert.Equal("And 10,796 more hints are not listed.", result.Warnings[20]);
    }

    [Fact]
    public void ResolveProfile_ANearMissKeyForEveryIdAndPairOfLetters_GiveTwentyHintsAndTheTrailer()
    {
        var keys = NearMissKeys(10_816);

        var resolution = Catalog.ResolveProfile(ScanCellTypes.Forensic, Modules("{" + NearMissEntries(keys.Select(pair => pair.Key)) + "}"));

        AssertTwentyHintsAndTheTrailer(resolution.Warnings, resolution.PassThroughKeys, keys);
        Assert.Equal("And 10,796 more hints are not listed.", resolution.Warnings[20]);
    }

    [Fact]
    public void TheTrailers_AreWrittenInTheInvariantCulture_WhateverTheCultureOfTheThread()
    {
        var german = new CultureInfo("de-DE");
        Assert.Equal("1.980", 1_980.ToString("N0", german)); // the precondition: this culture groups digits with a dot, so a trailer written in it would differ
        var json = "{" + BadEntryProperties(2_000) + "," + NearMissEntries(NearMissKeys(2_000).Select(pair => pair.Key)) + "}";

        var (culture, uiCulture) = (CultureInfo.CurrentCulture, CultureInfo.CurrentUICulture);
        CultureInfo.CurrentCulture = german;
        CultureInfo.CurrentUICulture = german;
        try
        {
            var result = Validate(json);

            Assert.Equal("And 1,980 more problems are not listed.", result.Errors[20]);
            Assert.Equal("And 1,980 more hints are not listed.", result.Warnings[20]);
        }
        finally
        {
            CultureInfo.CurrentCulture = culture;
            CultureInfo.CurrentUICulture = uiCulture;
        }
    }

    // ----- Resolution -----

    [Fact]
    public void ResolveProfile_Overrides_ReplaceTheDefaultsOfTheModulesTheyName_AndKeepTheRest()
    {
        var resolution = Catalog.ResolveProfile(ScanCellTypes.Forensic, Modules("""
            {"defender-posture":{"enabled":true,"mode":"gate","required":true},
             "defender-storage-scan":{"enabled":true,"options":{"maxScanGb":100,"timeoutMinutes":45}},
             "defender-ti":{"enabled":false},
             "partner-scan":{"enabled":true,"partner":"litware"}}
            """));
        var defaults = Catalog.ResolveProfile(ScanCellTypes.Forensic);

        Assert.Equal(ScanProfileSources.Overrides, resolution.Source);
        Assert.Equal(ScanCellTypes.Forensic, resolution.CellType);
        Assert.Equal(Catalog.Modules.Select(module => module.Id), resolution.Entries.Select(entry => entry.Id));
        Assert.Equal(["partner-scan"], resolution.PassThroughKeys);
        Assert.Empty(resolution.Warnings);

        var posture = resolution.Entries.Single(entry => entry.Id == "defender-posture");
        // Whether it will run is read from the descriptor file (switched on, and a script named there), not from the service.
        Assert.Equal((true, ScanModes.Gate, true, ScanEntrySources.Override, ScanSourceCatalog.WillRun("defender-posture", enabled: true), ScanSourceCatalog.SkipReason("defender-posture", enabled: true)), (posture.Enabled, posture.Mode, posture.Required, posture.Source, posture.WillRun, posture.SkipReason));

        var storage = resolution.Entries.Single(entry => entry.Id == "defender-storage-scan");
        Assert.Equal(ScanEntrySources.Override, storage.Source);
        Assert.Equal(100, storage.Options["maxScanGb"].GetInt32());
        Assert.Equal(45, storage.Options["timeoutMinutes"].GetInt32());
        Assert.Equal("none", storage.Options["remediation"].GetString());
        // The names come from the descriptor file, never from a typed list: a later group adds options to a descriptor.
        var defaultNames = ScanSourceCatalog.Read("defender-storage-scan").GetProperty("options").GetProperty("defaults").EnumerateObject().Select(property => property.Name);
        Assert.Equal(defaultNames.Append("maxScanGb").Append("timeoutMinutes").Distinct().Order(StringComparer.Ordinal).ToArray(), storage.Options.Keys);

        foreach (var entry in resolution.Entries.Where(entry => entry.Id is not ("defender-posture" or "defender-storage-scan" or "defender-ti")))
        {
            Assert.Equal(ScanEntrySources.Default, entry.Source);
            Assert.Equal(Flat(defaults.Entries.Single(other => other.Id == entry.Id)), Flat(entry));
        }
    }

    [Fact]
    public void ResolveProfile_NoOverridesAndEmptyOverrides_AreTheDefaults()
    {
        var defaults = Catalog.ResolveProfile(ScanCellTypes.Forensic);

        foreach (var empty in new IReadOnlyDictionary<string, JsonElement>?[] { null, Modules("{}") })
        {
            var resolution = Catalog.ResolveProfile(ScanCellTypes.Forensic, empty);

            Assert.Equal(ScanProfileSources.Defaults, resolution.Source);
            Assert.Equal(Flat(defaults), Flat(resolution));
        }
    }

    [Fact]
    public void ResolveProfile_ADisabledEntry_WillNotRunAndSaysWhy_ButKeepsTheDefaultModeAndRequiredFlag()
    {
        var resolution = Catalog.ResolveProfile(ScanCellTypes.RecoveryTwinPersistent, Modules("""{"defender-storage-scan":{"enabled":false,"mode":"advisory","required":false,"options":{"maxScanGb":1}}}"""));

        var entry = resolution.Entries.Single(candidate => candidate.Id == "defender-storage-scan");
        Assert.Equal((false, ScanModes.Gate, true, false, ScanSkipReasons.Disabled, ScanEntrySources.Override), (entry.Enabled, entry.Mode, entry.Required, entry.WillRun, entry.SkipReason, entry.Source));
        Assert.Equal(500, entry.Options["maxScanGb"].GetInt32());
    }

    [Fact]
    public void ResolveProfile_AnEnabledEntryThatNamesAScript_WillRun_AndNothingClaimsAPrerequisiteIsMet()
    {
        // The module names a script in a catalog of its own, so the answer is the rule's (switched on, and a script named) whatever the shipped descriptors name.
        using var temp = TempCatalog.WithAllSource("ai-content-guard");
        var scripted = new ScanCatalogService(temp.Path);

        var resolution = scripted.ResolveProfile(ScanCellTypes.ValidationTwin, Modules("""{"ai-content-guard":{"enabled":true}}"""));

        var entry = resolution.Entries.Single(candidate => candidate.Id == "ai-content-guard");
        Assert.True(entry.WillRun);
        Assert.Null(entry.SkipReason);
        // The row has no member that could say a prerequisite is met: that is checked when the drill runs.
        Assert.DoesNotContain(typeof(ScanProfileEntry).GetProperties(), property => property.Name.Contains("Prerequisite", StringComparison.Ordinal) || property.Name.Contains("Ready", StringComparison.Ordinal));
    }

    [Fact]
    public void ResolveProfile_TheSameOverridesResolveDifferentlyPerCellType_BecauseTheDefaultsDiffer()
    {
        var overrides = Modules("""{"defender-storage-scan":{"enabled":true}}""");

        var validation = Catalog.ResolveProfile(ScanCellTypes.ValidationTwin, overrides).Entries.Single(entry => entry.Id == "defender-storage-scan");
        var forensic = Catalog.ResolveProfile(ScanCellTypes.Forensic, overrides).Entries.Single(entry => entry.Id == "defender-storage-scan");

        Assert.False(validation.Required);
        Assert.True(forensic.Required);
    }

    [Fact]
    public void ResolveProfile_PassThroughKeysAndWarnings_ComeFromTheOverrides()
    {
        var resolution = Catalog.ResolveProfile(ScanCellTypes.Analytics, Modules("""{"defender-storage-scn":{"enabled":true},"cell-networking":{"enabled":true}}"""));

        Assert.Equal(["cell-networking", "defender-storage-scn"], resolution.PassThroughKeys);
        Assert.Equal(["Module key 'defender-storage-scn' is not a scan module and passes through unchanged; did you mean 'defender-storage-scan'?"], resolution.Warnings);
        Assert.Equal(ScanProfileSources.Overrides, resolution.Source);
        Assert.All(resolution.Entries, entry => Assert.Equal(ScanEntrySources.Default, entry.Source));
    }

    [Fact]
    public void ResolveProfile_InvalidOverrides_AreRefusedAsAValidationErrorWithEveryMessage()
    {
        var overrides = Modules("""
            {"zzz-engine":{"enabled":true,"mode":"gate"},
             "defender-posture":{"enabled":true,"mode":"advisory","required":true},
             "defender-sql":{"enabled":true,"options":{"nope":1}}}
            """);

        var error = Assert.Throws<ArgumentException>(() => Catalog.ResolveProfile(ScanCellTypes.Forensic, overrides));

        Assert.Equal(ServiceErrorKind.Validation, ServiceErrors.KindOf(error));
        Assert.Equal(
            $"Module 'defender-posture': required:true needs mode 'gate'; Module 'defender-sql': unknown option 'nope'; Unknown scan module 'zzz-engine'. Known: {Known}",
            ServiceErrors.MessageOf(error));
    }

    [Fact]
    public void ResolveProfile_ACellTypeThatIsNotListed_IsRefusedBeforeTheOverridesAreRead()
    {
        var error = Assert.Throws<ArgumentException>(() => Catalog.ResolveProfile("mars", Modules("""{"zzz":{"enabled":true,"mode":"gate"}}""")));

        Assert.Equal($"Unknown CELL type 'mars'. Valid values: {ScanCellTypes.Names}.", ServiceErrors.MessageOf(error));
    }

    [Fact]
    public void ResolveProfile_ACellTypeIsMatchedIgnoringCase_AndTheEntriesAreImmutable()
    {
        var resolution = Catalog.ResolveProfile(" Forensic ", Modules("""{"defender-ti":{"enabled":false}}"""));

        Assert.Equal(ScanCellTypes.Forensic, resolution.CellType);
        Assert.Throws<NotSupportedException>(() => ((ICollection<ScanProfileEntry>)resolution.Entries).Clear());
        Assert.Throws<NotSupportedException>(() => ((IDictionary<string, JsonElement>)resolution.Entries[0].Options).Clear());
        Assert.Throws<NotSupportedException>(() => ((ICollection<string>)resolution.PassThroughKeys).Clear());
        Assert.Throws<NotSupportedException>(() => ((ICollection<string>)resolution.Warnings).Clear());
    }

    [Fact]
    public void ResolveProfile_ManyThreadsAtOnce_GetTheSameAnswer()
    {
        var overrides = Modules("""{"defender-storage-scan":{"enabled":true,"options":{"timeoutMinutes":45}},"zz":{"enabled":true}}""");
        var expected = Catalog.ResolveProfile(ScanCellTypes.Forensic, overrides);

        var results = Enumerable.Range(0, 64).AsParallel().Select(_ => Flat(Catalog.ResolveProfile(ScanCellTypes.Forensic, overrides))).ToList();

        Assert.All(results, result => Assert.Equal(Flat(expected), result));
    }

    // ----- The hook in ManifestService -----

    private const string Recovery = "recovery:\n  mode: basic\n  regions: [primary]\n";

    private static ManifestService NewService(IScanCatalogService? catalog) =>
        new(new InMemoryManifestSigner(), new InMemoryManifestSealStore(TimeProvider.System), TimeProvider.System, customers: null, scanCatalog: catalog);

    private static async Task<(bool IsValid, string[] Errors)> ValidatedAsync(ManifestService service, string manifestId)
    {
        var result = JsonSerializer.SerializeToElement(await service.ValidateAsync(manifestId, Ct));
        return (result.GetProperty("IsValid").GetBoolean(), [.. result.GetProperty("Errors").EnumerateArray().Select(error => error.GetString()!)]);
    }

    private const string InvalidScanEntry = "spec:\n  modules:\n    unknown-engine: { enabled: true, mode: gate }\n    defender-ti: { enabled: true }";

    [Fact]
    public async Task CreateAsync_ARefusedScanEntry_IsRecordedAsInvalidWithItsMessage()
    {
        var service = NewService(Catalog);

        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + InvalidScanEntry, Ct);

        Assert.False(manifest.IsValid);
        Assert.Equal($"Unknown scan module 'unknown-engine'. Known: {Known}", manifest.ValidationError);
    }

    [Fact]
    public async Task ValidateAsync_ARefusedScanEntry_IsReportedAfterTheExistingMessages()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", "spec:\n  modules:\n    defender-ti: { enabled: \"yes\" }", Ct);

        var (isValid, errors) = await ValidatedAsync(service, manifest.Id);

        Assert.False(isValid);
        Assert.Equal(["Missing required 'recovery:' section.", "Missing required 'mode:' field in recovery section.", "Module 'defender-ti': enabled must be true or false"], errors);
    }

    [Fact]
    public async Task PublishAsync_ARefusedScanEntry_IsABusinessRuleAndNothingIsSealed()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + InvalidScanEntry, Ct);

        var error = await Assert.ThrowsAsync<BusinessRuleException>(() => service.PublishAsync(manifest.Id, Ct));

        Assert.Contains($"Unknown scan module 'unknown-engine'. Known: {Known}", error.Message, StringComparison.Ordinal);
        Assert.False((await service.GetByIdAsync(manifest.Id, Ct))!.IsSealed);
    }

    [Fact]
    public async Task APublishedManifestWithValidScanEntries_IsSealed()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + "spec:\n  modules:\n    defender-ti: { enabled: true }\n    defender-storage-scan: { enabled: true, mode: gate, required: true, options: { timeoutMinutes: 60 } }\n    partner-scan: { enabled: true, partner: litware }", Ct);

        var sealedManifest = await service.PublishAsync(manifest.Id, Ct);

        Assert.True(manifest.IsValid);
        Assert.True(sealedManifest.IsSealed);
    }

    [Fact]
    public async Task WithoutTheCatalog_TheServiceValidatesAsBefore_AndAScanEntryIsNotJudged()
    {
        var service = NewService(null);

        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + InvalidScanEntry, Ct);

        Assert.True(manifest.IsValid);
        Assert.Null(manifest.ValidationError);
    }

    public static TheoryData<string> ManifestsWithoutScanEntries =>
    [
        "recovery:\n  mode: basic\n  regions: [primary]\n  vms: standard\n  retention: 30d",
        "recovery:\n  mode: enterprise\n  regions: [primary, secondary]\n  vms: confidential\n  retention: 365d\n  pairing: active-passive",
        "recovery:\n  mode: forensic\n  isolation: full\n  chain-of-custody: enabled\n  retention: legal-hold",
        "name: only a name",
        "recovery:\n  regions: [primary]",
        "mode: basic",
        "recovery:\n  mode: basic\n  a: &x 1\n  b: *x\n  c: !!str 3",
        "recovery:\n  mode: basic\n  broken: [unclosed",
        "recovery:\n  mode: basic\nspec:\n  region: eastus2\n  modules: [1, 2]",
        "recovery:\n  mode: basic\nother:\n  modules:\n    x: &a { enabled: true }\n    y: *a",
        "recovery:\n  mode: basic\nspec:\n  modules:\n    partner-scan: { enabled: true, partner: litware }\n    cell-networking: { enabled: true }\n    chaos-studio: { enabled: false }",
        "recovery:\n  mode: basic\nspec:\n  modules:\n    defender-ti: { enabled: true }\n    purview: { enabled: false }\n    defender-storage-scan: { enabled: true, mode: gate, required: true }",
    ];

    [Theory]
    [MemberData(nameof(ManifestsWithoutScanEntries))]
    public async Task AManifestWithoutInvalidScanEntries_ValidatesExactlyAsItDoesWithoutTheCatalog(string yaml)
    {
        var withCatalog = NewService(Catalog);
        var without = NewService(null);

        var a = await withCatalog.CreateAsync("cust-1", "Plan", yaml, Ct);
        var b = await without.CreateAsync("cust-1", "Plan", yaml, Ct);

        Assert.Equal((b.IsValid, b.ValidationError), (a.IsValid, a.ValidationError));
        var validatedWithout = await ValidatedAsync(without, b.Id);
        var validatedWith = await ValidatedAsync(withCatalog, a.Id);
        Assert.Equal(validatedWithout.IsValid, validatedWith.IsValid);
        Assert.Equal(validatedWithout.Errors, validatedWith.Errors);
    }

    [Fact]
    public async Task TheTemplates_StillCreateValidManifests_WithTheCatalogPresent()
    {
        var service = NewService(Catalog);

        foreach (var template in await service.ListTemplatesAsync(Ct))
        {
            var manifest = await service.CreateFromTemplateAsync(template.Id, "cust-1", Ct);

            Assert.True(manifest.IsValid, template.Id);
            Assert.True((await ValidatedAsync(service, manifest.Id)).IsValid, template.Id);
        }
    }

    [Fact]
    public async Task ResolveScanProfileAsync_ReadsTheManifestsOverrides_AndResolvesThemForTheCellType()
    {
        var service = NewService(Catalog);
        var yaml = Recovery + "spec:\n  modules:\n    defender-posture: { enabled: true, mode: gate, required: true }\n    defender-ti: { enabled: false }\n    partner-scan: { enabled: true, partner: litware }";
        var manifest = await service.CreateAsync("cust-1", "Plan", yaml, Ct);

        var resolution = await service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct);

        Assert.Equal(ScanProfileSources.Overrides, resolution.Source);
        Assert.Equal(ScanCellTypes.Forensic, resolution.CellType);
        Assert.Equal(["partner-scan"], resolution.PassThroughKeys);
        Assert.Equal((true, ScanModes.Gate, true), resolution.Entries.Where(entry => entry.Id == "defender-posture").Select(entry => (entry.Enabled, entry.Mode, entry.Required)).Single());
        Assert.False(resolution.Entries.Single(entry => entry.Id == "defender-ti").Enabled);
    }

    [Fact]
    public async Task ResolveScanProfileAsync_AManifestWithoutSpecModules_ResolvesTheDefaults()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery, Ct);

        var resolution = await service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Analytics, Ct);

        Assert.Equal(Catalog.ResolveProfile(ScanCellTypes.Analytics), resolution);
        Assert.Equal(ScanProfileSources.Defaults, resolution.Source);
    }

    [Fact]
    public async Task ResolveScanProfileAsync_ATemplateManifestWithNoContent_ResolvesTheDefaults()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateFromTemplateAsync("tmpl-basic", "cust-1", Ct);

        var resolution = await service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.ValidationTwin, Ct);

        Assert.Equal(ScanProfileSources.Defaults, resolution.Source);
    }

    [Fact]
    public async Task ResolveScanProfileAsync_AnUnknownManifest_IsNotFound()
    {
        var error = await Assert.ThrowsAsync<NotFoundException>(() => NewService(Catalog).ResolveScanProfileAsync("mfst-nobody", ScanCellTypes.Forensic, Ct));

        Assert.Equal("Manifest 'mfst-nobody' not found.", error.Message);
    }

    [Fact]
    public async Task ResolveScanProfileAsync_WithoutTheCatalog_IsAnInvalidOperation()
    {
        var service = NewService(null);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery, Ct);

        await Assert.ThrowsAsync<InvalidOperationException>(() => service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct));
    }

    [Theory]
    [InlineData("mars")]
    [InlineData("")]
    [InlineData("   ")]
    public async Task ResolveScanProfileAsync_ACellTypeThatIsNotListed_IsRefusedBeforeTheManifestIsLookedUp(string cellType)
    {
        var error = await Assert.ThrowsAnyAsync<ArgumentException>(() => NewService(Catalog).ResolveScanProfileAsync("mfst-nobody", cellType, Ct));

        Assert.Equal(ServiceErrorKind.Validation, ServiceErrors.KindOf(error));
    }

    [Fact]
    public async Task ResolveScanProfileAsync_InvalidOverridesInTheManifest_AreAValidationErrorWithTheMessages()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + InvalidScanEntry, Ct);

        var error = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct));

        Assert.Equal($"Unknown scan module 'unknown-engine'. Known: {Known}", ServiceErrors.MessageOf(error));
    }

    [Fact]
    public async Task ResolveScanProfileAsync_AnAnchorInTheManifest_IsAValidationErrorWithTheFixedMessage()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + "spec:\n  modules:\n    defender-ti: &t { enabled: true }\n    purview: *t", Ct);

        var error = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct));

        Assert.Equal(AnchorsRefused, ServiceErrors.MessageOf(error));
        Assert.False(manifest.IsValid);
        Assert.Equal(AnchorsRefused, manifest.ValidationError);
    }

    // 50 KB of bad entries: 1,980 more than the cap. The 5 second budget of the parse can run out over a manifest at the cap on a machine under
    // heavy load, and the cap on the messages and on the hints does not depend on the size, so the entry points are checked with a smaller one.
    private const int ManyBadEntries = 2_000;

    [Fact]
    public async Task CreateAsync_ManyBadScanEntries_AreRecordedAsAMessageOfAFewKilobytes()
    {
        var service = NewService(Catalog);

        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + BadEntriesYaml(ManyBadEntries), Ct);

        Assert.False(manifest.IsValid);
        Assert.Equal(string.Join("; ", TwentyMessagesAndTheTrailer(ManyBadEntries)), manifest.ValidationError);
        Assert.True(manifest.ValidationError!.Length <= 8_000);
    }

    [Fact]
    public async Task ValidateAsync_ManyBadScanEntries_AreReportedAsTwentyMessagesAndTheTrailer()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + BadEntriesYaml(ManyBadEntries), Ct);

        var (isValid, errors) = await ValidatedAsync(service, manifest.Id);

        Assert.False(isValid);
        Assert.Equal(TwentyMessagesAndTheTrailer(ManyBadEntries), errors);
        Assert.Equal("And 1,980 more problems are not listed.", errors[20]);
    }

    [Fact]
    public async Task PublishAsync_ManyBadScanEntries_AreABusinessRuleWithAMessageOfAFewKilobytes()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + BadEntriesYaml(ManyBadEntries), Ct);

        var error = await Assert.ThrowsAsync<BusinessRuleException>(() => service.PublishAsync(manifest.Id, Ct));

        Assert.Equal($"Manifest '{manifest.Id}' is not valid; refusing to seal. Errors: {string.Join("; ", TwentyMessagesAndTheTrailer(ManyBadEntries))}", error.Message);
        Assert.True(error.Message.Length <= 8_000);
    }

    [Fact]
    public async Task ResolveScanProfileAsync_ManyBadScanEntries_AreAValidationErrorWithAMessageOfAFewKilobytes()
    {
        var service = NewService(Catalog);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + BadEntriesYaml(ManyBadEntries), Ct);

        var error = await Assert.ThrowsAsync<ArgumentException>(() => service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct));

        Assert.Equal(string.Join("; ", TwentyMessagesAndTheTrailer(ManyBadEntries)), ServiceErrors.MessageOf(error));
        Assert.True(ServiceErrors.MessageOf(error).Length <= 8_000);
    }

    [Fact]
    public async Task ResolveScanProfileAsync_ManyNearMissKeys_AreTwentyHintsAndTheTrailer()
    {
        var service = NewService(Catalog);
        var keys = NearMissKeys(ManyBadEntries);
        var manifest = await service.CreateAsync("cust-1", "Plan", Recovery + "spec:\n  modules:\n" + string.Concat(keys.Select(pair => $"    {pair.Key}: 1\n")), Ct);

        var resolution = await service.ResolveScanProfileAsync(manifest.Id, ScanCellTypes.Forensic, Ct);

        Assert.True(manifest.IsValid);
        AssertTwentyHintsAndTheTrailer(resolution.Warnings, resolution.PassThroughKeys, keys);
        Assert.Equal("And 1,980 more hints are not listed.", resolution.Warnings[20]);
    }

    // ----- The deployed wiring (the optional catalog must be supplied by the app) -----

    [Fact]
    public async Task TheDeployedWiring_SuppliesTheCatalogToTheManifestService()
    {
        var catalog = demo.Services.GetRequiredService<IScanCatalogService>();
        var manifests = demo.Services.GetRequiredService<IManifestService>();

        var manifest = await manifests.CreateAsync("cust-contoso", "Plan", Recovery + InvalidScanEntry, Ct);

        Assert.Equal(Catalog.Modules.Count, catalog.Modules.Count);
        Assert.False(manifest.IsValid);
        Assert.StartsWith("Unknown scan module 'unknown-engine'.", manifest.ValidationError, StringComparison.Ordinal);
        // Without the catalog this would be an invalid operation, not a missing manifest.
        await Assert.ThrowsAsync<NotFoundException>(() => manifests.ResolveScanProfileAsync("mfst-missing", ScanCellTypes.Forensic, Ct));
    }
}
