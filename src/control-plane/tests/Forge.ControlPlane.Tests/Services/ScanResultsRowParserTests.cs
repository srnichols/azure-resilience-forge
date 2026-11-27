using System.Text.Json;
using System.Text.Json.Nodes;
using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class ScanResultsRowParserTests
{
    private static readonly string[] ExpectedModuleIds = ["example-malware", "example-posture"];

    private static JsonObject Valid() => JsonNode.Parse(File.ReadAllText(Path.Combine(
        ScanResultsQueryBuilderTests.RepoRoot(), "tests", "fixtures", "scan-results", "rows", "valid.json")))!.AsObject();

    private static LogsTable Table(params JsonObject[] rows)
    {
        var names = rows.SelectMany(row => row.Select(pair => pair.Key)).Distinct(StringComparer.Ordinal).ToArray();
        var columns = names.Select(name => MonitorQueryModelFactory.LogsTableColumn(name, name switch
        {
            "TimeGenerated" => LogsColumnType.Datetime,
            "SmokeTestResults" or "ScanEngineResults" => LogsColumnType.Dynamic,
            "RTOMet" or "RPOMet" => LogsColumnType.Bool,
            "RTOActualSeconds" or "RTOTargetSeconds" or "RPOActualSeconds" or "RPOTargetSeconds" or
                "ConfidenceScore" or "DataHealthScore" or "InfraHealthScore" or "RecoveryHealthScore" or "SecurityHealthScore" => LogsColumnType.Int,
            _ => LogsColumnType.String,
        })).ToArray();
        var tableRows = rows.Select(row => MonitorQueryModelFactory.LogsTableRow(columns, names.Select(name =>
        {
            var node = row[name];
            if (node is null) return null!;
            if (name == "TimeGenerated") return (object)DateTimeOffset.Parse(node.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture);
            if (name is "SmokeTestResults" or "ScanEngineResults") return JsonSerializer.Serialize(node);
            return node is JsonValue value ? (object)JsonSerializer.SerializeToElement(value) : JsonSerializer.SerializeToElement(node);
        }))).ToArray();
        return MonitorQueryModelFactory.LogsTable("test", columns, tableRows);
    }

    [Fact]
    public void OlderRowsAndPublishedGoldenParse()
    {
        var older = Valid();
        var missing = Valid();
        missing["ValidationId"] = "val-example-002";
        missing.Remove("ScanEngineResults");
        var newRow = Valid();
        newRow["ValidationId"] = "val-example-003";
        newRow["ScanEngineResults"] = JsonNode.Parse(File.ReadAllText(Path.Combine(
            ScanResultsQueryBuilderTests.RepoRoot(), "tests", "fixtures", "scan-results", "telemetry", "scan-engine-results.json")));
        var parser = new ScanResultsRowParser();
        var absent = parser.Parse(Table(missing));
        Assert.Null(Assert.Single(absent.Drills).ScanModules);
        var result = parser.Parse(Table(older, newRow));
        Assert.Equal(0, result.RejectedCount);
        Assert.Equal(3, result.Drills[0].SmokeTestsTotal);
        Assert.Equal(2, result.Drills[0].SmokeTestsPassed);
        Assert.Null(result.Drills[0].ScanModules);
        Assert.Equal(CellType.RecoveryTwinEphemeral, result.Drills[1].CellType);
        Assert.Equal(ExpectedModuleIds, result.Drills[1].ScanModules!.Value.Select(m => m.Id));
    }

    [Theory]
    [InlineData("ValidationId", "bad id")]
    [InlineData("CellId", "bad\n")]
    [InlineData("CustomerId", "")]
    [InlineData("OverallResult", "unknown")]
    [InlineData("ConfidenceScore", 101)]
    [InlineData("DataHealthScore", -1)]
    [InlineData("InfraHealthScore", 85.5)]
    [InlineData("RTOActualSeconds", -1)]
    [InlineData("RPOTargetSeconds", 31622401)]
    [InlineData("TimeGenerated", null)]
    public void InvalidRowsAreDroppedAndCounted(string field, object? value)
    {
        var row = Valid();
        row[field] = value is null ? null : JsonSerializer.SerializeToNode(value);
        var result = new ScanResultsRowParser().Parse(Table(row));
        Assert.Empty(result.Drills);
        Assert.Equal(1, result.RejectedCount);
    }

    [Fact]
    public void NullSecondsAndLatestDuplicateArePreserved()
    {
        var old = Valid();
        old["RTOActualSeconds"] = null;
        var newer = (JsonObject)old.DeepClone();
        newer["TimeGenerated"] = "2026-10-23T09:30:00Z";
        newer["ConfidenceScore"] = 42;
        var result = new ScanResultsRowParser().Parse(Table(old, newer));
        var drill = Assert.Single(result.Drills);
        Assert.Equal(42, drill.ConfidenceScore);
        Assert.Null(drill.RTOActualSeconds);
    }

    [Fact]
    public void InvalidModulesAreCountedAndReasonsAreTokens()
    {
        var row = Valid();
        row["ScanEngineResults"] = JsonNode.Parse("""
          {"cellType":"invalid", "modules":[
            {"id":"partner-scan","mode":"gate","required":true,"coverage":{"state":"partial","reason":"not-ready","fraction":0.5},"findingCounts":{"critical":0,"high":0,"medium":0,"low":0,"info":0}},
            {"id":"bad\n","mode":"gate","required":true,"coverage":{"state":"complete","fraction":1},"findingCounts":{"critical":0,"high":0,"medium":0,"low":0,"info":0}},
            {"id":"second","mode":"advisory","required":false,"coverage":{"state":"partial","reason":"bad\n","fraction":0},"findingCounts":{"critical":0,"high":0,"medium":0,"low":0,"info":0}}
          ]}
          """);
        var result = new ScanResultsRowParser().Parse(Table(row));
        var drill = Assert.Single(result.Drills);
        Assert.Equal(1, result.RejectedCount);
        Assert.Null(drill.CellType);
        Assert.Equal(2, drill.ScanModules!.Value.Length);
        Assert.Equal("not-ready", drill.ScanModules.Value[0].Reason);
        Assert.Null(drill.ScanModules.Value[1].Reason);
    }

    [Theory]
    [InlineData("mode", "invalid")]
    [InlineData("state", "invalid")]
    [InlineData("fraction", -0.1)]
    [InlineData("fraction", 1.1)]
    [InlineData("fraction", "not-a-number")]
    [InlineData("critical", -1)]
    [InlineData("high", 1000001)]
    [InlineData("info", 0.5)]
    public void InvalidModuleFieldsAreDropped(string field, object value)
    {
        var row = Valid();
        var payload = JsonNode.Parse(File.ReadAllText(Path.Combine(
            ScanResultsQueryBuilderTests.RepoRoot(), "tests", "fixtures", "scan-results", "telemetry", "scan-engine-results.json")))!.AsObject();
        var module = payload["modules"]![0]!.AsObject();
        var target = field switch
        {
            "mode" => module,
            "state" or "fraction" => module["coverage"]!.AsObject(),
            _ => module["findingCounts"]!.AsObject(),
        };
        target[field] = JsonSerializer.SerializeToNode(value);
        row["ScanEngineResults"] = payload;
        var result = new ScanResultsRowParser().Parse(Table(row));
        Assert.Equal(1, result.RejectedCount);
        Assert.Equal("example-posture", Assert.Single(Assert.Single(result.Drills).ScanModules!.Value).Id);
    }

    [Theory]
    [InlineData("validation-twin", CellType.ValidationTwin)]
    [InlineData("recovery-twin-ephemeral", CellType.RecoveryTwinEphemeral)]
    [InlineData("recovery-twin-persistent", CellType.RecoveryTwinPersistent)]
    [InlineData("forensic", CellType.Forensic)]
    [InlineData("analytics", CellType.Analytics)]
    public void KnownCellTypesAreKept(string cellType, CellType expected)
    {
        var row = Valid();
        row["ScanEngineResults"] = JsonNode.Parse("""{"cellType":"validation-twin","modules":[]}""");
        row["ScanEngineResults"]!["cellType"] = cellType;
        Assert.Equal(expected, Assert.Single(new ScanResultsRowParser().Parse(Table(row)).Drills).CellType);
    }

    [Fact]
    public void CapsModulesAndSmokeTestsInSourceOrder()
    {
        var row = Valid();
        var modules = new JsonArray();
        for (var i = 0; i < 33; i++)
        {
            modules.Add(new JsonObject
            {
                ["id"] = $"module-{i}",
                ["mode"] = "gate",
                ["required"] = true,
                ["coverage"] = new JsonObject { ["state"] = "complete", ["reason"] = "ignored", ["fraction"] = 1 },
                ["findingCounts"] = new JsonObject { ["critical"] = 0, ["high"] = 0, ["medium"] = 0, ["low"] = 0, ["info"] = 0 },
            });
        }
        row["ScanEngineResults"] = new JsonObject { ["cellType"] = "validation-twin", ["modules"] = modules };
        var smoke = new JsonArray();
        for (var i = 0; i < 1001; i++) smoke.Add(JsonNode.Parse("""{"result":"pass"}"""));
        row["SmokeTestResults"] = smoke;
        var result = new ScanResultsRowParser().Parse(Table(row));
        var drill = Assert.Single(result.Drills);
        Assert.Equal(1000, drill.SmokeTestsTotal);
        Assert.Equal(1000, drill.SmokeTestsPassed);
        Assert.Equal(32, drill.ScanModules!.Value.Length);
        Assert.Equal("module-31", drill.ScanModules.Value[^1].Id);
        Assert.Null(drill.ScanModules.Value[0].Reason);
        Assert.Equal(0, result.RejectedCount);
    }

    [Fact]
    public void OversizedAndDeepDynamicCellsAreIgnoredAndCounted()
    {
        var row = Valid();
        row["SmokeTestResults"] = new JsonArray(new string('x', 65537));
        row["ScanEngineResults"] = JsonNode.Parse("""{"modules":[],"unknown":{"a":{"b":{"c":{"d":{"e":{"f":{"g":{"h":{}}}}}}}}}}""");
        var result = new ScanResultsRowParser().Parse(Table(row));
        Assert.Equal(2, result.RejectedCount);
        var drill = Assert.Single(result.Drills);
        Assert.Equal(0, drill.SmokeTestsTotal);
        Assert.Null(drill.ScanModules);
    }

    [Fact]
    public void CanaryNeverReachesOutput()
    {
        var canary = "CANARY-" + Guid.NewGuid().ToString();
        var row = Valid();
        row["SmokeTestResults"] = JsonNode.Parse(JsonSerializer.Serialize(new[] { new { result = "pass", testName = canary, errorMessage = canary } }));
        row["ValidationSchedule"] = canary;
        row["ManifestVersion"] = canary;
        row["PipelineRunId"] = canary;
        row["ScanEngineResults"] = JsonNode.Parse(JsonSerializer.Serialize(new
        {
            cellType = canary,
            modules = new[] { new { id = "safe", mode = "gate", required = true, coverage = new { state = "partial", reason = canary, fraction = 0.5 }, findingCounts = new { critical = 0, high = 0, medium = 0, low = 0, info = 0 }, extra = canary } }
        }));
        var result = new ScanResultsRowParser().Parse(Table(row));
        Assert.DoesNotContain(canary, JsonSerializer.Serialize(result), StringComparison.Ordinal);
    }
}
