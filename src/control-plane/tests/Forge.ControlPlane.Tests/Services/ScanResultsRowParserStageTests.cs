using System.Text.Json;
using System.Text.Json.Nodes;
using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>Golden rows and table builders for the tests of the stage columns (<c>tests/stage-surfaces/fixtures/rows</c>).</summary>
internal static class StageRowFixtures
{
    private static readonly string[] DynamicColumns = ["SmokeTestResults", "ScanEngineResults", "StageModuleResults", "MeasuredRto", "MeasuredRpo"];

    private static readonly string[] IntegerColumns =
    [
        "RTOActualSeconds", "RTOTargetSeconds", "RPOActualSeconds", "RPOTargetSeconds",
        "ConfidenceScore", "DataHealthScore", "InfraHealthScore", "RecoveryHealthScore", "SecurityHealthScore",
    ];

    private static string StageRow(string name) => System.IO.Path.Combine(StageFixtures.Root, "rows", name);

    /// <summary>One row of the golden folder of this group (a file holds one row object).</summary>
    public static JsonObject Row(string name) => JsonNode.Parse(File.ReadAllText(StageRow(name)))!.AsObject();

    /// <summary>The rows of a golden file that holds a list of them.</summary>
    public static JsonObject[] Rows(string name) => [.. JsonNode.Parse(File.ReadAllText(StageRow(name)))!.AsArray().Select(node => node!.AsObject())];

    /// <summary>The scan row that has none of the new columns.</summary>
    public static JsonObject RowWithoutTheNewColumns() =>
        JsonNode.Parse(File.ReadAllText(System.IO.Path.Combine(ScanResultsQueryBuilderTests.RepoRoot(), "tests", "fixtures", "scan-results", "rows", "valid.json")))!.AsObject();

    public static JsonObject Clone(JsonObject row) => (JsonObject)row.DeepClone();

    public static JsonObject Entry(JsonObject row, string stage, string id) =>
        row["StageModuleResults"]!.AsArray().Select(node => node!.AsObject()).Single(entry => entry["stage"]!.GetValue<string>() == stage && entry["id"]!.GetValue<string>() == id);

    public static JsonObject Inventory(JsonObject row) => Entry(row, ScoreStages.Protect, "recoverability-inventory");

    /// <summary>A table of the rows; a dynamic cell is the JSON text of its node, as the workspace returns it.</summary>
    public static LogsTable Table(params JsonObject[] rows) => Table(overrides: null, rows);

    /// <summary>A table in which the named cells of every row hold the given raw values (text that need not be JSON, or a huge value).</summary>
    public static LogsTable Table(IReadOnlyDictionary<string, object?>? overrides, params JsonObject[] rows)
    {
        var names = rows.SelectMany(row => row.Select(pair => pair.Key)).Distinct(StringComparer.Ordinal).ToArray();
        var columns = names.Select(name => MonitorQueryModelFactory.LogsTableColumn(name, name switch
        {
            "TimeGenerated" => LogsColumnType.Datetime,
            "RTOMet" or "RPOMet" => LogsColumnType.Bool,
            _ when DynamicColumns.Contains(name) => LogsColumnType.Dynamic,
            _ when IntegerColumns.Contains(name) => LogsColumnType.Int,
            _ => LogsColumnType.String,
        })).ToArray();
        var tableRows = rows.Select(row => MonitorQueryModelFactory.LogsTableRow(columns, names.Select(name => Cell(row, name, overrides)))).ToArray();
        return MonitorQueryModelFactory.LogsTable("test", columns, tableRows);
    }

    private static object Cell(JsonObject row, string name, IReadOnlyDictionary<string, object?>? overrides)
    {
        if (overrides is not null && overrides.TryGetValue(name, out var given))
        {
            return given!;
        }

        var node = row[name];
        if (node is null)
        {
            return null!;
        }

        if (name == "TimeGenerated")
        {
            return DateTimeOffset.Parse(node.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture);
        }

        return DynamicColumns.Contains(name) ? JsonSerializer.Serialize(node) : JsonSerializer.SerializeToElement(node);
    }

    /// <summary>Everything the parser kept of the rows, as the JSON text a surface could show, so a test can look for a string in it.</summary>
    public static string Shown(StageResultsParseResult result) => JsonSerializer.Serialize(result.Drills);
}

/// <summary>
/// The stage columns of a recorded row: a row is untrusted input, so the parser keeps
/// closed vocabularies and bounded numbers and nothing else, counts what it drops, and never lets a text of the row reach an output.
/// </summary>
public sealed class ScanResultsRowParserStageTests
{
    private static readonly ScanResultsRowParser Parser = new();

    private static StageResultsParseResult Parse(params JsonObject[] rows) => Parser.ParseStageDrills(StageRowFixtures.Table(rows));

    private static RecordedStageDrill Single(StageResultsParseResult result) => Assert.Single(result.Drills);

    private static (string Stage, string Id)[] Listed(RecordedStageDrill drill) => [.. drill.Modules.Select(module => (module.Stage, module.Id))];

    // ----- Rows that have no stage column, and the four golden rows of "one scan module is one module" -----

    [Fact]
    public void ARowWithoutTheNewColumns_ParsesToNoModulesAndNoMeasuredValue()
    {
        var result = Parse(StageRowFixtures.RowWithoutTheNewColumns());

        var drill = Single(result);
        Assert.Equal("val-example-001", drill.Drill.ValidationId);
        Assert.Empty(drill.Modules);
        Assert.Null(drill.Rto);
        Assert.Null(drill.Rpo);
        Assert.Null(drill.ScoreVersion);
        Assert.Equal(0, result.RejectedCount);
    }

    [Fact]
    public void NeitherColumn_ListsNoModuleAndNoMeasuredValue()
    {
        var result = Parse(StageRowFixtures.Row("neither.json"));

        var drill = Single(result);
        Assert.Empty(drill.Modules);
        Assert.Null(drill.Drill.CellType);
        Assert.Null(drill.Rto);
        Assert.Null(drill.Rpo);
        Assert.Null(drill.ScoreVersion);
        Assert.Equal(0, result.RejectedCount);
    }

    [Fact]
    public void BothColumns_ListEachScanModuleOnce_FromScanEngineResults()
    {
        var drill = Single(Parse(StageRowFixtures.Row("both.json")));

        // The scan entries of StageModuleResults (one that differs from the engine's, one that the engine does not have) are not read.
        Assert.Equal(
            [("protect", "recoverability-inventory"), ("restore", "azure-backup-vm"), ("scan", "defender-posture"), ("scan", "defender-storage-scan"), ("score", "rto-collector")],
            Listed(drill));
        var storage = drill.Modules.Single(module => module.Id == "defender-storage-scan");
        Assert.Equal(("gate", true, "complete", 1.0), (storage.Mode, storage.Required, storage.State, storage.Fraction));
        var posture = drill.Modules.Single(module => module.Id == "defender-posture");
        Assert.Equal(("partial", "assessments-pending", 1), (posture.State, posture.Reason, posture.FindingCounts.High));
        Assert.Equal(CellType.ValidationTwin, drill.Drill.CellType);
    }

    [Fact]
    public void ScanEngineResultsOnly_ListsItsModulesWithTheirCellType()
    {
        var drill = Single(Parse(StageRowFixtures.Row("scan-engine-only.json")));

        Assert.Equal([("scan", "defender-posture"), ("scan", "defender-storage-scan")], Listed(drill));
        Assert.Equal(CellType.RecoveryTwinEphemeral, drill.Drill.CellType);
        Assert.Equal("assessments-pending", drill.Modules.Single(module => module.Id == "defender-posture").Reason);
    }

    [Fact]
    public void StageModuleResultsOnly_ListsTheScanEntriesWithTheirReasonTokensAndNoCellType()
    {
        var drill = Single(Parse(StageRowFixtures.Row("stage-only.json")));

        Assert.Equal([("protect", "recoverability-inventory"), ("scan", "defender-posture"), ("scan", "defender-storage-scan")], Listed(drill));
        Assert.Equal("timeout", drill.Modules.Single(module => module.Id == "defender-storage-scan").Reason);
        Assert.Null(drill.Modules.Single(module => module.Id == "defender-posture").Reason);
        Assert.Null(drill.Drill.CellType);
    }

    [Fact]
    public void TheOtherStages_AlwaysComeFromStageModuleResults()
    {
        var row = StageRowFixtures.Row("both.json");
        var drill = Single(Parse(row));

        var fromEntries = StageRowFixtures.Entry(row, "restore", "azure-backup-vm");
        var restore = drill.Modules.Single(module => module.Stage == "restore");
        Assert.Equal((fromEntries["version"]!.GetValue<string>(), fromEntries["mode"]!.GetValue<string>(), 1), (restore.Version, restore.Mode, restore.FindingCounts.Info));
        Assert.Equal("timeout", drill.Modules.Single(module => module.Stage == "score").Reason);
    }

    [Fact]
    public void NoModuleIsListedTwice_AScanModuleOfTheEngineOrAnEntryOfAnotherStage()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));
        var baseline = Parse(row).RejectedCount;
        var engine = row["ScanEngineResults"]!["modules"]!.AsArray();
        engine.Add(engine[1]!.DeepClone());
        var entries = row["StageModuleResults"]!.AsArray();
        entries.Add(StageRowFixtures.Entry(row, "restore", "azure-backup-vm").DeepClone());

        var result = Parse(row);

        var drill = Single(result);
        Assert.Equal(1, drill.Modules.Count(module => module is { Stage: "scan", Id: "defender-posture" }));
        Assert.Equal(1, drill.Modules.Count(module => module is { Stage: "restore", Id: "azure-backup-vm" }));
        Assert.True(result.RejectedCount >= baseline + 2, "each repeat is counted");
    }

    // ----- Modules -----

    [Fact]
    public void PostureCounts_AreReadOnlyForTheTwoCanonicalNamesOfTheInventoryEntryOfStageProtect()
    {
        var row = StageRowFixtures.Row("both.json");
        var baseline = Parse(row).RejectedCount;
        var drill = Single(Parse(row));

        var inventory = drill.Modules.Single(module => module.Id == "recoverability-inventory");
        Assert.Equal((14, 3), (inventory.PostureProtected, inventory.PostureNeverDrilled));
        Assert.All(drill.Modules.Where(module => module.Id != "recoverability-inventory"), module => Assert.Null(module.PostureProtected));

        // The other measurement of that entry and the posture names on another module or another stage are not read, and each is counted.
        var moved = StageRowFixtures.Clone(row);
        var restore = StageRowFixtures.Entry(moved, "restore", "azure-backup-vm");
        restore["measurements"]!.AsArray().Add(JsonNode.Parse("""{ "name": "posture.items.protected", "value": 5, "unit": "count" }"""));
        var other = Single(Parse(moved));
        Assert.Null(other.Modules.Single(module => module.Stage == "restore").PostureProtected);

        var wrongStage = StageRowFixtures.Clone(row);
        StageRowFixtures.Inventory(wrongStage)["stage"] = "restore";
        var third = Single(Parse(wrongStage));
        Assert.Null(third.Modules.Single(module => module is { Stage: "restore", Id: "recoverability-inventory" }).PostureProtected);

        Assert.Equal(baseline + 1, Parse(moved).RejectedCount);
        Assert.True(baseline >= 2, "restore.job.duration on two modules is dropped and counted");
    }

    [Theory]
    [InlineData(-1)]
    [InlineData(1_000_001)]
    [InlineData(14.5)]
    [InlineData("14")]
    [InlineData(null)]
    public void AnInvalidPostureValue_IsDroppedAndCounted_AndTheModuleStays(object? value)
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("stage-only.json"));
        var baseline = Parse(row).RejectedCount;
        StageRowFixtures.Inventory(row)["measurements"]![0]!["value"] = value is null ? null : JsonSerializer.SerializeToNode(value);

        var result = Parse(row);

        var inventory = Single(result).Modules.Single(module => module.Id == "recoverability-inventory");
        Assert.Null(inventory.PostureProtected);
        Assert.Equal(3, inventory.PostureNeverDrilled);
        Assert.Equal(baseline + 1, result.RejectedCount);
    }

    [Fact]
    public void APostureValueWithAUnitThatIsNotACount_IsDropped()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("stage-only.json"));
        StageRowFixtures.Inventory(row)["measurements"]![1]!["unit"] = "s";

        var inventory = Single(Parse(row)).Modules.Single(module => module.Id == "recoverability-inventory");

        Assert.Equal(14, inventory.PostureProtected);
        Assert.Null(inventory.PostureNeverDrilled);
    }

    [Theory]
    [InlineData("stage", "unknown")]
    [InlineData("stage", "Protect")]
    [InlineData("id", "Bad Id")]
    [InlineData("id", "Upper")]
    [InlineData("id", "ends-with-a-line-feed\n")]
    [InlineData("version", "1")]
    [InlineData("version", "1.0.0.0")]
    [InlineData("version", "v1.0")]
    [InlineData("version", "1.0\n")]
    [InlineData("mode", "invalid")]
    [InlineData("mode", "Gate")]
    [InlineData("required", "yes")]
    [InlineData("required", null)]
    public void AModuleWithAnInvalidMember_IsDroppedAndCounted_AndTheOthersStay(string member, object? value)
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));
        var baseline = Parse(row).RejectedCount;
        StageRowFixtures.Entry(row, "restore", "azure-backup-vm")[member] = value is null ? null : JsonSerializer.SerializeToNode(value);

        var result = Parse(row);

        var drill = Single(result);
        Assert.DoesNotContain(drill.Modules, module => module.Stage == "restore");
        Assert.Contains(drill.Modules, module => module.Id == "recoverability-inventory");
        Assert.True(result.RejectedCount == baseline, "the module is counted once, and its own measurement, which is never read, is not");
    }

    [Theory]
    [InlineData("state", "invalid")]
    [InlineData("fraction", -0.1)]
    [InlineData("fraction", 1.1)]
    [InlineData("fraction", "not-a-number")]
    [InlineData("critical", -1)]
    [InlineData("high", 1_000_001)]
    [InlineData("info", 0.5)]
    public void ACoverageOrCountThatBreaksARule_DropsTheModule(string member, object value)
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));
        var entry = StageRowFixtures.Entry(row, "restore", "azure-backup-vm");
        var target = member switch
        {
            "state" or "fraction" => entry["coverage"]!.AsObject(),
            _ => entry["findingCounts"]!.AsObject(),
        };
        target[member] = JsonSerializer.SerializeToNode(value);

        var drill = Single(Parse(row));

        Assert.DoesNotContain(drill.Modules, module => module.Stage == "restore");
    }

    [Fact]
    public void ACoverageReason_IsAKeptTokenOnlyBesideAStateThatIsNotComplete()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));
        var baseline = Parse(row).RejectedCount;

        // Complete, with a reason: ignored and counted, the module stays.
        StageRowFixtures.Entry(row, "restore", "azure-backup-vm")["coverage"]!["reason"] = "customer-config";
        var complete = Parse(row);
        Assert.Null(Single(complete).Modules.Single(module => module.Stage == "restore").Reason);
        Assert.Equal(baseline + 1, complete.RejectedCount);

        // Not complete: a token is kept, anything else is ignored and counted, and the module stays in both cases.
        var score = StageRowFixtures.Entry(row, "score", "rto-collector");
        foreach (var (text, expected) in new (string Text, string? Expected)[] { ("customer-config", "customer-config"), ("Customer Config", null), ("customer-config\n", null), (new string('a', 65), null), (string.Empty, null) })
        {
            score["coverage"]!["reason"] = text;
            var module = Single(Parse(row)).Modules.Single(listed => listed.Stage == "score");
            Assert.Equal(expected, module.Reason);
        }
    }

    [Fact]
    public void AtMost128ModulesAndAtMost32MeasurementsOfAModuleAreRead()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("stage-only.json"));
        var entries = row["StageModuleResults"]!.AsArray();
        for (var index = 0; index < 150; index++)
        {
            var extra = StageRowFixtures.Clone(StageRowFixtures.Entry(row, "protect", "recoverability-inventory"));
            extra["id"] = $"module-{index:000}";
            extra["measurements"] = new JsonArray();
            entries.Add(extra);
        }

        var result = Parse(row);

        // The first 128 entries are read: the three of the row and 125 of the others.
        Assert.Equal(125, Single(result).Modules.Count(module => module.Id.StartsWith("module-", StringComparison.Ordinal)));
        Assert.True(result.RejectedCount > 0);

        var wide = StageRowFixtures.Clone(StageRowFixtures.Row("stage-only.json"));
        var measurements = StageRowFixtures.Inventory(wide)["measurements"]!.AsArray();
        measurements.Clear();
        for (var index = 0; index < 40; index++)
        {
            measurements.Add(JsonNode.Parse($$"""{ "name": "restore.step{{index}}.duration", "value": 1, "unit": "s" }"""));
        }

        measurements.Add(JsonNode.Parse("""{ "name": "posture.items.protected", "value": 9, "unit": "count" }"""));

        // The 41st entry is beyond the 32 that are examined, so the canonical name that stands there is never read.
        Assert.Null(Single(Parse(wide)).Modules.Single(module => module.Id == "recoverability-inventory").PostureProtected);
    }

    [Fact]
    public void ADynamicCellOver65536CharactersOrDeeperThanEight_IsIgnoredAndCounted_AndTheRowStays()
    {
        var row = StageRowFixtures.Row("both.json");

        var huge = Parser.ParseStageDrills(StageRowFixtures.Table(new Dictionary<string, object?> { ["StageModuleResults"] = "[" + new string(' ', 70_000) + "]" }, row));
        Assert.Empty(Single(huge).Modules.Where(module => module.Stage != "scan"));
        Assert.True(huge.RejectedCount >= 1);

        var deepText = string.Concat(Enumerable.Repeat("[", 9)) + string.Concat(Enumerable.Repeat("]", 9));
        var deep = Parser.ParseStageDrills(StageRowFixtures.Table(new Dictionary<string, object?> { ["StageModuleResults"] = deepText }, row));
        Assert.Empty(Single(deep).Modules.Where(module => module.Stage != "scan"));
        Assert.True(deep.RejectedCount >= 1);

        var notJson = Parser.ParseStageDrills(StageRowFixtures.Table(new Dictionary<string, object?> { ["StageModuleResults"] = "not json" }, row));
        Assert.Single(notJson.Drills);
        Assert.True(notJson.RejectedCount >= 1);
    }

    // ----- Measured RTO and RPO, and the score version -----

    [Fact]
    public void AMeasuredObject_KeepsItsClosedListsAndBoundedNumbers()
    {
        var drill = Single(Parse(StageRowFixtures.Row("measured-met.json")));

        var rto = Assert.IsType<RecordedMeasured>(drill.Rto);
        Assert.Equal(("rto-data", 1260, 3600, "met"), (rto.Basis, rto.ValueSeconds, rto.TargetSeconds, rto.Verdict));
        Assert.Equal(("platform", "high", "exact"), (rto.Source, rto.Confidence, rto.Bound));
        Assert.Null(rto.Reason);
        var workload = Assert.Single(rto.ByWorkload);
        Assert.Equal(("app-01", 1260, 3600, "met"), (workload.Workload, workload.ValueSeconds, workload.TargetSeconds, workload.Verdict));
        var rpo = Assert.IsType<RecordedMeasured>(drill.Rpo);
        Assert.Equal(("rpo", 600, 900, "met", "none"), (rpo.Basis, rpo.ValueSeconds, rpo.TargetSeconds, rpo.Verdict, rpo.Reason ?? "none"));
        Assert.Equal("2.0", drill.ScoreVersion);
    }

    [Fact]
    public void TheLegacyActualColumns_NeverBecomeAMeasuredValue()
    {
        // The scan row has legacy actual seconds and no measured object: there is no measured value, and the legacy column stays where it was.
        var drill = Single(Parse(StageRowFixtures.RowWithoutTheNewColumns()));

        Assert.Null(drill.Rto);
        Assert.Null(drill.Rpo);
        Assert.Equal(2700, drill.Drill.RTOActualSeconds);
    }

    [Fact]
    public void EachOfTheSixReasons_IsKeptOnAnUnknownVerdict()
    {
        var result = Parse(StageRowFixtures.Rows("measured-reasons.json"));

        var reasons = result.Drills.Select(drill => Assert.IsType<RecordedMeasured>(drill.Rto)).Select(measured => measured.Reason).Order(StringComparer.Ordinal).ToArray();
        Assert.Equal(["clock-order", "estimate", "invalid-target", "lower-bound", "no-target", "not-measured"], reasons);
        Assert.All(result.Drills, drill => Assert.Equal("unknown", drill.Rto!.Verdict));
        Assert.Equal(0, result.RejectedCount);
    }

    [Fact]
    public void TheReasonFollowsTheVerdict_AMetOrMissedObjectNeedsNone_AndAnUnknownOneKeepsItsVerdictWhateverItsReason()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        var baseline = Parse(row).RejectedCount;

        // A reason on a met object is dropped and counted.
        row["MeasuredRto"]!["reason"] = "not-measured";
        var withReason = Parse(row);
        Assert.Null(Single(withReason).Rto!.Reason);
        Assert.Equal("met", Single(withReason).Rto!.Verdict);
        Assert.Equal(baseline + 1, withReason.RejectedCount);

        // An unknown object with no reason, or one outside the list, keeps the verdict, gets no reason and is counted once.
        foreach (var reason in new object?[] { null, "free text", "NOT-MEASURED" })
        {
            var unknown = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
            unknown["MeasuredRto"]!["verdict"] = "unknown";
            unknown["MeasuredRto"]!["reason"] = reason is null ? null : JsonValue.Create(reason.ToString());
            var result = Parse(unknown);
            Assert.Equal("unknown", Single(result).Rto!.Verdict);
            Assert.Null(Single(result).Rto!.Reason);
            Assert.Equal(baseline + 1, result.RejectedCount);
        }
    }

    [Theory]
    [InlineData("MET")]
    [InlineData("yes")]
    [InlineData("")]
    [InlineData(null)]
    public void AVerdictThatIsMissingOrOutsideTheList_BecomesUnknown_NeverMet(string? verdict)
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        var baseline = Parse(row).RejectedCount;
        row["MeasuredRto"]!["verdict"] = verdict;

        var result = Parse(row);

        Assert.Equal("unknown", Single(result).Rto!.Verdict);
        Assert.True(result.RejectedCount > baseline);
    }

    [Theory]
    [InlineData("basis", "rto")]
    [InlineData("source", "mock")]
    [InlineData("source", null)]
    [InlineData("confidence", "certain")]
    [InlineData("bound", "upper-bound")]
    public void AMemberOutsideItsClosedList_DropsTheMeasuredObject_AndCountsIt(string member, string? value)
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        var baseline = Parse(row).RejectedCount;
        row["MeasuredRto"]![member] = value;

        var result = Parse(row);

        Assert.Null(Single(result).Rto);
        Assert.NotNull(Single(result).Rpo);
        Assert.Equal(baseline + 1, result.RejectedCount);
    }

    [Theory]
    [InlineData("valueSeconds", -1)]
    [InlineData("valueSeconds", 31_622_401)]
    [InlineData("targetSeconds", -5)]
    [InlineData("targetSeconds", 0.5)]
    [InlineData("targetSeconds", "3600")]
    public void SecondsOutsideZeroTo31622400_AreDroppedAndCounted(string member, object value)
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        var baseline = Parse(row).RejectedCount;
        row["MeasuredRto"]![member] = JsonSerializer.SerializeToNode(value);

        var result = Parse(row);

        var rto = Single(result).Rto!;
        Assert.Null(member == "valueSeconds" ? rto.ValueSeconds : rto.TargetSeconds);
        Assert.Equal(baseline + 1, result.RejectedCount);
    }

    [Fact]
    public void TheLargestSecondsThatAreAllowed_AreKept()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        row["MeasuredRto"]!["valueSeconds"] = 31_622_400;
        row["MeasuredRto"]!["targetSeconds"] = 0;

        var rto = Single(Parse(row)).Rto!;

        Assert.Equal((31_622_400, 0), (rto.ValueSeconds, rto.TargetSeconds));
    }

    [Fact]
    public void ByWorkload_IsCutAtFiftyEntries_AndKeepsOnlyTokenIds()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        var list = row["MeasuredRto"]!["byWorkload"]!.AsArray();
        list.Clear();
        for (var index = 0; index < 60; index++)
        {
            list.Add(JsonNode.Parse($$"""{ "workload": "app-{{index:00}}", "valueSeconds": {{index}}, "targetSeconds": 3600, "verdict": "met" }"""));
        }

        list.Add(JsonNode.Parse("""{ "workload": "Not A Token", "valueSeconds": 1, "targetSeconds": 2, "verdict": "met" }"""));
        var result = Parse(row);
        Assert.Equal(50, Single(result).Rto!.ByWorkload.Length);
        Assert.True(result.RejectedCount >= 1);

        var bad = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        bad["MeasuredRto"]!["byWorkload"]![0]!["workload"] = "App 01";
        bad["MeasuredRto"]!["byWorkload"]!.AsArray().Add(JsonNode.Parse("""{ "workload": "app-02", "valueSeconds": 5, "targetSeconds": 9, "verdict": "bogus" }"""));
        var kept = Single(Parse(bad)).Rto!.ByWorkload;
        Assert.Equal("app-02", Assert.Single(kept).Workload);
        Assert.Equal("unknown", kept[0].Verdict);
    }

    [Theory]
    [InlineData("2.0", "2.0")]
    [InlineData("12.34", "12.34")]
    [InlineData("2", null)]
    [InlineData("v2.0", null)]
    [InlineData("2.0.1", null)]
    [InlineData("2.0\n", null)]
    [InlineData("two.zero", null)]
    public void AScoreVersion_MustLookLikeMajorDotMinor(string version, string? expected)
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        var baseline = Parse(row).RejectedCount;
        row["ScoreVersion"] = version;

        var result = Parse(row);

        Assert.Equal(expected, Single(result).ScoreVersion);
        Assert.Equal(expected is null ? baseline + 1 : baseline, result.RejectedCount);
    }

    [Fact]
    public void AnEmptyOrAbsentScoreVersion_IsNoVersionAndNoRejection()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        row["ScoreVersion"] = "";
        var empty = Parse(row);
        row.Remove("ScoreVersion");
        var absent = Parse(row);

        Assert.Null(Single(empty).ScoreVersion);
        Assert.Null(Single(absent).ScoreVersion);
        Assert.Equal(0, empty.RejectedCount);
        Assert.Equal(0, absent.RejectedCount);
    }

    // ----- Rows are untrusted input -----

    [Fact]
    public void ACanaryInAnyStringPosition_NeverAppearsInTheOutput()
    {
        var canary = "CANARY-" + Guid.NewGuid();
        var sources = new[] { StageRowFixtures.Row("both.json"), StageRowFixtures.Row("measured-met.json"), StageRowFixtures.Row("stage-only.json") };
        var tried = 0;

        foreach (var source in sources)
        {
            foreach (var path in StringPositions(source, "StageModuleResults", "MeasuredRto", "MeasuredRpo", "ScanEngineResults", "ScoreVersion"))
            {
                var poisoned = StageRowFixtures.Clone(source);
                SetAt(poisoned, path, canary);

                var result = Parse(poisoned);

                Assert.DoesNotContain(canary, StageRowFixtures.Shown(result), StringComparison.Ordinal);
                tried++;
            }
        }

        // Also a member that no rule names, in every object of the cells, and a reason and a unit that look like text.
        var extra = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));
        foreach (var entry in extra["StageModuleResults"]!.AsArray())
        {
            entry!["note"] = canary;
            entry["coverage"]!["detail"] = canary;
        }

        extra["StageModuleResults"]!.AsArray()[0]!["measurements"]!.AsArray().Add(JsonNode.Parse($$"""{ "name": "{{canary}}", "value": 1, "unit": "{{canary}}" }"""));
        Assert.DoesNotContain(canary, StageRowFixtures.Shown(Parse(extra)), StringComparison.Ordinal);
        Assert.True(tried > 50, "the canary reached every string position of the fixtures");
    }

    [Fact]
    public void TheLatestRowOfAValidationId_Wins()
    {
        var older = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        older["TimeGenerated"] = "2026-10-21T09:30:00Z";
        older["ScoreVersion"] = "1.0";
        var newer = StageRowFixtures.Clone(StageRowFixtures.Row("measured-met.json"));
        newer["TimeGenerated"] = "2026-10-23T09:30:00Z";

        var result = Parse(older, newer);

        Assert.Equal("2.0", Single(result).ScoreVersion);
    }

    [Fact]
    public void ARowThatFailsAnIdRule_IsDroppedAndCounted_LikeARowOfTheScanPlans()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));
        row["ValidationId"] = "bad id";

        var result = Parse(row);

        Assert.Empty(result.Drills);
        Assert.True(result.RejectedCount >= 1);
    }

    [Fact]
    public void AModuleListIsOrderedByStageAndThenById_WhateverTheOrderOfTheRow()
    {
        var row = StageRowFixtures.Clone(StageRowFixtures.Row("both.json"));
        var entries = row["StageModuleResults"]!.AsArray();
        var reversed = entries.Select(node => node!.DeepClone()).Reverse().ToArray();
        entries.Clear();
        foreach (var node in reversed)
        {
            entries.Add(node);
        }

        var stages = Single(Parse(row)).Modules.Select(module => ScoreStages.All.ToList().IndexOf(module.Stage)).ToArray();

        string[] expectedScanOrder = ["defender-posture", "defender-storage-scan"];
        Assert.Equal(stages.Order().ToArray(), stages);
        Assert.Equal(
            expectedScanOrder,
            Single(Parse(row)).Modules.Where(module => module.Stage == "scan").Select(module => module.Id).ToArray());
    }

    // The path of every string value of the named members, as a list of keys and indexes.
    private static IEnumerable<object[]> StringPositions(JsonObject row, params string[] members)
    {
        foreach (var member in members)
        {
            if (row[member] is { } node)
            {
                foreach (var path in Walk(node, [member]))
                {
                    yield return path;
                }
            }
        }
    }

    private static IEnumerable<object[]> Walk(JsonNode node, object[] path)
    {
        switch (node)
        {
            case JsonValue value when value.TryGetValue<string>(out _):
                yield return path;
                break;
            case JsonObject obj:
                foreach (var pair in obj)
                {
                    if (pair.Value is { } child)
                    {
                        foreach (var inner in Walk(child, [.. path, pair.Key]))
                        {
                            yield return inner;
                        }
                    }
                }

                break;
            case JsonArray array:
                for (var index = 0; index < array.Count; index++)
                {
                    if (array[index] is { } child)
                    {
                        foreach (var inner in Walk(child, [.. path, index]))
                        {
                            yield return inner;
                        }
                    }
                }

                break;
            default:
                break;
        }
    }

    private static void SetAt(JsonObject row, object[] path, string text)
    {
        JsonNode current = row;
        for (var index = 0; index < path.Length - 1; index++)
        {
            current = path[index] is string key ? current[key]! : current[(int)path[index]]!;
        }

        if (path[^1] is string last)
        {
            current[last] = text;
        }
        else
        {
            current[(int)path[^1]] = text;
        }
    }
}
