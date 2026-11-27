using System.Collections.Immutable;
using System.Text.Json;
using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Validated drills and the number of rejected rows, modules or dynamic cells.</summary>
public sealed record ScanResultsParseResult(IReadOnlyList<RecordedDrill> Drills, int RejectedCount);

/// <summary>Extracts bounded, allow-listed values from untrusted query rows.</summary>
public sealed class ScanResultsRowParser
{
    private const int MaxSeconds = 31_622_400;
    private const int MaxDynamicLength = 65_536;
    private const int MaxModules = 32;
    private const int MaxSmokeTests = 1000;
    private const int MaxFindings = 1_000_000;
    private static readonly object InvalidCellValue = new();

    public ScanResultsParseResult Parse(LogsTable table)
    {
        ArgumentNullException.ThrowIfNull(table);
        var indexes = table.Columns.Select((column, index) => (column.Name, index))
            .ToDictionary(pair => pair.Name, pair => pair.index, StringComparer.Ordinal);
        var drills = new Dictionary<string, RecordedDrill>(StringComparer.Ordinal);
        var rejected = 0;
        foreach (var row in table.Rows)
        {
            if (!TryParseRow(row, indexes, out var drill, ref rejected))
            {
                rejected++;
                continue;
            }
            if (!drills.TryGetValue(drill.ValidationId, out var prior) || drill.TimeGenerated > prior.TimeGenerated)
                drills[drill.ValidationId] = drill;
        }
        return new ScanResultsParseResult(drills.Values.ToArray(), rejected);
    }

    private static bool TryParseRow(LogsTableRow row, Dictionary<string, int> indexes, out RecordedDrill drill, ref int rejected)
    {
        drill = null!;
        var validationId = Text(Value(row, indexes, "ValidationId"));
        var cellId = Text(Value(row, indexes, "CellId"));
        var customerId = Text(Value(row, indexes, "CustomerId"));
        var overall = Text(Value(row, indexes, "OverallResult"));
        if (!ScanResultsQueryBuilder.IsValidId(validationId) || !ScanResultsQueryBuilder.IsValidId(cellId) ||
            !ScanResultsQueryBuilder.IsValidId(customerId) || !ScanOverallResults.Contains(overall) ||
            !TryTime(Value(row, indexes, "TimeGenerated"), out var time) ||
            !TryOptionalInt(Value(row, indexes, "RTOActualSeconds"), MaxSeconds, out var rto) ||
            !TryOptionalInt(Value(row, indexes, "RTOTargetSeconds"), MaxSeconds, out var rtoTarget) ||
            !TryOptionalInt(Value(row, indexes, "RPOActualSeconds"), MaxSeconds, out var rpo) ||
            !TryOptionalInt(Value(row, indexes, "RPOTargetSeconds"), MaxSeconds, out var rpoTarget) ||
            !TryBool(Value(row, indexes, "RTOMet"), out var rtoMet) ||
            !TryBool(Value(row, indexes, "RPOMet"), out var rpoMet) ||
            !TryInt(Value(row, indexes, "ConfidenceScore"), 100, out var confidence) ||
            !TryInt(Value(row, indexes, "DataHealthScore"), 100, out var data) ||
            !TryInt(Value(row, indexes, "InfraHealthScore"), 100, out var infra) ||
            !TryInt(Value(row, indexes, "RecoveryHealthScore"), 100, out var recovery) ||
            !TryInt(Value(row, indexes, "SecurityHealthScore"), 100, out var security))
            return false;

        var (total, passed) = ParseSmoke(Value(row, indexes, "SmokeTestResults"), ref rejected);
        var (cellType, modules) = ParseModules(Value(row, indexes, "ScanEngineResults"), ref rejected);
        drill = new RecordedDrill
        {
            ValidationId = validationId!, CellId = cellId!, CustomerId = customerId!, OverallResult = overall!,
            TimeGenerated = time, RTOActualSeconds = rto, RTOTargetSeconds = rtoTarget,
            RPOActualSeconds = rpo, RPOTargetSeconds = rpoTarget, RTOMet = rtoMet, RPOMet = rpoMet,
            ConfidenceScore = confidence, DataHealthScore = data, InfraHealthScore = infra,
            RecoveryHealthScore = recovery, SecurityHealthScore = security, SmokeTestsTotal = total,
            SmokeTestsPassed = passed, CellType = cellType, ScanModules = modules,
        };
        return true;
    }

    private static object? Value(LogsTableRow row, Dictionary<string, int> indexes, string name)
    {
        if (!indexes.TryGetValue(name, out var index)) return null;
        try
        {
            return row[index];
        }
        catch (Exception error) when (error is FormatException or InvalidOperationException or ArgumentOutOfRangeException)
        {
            return InvalidCellValue;
        }
    }

    private static string? Text(object? value) => value switch
    {
        string text => text,
        JsonElement { ValueKind: JsonValueKind.String } element => element.GetString(),
        _ => null,
    };

    private static bool TryTime(object? value, out DateTimeOffset time)
    {
        if (value is DateTimeOffset timestamp) { time = timestamp; return true; }
        if (value is DateTime date) { time = new DateTimeOffset(date); return true; }
        return DateTimeOffset.TryParse(Text(value), System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.RoundtripKind, out time);
    }

    private static bool TryBool(object? value, out bool result)
    {
        if (value is bool b) { result = b; return true; }
        if (value is JsonElement { ValueKind: JsonValueKind.True or JsonValueKind.False } e) { result = e.GetBoolean(); return true; }
        result = false;
        return false;
    }

    private static bool TryInt(object? value, int maximum, out int result)
    {
        var valid = value switch
        {
            int n => Set(n, out result),
            long n when n is >= int.MinValue and <= int.MaxValue => Set((int)n, out result),
            JsonElement { ValueKind: JsonValueKind.Number } e => e.TryGetInt32(out result),
            _ => Set(-1, out result),
        };
        return valid && result >= 0 && result <= maximum;
    }

    private static bool Set(int value, out int result) { result = value; return true; }

    private static bool TryOptionalInt(object? value, int maximum, out int? result)
    {
        if (value is null || value is JsonElement { ValueKind: JsonValueKind.Null }) { result = null; return true; }
        var valid = TryInt(value, maximum, out var number);
        result = valid ? number : null;
        return valid;
    }

    private static JsonDocument? Dynamic(object? value, ref int rejected)
    {
        if (value is null || value is JsonElement { ValueKind: JsonValueKind.Null }) return null;
        var text = value switch
        {
            BinaryData data => data.ToString(),
            JsonElement element => element.GetRawText(),
            string s => s,
            _ => null,
        };
        if (text is null || text.Length > MaxDynamicLength) { rejected++; return null; }
        try { return JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = 8 }); }
        catch (JsonException) { rejected++; return null; }
    }

    private static (int Total, int Passed) ParseSmoke(object? value, ref int rejected)
    {
        using var document = Dynamic(value, ref rejected);
        if (document is null) return (0, 0);
        if (document.RootElement.ValueKind != JsonValueKind.Array) { rejected++; return (0, 0); }
        var total = 0;
        var passed = 0;
        foreach (var entry in document.RootElement.EnumerateArray())
        {
            if (total == MaxSmokeTests) break;
            total++;
            if (entry.ValueKind == JsonValueKind.Object && entry.TryGetProperty("result", out var result) &&
                result.ValueKind == JsonValueKind.String && string.Equals(result.GetString(), "pass", StringComparison.OrdinalIgnoreCase))
                passed++;
        }
        return (total, passed);
    }

    private static (CellType? CellType, ImmutableArray<RecordedScanModule>? Modules) ParseModules(object? value, ref int rejected)
    {
        using var document = Dynamic(value, ref rejected);
        if (document is null) return (null, null);
        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("modules", out var entries) || entries.ValueKind != JsonValueKind.Array)
        {
            rejected++;
            return (null, null);
        }
        var cellType = StringProperty(root, "cellType") switch
        {
            ScanCellTypes.ValidationTwin => CellType.ValidationTwin,
            ScanCellTypes.RecoveryTwinEphemeral => CellType.RecoveryTwinEphemeral,
            ScanCellTypes.RecoveryTwinPersistent => CellType.RecoveryTwinPersistent,
            ScanCellTypes.Forensic => CellType.Forensic,
            ScanCellTypes.Analytics => CellType.Analytics,
            _ => (CellType?)null,
        };
        var modules = ImmutableArray.CreateBuilder<RecordedScanModule>();
        var processed = 0;
        foreach (var entry in entries.EnumerateArray())
        {
            if (processed++ == MaxModules) break;
            if (TryModule(entry, out var module)) modules.Add(module);
            else rejected++;
        }
        return (cellType, modules.ToImmutable());
    }

    private static bool TryModule(JsonElement entry, out RecordedScanModule module)
    {
        module = null!;
        if (entry.ValueKind != JsonValueKind.Object) return false;
        var id = StringProperty(entry, "id");
        var mode = StringProperty(entry, "mode");
        if (id is null || !ScanTokens.Pattern().IsMatch(id) || !ScanModes.Contains(mode) ||
            !entry.TryGetProperty("required", out var required) || required.ValueKind is not (JsonValueKind.True or JsonValueKind.False) ||
            !entry.TryGetProperty("coverage", out var coverage) || coverage.ValueKind != JsonValueKind.Object ||
            !entry.TryGetProperty("findingCounts", out var counts) || counts.ValueKind != JsonValueKind.Object)
            return false;
        var state = StringProperty(coverage, "state");
        if (!ScanCoverageStates.Contains(state) ||
            !coverage.TryGetProperty("fraction", out var fraction) || fraction.ValueKind != JsonValueKind.Number ||
            !fraction.TryGetDouble(out var amount) || !double.IsFinite(amount) || amount is < 0 or > 1 ||
            !Count(counts, "critical", out var critical) || !Count(counts, "high", out var high) ||
            !Count(counts, "medium", out var medium) || !Count(counts, "low", out var low) || !Count(counts, "info", out var info))
            return false;
        var reason = StringProperty(coverage, "reason");
        module = new RecordedScanModule
        {
            Id = id, Mode = mode!, Required = required.GetBoolean(), State = state!,
            Reason = state != ScanCoverageStates.Complete && reason is not null && ScanTokens.Pattern().IsMatch(reason) ? reason : null,
            Fraction = amount, FindingCounts = new ScanFindingCounts(critical, high, medium, low, info),
        };
        return true;
    }

    private static string? StringProperty(JsonElement element, string name) =>
        element.TryGetProperty(name, out var property) && property.ValueKind == JsonValueKind.String ? property.GetString() : null;

    private static bool Count(JsonElement element, string name, out int count)
    {
        count = 0;
        return element.TryGetProperty(name, out var property) && TryInt(property, MaxFindings, out count);
    }
}
