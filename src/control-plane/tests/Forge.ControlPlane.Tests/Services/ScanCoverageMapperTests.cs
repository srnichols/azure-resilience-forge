using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The stage 4 and stage 6 artifacts the coverage tests map, built from parts or read from the shared scan fixture the test
/// project links (<c>ScanFixtures/stage4/valid-complete.json</c>). <see cref="DrScanCoverageTests"/> shares them.
/// </summary>
internal static class ScanArtifacts
{
    /// <summary>The run both fixtures describe.</summary>
    public const string FixtureRunId = "dr-20261026-0a1b2c3d";

    /// <summary>
    /// The stage 6 artifact for that run (<c>tests/scan/fixtures/scoring/stage6/stage-6-result.expected.json</c>), which the test
    /// project does not link. It carries a numeric <c>overall</c>, a score from 0 to 100 that is not the verdict, and the verdict in
    /// <c>overallResult</c>.
    /// </summary>
    public const string FixtureStage6 = """
        {
          "runId": "dr-20261026-0a1b2c3d",
          "dataHealth": 0.9433333333333334,
          "infraHealth": 0.8566666666666668,
          "recoveryHealth": 0.9,
          "securityHealth": 0.7,
          "overall": 86.4,
          "grade": "Excellent",
          "pass": true,
          "evidence": "live",
          "quotable": true,
          "arithmeticGrade": "Excellent",
          "arithmeticPass": true,
          "contributingStages": [
            { "stage": 2, "name": "restore", "evidence": "live" },
            { "stage": 4, "name": "security-scan", "evidence": "live" }
          ],
          "notScoreInputs": [],
          "overallResult": "partial"
        }
        """;

    /// <summary>The stage 4 result v2 fixture used by the shared scan tests.</summary>
    public static string FixtureStage4() => File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "ScanFixtures", "stage4", "valid-complete.json"));

    /// <summary>One <c>engines[]</c> object, the shape of the fixture's rows; every finding carries text and references that must never be copied.</summary>
    public static JsonObject Engine(
        string id,
        string mode = ScanModes.Advisory,
        bool required = false,
        string state = ScanCoverageStates.Complete,
        double fraction = 1,
        string? reason = null,
        IReadOnlyList<string>? severities = null)
    {
        var coverage = new JsonObject { ["state"] = state, ["fraction"] = fraction };
        if (reason is not null)
        {
            coverage["reason"] = reason;
        }

        var findings = new JsonArray();
        var number = 0;
        foreach (var severity in severities ?? [])
        {
            number++;
            findings.Add(new JsonObject
            {
                ["id"] = $"f-{number:000}",
                ["severity"] = severity,
                ["category"] = "posture",
                ["title"] = "Example finding title",
                ["resourceRef"] = "restored/vm-twin-example",
                ["evidenceRef"] = "evidence/example.json",
            });
        }

        return new JsonObject
        {
            ["schemaVersion"] = "1.0",
            ["engine"] = new JsonObject { ["id"] = id, ["version"] = "1.0.0", ["sources"] = new JsonArray() },
            ["mode"] = mode,
            ["required"] = required,
            ["coverage"] = coverage,
            ["findings"] = findings,
        };
    }

    /// <summary>The severities of <c>findings[]</c> with the given counts of each, most severe first.</summary>
    public static List<string> Severities(int critical = 0, int high = 0, int medium = 0, int low = 0, int info = 0)
    {
        var all = new List<string>();
        all.AddRange(Enumerable.Repeat(ScanFindingSeverities.Critical, critical));
        all.AddRange(Enumerable.Repeat(ScanFindingSeverities.High, high));
        all.AddRange(Enumerable.Repeat(ScanFindingSeverities.Medium, medium));
        all.AddRange(Enumerable.Repeat(ScanFindingSeverities.Low, low));
        all.AddRange(Enumerable.Repeat(ScanFindingSeverities.Info, info));
        return all;
    }

    /// <summary>A stage 4 result v2 holding the given engines; <paramref name="runId"/> null leaves the member out.</summary>
    public static JsonObject Stage4Node(
        IEnumerable<JsonObject> engines,
        IEnumerable<string>? recommended = null,
        string cellType = ScanCellTypes.RecoveryTwinPersistent,
        string? runId = "dr-test-1")
    {
        var root = new JsonObject { ["schemaVersion"] = "2.0" };
        if (runId is not null)
        {
            root["runId"] = runId;
        }

        root["evidence"] = "mock";
        root["profile"] = new JsonObject { ["source"] = "defaults", ["cellType"] = cellType };
        root["engines"] = new JsonArray(engines.Select(engine => (JsonNode?)engine).ToArray());
        root["coverage"] = new JsonObject
        {
            ["fraction"] = 1,
            ["recommended"] = new JsonArray((recommended ?? []).Select(id => (JsonNode?)JsonValue.Create(id)).ToArray()),
            ["incomplete"] = new JsonArray(),
            ["requiredIncomplete"] = new JsonArray(),
        };
        return root;
    }

    /// <summary>A stage 4 result v2 around one row given as text (so a test can break it any way it likes).</summary>
    public static string Stage4Text(string enginesJson, string recommendedJson = "[]") =>
        "{\"schemaVersion\":\"2.0\",\"runId\":\"dr-test-1\",\"profile\":{\"cellType\":\"validation-twin\"},\"engines\":[" + enginesJson + "],\"coverage\":{\"recommended\":" + recommendedJson + "}}";

    /// <summary>A stage 6 artifact with the keys the mapper reads and the numeric <c>overall</c> it must not.</summary>
    public static string Stage6(string overallResult = ScanOverallResults.Pass, double securityHealth = 0.9, string? runId = "dr-test-1")
    {
        var root = new JsonObject();
        if (runId is not null)
        {
            root["runId"] = runId;
        }

        root["securityHealth"] = securityHealth;
        root["overall"] = 86.4;
        root["overallResult"] = overallResult;
        return root.ToJsonString();
    }

    /// <summary>A module row as one line of text, so a test compares every field of many rows at once.</summary>
    public static string Render(ScanModuleCoverage module) =>
        string.Create(
            CultureInfo.InvariantCulture,
            $"{module.Id}|{module.Mode}|{module.Required}|{module.State}|{module.Fraction}|{module.Reason ?? "-"}|{module.FindingCounts.Critical}/{module.FindingCounts.High}/{module.FindingCounts.Medium}/{module.FindingCounts.Low}/{module.FindingCounts.Info}");
}

/// <summary>
/// <see cref="ScanCoverageMapper.FromArtifacts"/>: the stage 4 result v2 and the stage 6 artifact of a
/// drill become the <see cref="DrScanCoverage"/> read model. The expectations are written from the contract and shared scan fixtures,
/// not read back from the code.
/// </summary>
public sealed class ScanCoverageMapperTests
{
    private const string Canary = "CANARY-7c1e-do-not-copy";
    private const string Stage4Label = "stage 4";
    private const string Stage6Label = "stage 6";
    private const string IdRule = "a module id: lowercase letters, digits and hyphens, at most 64 characters, starting with a letter or digit";

    private static DrScanCoverage Mapped(string stage4, string? stage6 = null, string? operationId = null)
    {
        var coverage = ScanCoverageMapper.FromArtifacts(stage4, stage6 ?? ScanArtifacts.Stage6(), operationId);
        Assert.NotNull(coverage);
        return coverage;
    }

    private static string Json(DrScanCoverage coverage) => JsonSerializer.Serialize(coverage);

    private static void AssertRefused(string stage4, string stage6, string stage, string reason)
    {
        var refusal = Assert.Throws<ArgumentException>(() => ScanCoverageMapper.FromArtifacts(stage4, stage6));
        Assert.Equal($"The {stage} result can't be mapped: {reason}.", refusal.Message);
        Assert.DoesNotContain(Canary, refusal.Message, StringComparison.Ordinal);
    }

    // The stage 6 artifact the stage 4 refusals use names no run, so that a stage 4 result with another run id is judged on its own.
    private static void AssertRefused4(JsonObject stage4, string reason, string? stage6 = null) =>
        AssertRefused(stage4.ToJsonString(), stage6 ?? ScanArtifacts.Stage6(runId: null), Stage4Label, reason);

    private static JsonObject OneEngine(JsonObject? engine = null) => ScanArtifacts.Stage4Node([engine ?? ScanArtifacts.Engine("defender-ti")]);

    private static List<string> Rows(DrScanCoverage coverage) => coverage.Modules.Select(ScanArtifacts.Render).ToList();

    // ---------------------------------------------------------------------------------------------------------------------
    // The real v2 fixture
    // ---------------------------------------------------------------------------------------------------------------------

    [Fact]
    public void TheRealV2Fixture_MapsToItsModules_InIdOrder()
    {
        var coverage = Mapped(ScanArtifacts.FixtureStage4(), ScanArtifacts.FixtureStage6);

        Assert.Equal(ScanArtifacts.FixtureRunId, coverage.OperationId);
        Assert.Equal(ScanCellTypes.RecoveryTwinEphemeral, coverage.CellType);
        Assert.Equal(ScanOverallResults.Partial, coverage.Overall);
        Assert.Equal(0.7, coverage.SecurityHealth);
        Assert.Equal(
            ["example-malware|gate|True|complete|1|-|0/0/0/0/0", "example-posture|advisory|False|complete|1|-|0/0/0/1/0"],
            Rows(coverage));
        Assert.Empty(coverage.RecommendedNotRun);
    }

    [Fact]
    public void TheOperationId_IsTheOneGiven_AndOtherwiseTheRunId()
    {
        Assert.Equal("op-001", Mapped(ScanArtifacts.FixtureStage4(), ScanArtifacts.FixtureStage6, "op-001").OperationId);
        Assert.Equal(ScanArtifacts.FixtureRunId, Mapped(ScanArtifacts.FixtureStage4(), ScanArtifacts.FixtureStage6).OperationId);
    }

    [Fact]
    public void Overall_IsTheVerdictOfTheStage6Artifact_NotItsNumericScore()
    {
        var stage6 = new JsonObject { ["runId"] = "dr-test-1", ["securityHealth"] = 0.5, ["overall"] = 99.9, ["overallResult"] = ScanOverallResults.Fail }.ToJsonString();

        var coverage = Mapped(ScanArtifacts.Stage4Node([]).ToJsonString(), stage6);

        Assert.Equal(ScanOverallResults.Fail, coverage.Overall);
        Assert.Equal(0.5, coverage.SecurityHealth);
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // v1 and other results that are not v2: no coverage, and nothing invented
    // ---------------------------------------------------------------------------------------------------------------------

    [Theory]
    [InlineData("""{"runId":"dr-test-1","engines":[]}""")]
    [InlineData("""{"schemaVersion":"1.0","runId":"dr-test-1"}""")]
    [InlineData("""{"schemaVersion":"2.1","runId":"dr-test-1"}""")]
    [InlineData("""{"schemaVersion":"2.0 ","runId":"dr-test-1"}""")]
    [InlineData("""{"schemaVersion":2.0,"runId":"dr-test-1"}""")]
    [InlineData("""{"schemaVersion":null}""")]
    [InlineData("""{"schemaVersion":["2.0"]}""")]
    [InlineData("""{}""")]
    [InlineData("""[{"schemaVersion":"2.0"}]""")]
    [InlineData("\"2.0\"")]
    [InlineData("5")]
    public void AResultThatIsNotV2_MapsToNull_AndTheStage6ArtifactIsNotRead(string stage4)
    {
        Assert.Null(ScanCoverageMapper.FromArtifacts(stage4, ScanArtifacts.Stage6()));
        Assert.Null(ScanCoverageMapper.FromArtifacts(stage4, "this is not json"));
        Assert.Null(ScanCoverageMapper.FromArtifacts(stage4, "  "));
        Assert.Null(ScanCoverageMapper.FromArtifacts(stage4, null!));
    }

    [Fact]
    public void AResultThatIsV2_IsMapped_WhateverElseItCarries()
    {
        Assert.NotNull(ScanCoverageMapper.FromArtifacts(ScanArtifacts.Stage4Node([]).ToJsonString(), ScanArtifacts.Stage6()));
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // The two artifacts themselves
    // ---------------------------------------------------------------------------------------------------------------------

    [Fact]
    public void ANullStage4Artifact_IsAnArgumentNullError_NamingTheParameter()
    {
        var refusal = Assert.Throws<ArgumentNullException>(() => ScanCoverageMapper.FromArtifacts(null!, ScanArtifacts.Stage6()));

        Assert.Equal("stage4ResultJson", refusal.ParamName);
    }

    [Fact]
    public void ANullStage6Artifact_IsAnArgumentNullError_NamingTheParameter_WhenTheResultIsV2()
    {
        var refusal = Assert.Throws<ArgumentNullException>(() => ScanCoverageMapper.FromArtifacts(ScanArtifacts.Stage4Node([]).ToJsonString(), null!));

        Assert.Equal("stage6ResultJson", refusal.ParamName);
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("\r\n")]
    public void ABlankArtifact_IsRefused_AsNotValidJson(string blank)
    {
        var stage4 = Assert.Throws<ArgumentException>(() => ScanCoverageMapper.FromArtifacts(blank, ScanArtifacts.Stage6()));
        var stage6 = Assert.Throws<ArgumentException>(() => ScanCoverageMapper.FromArtifacts(ScanArtifacts.Stage4Node([]).ToJsonString(), blank));

        Assert.Equal("The stage 4 result is not valid JSON.", stage4.Message);
        Assert.Equal("The stage 6 result is not valid JSON.", stage6.Message);
    }

    [Theory]
    [InlineData("{ not json")]
    [InlineData("[1,2")]
    [InlineData("""{"schemaVersion":"2.0",}""")]
    [InlineData("""{"schemaVersion":"2.0"} trailing""")]
    [InlineData("""{/* comment */"schemaVersion":"2.0"}""")]
    [InlineData("{\"schemaVersion\":\"2.0\"}\ud800")]
    public void Stage4Text_ThatIsNotJson_IsRefused_WithAFixedMessage(string stage4)
    {
        var refusal = Assert.Throws<ArgumentException>(() => ScanCoverageMapper.FromArtifacts(stage4, ScanArtifacts.Stage6()));

        Assert.Equal("The stage 4 result is not valid JSON.", refusal.Message);
    }

    [Theory]
    [InlineData("{ not json")]
    [InlineData("""{"overallResult":"pass",}""")]
    [InlineData("pass")]
    [InlineData("{\"overallResult\":\"pass\"}\ud800")]
    public void Stage6Text_ThatIsNotJson_IsRefused_WithAFixedMessage(string stage6)
    {
        var refusal = Assert.Throws<ArgumentException>(() => ScanCoverageMapper.FromArtifacts(ScanArtifacts.Stage4Node([]).ToJsonString(), stage6));

        Assert.Equal("The stage 6 result is not valid JSON.", refusal.Message);
    }

    [Theory]
    [InlineData("[]")]
    [InlineData("5")]
    [InlineData("\"pass\"")]
    [InlineData("null")]
    public void AStage6Artifact_ThatIsNotAnObject_IsRefused(string stage6)
    {
        AssertRefused(ScanArtifacts.Stage4Node([]).ToJsonString(), stage6, Stage6Label, "it must be a JSON object");
    }

    [Fact]
    public void TheTwoArtifacts_MustDescribeTheSameRun_WhenBothNameOne()
    {
        var stage4 = ScanArtifacts.Stage4Node([], runId: "dr-test-1").ToJsonString();

        AssertRefused(stage4, ScanArtifacts.Stage6(runId: "dr-test-2"), Stage6Label, "it is not the result of the run in the stage 4 result");
        Assert.NotNull(ScanCoverageMapper.FromArtifacts(stage4, ScanArtifacts.Stage6(runId: "dr-test-1")));
        Assert.NotNull(ScanCoverageMapper.FromArtifacts(stage4, ScanArtifacts.Stage6(runId: null)));
        Assert.NotNull(ScanCoverageMapper.FromArtifacts(ScanArtifacts.Stage4Node([], runId: null).ToJsonString(), ScanArtifacts.Stage6(runId: "dr-test-2"), "op-001"));
    }

    [Fact]
    public void ARunId_ThatIsNotAString_IsNotComparedAtAll()
    {
        var stage6 = new JsonObject { ["runId"] = 7, ["securityHealth"] = 0.9, ["overallResult"] = ScanOverallResults.Pass }.ToJsonString();

        Assert.NotNull(ScanCoverageMapper.FromArtifacts(ScanArtifacts.Stage4Node([]).ToJsonString(), stage6));
    }

    [Fact]
    public void TheRunIdsAreComparedExactly_NotIgnoringCase()
    {
        AssertRefused(ScanArtifacts.Stage4Node([], runId: "dr-test-1").ToJsonString(), ScanArtifacts.Stage6(runId: "DR-TEST-1"), Stage6Label, "it is not the result of the run in the stage 4 result");
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // The operation id
    // ---------------------------------------------------------------------------------------------------------------------

    [Theory]
    [InlineData("op-001")]
    [InlineData("op-r05")]
    [InlineData("a")]
    [InlineData("0")]
    [InlineData("Dr.2026_10:26-x")]
    public void AnOperationId_OfTheAllowedShape_IsKept(string operationId)
    {
        Assert.Equal(operationId, Mapped(ScanArtifacts.Stage4Node([]).ToJsonString(), operationId: operationId).OperationId);
    }

    [Theory]
    [InlineData("")]
    [InlineData(" ")]
    [InlineData("op 001")]
    [InlineData("-op")]
    [InlineData(".op")]
    [InlineData("op/001")]
    [InlineData("op-001\n")]
    [InlineData("op-é")]
    [InlineData("CANARY-7c1e-do-not-copy\u0007")]
    public void AnOperationId_OfAnotherShape_IsRefused_WithoutBeingEchoed(string operationId)
    {
        var refusal = Assert.Throws<ArgumentException>(() => ScanCoverageMapper.FromArtifacts(ScanArtifacts.Stage4Node([]).ToJsonString(), ScanArtifacts.Stage6(), operationId));

        Assert.Equal("operationId", refusal.ParamName);
        Assert.Equal("The operation id must be 1 to 128 letters, digits or . _ : -, starting with a letter or digit. (Parameter 'operationId')", refusal.Message);
        Assert.DoesNotContain(Canary, refusal.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void AnOperationId_OfOneHundredTwentyEightCharacters_IsKept_AndOfOneHundredTwentyNineIsRefused()
    {
        var longest = "a" + new string('b', 127);

        Assert.Equal(longest, Mapped(ScanArtifacts.Stage4Node([]).ToJsonString(), operationId: longest).OperationId);
        Assert.Equal("operationId", Assert.Throws<ArgumentException>(() => ScanCoverageMapper.FromArtifacts(ScanArtifacts.Stage4Node([]).ToJsonString(), ScanArtifacts.Stage6(), longest + "b")).ParamName);
    }

    [Theory]
    [InlineData("")]
    [InlineData("a b")]
    [InlineData("-run")]
    [InlineData("run/1")]
    [InlineData("CANARY-7c1e-do-not-copy\u0007")]
    [InlineData("run-1\n")]
    public void WithoutAnOperationId_ARunIdOfAnotherShape_IsRefused(string runId)
    {
        AssertRefused4(ScanArtifacts.Stage4Node([], runId: runId), "it has no usable runId, and no operation id was given");
    }

    [Fact]
    public void WithoutAnOperationId_AResultWithoutARunId_IsRefused_ButGivenOneItIsMapped()
    {
        var stage4 = ScanArtifacts.Stage4Node([], runId: null);

        AssertRefused4(stage4, "it has no usable runId, and no operation id was given");
        Assert.Equal("op-009", Mapped(stage4.ToJsonString(), operationId: "op-009").OperationId);
    }

    [Fact]
    public void WithoutAnOperationId_ARunIdThatIsNotAString_IsRefused()
    {
        var stage4 = ScanArtifacts.Stage4Node([]);
        stage4["runId"] = 12;

        AssertRefused4(stage4, "it has no usable runId, and no operation id was given");
    }

    [Fact]
    public void ARunId_OfOneHundredTwentyEightCharacters_Stands_AndOfOneHundredTwentyNineIsRefused()
    {
        var longest = "a" + new string('b', 127);

        Assert.Equal(longest, Mapped(ScanArtifacts.Stage4Node([], runId: longest).ToJsonString(), ScanArtifacts.Stage6(runId: longest)).OperationId);
        AssertRefused4(ScanArtifacts.Stage4Node([], runId: longest + "b"), "it has no usable runId, and no operation id was given", ScanArtifacts.Stage6(runId: null));
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // The CELL type, the verdict and the security health
    // ---------------------------------------------------------------------------------------------------------------------

    [Theory]
    [InlineData(ScanCellTypes.ValidationTwin)]
    [InlineData(ScanCellTypes.RecoveryTwinEphemeral)]
    [InlineData(ScanCellTypes.RecoveryTwinPersistent)]
    [InlineData(ScanCellTypes.Forensic)]
    [InlineData(ScanCellTypes.Analytics)]
    public void TheCellType_IsTheProfilesCellType(string cellType)
    {
        Assert.Equal(cellType, Mapped(ScanArtifacts.Stage4Node([], cellType: cellType).ToJsonString()).CellType);
    }

    [Theory]
    [InlineData("Validation-Twin")]
    [InlineData("validation_twin")]
    [InlineData("ValidationTwin")]
    [InlineData("unknown")]
    [InlineData("")]
    [InlineData(" validation-twin")]
    [InlineData("CANARY-7c1e-do-not-copy")]
    public void ACellType_OutsideTheFive_IsRefused_WithoutBeingEchoed(string cellType)
    {
        AssertRefused4(ScanArtifacts.Stage4Node([], cellType: cellType), "profile.cellType must be one of: " + ScanCellTypes.Names);
    }

    [Fact]
    public void AMissingOrMisshapenProfile_IsRefused()
    {
        var reason = "profile.cellType must be one of: " + ScanCellTypes.Names;

        var withoutProfile = ScanArtifacts.Stage4Node([]);
        withoutProfile.Remove("profile");
        AssertRefused4(withoutProfile, reason);

        var notAnObject = ScanArtifacts.Stage4Node([]);
        notAnObject["profile"] = "validation-twin";
        AssertRefused4(notAnObject, reason);

        var withoutCellType = ScanArtifacts.Stage4Node([]);
        withoutCellType["profile"]!.AsObject().Remove("cellType");
        AssertRefused4(withoutCellType, reason);

        var numeric = ScanArtifacts.Stage4Node([]);
        numeric["profile"]!["cellType"] = 5;
        AssertRefused4(numeric, reason);
    }

    [Theory]
    [InlineData(ScanOverallResults.Pass)]
    [InlineData(ScanOverallResults.Partial)]
    [InlineData(ScanOverallResults.Fail)]
    [InlineData(ScanOverallResults.Error)]
    public void TheOverallResult_IsTheVerdictOfTheStage6Artifact(string verdict)
    {
        Assert.Equal(verdict, Mapped(ScanArtifacts.Stage4Node([]).ToJsonString(), ScanArtifacts.Stage6(verdict)).Overall);
    }

    [Theory]
    [InlineData("PASS")]
    [InlineData("passed")]
    [InlineData("ok")]
    [InlineData("")]
    [InlineData(" pass")]
    [InlineData("CANARY-7c1e-do-not-copy")]
    public void AnOverallResult_OutsideTheFour_IsRefused_WithoutBeingEchoed(string verdict)
    {
        AssertRefused(ScanArtifacts.Stage4Node([]).ToJsonString(), ScanArtifacts.Stage6(verdict), Stage6Label, "overallResult must be one of: " + ScanOverallResults.Names);
    }

    [Fact]
    public void AStage6Artifact_WithOnlyTheNumericOverall_HasNoVerdict()
    {
        var stage6 = new JsonObject { ["runId"] = "dr-test-1", ["securityHealth"] = 0.9, ["overall"] = 86.4 }.ToJsonString();
        var numericVerdict = new JsonObject { ["runId"] = "dr-test-1", ["securityHealth"] = 0.9, ["overallResult"] = 1 }.ToJsonString();

        AssertRefused(ScanArtifacts.Stage4Node([]).ToJsonString(), stage6, Stage6Label, "overallResult must be one of: " + ScanOverallResults.Names);
        AssertRefused(ScanArtifacts.Stage4Node([]).ToJsonString(), numericVerdict, Stage6Label, "overallResult must be one of: " + ScanOverallResults.Names);
    }

    [Theory]
    [InlineData(0.0)]
    [InlineData(1.0)]
    [InlineData(0.5)]
    [InlineData(0.8333333333333334)]
    [InlineData(0.0000001)]
    public void TheSecurityHealth_IsTheNumberOfTheStage6Artifact_FromZeroToOne(double health)
    {
        Assert.Equal(health, Mapped(ScanArtifacts.Stage4Node([]).ToJsonString(), ScanArtifacts.Stage6(securityHealth: health)).SecurityHealth);
    }

    [Theory]
    [InlineData(-0.0001)]
    [InlineData(1.0001)]
    [InlineData(2.0)]
    [InlineData(-1.0)]
    [InlineData(94.0)]
    public void ASecurityHealth_OutsideZeroToOne_IsRefused(double health)
    {
        AssertRefused(ScanArtifacts.Stage4Node([]).ToJsonString(), ScanArtifacts.Stage6(securityHealth: health), Stage6Label, "securityHealth must be a number from 0 to 1");
    }

    [Fact]
    public void ASecurityHealth_ThatIsNoNumber_IsRefused()
    {
        var stage4 = ScanArtifacts.Stage4Node([]).ToJsonString();
        var asText = new JsonObject { ["runId"] = "dr-test-1", ["securityHealth"] = "0.9", ["overallResult"] = ScanOverallResults.Pass }.ToJsonString();
        var missing = new JsonObject { ["runId"] = "dr-test-1", ["overallResult"] = ScanOverallResults.Pass }.ToJsonString();
        var isNull = new JsonObject { ["runId"] = "dr-test-1", ["securityHealth"] = null, ["overallResult"] = ScanOverallResults.Pass }.ToJsonString();
        var tooBig = """{"runId":"dr-test-1","securityHealth":1e999,"overallResult":"pass"}""";

        foreach (var stage6 in new[] { asText, missing, isNull, tooBig })
        {
            AssertRefused(stage4, stage6, Stage6Label, "securityHealth must be a number from 0 to 1");
        }
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // The modules
    // ---------------------------------------------------------------------------------------------------------------------

    [Fact]
    public void EachCoverageState_IsMapped_WithItsFractionAndItsReasonOnlyWhenNotComplete()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node(
        [
            ScanArtifacts.Engine("m-complete", state: ScanCoverageStates.Complete, fraction: 1),
            ScanArtifacts.Engine("m-partial", state: ScanCoverageStates.Partial, fraction: 0.25, reason: "timeout"),
            ScanArtifacts.Engine("m-skipped", state: ScanCoverageStates.Skipped, fraction: 0, reason: "disabled"),
            ScanArtifacts.Engine("m-unavailable", state: ScanCoverageStates.Unavailable, fraction: 0, reason: "awaiting-scan"),
            ScanArtifacts.Engine("m-notapplicable", state: ScanCoverageStates.NotApplicable, fraction: 0, reason: "no-resources"),
        ]).ToJsonString());

        Assert.Equal(
            [
                "m-complete|advisory|False|complete|1|-|0/0/0/0/0",
                "m-notapplicable|advisory|False|not-applicable|0|no-resources|0/0/0/0/0",
                "m-partial|advisory|False|partial|0.25|timeout|0/0/0/0/0",
                "m-skipped|advisory|False|skipped|0|disabled|0/0/0/0/0",
                "m-unavailable|advisory|False|unavailable|0|awaiting-scan|0/0/0/0/0",
            ],
            Rows(coverage));
    }

    [Fact]
    public void AReason_OfACompleteModule_IsNotKept()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node([ScanArtifacts.Engine("defender-ti", state: ScanCoverageStates.Complete, reason: "leftover")]).ToJsonString());

        Assert.Null(Assert.Single(coverage.Modules).Reason);
    }

    [Theory]
    [InlineData(ScanCoverageStates.Partial)]
    [InlineData(ScanCoverageStates.Skipped)]
    [InlineData(ScanCoverageStates.Unavailable)]
    [InlineData(ScanCoverageStates.NotApplicable)]
    public void AReasonThatIsMissing_OrIsNotAToken_BecomesNotRecorded_ForEveryIncompleteState(string state)
    {
        var tooLong = new string('a', 65);
        var maximum = new string('a', 64);
        var engines = new List<JsonObject>
        {
            ScanArtifacts.Engine("m-0-missing", state: state),
            ScanArtifacts.Engine("m-1-empty", state: state, reason: string.Empty),
            ScanArtifacts.Engine("m-2-upper", state: state, reason: "Awaiting-Scan"),
            ScanArtifacts.Engine("m-3-space", state: state, reason: "awaiting scan"),
            ScanArtifacts.Engine("m-4-long", state: state, reason: tooLong),
            ScanArtifacts.Engine("m-5-leading-hyphen", state: state, reason: "-awaiting"),
            ScanArtifacts.Engine("m-6-canary", state: state, reason: "CANARY-7c1e-do-not-copy"),
            ScanArtifacts.Engine("m-7-newline", state: state, reason: "awaiting-scan\n"),
            ScanArtifacts.Engine("m-8-maximum", state: state, reason: maximum),
            ScanArtifacts.Engine("m-9-digits", state: state, reason: "0-9"),
        };
        var number = ScanArtifacts.Engine("m-a-number", state: state);
        number["coverage"]!["reason"] = 12;
        engines.Add(number);

        var coverage = Mapped(ScanArtifacts.Stage4Node(engines).ToJsonString());

        // The rows come back in id order: m-0 ... m-9, then m-a.
        const string notRecorded = "not-recorded";
        Assert.Equal(
            [notRecorded, notRecorded, notRecorded, notRecorded, notRecorded, notRecorded, notRecorded, notRecorded, maximum, "0-9", notRecorded],
            coverage.Modules.Select(module => module.Reason).ToList());
        Assert.DoesNotContain(Canary, Json(coverage), StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void TheNotRecordedReason_IsTheFixedToken()
    {
        Assert.Equal("not-recorded", ScanCoverageMapper.NotRecordedReason);
    }

    [Fact]
    public void FindingCounts_AreCountedBySeverity_AndEveryBucketIsItsOwn()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node(
        [
            ScanArtifacts.Engine("m-counted", severities: ScanArtifacts.Severities(critical: 1, high: 2, medium: 3, low: 4, info: 5)),
            ScanArtifacts.Engine("m-critical", severities: ScanArtifacts.Severities(critical: 7)),
            ScanArtifacts.Engine("m-high", severities: ScanArtifacts.Severities(high: 7)),
            ScanArtifacts.Engine("m-medium", severities: ScanArtifacts.Severities(medium: 7)),
            ScanArtifacts.Engine("m-low", severities: ScanArtifacts.Severities(low: 7)),
            ScanArtifacts.Engine("m-info", severities: ScanArtifacts.Severities(info: 7)),
            ScanArtifacts.Engine("m-none"),
        ]).ToJsonString());

        Assert.Equal(
            [
                "m-counted|advisory|False|complete|1|-|1/2/3/4/5",
                "m-critical|advisory|False|complete|1|-|7/0/0/0/0",
                "m-high|advisory|False|complete|1|-|0/7/0/0/0",
                "m-info|advisory|False|complete|1|-|0/0/0/0/7",
                "m-low|advisory|False|complete|1|-|0/0/0/7/0",
                "m-medium|advisory|False|complete|1|-|0/0/7/0/0",
                "m-none|advisory|False|complete|1|-|0/0/0/0/0",
            ],
            Rows(coverage));
    }

    [Fact]
    public void ModeAndRequired_AreTheOnesTheResultRecorded()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node(
        [
            ScanArtifacts.Engine("m-a", mode: ScanModes.Gate, required: true),
            ScanArtifacts.Engine("m-b", mode: ScanModes.Gate, required: false),
            ScanArtifacts.Engine("m-c", mode: ScanModes.Advisory, required: true),
            ScanArtifacts.Engine("m-d", mode: ScanModes.Advisory, required: false),
        ]).ToJsonString());

        Assert.Equal(
            [
                "m-a|gate|True|complete|1|-|0/0/0/0/0",
                "m-b|gate|False|complete|1|-|0/0/0/0/0",
                "m-c|advisory|True|complete|1|-|0/0/0/0/0",
                "m-d|advisory|False|complete|1|-|0/0/0/0/0",
            ],
            Rows(coverage));
    }

    [Theory]
    [InlineData(0.0)]
    [InlineData(1.0)]
    [InlineData(0.5)]
    [InlineData(0.8333333333333334)]
    public void TheFraction_IsKeptAsRecorded_FromZeroToOne(double fraction)
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node([ScanArtifacts.Engine("defender-ti", state: ScanCoverageStates.Partial, fraction: fraction, reason: "timeout")]).ToJsonString());

        Assert.Equal(fraction, Assert.Single(coverage.Modules).Fraction);
    }

    [Fact]
    public void ModuleIds_OutsideTheCatalog_AreKeptAsTheyAre()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node(
        [
            ScanArtifacts.Engine("partner-scan", mode: ScanModes.Gate),
            ScanArtifacts.Engine("defender-ti"),
            ScanArtifacts.Engine("0-first"),
        ]).ToJsonString());

        Assert.Equal(["0-first", "defender-ti", "partner-scan"], coverage.Modules.Select(module => module.Id));
    }

    [Fact]
    public void Modules_AreOrderedByIdOrdinally_WhateverTheOrderOfTheResult()
    {
        // Under a culture comparison the hyphen is ignored, which would put "ab" before "a-z".
        var ids = new[] { "b", "ab", "a-z", "a", "9", "a0" };
        var forward = Mapped(ScanArtifacts.Stage4Node(ids.Select(id => ScanArtifacts.Engine(id))).ToJsonString());
        var backward = Mapped(ScanArtifacts.Stage4Node(Enumerable.Reverse(ids).Select(id => ScanArtifacts.Engine(id))).ToJsonString());

        Assert.Equal(["9", "a", "a-z", "a0", "ab", "b"], forward.Modules.Select(module => module.Id));
        Assert.Equal(Json(forward), Json(backward));
    }

    [Fact]
    public void Modules_AreOrderedOrdinally_WhateverTheCurrentCulture()
    {
        // In Lithuanian "y" sorts between "i" and "j"; an ordinal order does not care which culture is current.
        var before = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = new CultureInfo("lt-LT");
            var engines = new List<JsonObject> { ScanArtifacts.Engine("y"), ScanArtifacts.Engine("j"), ScanArtifacts.Engine("i") };
            var coverage = Mapped(ScanArtifacts.Stage4Node(engines).ToJsonString());

            Assert.Equal(["i", "j", "y"], coverage.Modules.Select(module => module.Id));
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Fact]
    public void RecommendedNotRun_IsOrderedOrdinally_WhateverTheCurrentCulture()
    {
        var before = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = new CultureInfo("lt-LT");
            var coverage = Mapped(ScanArtifacts.Stage4Node([], recommended: ["y", "j", "i"]).ToJsonString());

            Assert.Equal(["i", "j", "y"], coverage.RecommendedNotRun);
        }
        finally
        {
            CultureInfo.CurrentCulture = before;
        }
    }

    [Fact]
    public void AModuleId_OfSixtyFourCharacters_IsKept_AndOfSixtyFiveIsRefused()
    {
        var longest = "a" + new string('-', 63);

        Assert.Equal(longest, Assert.Single(Mapped(ScanArtifacts.Stage4Node([ScanArtifacts.Engine(longest)]).ToJsonString()).Modules).Id);
        AssertRefused4(OneEngine(ScanArtifacts.Engine(longest + "a")), $"engines[0].engine.id must be {IdRule}");
    }

    [Fact]
    public void ThirtyTwoModules_AreMapped_AndThirtyThreeAreRefused()
    {
        var thirtyTwo = Enumerable.Range(0, 32).Select(number => ScanArtifacts.Engine($"m-{number:00}")).ToList();
        var thirtyThree = Enumerable.Range(0, 33).Select(number => ScanArtifacts.Engine($"m-{number:00}")).ToList();

        Assert.Equal(32, Mapped(ScanArtifacts.Stage4Node(thirtyTwo).ToJsonString()).Modules.Count);
        AssertRefused4(ScanArtifacts.Stage4Node(thirtyThree), "it holds more than 32 modules");
    }

    [Fact]
    public void AResultWithNoModules_HasNoRows_AndEverythingRecommendedWasNotRun()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node([], recommended: ["defender-ti", "defender-posture"]).ToJsonString());

        Assert.Empty(coverage.Modules);
        Assert.Equal(["defender-posture", "defender-ti"], coverage.RecommendedNotRun);
    }

    [Fact]
    public void ADuplicateModuleId_IsRefused_NamingTheTwoPositions()
    {
        var stage4 = ScanArtifacts.Stage4Node([ScanArtifacts.Engine("a"), ScanArtifacts.Engine("b"), ScanArtifacts.Engine("a")]);

        AssertRefused4(stage4, "engines[2] repeats the module id of engines[0]");
    }

    [Fact]
    public void TheEnginesMember_MustBeAnArray()
    {
        var missing = ScanArtifacts.Stage4Node([]);
        missing.Remove("engines");
        var notAnArray = ScanArtifacts.Stage4Node([]);
        notAnArray["engines"] = new JsonObject();
        var isNull = ScanArtifacts.Stage4Node([]);
        isNull["engines"] = null;

        AssertRefused4(missing, "engines must be an array");
        AssertRefused4(notAnArray, "engines must be an array");
        AssertRefused4(isNull, "engines must be an array");
    }

    public static TheoryData<string, string> BrokenRows()
    {
        var data = new TheoryData<string, string>();

        void Add(Action<JsonObject> breakIt, string reason)
        {
            var engine = ScanArtifacts.Engine("defender-ti");
            breakIt(engine);
            data.Add(engine.ToJsonString(), reason);
        }

        var id = $"engines[0].engine.id must be {IdRule}";
        var mode = $"engines[0].mode must be one of: {ScanModes.Names}";
        var state = $"engines[0].coverage.state must be one of: {ScanCoverageStates.Names}";
        var fraction = "engines[0].coverage.fraction must be a number from 0 to 1";
        var severity = $"engines[0].findings[0].severity must be one of: {ScanFindingSeverities.Names}";

        data.Add("5", "engines[0] must be an object");
        data.Add("null", "engines[0] must be an object");
        data.Add("[]", "engines[0] must be an object");
        data.Add("\"defender-ti\"", "engines[0] must be an object");

        Add(engine => engine["engine"]!["id"] = "Defender-TI", id);
        Add(engine => engine["engine"]!["id"] = "defender ti", id);
        Add(engine => engine["engine"]!["id"] = "defender_ti", id);
        Add(engine => engine["engine"]!["id"] = "-defender", id);
        Add(engine => engine["engine"]!["id"] = string.Empty, id);
        Add(engine => engine["engine"]!["id"] = "defender-ti\n", id);
        Add(engine => engine["engine"]!["id"] = "défender", id);
        Add(engine => engine["engine"]!["id"] = 5, id);
        Add(engine => engine["engine"]!["id"] = null, id);
        Add(engine => engine["engine"]!.AsObject().Remove("id"), id);
        Add(engine => engine["engine"] = "defender-ti", id);
        Add(engine => engine.Remove("engine"), id);

        Add(engine => engine["mode"] = "Gate", mode);
        Add(engine => engine["mode"] = "blocking", mode);
        Add(engine => engine["mode"] = string.Empty, mode);
        Add(engine => engine["mode"] = 1, mode);
        Add(engine => engine["mode"] = null, mode);
        Add(engine => engine.Remove("mode"), mode);

        Add(engine => engine["required"] = "true", "engines[0].required must be true or false");
        Add(engine => engine["required"] = 1, "engines[0].required must be true or false");
        Add(engine => engine["required"] = null, "engines[0].required must be true or false");
        Add(engine => engine.Remove("required"), "engines[0].required must be true or false");

        Add(engine => engine["coverage"]!["state"] = "Complete", state);
        Add(engine => engine["coverage"]!["state"] = "done", state);
        Add(engine => engine["coverage"]!["state"] = string.Empty, state);
        Add(engine => engine["coverage"]!["state"] = 1, state);
        Add(engine => engine["coverage"]!.AsObject().Remove("state"), state);
        Add(engine => engine["coverage"] = "complete", state);
        Add(engine => engine.Remove("coverage"), state);

        Add(engine => engine["coverage"]!["fraction"] = 1.0001, fraction);
        Add(engine => engine["coverage"]!["fraction"] = -0.0001, fraction);
        Add(engine => engine["coverage"]!["fraction"] = 100, fraction);
        Add(engine => engine["coverage"]!["fraction"] = "1", fraction);
        Add(engine => engine["coverage"]!["fraction"] = null, fraction);
        Add(engine => engine["coverage"]!.AsObject().Remove("fraction"), fraction);

        Add(engine => engine["findings"] = new JsonObject(), "engines[0].findings must be an array");
        Add(engine => engine["findings"] = "none", "engines[0].findings must be an array");
        Add(engine => engine["findings"] = null, "engines[0].findings must be an array");
        Add(engine => engine.Remove("findings"), "engines[0].findings must be an array");

        Add(engine => engine["findings"] = new JsonArray(5), severity);
        Add(engine => engine["findings"] = new JsonArray(new JsonObject()), severity);
        Add(engine => engine["findings"] = new JsonArray(new JsonObject { ["severity"] = "urgent" }), severity);
        Add(engine => engine["findings"] = new JsonArray(new JsonObject { ["severity"] = "High" }), severity);
        Add(engine => engine["findings"] = new JsonArray(new JsonObject { ["severity"] = 3 }), severity);
        Add(engine => engine["findings"] = new JsonArray(new JsonObject { ["severity"] = "CANARY-7c1e-do-not-copy" }), severity);
        Add(engine => engine["findings"] = new JsonArray(new JsonObject { ["severity"] = "low" }, new JsonObject()), severity.Replace("findings[0]", "findings[1]", StringComparison.Ordinal));

        return data;
    }

    [Theory]
    [MemberData(nameof(BrokenRows))]
    public void ABrokenModuleRow_IsRefused_NamingTheFieldAndNeverTheValue(string engineJson, string reason)
    {
        AssertRefused(ScanArtifacts.Stage4Text(engineJson), ScanArtifacts.Stage6(), Stage4Label, reason);
    }

    [Fact]
    public void ABrokenRow_IsNamedByItsPositionInTheResult_NotByItsId()
    {
        var stage4 = ScanArtifacts.Stage4Node([ScanArtifacts.Engine("a"), ScanArtifacts.Engine("b"), ScanArtifacts.Engine("c")]);
        stage4["engines"]![2]!["mode"] = "blocking";

        AssertRefused4(stage4, $"engines[2].mode must be one of: {ScanModes.Names}");
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // recommendedNotRun: the recommended modules minus the ones that have a row
    // ---------------------------------------------------------------------------------------------------------------------

    [Fact]
    public void RecommendedNotRun_IsTheRecommendedSet_MinusTheModulesThatHaveARow_InOrdinalOrder()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node(
            [ScanArtifacts.Engine("b"), ScanArtifacts.Engine("d"), ScanArtifacts.Engine("extra")],
            recommended: ["z", "d", "b", "a-z", "ab", "c"]).ToJsonString());

        Assert.Equal(["a-z", "ab", "c", "z"], coverage.RecommendedNotRun);
    }

    [Fact]
    public void ARecommendedModule_ThatHasARow_IsNotListed_WhateverTheStateOfTheRow()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node(
            [
                ScanArtifacts.Engine("m-complete"),
                ScanArtifacts.Engine("m-partial", state: ScanCoverageStates.Partial, fraction: 0.5, reason: "timeout"),
                ScanArtifacts.Engine("m-skipped", state: ScanCoverageStates.Skipped, fraction: 0, reason: "disabled"),
                ScanArtifacts.Engine("m-unavailable", state: ScanCoverageStates.Unavailable, fraction: 0, reason: "engine-error"),
                ScanArtifacts.Engine("m-notapplicable", state: ScanCoverageStates.NotApplicable, fraction: 0, reason: "no-resources"),
            ],
            recommended: ["m-complete", "m-partial", "m-skipped", "m-unavailable", "m-notapplicable", "m-without-a-row"]).ToJsonString());

        Assert.Equal(["m-without-a-row"], coverage.RecommendedNotRun);
    }

    [Fact]
    public void RecommendedNotRun_ListsAnIdOnce_WhateverHowOftenTheResultRecommendsIt()
    {
        var coverage = Mapped(ScanArtifacts.Stage4Node([], recommended: ["b", "a", "b", "a", "b"]).ToJsonString());

        Assert.Equal(["a", "b"], coverage.RecommendedNotRun);
    }

    [Fact]
    public void RecommendedNotRun_IsEmpty_WhenNothingIsRecommended_OrEveryRecommendedModuleHasARow()
    {
        Assert.Empty(Mapped(ScanArtifacts.Stage4Node([ScanArtifacts.Engine("a")]).ToJsonString()).RecommendedNotRun);
        Assert.Empty(Mapped(ScanArtifacts.Stage4Node([ScanArtifacts.Engine("a")], recommended: ["a"]).ToJsonString()).RecommendedNotRun);
    }

    [Fact]
    public void TheRecommendedMember_MustBeAnArrayOfModuleIds()
    {
        var missingCoverage = ScanArtifacts.Stage4Node([]);
        missingCoverage.Remove("coverage");
        var missingRecommended = ScanArtifacts.Stage4Node([]);
        missingRecommended["coverage"]!.AsObject().Remove("recommended");
        var notAnArray = ScanArtifacts.Stage4Node([]);
        notAnArray["coverage"]!["recommended"] = "defender-ti";
        var coverageNotAnObject = ScanArtifacts.Stage4Node([]);
        coverageNotAnObject["coverage"] = "none";

        AssertRefused4(missingCoverage, "coverage.recommended must be an array");
        AssertRefused4(missingRecommended, "coverage.recommended must be an array");
        AssertRefused4(notAnArray, "coverage.recommended must be an array");
        AssertRefused4(coverageNotAnObject, "coverage.recommended must be an array");
    }

    [Theory]
    [InlineData("\"Defender-TI\"")]
    [InlineData("\"defender ti\"")]
    [InlineData("\"\"")]
    [InlineData("5")]
    [InlineData("null")]
    [InlineData("{}")]
    [InlineData("\"CANARY-7c1e-do-not-copy\"")]
    [InlineData("\"defender-ti\\n\"")]
    public void ARecommendedId_ThatIsNotAModuleId_IsRefused_NamingItsPosition(string element)
    {
        AssertRefused(
            ScanArtifacts.Stage4Text(string.Empty, "[\"defender-ti\"," + element + "]"),
            ScanArtifacts.Stage6(),
            Stage4Label,
            $"coverage.recommended[1] must be {IdRule}");
    }

    [Fact]
    public void ThirtyTwoRecommendedIds_AreMapped_AndThirtyThreeAreRefused()
    {
        var thirtyTwo = Enumerable.Range(0, 32).Select(number => $"m-{number:00}").ToList();
        var thirtyThree = Enumerable.Range(0, 33).Select(number => $"m-{number:00}").ToList();

        Assert.Equal(32, Mapped(ScanArtifacts.Stage4Node([], recommended: thirtyTwo).ToJsonString()).RecommendedNotRun.Count);
        AssertRefused4(ScanArtifacts.Stage4Node([], recommended: thirtyThree), "coverage.recommended holds more than 32 ids");
    }

    [Fact]
    public void TheRecommendedCap_CountsEveryElement_NotOnlyTheDistinctOnes()
    {
        var repeated = Enumerable.Repeat("a", 33).ToList();

        AssertRefused4(ScanArtifacts.Stage4Node([], recommended: repeated), "coverage.recommended holds more than 32 ids");
    }

    // ---------------------------------------------------------------------------------------------------------------------
    // What is read, and what is never copied
    // ---------------------------------------------------------------------------------------------------------------------

    [Fact]
    public void UnknownFields_AreIgnored_AtEveryLevel()
    {
        var clean = ScanArtifacts.Stage4Node(
            [ScanArtifacts.Engine("defender-ti", severities: ScanArtifacts.Severities(high: 1)), ScanArtifacts.Engine("defender-posture", state: ScanCoverageStates.Partial, fraction: 0.5, reason: "timeout")],
            recommended: ["defender-ti", "defender-posture", "defender-sql"]);
        var noisy = JsonNode.Parse(clean.ToJsonString())!.AsObject();
        noisy["futureMember"] = new JsonObject { ["nested"] = new JsonArray(1, 2, 3) };
        noisy["profile"]!["futureMember"] = "x";
        noisy["coverage"]!["futureMember"] = 12;
        foreach (var engine in noisy["engines"]!.AsArray())
        {
            engine!["futureMember"] = new JsonObject { ["a"] = new JsonArray(new JsonObject { ["b"] = "c" }) };
            engine["engine"]!["futureMember"] = true;
            engine["coverage"]!["futureMember"] = null;
            engine["coverage"]!["scope"] = new JsonObject { ["unit"] = "blobs", ["total"] = 40 };
            engine["scores"] = new JsonObject { ["securityScore"] = 0.5 };
            foreach (var finding in engine["findings"]!.AsArray())
            {
                finding!["futureMember"] = new JsonArray();
            }
        }

        var stage6Clean = ScanArtifacts.Stage6(ScanOverallResults.Partial, 0.5);
        var stage6Noisy = JsonNode.Parse(stage6Clean)!.AsObject();
        stage6Noisy["grade"] = "Fair";
        stage6Noisy["contributingStages"] = new JsonArray(new JsonObject { ["stage"] = 4 });

        Assert.Equal(Json(Mapped(clean.ToJsonString(), stage6Clean)), Json(Mapped(noisy.ToJsonString(), stage6Noisy.ToJsonString())));
    }

    [Fact]
    public void TheMapper_NeverCopiesFindingTextOrReferences_OnlyCounts()
    {
        var root = JsonNode.Parse(ScanArtifacts.FixtureStage4())!.AsObject();
        root["evidence"] = Canary;
        root["data"]!["details"] = Canary;
        foreach (var engine in root["engines"]!.AsArray())
        {
            engine!["engine"]!["sources"] = new JsonArray(Canary);
            engine["engine"]!["version"] = Canary;
            engine["coverage"]!["scope"]!["unit"] = Canary;
            engine["findings"]!.AsArray().Add(new JsonObject
            {
                ["id"] = Canary,
                ["severity"] = ScanFindingSeverities.High,
                ["category"] = Canary,
                ["title"] = Canary,
                ["resourceRef"] = Canary,
                ["evidenceRef"] = Canary,
                ["evidencePath"] = Canary,
                ["details"] = new JsonObject { ["path"] = Canary },
            });
        }

        var coverage = Mapped(root.ToJsonString(), ScanArtifacts.FixtureStage6);

        Assert.DoesNotContain(Canary, Json(coverage), StringComparison.OrdinalIgnoreCase);
        Assert.Equal(
            ["example-malware|gate|True|complete|1|-|0/1/0/0/0", "example-posture|advisory|False|complete|1|-|0/1/0/1/0"],
            Rows(coverage));
    }

    [Fact]
    public void TheMappedCoverage_HoldsOnlyTheFieldsOfTheReadModel()
    {
        var coverage = Mapped(ScanArtifacts.FixtureStage4(), ScanArtifacts.FixtureStage6, "op-001");

        using var document = JsonDocument.Parse(Json(coverage));
        Assert.Equal(["OperationId", "CellType", "Overall", "SecurityHealth", "Modules", "RecommendedNotRun"], document.RootElement.EnumerateObject().Select(property => property.Name));
        Assert.Equal(
            ["Id", "Mode", "Required", "State", "Fraction", "Reason", "FindingCounts"],
            document.RootElement.GetProperty("Modules")[0].EnumerateObject().Select(property => property.Name));
    }

    [Fact]
    public void TwoRuns_OnTheSameInput_AreEqual_AndTheOrderOfTheEnginesDoesNotMatter()
    {
        var engines = new[]
        {
            ScanArtifacts.Engine("defender-storage-scan", mode: ScanModes.Gate, required: true, severities: ScanArtifacts.Severities(medium: 2)),
            ScanArtifacts.Engine("defender-posture", severities: ScanArtifacts.Severities(low: 1, info: 1)),
            ScanArtifacts.Engine("defender-ti", state: ScanCoverageStates.Skipped, fraction: 0, reason: "disabled"),
        };
        var first = Mapped(ScanArtifacts.Stage4Node(engines, recommended: ["defender-ti", "defender-sql"]).ToJsonString());
        var second = Mapped(ScanArtifacts.Stage4Node(Enumerable.Reverse(engines.Select(engine => JsonNode.Parse(engine.ToJsonString())!.AsObject())), recommended: ["defender-sql", "defender-ti"]).ToJsonString());

        Assert.Equal(Json(first), Json(second));
        Assert.Equal(Json(first), Json(Mapped(ScanArtifacts.Stage4Node(engines.Select(engine => JsonNode.Parse(engine.ToJsonString())!.AsObject()), recommended: ["defender-ti", "defender-sql"]).ToJsonString())));
    }

    [Fact]
    public void ADocumentNestedPastTheParsersLimit_IsRefusedAsNotJson_AndNeverOverflowsTheStack()
    {
        var deep = new string('[', 5000) + new string(']', 5000);
        var stage4 = "{\"schemaVersion\":\"2.0\",\"future\":" + deep + "}";

        var refusal = Assert.Throws<ArgumentException>(() => ScanCoverageMapper.FromArtifacts(stage4, ScanArtifacts.Stage6()));

        Assert.Equal("The stage 4 result is not valid JSON.", refusal.Message);
    }
}

/// <summary>
/// The mapper's promise on input nobody chose: whatever the two artifacts hold, it returns a coverage that keeps every rule of the read
/// model, returns null for a result that is not v2, or refuses with a fixed message; it throws nothing else and echoes nothing.
/// </summary>
public sealed class ScanCoverageMapperFuzzTests
{
    private const string Canary = "CANARY-7c1e-do-not-copy";
    private const int Iterations = 1500;

    private static readonly Regex Refusal =
        new(@"^The stage [46] result (is not valid JSON|can't be mapped: [^\r\n]+)\.$", RegexOptions.CultureInvariant);

    private static readonly Regex Token =
        new(@"^[a-z0-9][a-z0-9-]{0,63}\z", RegexOptions.CultureInvariant);

    private static readonly Regex OperationId =
        new(@"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z", RegexOptions.CultureInvariant);

    [Theory]
    [InlineData(20261026)]
    [InlineData(7)]
    [InlineData(424242)]
    public void Mapping_WhateverTheArtifactsHold_ThrowsOnlyARefusal_AndEveryResultKeepsTheRulesOfTheReadModel(int seed)
    {
        var random = new Random(seed);
        string[] stage4Texts = [ScanArtifacts.FixtureStage4(), DemoScanSamples.Stage4("op-001"), DemoScanSamples.Stage4("op-003"), DemoScanSamples.Stage4("op-004")];
        string[] stage6Texts = [ScanArtifacts.FixtureStage6, DemoScanSamples.Stage6("op-001"), DemoScanSamples.Stage6("op-003"), DemoScanSamples.Stage6("op-004")];
        int mapped = 0, refused = 0, notV2 = 0;

        for (var iteration = 0; iteration < Iterations; iteration++)
        {
            var which = random.Next(stage4Texts.Length);
            var stage4 = JsonNode.Parse(stage4Texts[which])!;
            var stage6 = JsonNode.Parse(stage6Texts[which])!;
            for (var edits = random.Next(1, 4); edits > 0; edits--)
            {
                Mutate(random.Next(3) == 0 ? stage6 : stage4, random);
            }

            var text4 = stage4.ToJsonString();
            var text6 = stage6.ToJsonString();
            DrScanCoverage? coverage;
            try
            {
                coverage = ScanCoverageMapper.FromArtifacts(text4, text6);
            }
            catch (ArgumentException refusal)
            {
                refused++;
                Assert.True(Refusal.IsMatch(refusal.Message), $"seed {seed}, iteration {iteration}: the message '{refusal.Message}' is not a fixed refusal.");
                Assert.DoesNotContain(Canary, refusal.Message, StringComparison.Ordinal);
                continue;
            }

            if (coverage is null)
            {
                notV2++;
                continue;
            }

            mapped++;
            AssertRules(coverage, $"seed {seed}, iteration {iteration}");
        }

        Assert.True(mapped >= 100, $"seed {seed}: only {mapped} of {Iterations} mutated results were mapped.");
        Assert.True(refused >= 100, $"seed {seed}: only {refused} of {Iterations} mutated results were refused.");
        Assert.True(notV2 >= 5, $"seed {seed}: only {notV2} of {Iterations} mutated results were not v2.");
    }

    private static void AssertRules(DrScanCoverage coverage, string where)
    {
        Assert.True(OperationId.IsMatch(coverage.OperationId), $"{where}: the operation id is not of the allowed shape.");
        Assert.Contains(coverage.CellType, ScanCellTypes.All);
        Assert.Contains(coverage.Overall, ScanOverallResults.All);
        Assert.InRange(coverage.SecurityHealth, 0, 1);
        Assert.True(coverage.Modules.Count <= 32, $"{where}: {coverage.Modules.Count} modules.");
        Assert.True(coverage.RecommendedNotRun.Count <= 32, $"{where}: {coverage.RecommendedNotRun.Count} recommended ids.");

        var ids = coverage.Modules.Select(module => module.Id).ToList();
        Assert.Equal(ids.Order(StringComparer.Ordinal), ids);
        Assert.Equal(ids.Distinct(StringComparer.Ordinal).Count(), ids.Count);
        foreach (var module in coverage.Modules)
        {
            Assert.True(Token.IsMatch(module.Id), $"{where}: the module id is not a token.");
            Assert.Contains(module.Mode, ScanModes.All);
            Assert.Contains(module.State, ScanCoverageStates.All);
            Assert.InRange(module.Fraction, 0, 1);
            Assert.True(module.FindingCounts is { Critical: >= 0, High: >= 0, Medium: >= 0, Low: >= 0, Info: >= 0 }, $"{where}: a finding count is negative.");
            if (module.State == ScanCoverageStates.Complete)
            {
                Assert.Null(module.Reason);
            }
            else
            {
                Assert.True(module.Reason is not null && Token.IsMatch(module.Reason), $"{where}: an incomplete module has no token as its reason.");
            }
        }

        var notRun = coverage.RecommendedNotRun.ToList();
        Assert.Equal(notRun.Order(StringComparer.Ordinal), notRun);
        Assert.Equal(notRun.Distinct(StringComparer.Ordinal).Count(), notRun.Count);
        Assert.All(notRun, id => Assert.True(Token.IsMatch(id), $"{where}: a recommended id is not a token."));
        Assert.Empty(notRun.Intersect(ids, StringComparer.Ordinal));

        Assert.DoesNotContain(Canary, JsonSerializer.Serialize(coverage), StringComparison.OrdinalIgnoreCase);
    }

    // One random edit: replace a value, remove it, or add a member that nothing reads.
    private static void Mutate(JsonNode root, Random random)
    {
        var slots = new List<(JsonNode Parent, string? Key, int Index)>();
        Collect(root, slots);
        if (slots.Count == 0)
        {
            return;
        }

        var (parent, key, index) = slots[random.Next(slots.Count)];
        switch (random.Next(5))
        {
            case 0:
                if (parent is JsonObject removeFrom)
                {
                    removeFrom.Remove(key!);
                }
                else
                {
                    ((JsonArray)parent).RemoveAt(index);
                }

                break;
            case 1:
                if (parent is JsonObject addTo)
                {
                    addTo["futureMember" + random.Next(100)] = RandomValue(random);
                }

                break;
            default:
                if (parent is JsonObject replaceIn)
                {
                    replaceIn[key!] = RandomValue(random);
                }
                else
                {
                    ((JsonArray)parent)[index] = RandomValue(random);
                }

                break;
        }
    }

    private static void Collect(JsonNode node, List<(JsonNode Parent, string? Key, int Index)> slots)
    {
        switch (node)
        {
            case JsonObject obj:
                foreach (var member in obj)
                {
                    slots.Add((obj, member.Key, -1));
                    if (member.Value is not null)
                    {
                        Collect(member.Value, slots);
                    }
                }

                break;
            case JsonArray array:
                for (var index = 0; index < array.Count; index++)
                {
                    slots.Add((array, null, index));
                    if (array[index] is { } element)
                    {
                        Collect(element, slots);
                    }
                }

                break;
            default:
                break;
        }
    }

    private static JsonNode? RandomValue(Random random) => random.Next(24) switch
    {
        0 => null,
        1 => JsonValue.Create(true),
        2 => JsonValue.Create(false),
        3 => JsonValue.Create(0),
        4 => JsonValue.Create(1),
        5 => JsonValue.Create(-1),
        6 => JsonValue.Create(0.5),
        7 => JsonValue.Create(1.0001),
        8 => JsonValue.Create(Canary),
        9 => JsonValue.Create(string.Empty),
        10 => JsonValue.Create(new string('a', 300)),
        11 => JsonValue.Create(ScanCoverageStates.Partial),
        12 => JsonValue.Create(ScanCoverageStates.Complete),
        13 => JsonValue.Create(ScanModes.Gate),
        14 => JsonValue.Create(ScanFindingSeverities.High),
        15 => JsonValue.Create("awaiting-scan"),
        16 => JsonValue.Create("defender-ti"),
        17 => JsonValue.Create("2.0"),
        18 => JsonValue.Create("dr-test-9"),
        19 => new JsonObject(),
        20 => new JsonArray(),
        21 => new JsonArray(JsonValue.Create("defender-ti"), JsonValue.Create(Canary), JsonValue.Create(3)),
        22 => new JsonObject { ["engine"] = new JsonObject { ["id"] = "x" }, ["mode"] = ScanModes.Advisory },
        _ => JsonValue.Create(ScanOverallResults.Pass),
    };
}
