using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The C# ScoreV2 and the PowerShell one (<c>Get-ScoreV2</c>) are one definition: the same inputs give the
/// same score. Every <c>&lt;case&gt;.input.json</c> of <c>tests/scoring/fixtures/score</c> goes through
/// <see cref="ScoreV2.Compute"/> and is compared with its <c>&lt;case&gt;.expected.json</c>, which implementation stage wrote (the first
/// seven by hand, with a derivation in words, the rest from the PowerShell engine, read by hand): <c>overall</c> within
/// 0.01, each dimension within 0.001, and the grade, the verdict, the caps, the reasons and the components (kind, id,
/// stage, weight, coverage, score, included, approved contract change) equal. The folder is the one that the test project links next
/// to the binaries, or the one that the environment variable <c>FORGE_SCORE_FIXTURES</c> names (the harness points it at a
/// copy whose expected overall was moved by 0.02 and requires this class to fail).
/// </summary>
public sealed class ScoreV2ParityTests
{
    private const double OverallTolerance = 0.01;
    private const double DimensionTolerance = 0.001;
    private const double ExactTolerance = 1e-9;
    private const int MinimumPairs = 16;
    private const string InputSuffix = ".input.json";
    private const string ExpectedSuffix = ".expected.json";

    public static TheoryData<string> CaseNames()
    {
        var names = new TheoryData<string>();
        foreach (var name in ScoreFixtures.CaseNames())
        {
            names.Add(name);
        }

        return names;
    }

    [Fact]
    public void TheFixtureFolder_HoldsAtLeastSixteenPairs_AndNoInputWithoutItsExpectedFile()
    {
        var folder = ScoreFixtures.Folder;
        Assert.True(Directory.Exists(folder), $"The shared score fixtures were not found ({folder}); see the linked item of the test project.");

        var inputs = ScoreFixtures.CaseNames();
        var missing = inputs.Where(name => !File.Exists(Path.Combine(folder, name + ExpectedSuffix))).ToList();

        Assert.True(inputs.Count >= MinimumPairs, $"Only {inputs.Count} input files were found in {folder}; the parity test needs at least {MinimumPairs}.");
        Assert.True(missing.Count == 0, "An input file has no expected file: " + string.Join(", ", missing));
        Assert.True(File.Exists(Path.Combine(folder, "definition.json")), "definition.json is missing from " + folder);
    }

    [Fact]
    public void TheFixtureFolder_HoldsNoExpectedFileWithoutItsInput()
    {
        var folder = ScoreFixtures.Folder;
        var orphans = Directory.GetFiles(folder, "*" + ExpectedSuffix)
            .Select(file => Path.GetFileName(file)![..^ExpectedSuffix.Length])
            .Where(name => !File.Exists(Path.Combine(folder, name + InputSuffix)))
            .ToList();

        Assert.True(orphans.Count == 0, "An expected file has no input file: " + string.Join(", ", orphans));
    }

    [Theory]
    [MemberData(nameof(CaseNames))]
    public void ACase_GivesTheScoreThatThePowerShellEngineGives(string name)
    {
        using var input = ScoreFixtures.Read(name + InputSuffix);
        using var expected = ScoreFixtures.Read(name + ExpectedSuffix);

        var actual = ScoreV2.Compute(ScoreFixtures.ReadInput(input.RootElement));

        AssertSame(name, expected.RootElement, actual);
    }

    [Fact]
    public void TheCompare_RefusesAnOverallThatDiffersByMoreThanTheTolerance()
    {
        // The compare is a gate: a copy of an expected file whose overall moved by 0.02 must not pass it. It reads the
        // linked folder and not the one the environment variable names, so the harness's shifted copy cannot touch it.
        const string Name = "s04-missed-rto-cap";
        using var input = JsonDocument.Parse(ScoreFixtures.ReadLinkedText(Name + InputSuffix));
        var actual = ScoreV2.Compute(ScoreFixtures.ReadInput(input.RootElement));
        var node = JsonNode.Parse(ScoreFixtures.ReadLinkedText(Name + ExpectedSuffix))!;
        node["overall"] = actual.Overall + 0.02;
        using var shifted = JsonDocument.Parse(node.ToJsonString());
        using var exact = JsonDocument.Parse(ScoreFixtures.ReadLinkedText(Name + ExpectedSuffix));

        AssertSame(Name, exact.RootElement, actual);
        Assert.ThrowsAny<Xunit.Sdk.XunitException>(() => AssertSame(Name, shifted.RootElement, actual));
    }

    private static void AssertSame(string name, JsonElement expected, ScoreResult actual)
    {
        Assert.Equal(expected.GetProperty("scoreVersion").GetString(), actual.ScoreVersion);
        AssertNear(name, "overall", expected.GetProperty("overall").GetDouble(), actual.Overall, OverallTolerance);
        AssertNear(name, "dataHealth", expected.GetProperty("dataHealth").GetDouble(), actual.DataHealth, DimensionTolerance);
        AssertNear(name, "infraHealth", expected.GetProperty("infraHealth").GetDouble(), actual.InfraHealth, DimensionTolerance);
        AssertNear(name, "recoveryHealth", expected.GetProperty("recoveryHealth").GetDouble(), actual.RecoveryHealth, DimensionTolerance);
        AssertNear(name, "securityHealth", expected.GetProperty("securityHealth").GetDouble(), actual.SecurityHealth, DimensionTolerance);
        Assert.True(expected.GetProperty("grade").GetString() == actual.Grade, $"{name}: grade {actual.Grade}, expected {expected.GetProperty("grade").GetString()}.");
        Assert.True(expected.GetProperty("overallResult").GetString() == actual.OverallResult, $"{name}: overallResult {actual.OverallResult}, expected {expected.GetProperty("overallResult").GetString()}.");
        Assert.True(expected.GetProperty("pass").GetBoolean() == actual.Pass, $"{name}: pass {actual.Pass}, expected {expected.GetProperty("pass").GetBoolean()}.");

        var expectedCaps = expected.GetProperty("caps").EnumerateArray()
            .Select(cap => $"{cap.GetProperty("dimension").GetString()}|{Number(cap.GetProperty("cap").GetDouble())}|{cap.GetProperty("applied").GetBoolean()}")
            .ToList();
        var actualCaps = actual.Caps.Select(cap => $"{cap.Dimension}|{Number(cap.Cap)}|{cap.Applied}").ToList();
        Assert.True(expectedCaps.SequenceEqual(actualCaps, StringComparer.Ordinal), $"{name}: caps {string.Join(";", actualCaps)}, expected {string.Join(";", expectedCaps)}.");

        var expectedReasons = expected.GetProperty("reasons").EnumerateArray().Select(reason => reason.GetString()!).ToList();
        Assert.True(expectedReasons.SequenceEqual(actual.Reasons, StringComparer.Ordinal), $"{name}: reasons [{string.Join(", ", actual.Reasons)}], expected [{string.Join(", ", expectedReasons)}].");

        var expectedCorroboration = expected.GetProperty("corroboration").EnumerateArray()
            .Select(item => $"{item.GetProperty("module").GetString()}|{item.GetProperty("coverage").GetString()}|{CountText(item.GetProperty("findingCounts"))}")
            .ToList();
        var actualCorroboration = actual.Corroboration
            .Select(item => $"{item.Module}|{item.Coverage}|{item.FindingCounts.Critical},{item.FindingCounts.High},{item.FindingCounts.Medium},{item.FindingCounts.Low},{item.FindingCounts.Info}")
            .ToList();
        Assert.True(expectedCorroboration.SequenceEqual(actualCorroboration, StringComparer.Ordinal), $"{name}: corroboration [{string.Join(";", actualCorroboration)}], expected [{string.Join(";", expectedCorroboration)}].");

        var expectedDimensions = expected.GetProperty("dimensions").EnumerateArray().ToList();
        Assert.True(expectedDimensions.Count == actual.Dimensions.Count, $"{name}: {actual.Dimensions.Count} dimensions, expected {expectedDimensions.Count}.");
        for (var index = 0; index < expectedDimensions.Count; index++)
        {
            AssertDimension(name, expectedDimensions[index], actual.Dimensions[index]);
        }
    }

    private static void AssertDimension(string name, JsonElement expected, ScoreDimensionResult actual)
    {
        var dimension = expected.GetProperty("name").GetString()!;
        Assert.True(dimension == actual.Name, $"{name}: dimension {actual.Name}, expected {dimension}.");
        AssertNear(name, dimension + ".weight", expected.GetProperty("weight").GetDouble(), actual.Weight, ExactTolerance);
        AssertNear(name, dimension + ".value", expected.GetProperty("value").GetDouble(), actual.Value, DimensionTolerance);
        Assert.True(expected.GetProperty("capped").GetBoolean() == actual.Capped, $"{name}: {dimension}.capped {actual.Capped}, expected {expected.GetProperty("capped").GetBoolean()}.");

        var expectedComponents = expected.GetProperty("components").EnumerateArray().ToList();
        Assert.True(expectedComponents.Count == actual.Components.Count, $"{name}: {dimension} has {actual.Components.Count} components, expected {expectedComponents.Count}.");
        for (var index = 0; index < expectedComponents.Count; index++)
        {
            var component = expectedComponents[index];
            var actualComponent = actual.Components[index];
            var label = $"{name}: {dimension} component {index + 1}";
            Assert.True(component.GetProperty("kind").GetString() == actualComponent.Kind, $"{label} kind {actualComponent.Kind}, expected {component.GetProperty("kind").GetString()}.");
            Assert.True(component.GetProperty("id").GetString() == actualComponent.Id, $"{label} id {actualComponent.Id}, expected {component.GetProperty("id").GetString()}.");
            var expectedStage = component.TryGetProperty("stage", out var stage) ? stage.GetString() : null;
            Assert.True(expectedStage == actualComponent.Stage, $"{label} stage {actualComponent.Stage ?? "(none)"}, expected {expectedStage ?? "(none)"}.");
            AssertNear(label, "weight", component.GetProperty("weight").GetDouble(), actualComponent.Weight, ExactTolerance);
            AssertNear(label, "coverage", component.GetProperty("coverage").GetDouble(), actualComponent.Coverage, ExactTolerance);
            AssertNear(label, "score", component.GetProperty("score").GetDouble(), actualComponent.Score, ExactTolerance);
            Assert.True(component.GetProperty("included").GetBoolean() == actualComponent.Included, $"{label} included {actualComponent.Included}, expected {component.GetProperty("included").GetBoolean()}.");
        }
    }

    private static void AssertNear(string name, string member, double expected, double actual, double tolerance) =>
        Assert.True(
            Math.Abs(expected - actual) <= tolerance,
            $"{name}: {member} is {Number(actual)}, expected {Number(expected)} (tolerance {Number(tolerance)}).");

    private static string Number(double value) => value.ToString("R", CultureInfo.InvariantCulture);

    private static string CountText(JsonElement counts) =>
        string.Join(
            ",",
            new[] { ScoreSeverities.Critical, ScoreSeverities.High, ScoreSeverities.Medium, ScoreSeverities.Low, ScoreSeverities.Info }
                .Select(severity => counts.GetProperty(severity).GetInt32().ToString(CultureInfo.InvariantCulture)));
}

/// <summary>
/// The shared score fixtures and the reader that
/// turns an <c>*.input.json</c> into the typed input of <see cref="ScoreV2.Compute"/>. The reader is test code: the
/// production type takes typed values and has no JSON of its own.
/// </summary>
internal static class ScoreFixtures
{
    public const string FolderVariable = "FORGE_SCORE_FIXTURES";

    /// <summary>The folder that the test project links next to the binaries.</summary>
    public static string LinkedFolder => Path.Combine(AppContext.BaseDirectory, "Fixtures", "Score");

    /// <summary>The folder that <see cref="FolderVariable"/> names when it is set, else <see cref="LinkedFolder"/>.</summary>
    public static string Folder
    {
        get
        {
            var overridden = Environment.GetEnvironmentVariable(FolderVariable);
            return string.IsNullOrWhiteSpace(overridden) ? LinkedFolder : overridden;
        }
    }

    public static IReadOnlyList<string> CaseNames() =>
        Directory.Exists(Folder)
            ? Directory.GetFiles(Folder, "*.input.json").Select(file => Path.GetFileName(file)![..^".input.json".Length]).Order(StringComparer.Ordinal).ToList()
            : throw new DirectoryNotFoundException($"The shared score fixtures were not found ({Folder}); see the linked item of the test project.");

    public static string ReadText(string fileName) => File.ReadAllText(Path.Combine(Folder, fileName));

    public static string ReadLinkedText(string fileName) => File.ReadAllText(Path.Combine(LinkedFolder, fileName));

    public static JsonDocument Read(string fileName) => JsonDocument.Parse(ReadText(fileName));

    public static JsonDocument ReadDefinition() => Read("definition.json");

    public static ScoreInput ReadInput(JsonElement root) => new(
        StageResults: root.GetProperty("stageResults").EnumerateArray().Select(ReadStageResult).ToList(),
        Targets: root.GetProperty("targets").EnumerateArray().Select(ReadTarget).ToList(),
        Measurements: ReadMeasurements(root.GetProperty("measurements")),
        Recommended: root.GetProperty("recommended").EnumerateArray().Select(ReadRecommended).ToList(),
        Weights: root.GetProperty("weights").EnumerateObject().ToDictionary(property => property.Name, property => property.Value.GetDouble(), StringComparer.Ordinal),
        Gates: root.GetProperty("gates").EnumerateArray().Select(gate => gate.GetString()!).ToList());

    private static ScoreStageResult ReadStageResult(JsonElement item)
    {
        var hasModule = item.TryGetProperty("module", out var module);
        var hasEngine = item.TryGetProperty("engine", out var engine);
        // A public contract result (an engine id and no stage) counts as stage scan; the production type takes the stage as a value.
        var stage = item.TryGetProperty("stage", out var stageElement)
            ? stageElement.GetString()!
            : hasEngine && !hasModule ? ScoreStages.Scan : throw new InvalidDataException("A stage result has neither a stage nor an engine.");
        var holder = hasModule ? module : engine;
        var id = holder.ValueKind == JsonValueKind.Object && holder.TryGetProperty("id", out var idElement) ? idElement.GetString() : null;

        ScoreCoverage? coverage = null;
        if (item.TryGetProperty("coverage", out var coverageElement) && coverageElement.ValueKind == JsonValueKind.Object)
        {
            double? fraction = coverageElement.TryGetProperty("fraction", out var fractionElement) && fractionElement.ValueKind == JsonValueKind.Number
                ? fractionElement.GetDouble()
                : null;
            coverage = new ScoreCoverage(coverageElement.GetProperty("state").GetString()!, fraction);
        }

        IReadOnlyList<ScoreFinding>? findings = item.TryGetProperty("findings", out var findingsElement) && findingsElement.ValueKind == JsonValueKind.Array
            ? findingsElement.EnumerateArray().Select(finding => new ScoreFinding(finding.GetProperty("severity").GetString()!)).ToList()
            : null;

        return new ScoreStageResult
        {
            Stage = stage,
            ModuleId = id,
            Mode = item.TryGetProperty("mode", out var mode) ? mode.GetString() ?? ScoreModes.Advisory : ScoreModes.Advisory,
            Required = item.TryGetProperty("required", out var required) && required.ValueKind == JsonValueKind.True,
            Coverage = coverage,
            Findings = findings,
            HasSelfReportedScores = item.TryGetProperty("scores", out _),
        };
    }

    private static ScoreTarget ReadTarget(JsonElement row) => new(
        row.TryGetProperty("workload", out var workload) && workload.ValueKind == JsonValueKind.String ? workload.GetString() : null,
        row.TryGetProperty("rto", out var rto) && rto.ValueKind == JsonValueKind.String ? rto.GetString() : null,
        row.TryGetProperty("rpo", out var rpo) && rpo.ValueKind == JsonValueKind.String ? rpo.GetString() : null);

    private static ScoreRecommendedModule ReadRecommended(JsonElement row) => new(
        row.GetProperty("stage").GetString()!,
        row.GetProperty("module").GetString()!,
        row.TryGetProperty("weight", out var weight) && weight.ValueKind == JsonValueKind.Number ? weight.GetDouble() : null);

    private static ScoreMeasurements? ReadMeasurements(JsonElement measurements)
    {
        if (measurements.ValueKind != JsonValueKind.Object)
        {
            return null;
        }

        var drill = measurements.TryGetProperty("drill", out var drillElement) && drillElement.ValueKind == JsonValueKind.Object ? drillElement : default;
        return new ScoreMeasurements(
            measurements.GetProperty("comparison").EnumerateArray().Select(ReadRow).ToList(),
            ReadDrillRow(drill, ScoreMetrics.Rto),
            ReadDrillRow(drill, ScoreMetrics.Rpo));
    }

    private static ScoreComparisonRow? ReadDrillRow(JsonElement drill, string metric) =>
        drill.ValueKind == JsonValueKind.Object && drill.TryGetProperty(metric, out var row) && row.ValueKind == JsonValueKind.Object ? ReadRow(row) : null;

    private static ScoreComparisonRow ReadRow(JsonElement row) => new(
        row.GetProperty("workload").GetString()!,
        row.GetProperty("metric").GetString()!,
        row.GetProperty("verdict").GetString()!,
        row.TryGetProperty("reason", out var reason) && reason.ValueKind == JsonValueKind.String ? reason.GetString() : null,
        Seconds(row, "valueSeconds"),
        Seconds(row, "targetSeconds"),
        Text(row, "source"),
        Text(row, "confidence"),
        Text(row, "bound"));

    private static double? Seconds(JsonElement row, string name) =>
        row.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Number ? value.GetDouble() : null;

    private static string? Text(JsonElement row, string name) =>
        row.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
}
