using System.Globalization;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Tests.Hosting;
using Forge.ControlPlane.Tests.Mcp;
using Microsoft.AspNetCore.Mvc.Testing;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using Xunit;

namespace Forge.ControlPlane.Tests.Integration;

public sealed partial class ScanResultsBaselineTests
{
    private const string CellId = "cell-con-eus-01";
    private const string WithCoverageId = "op-001";
    private const string WithoutCoverageId = "op-002";
    private const string UnknownOperationId = "op-not-recorded";
    private const string DemoFileName = "demo.json";
    private const string UnconfiguredFileName = "unconfigured.json";
    private const string OperationFields = """
        id
        cellId
        customerId
        operationType
        status
        startedAt
        completedAt
        durationMs
        errorMessage
        confidenceResult {
            operationId
            confidenceScore
            rtoAchievedMinutes
            rpoAchievedMinutes
            applicationsTested
            applicationsPassed
            assessedAt
            findings
        }
        scanCoverage {
            operationId
            cellType
            overall
            securityHealth
            recommendedNotRun
            modules {
                id
                mode
                required
                state
                fraction
                reason
                findingCounts { critical high medium low info }
            }
        }
        """;
    private const string ConfidenceFields = """
        operationId
        confidenceScore
        rtoAchievedMinutes
        rpoAchievedMinutes
        applicationsTested
        applicationsPassed
        assessedAt
        findings
        """;
    private const string ScanCoverageFields = """
        operationId
        cellType
        overall
        securityHealth
        recommendedNotRun
        modules {
            id
            mode
            required
            state
            fraction
            reason
            findingCounts { critical high medium low info }
        }
        """;

    private static readonly (string Name, string Id)[] OperationCases =
    [
        ("withCoverage", WithCoverageId),
        ("withoutCoverage", WithoutCoverageId),
        ("unknown", UnknownOperationId),
    ];
    private static readonly JsonSerializerOptions JsonOptions = new() { WriteIndented = true };
    private static readonly JsonSerializerOptions CompactJsonOptions = new() { WriteIndented = false };
    private static readonly UTF8Encoding Utf8WithoutBom = new(encoderShouldEmitUTF8Identifier: false);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task BranchBootstrap_RecordsDemoAndUnconfiguredSurfaceOutputs()
    {
        var mode = Environment.GetEnvironmentVariable("FORGE_BASELINE_MODE");
        if (string.IsNullOrWhiteSpace(mode))
        {
            Assert.Skip("Set FORGE_BASELINE_MODE to record or compare to run the branch-bootstrap baseline.");
        }

        if (mode is not ("record" or "compare"))
        {
            throw new InvalidOperationException("FORGE_BASELINE_MODE must be record or compare.");
        }

        var directory = GetBaselineDirectory(mode);
        var first = await CaptureBothHostsAsync();
        var second = await CaptureBothHostsAsync();
        Assert.Equal(Normalize(first), Normalize(second));

        WriteOrCompare(mode, directory, DemoFileName, Normalize(first["demo"]));
        WriteOrCompare(mode, directory, UnconfiguredFileName, Normalize(first["unconfigured"]));
    }

    private static async Task<JsonObject> CaptureBothHostsAsync() => new()
    {
        ["demo"] = await CaptureHostAsync(demoMode: true),
        ["unconfigured"] = await CaptureHostAsync(demoMode: false),
    };

    private static async Task<JsonObject> CaptureHostAsync(bool demoMode)
    {
        await using var factory = demoMode
            ? TestHosts.Create("Staging", demoMode: true)
            : TestHosts.RealDeployment();

        var token = demoMode ? null : TestIdentityProvider.CreateToken(ForgeRoles.PlatformAdmin);
        await using var mcpClient = await McpTestClient.ConnectAsync(factory, token);
        using var httpClient = factory.CreateClient();
        if (token is not null)
        {
            httpClient.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        }

        return new JsonObject
        {
            ["tools"] = new JsonObject
            {
                ["dr_history"] = await CallToolAsync(mcpClient, "dr_history", new Dictionary<string, object?>
                {
                    ["cellId"] = CellId,
                    ["limit"] = 100,
                }),
                ["dr_status"] = await CaptureToolOperationsAsync(mcpClient, "dr_status"),
                ["dr_confidence"] = await CaptureToolOperationsAsync(mcpClient, "dr_confidence"),
                ["dr_scan_coverage"] = await CaptureToolOperationsAsync(mcpClient, "dr_scan_coverage"),
                ["platform_capabilities"] = await CallToolAsync(mcpClient, "platform_capabilities"),
            },
            ["graphQl"] = new JsonObject
            {
                ["drHistory"] = await PostGraphQlAsync(
                    httpClient,
                    $$"""{ drHistory(cellId: "{{CellId}}", limit: 100) { totalCount pageInfo { hasNextPage endCursor } nodes { {{OperationFields}} } } }"""),
                ["operationStatus"] = await CaptureGraphQlOperationsAsync(httpClient, "operationStatus", OperationFields),
                ["drConfidence"] = await CaptureGraphQlOperationsAsync(httpClient, "drConfidence", ConfidenceFields),
                ["drScanCoverage"] = await CaptureGraphQlOperationsAsync(httpClient, "drScanCoverage", ScanCoverageFields),
            },
        };
    }

    private static async Task<JsonObject> CaptureToolOperationsAsync(McpClient client, string toolName)
    {
        var captured = new JsonObject();
        foreach (var (name, operationId) in OperationCases)
        {
            captured[name] = await CallToolAsync(client, toolName, new Dictionary<string, object?>
            {
                ["operationId"] = operationId,
            });
        }

        return captured;
    }

    private static async Task<JsonObject> CaptureGraphQlOperationsAsync(HttpClient client, string field, string selection)
    {
        var captured = new JsonObject();
        foreach (var (name, operationId) in OperationCases)
        {
            var query = $"{{ {field}(operationId: \"{operationId}\") {{ {selection} }} }}";
            captured[name] = await PostGraphQlAsync(client, query);
        }

        return captured;
    }

    private static async Task<JsonNode> CallToolAsync(
        McpClient client,
        string toolName,
        Dictionary<string, object?>? arguments = null)
    {
        var reply = await client.CallToolAsync(toolName, arguments ?? new Dictionary<string, object?>(), cancellationToken: Ct);
        return JsonSerializer.SerializeToNode(new
        {
            isError = reply.IsError == true,
            text = string.Join(" | ", reply.Content.OfType<TextContentBlock>().Select(block => block.Text)),
        })!;
    }

    private static async Task<JsonNode> PostGraphQlAsync(HttpClient client, string query)
    {
        using var content = new StringContent(JsonSerializer.Serialize(new { query }), Encoding.UTF8, "application/json");
        using var response = await client.PostAsync("/graphql", content, Ct);
        var body = await response.Content.ReadAsStringAsync(Ct);
        Assert.True(response.IsSuccessStatusCode, body);
        return JsonNode.Parse(body)!;
    }

    private static string GetBaselineDirectory(string mode)
    {
        var configured = Environment.GetEnvironmentVariable("FORGE_BASELINE_DIR");
        if (string.IsNullOrWhiteSpace(configured))
        {
            throw new InvalidOperationException("FORGE_BASELINE_DIR must name a directory.");
        }

        var directory = Path.IsPathRooted(configured)
            ? Path.GetFullPath(configured)
            : Path.GetFullPath(Path.Combine(FindRepositoryRoot(), configured));
        if (mode == "record")
        {
            CreateFreshTempDirectory(configured, directory);
        }
        else if (!File.Exists(Path.Combine(directory, DemoFileName)) || !File.Exists(Path.Combine(directory, UnconfiguredFileName)))
        {
            throw new FileNotFoundException("Compare mode requires demo.json and unconfigured.json in FORGE_BASELINE_DIR.");
        }

        return directory;
    }

    private static void CreateFreshTempDirectory(string configured, string directory)
    {
        if (!Path.IsPathRooted(configured))
        {
            throw new InvalidOperationException("Record mode requires an absolute FORGE_BASELINE_DIR.");
        }

        var tempRoot = Path.TrimEndingDirectorySeparator(Path.GetFullPath(Path.GetTempPath()));
        var relative = Path.GetRelativePath(tempRoot, directory);
        if (relative == "." || Path.IsPathRooted(relative) || relative.Equals("..", StringComparison.Ordinal)
            || relative.StartsWith($"..{Path.DirectorySeparatorChar}", StringComparison.Ordinal)
            || relative.StartsWith($"..{Path.AltDirectorySeparatorChar}", StringComparison.Ordinal))
        {
            throw new InvalidOperationException("Record mode only writes to a new directory under the system temp directory.");
        }

        var parent = Path.GetDirectoryName(directory)
            ?? throw new InvalidOperationException("Record mode requires a parent directory.");
        if (!Directory.Exists(parent))
        {
            throw new DirectoryNotFoundException("Record mode requires the baseline directory's parent to already exist.");
        }

        EnsureNoReparsePoints(tempRoot, parent);
        if (Directory.Exists(directory) || File.Exists(directory))
        {
            throw new InvalidOperationException("Record mode requires FORGE_BASELINE_DIR to be new.");
        }

        Directory.CreateDirectory(directory);
        EnsureNoReparsePoints(tempRoot, directory);
    }

    private static void EnsureNoReparsePoints(string root, string directory)
    {
        var rootInfo = new DirectoryInfo(root);
        if ((rootInfo.Attributes & FileAttributes.ReparsePoint) != 0)
        {
            throw new InvalidOperationException("The system temp root cannot be a reparse point in record mode.");
        }

        var relative = Path.GetRelativePath(root, directory);
        if (relative == ".")
        {
            return;
        }

        var current = root;
        foreach (var segment in relative.Split([Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar], StringSplitOptions.RemoveEmptyEntries))
        {
            current = Path.Combine(current, segment);
            if (!Directory.Exists(current))
            {
                throw new DirectoryNotFoundException($"Expected baseline path component '{current}' to exist.");
            }

            if ((new DirectoryInfo(current).Attributes & FileAttributes.ReparsePoint) != 0)
            {
                throw new InvalidOperationException($"Record mode refuses reparse-point path component '{current}'.");
            }
        }
    }

    private static string FindRepositoryRoot()
    {
        DirectoryInfo? directory = new(AppContext.BaseDirectory);
        while (directory is not null)
        {
            if (File.Exists(Path.Combine(directory.FullName, "global.json")))
            {
                return directory.FullName;
            }

            directory = directory.Parent;
        }

        throw new InvalidOperationException("Could not find the repository root from the test output directory.");
    }

    private static string Normalize(JsonNode? value) =>
        NormalizeNode(value?.DeepClone())?.ToJsonString(JsonOptions) ?? "null";

    private static JsonNode? NormalizeNode(JsonNode? value) => value switch
    {
        JsonObject sourceObject => NormalizeObject(sourceObject),
        JsonArray sourceArray => NormalizeArray(sourceArray),
        JsonValue sourceValue when sourceValue.TryGetValue<string>(out var text) => NormalizeText(text),
        _ => value?.DeepClone(),
    };

    private static JsonObject NormalizeObject(JsonObject source)
    {
        var normalized = new JsonObject();
        foreach (var property in source)
        {
            normalized[property.Key] = NormalizeNode(property.Value);
        }

        return normalized;
    }

    private static JsonArray NormalizeArray(JsonArray source)
    {
        var normalized = new JsonArray();
        foreach (var item in source)
        {
            normalized.Add(NormalizeNode(item));
        }

        return normalized;
    }

    private static JsonValue NormalizeText(string text)
    {
        if (IsoTimestampPattern().IsMatch(text)
            && DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out _))
        {
            return JsonValue.Create("<time>")!;
        }

        var trimmed = text.Trim();
        if (trimmed.StartsWith('{') || trimmed.StartsWith('['))
        {
            try
            {
                var embedded = JsonNode.Parse(text);
                if (embedded is not null)
                {
                    return JsonValue.Create(NormalizeNode(embedded)!.ToJsonString(CompactJsonOptions))!;
                }
            }
            catch (JsonException)
            {
                return JsonValue.Create(text)!;
            }
        }

        return JsonValue.Create(text)!;
    }

    [GeneratedRegex(@"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,7})?(?:Z|[+-]\d{2}:\d{2})$", RegexOptions.CultureInvariant)]
    private static partial Regex IsoTimestampPattern();

    private static void WriteOrCompare(string mode, string directory, string fileName, string actual)
    {
        var path = Path.Combine(directory, fileName);
        if (mode == "record")
        {
            using var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
            using var writer = new StreamWriter(stream, Utf8WithoutBom);
            writer.Write(actual);
            return;
        }

        Assert.Equal(File.ReadAllText(path), actual);
    }
}