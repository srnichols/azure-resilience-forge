using System.Text.Json;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Parity of the control plane with the PowerShell scan profile resolver. Each shared fixture
/// profile of scan fixture implementation is read as a manifest's <c>spec.modules</c> (JSON is a subset of YAML) and resolved in every CELL
/// type, and the answer must equal what <c>Resolve-ScanProfile</c> gave when the expectation file was written
/// (tests/scan-parity/Export-ParityExpectations.ps1; ParityExpectations.Tests.ps1 proves the files are current). Entries,
/// sources, pass-through keys, warnings and error messages are compared exactly, except the words of a failed option rule:
/// Test-Json and <see cref="ScanOptionValidator"/> word it differently, so only the module and the option are compared.
/// </summary>
public sealed partial class ScanProfileParityTests
{
    private static readonly string Profiles = Path.Combine(AppContext.BaseDirectory, "ScanFixtures", "profiles");
    private static readonly string Expectations = Path.Combine(AppContext.BaseDirectory, "ScanFixtures", "parity");
    private static readonly ScanCatalogService Catalog = ScanCatalogService.FromDefaultDirectory();

    private static IReadOnlyList<string> Names(string folder, string pattern, string suffix) =>
        Directory.Exists(folder)
            ? [.. Directory.EnumerateFiles(folder, pattern).Select(file => Path.GetFileName(file)[..^suffix.Length]).Order(StringComparer.Ordinal)]
            : [];

    public static TheoryData<string> FixtureNames => [.. Names(Profiles, "*.json", ".json")];

    [GeneratedRegex(@"^(Module '[^']*': option '[^']*' is invalid): .*$", RegexOptions.CultureInvariant | RegexOptions.Singleline)]
    private static partial Regex OptionRule();

    private static JsonElement Load(string path)
    {
        using var document = JsonDocument.Parse(File.ReadAllText(path));
        return document.RootElement.Clone();
    }

    private static IReadOnlyDictionary<string, JsonElement> ModulesOf(string fixture)
    {
        var profile = Load(Path.Combine(Profiles, fixture + ".json"));
        var section = ScanModuleYaml.Extract("spec:\n  modules: " + JsonSerializer.Serialize(profile) + "\n");

        Assert.Null(section.Error);
        return section.Modules ?? throw new InvalidOperationException($"The fixture '{fixture}' has no spec.modules mapping.");
    }

    private static bool JsonEqual(JsonElement left, JsonElement right)
    {
        if (left.ValueKind != right.ValueKind)
        {
            return false;
        }

        return left.ValueKind switch
        {
            JsonValueKind.Object => left.EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal).SequenceEqual(right.EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal), StringComparer.Ordinal)
                && left.EnumerateObject().All(property => JsonEqual(property.Value, right.GetProperty(property.Name))),
            JsonValueKind.Array => left.GetArrayLength() == right.GetArrayLength() && left.EnumerateArray().Zip(right.EnumerateArray()).All(pair => JsonEqual(pair.First, pair.Second)),
            JsonValueKind.String => string.Equals(left.GetString(), right.GetString(), StringComparison.Ordinal),
            JsonValueKind.Number => left.GetDecimal() == right.GetDecimal(),
            _ => true,
        };
    }

    private static string RuleFree(string message) => OptionRule().Replace(message, "$1");

    /// <summary>What differs between the expectation and the answer of the control plane for one CELL type; empty when they agree.</summary>
    private static List<string> Differences(JsonElement expected, string cellType, IReadOnlyDictionary<string, JsonElement> modules)
    {
        var differences = new List<string>();
        var errors = ScanModuleValidation.Validate(Catalog.Modules, modules, cellType).Errors;
        var expectedValid = expected.GetProperty("valid").GetBoolean();
        if (expectedValid != (errors.Count == 0))
        {
            differences.Add($"{cellType}: expected valid={expectedValid}, the control plane said: {string.Join(" | ", errors)}");
            return differences;
        }

        if (!expectedValid)
        {
            var wanted = expected.GetProperty("errors").EnumerateArray().Select(error => RuleFree(error.GetString()!)).ToList();
            var got = errors.Select(RuleFree).ToList();
            if (!wanted.SequenceEqual(got, StringComparer.Ordinal))
            {
                differences.Add($"{cellType}: expected errors [{string.Join(" | ", wanted)}] but got [{string.Join(" | ", got)}]");
            }

            var refusal = Assert.Throws<ArgumentException>(() => Catalog.ResolveProfile(cellType, modules));
            if (!string.Equals(ServiceErrors.MessageOf(refusal), string.Join("; ", errors), StringComparison.Ordinal))
            {
                differences.Add($"{cellType}: ResolveProfile did not refuse with the validation messages");
            }

            return differences;
        }

        var resolution = Catalog.ResolveProfile(cellType, modules);
        Compare(differences, cellType, "source", expected.GetProperty("source").GetString(), resolution.Source);
        Compare(differences, cellType, "passThroughKeys", string.Join(",", expected.GetProperty("passThroughKeys").EnumerateArray().Select(key => key.GetString())), string.Join(",", resolution.PassThroughKeys));
        Compare(differences, cellType, "warnings", string.Join(" | ", expected.GetProperty("warnings").EnumerateArray().Select(warning => warning.GetString())), string.Join(" | ", resolution.Warnings));

        var wantedEntries = expected.GetProperty("entries").EnumerateArray().ToList();
        if (wantedEntries.Count != resolution.Entries.Count)
        {
            differences.Add($"{cellType}: expected {wantedEntries.Count} entries, got {resolution.Entries.Count}");
            return differences;
        }

        foreach (var (wanted, entry) in wantedEntries.Zip(resolution.Entries))
        {
            var id = wanted.GetProperty("id").GetString();
            Compare(differences, $"{cellType}/{id}", "id", id, entry.Id);
            Compare(differences, $"{cellType}/{id}", "enabled", wanted.GetProperty("enabled").GetBoolean(), entry.Enabled);
            Compare(differences, $"{cellType}/{id}", "mode", wanted.GetProperty("mode").GetString(), entry.Mode);
            Compare(differences, $"{cellType}/{id}", "required", wanted.GetProperty("required").GetBoolean(), entry.Required);
            Compare(differences, $"{cellType}/{id}", "source", wanted.GetProperty("source").GetString(), entry.Source);
            var wantedOptions = wanted.GetProperty("options");
            var sameOptions = wantedOptions.EnumerateObject().Select(option => option.Name).Order(StringComparer.Ordinal).SequenceEqual(entry.Options.Keys, StringComparer.Ordinal)
                && wantedOptions.EnumerateObject().All(option => JsonEqual(option.Value, entry.Options[option.Name]));
            if (!sameOptions)
            {
                differences.Add($"{cellType}/{id}: the options differ");
            }
        }

        return differences;
    }

    private static void Compare<T>(List<string> differences, string where, string what, T expected, T actual)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
        {
            differences.Add($"{where}: {what} expected '{expected}' but got '{actual}'");
        }
    }

    [Fact]
    public void TheFixturesAndTheirExpectations_AreTheSameSet_AndThereAreSome()
    {
        var fixtures = Names(Profiles, "*.json", ".json");
        var expectations = Names(Expectations, "*.expected.json", ".expected.json");

        Assert.True(fixtures.Count >= 17, $"Only {fixtures.Count} shared profile fixtures are linked into the test output.");
        Assert.Equal(fixtures, expectations);
    }

    [Theory]
    [MemberData(nameof(FixtureNames))]
    public void ControlPlaneResolution_EqualsThePowerShellResolver_InEveryCellType(string fixture)
    {
        var expected = Load(Path.Combine(Expectations, fixture + ".expected.json"));
        var modules = ModulesOf(fixture);

        Assert.Equal(fixture, expected.GetProperty("fixture").GetString());
        Assert.Equal(ScanCellTypes.All, expected.GetProperty("results").EnumerateObject().Select(result => result.Name));
        foreach (var cellType in ScanCellTypes.All)
        {
            Assert.Empty(Differences(expected.GetProperty("results").GetProperty(cellType), cellType, modules));
        }
    }

    [Fact]
    public void TheExpectations_CannotPassVacuously_ValidFixturesResolveAndInvalidOnesAreRefused()
    {
        var results = Names(Profiles, "*.json", ".json").ToDictionary(fixture => fixture, fixture => Load(Path.Combine(Expectations, fixture + ".expected.json")).GetProperty("results"));

        foreach (var (fixture, perCellType) in results)
        {
            var valid = fixture.StartsWith("valid-", StringComparison.Ordinal);
            Assert.True(valid || fixture.StartsWith("invalid-", StringComparison.Ordinal), fixture);
            Assert.All(perCellType.EnumerateObject(), result => Assert.Equal(valid, result.Value.GetProperty("valid").GetBoolean()));
        }

        var messages = results.Where(result => result.Key.StartsWith("invalid-", StringComparison.Ordinal))
            .SelectMany(result => result.Value.GetProperty("forensic").GetProperty("errors").EnumerateArray().Select(error => error.GetString()!))
            .ToList();
        foreach (var rule in new[] { "Unknown scan module '", "required:true needs mode 'gate'", "unknown key '", "enabled must be true or false", "mode must be 'gate' or 'advisory'", "unknown option '", "is invalid: " })
        {
            Assert.Contains(messages, message => message.Contains(rule, StringComparison.Ordinal));
        }

        Assert.Contains(results["valid-typo-warning"].GetProperty("forensic").GetProperty("warnings").EnumerateArray(), warning => warning.GetString()!.Contains("did you mean 'defender-storage-scan'?", StringComparison.Ordinal));
        Assert.Contains(results["valid-passthrough"].GetProperty("forensic").GetProperty("passThroughKeys").EnumerateArray(), key => key.GetString() == "partner-scan");
    }

    // The comparison itself must be able to fail, or the parity above proves nothing.

    private const string Fixture = "valid-override-all-fields";

    private static JsonElement ExpectedFor(string cellType) => Load(Path.Combine(Expectations, Fixture + ".expected.json")).GetProperty("results").GetProperty(cellType);

    private static JsonElement Tampered(string cellType, Action<System.Text.Json.Nodes.JsonObject> change)
    {
        var node = System.Text.Json.Nodes.JsonNode.Parse(ExpectedFor(cellType).GetRawText())!.AsObject();
        change(node);
        return JsonSerializer.SerializeToElement(node);
    }

    [Fact]
    public void TheComparison_AcceptsTheUntouchedExpectation() =>
        Assert.Empty(Differences(ExpectedFor(ScanCellTypes.Forensic), ScanCellTypes.Forensic, ModulesOf(Fixture)));

    [Fact]
    public void TheComparison_NoticesAChangedModeRequiredEnabledSourceOrOption()
    {
        var modules = ModulesOf(Fixture);
        static System.Text.Json.Nodes.JsonObject Entry(System.Text.Json.Nodes.JsonObject node, string id) =>
            node["entries"]!.AsArray().Select(item => item!.AsObject()).Single(item => (string?)item["id"] == id);

        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => Entry(node, "defender-posture")["mode"] = ScanModes.Advisory), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => Entry(node, "defender-posture")["required"] = false), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => Entry(node, "defender-ti")["enabled"] = true), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => Entry(node, "purview")["source"] = "default"), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => Entry(node, "defender-storage-scan")["options"]!["timeoutMinutes"] = 46), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => Entry(node, "defender-storage-scan")["options"]!.AsObject().Remove("remediation")), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => node["entries"]!.AsArray().RemoveAt(0)), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => node["source"] = ScanProfileSources.Defaults), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => node["warnings"]!.AsArray().Add("x")), ScanCellTypes.Forensic, modules));
        Assert.NotEmpty(Differences(Tampered(ScanCellTypes.Forensic, node => node["passThroughKeys"]!.AsArray().Add("x")), ScanCellTypes.Forensic, modules));
    }

    [Fact]
    public void TheComparison_NoticesAnExpectedErrorTheControlPlaneDoesNotGive_AndAnOptionRuleOnlyByItsWords()
    {
        var invalid = Load(Path.Combine(Expectations, "invalid-option-value.expected.json")).GetProperty("results").GetProperty(ScanCellTypes.Forensic);
        var modules = ModulesOf("invalid-option-value");

        // The words of the rule differ between Test-Json and ScanOptionValidator, and that is allowed.
        Assert.Empty(Differences(invalid, ScanCellTypes.Forensic, modules));

        var otherOption = System.Text.Json.Nodes.JsonNode.Parse(invalid.GetRawText())!.AsObject();
        otherOption["errors"] = new System.Text.Json.Nodes.JsonArray("Module 'defender-storage-scan': option 'timeoutMinutes' is invalid: 0 should be at least 1");
        Assert.NotEmpty(Differences(JsonSerializer.SerializeToElement(otherOption), ScanCellTypes.Forensic, modules));

        var claimsValid = Tampered(ScanCellTypes.Forensic, _ => { });
        Assert.NotEmpty(Differences(claimsValid, ScanCellTypes.Forensic, modules));
    }
}
