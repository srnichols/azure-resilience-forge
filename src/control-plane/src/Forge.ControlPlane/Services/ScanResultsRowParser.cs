using System.Collections.Immutable;
using System.Text.Json;
using Azure.Monitor.Query.Models;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Validated drills and the number of rejected rows, modules or dynamic cells.</summary>
public sealed record ScanResultsParseResult(IReadOnlyList<RecordedDrill> Drills, int RejectedCount);

/// <summary>Validated drills with their stage columns, and the number of rows, modules, measurements or dynamic cells that were refused or dropped.</summary>
public sealed record StageResultsParseResult(IReadOnlyList<RecordedStageDrill> Drills, int RejectedCount);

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

    // ----- The stage columns of a recorded drill -----
    // The row of a drill is parsed by the code above, so a drill is read one way and its scan modules once. What follows reads the columns
    // that the scan listing does not know. Every value it keeps is a member of a closed list, a token or a bounded number; whatever else a row says is
    // dropped and counted, and no text of a row reaches a view, a log line or a message.

    private const int MaxStageModules = 128;
    private const int MaxMeasurements = 32;
    private const int MaxWorkloads = 50;
    private const int MaxPostureCount = 1_000_000;
    private const int MaxModuleVersionLength = 32;
    private const int MaxScoreVersionLength = 16;

    /// <summary>
    /// Parses the rows of the stage query: the drill of each row as <see cref="Parse"/> reads it, plus its stage modules, its measured RTO and RPO
    /// and its score version. A validation id that occurs twice keeps its latest row. A row without the new columns reads as a drill with no stage
    /// module and no measured value, and the legacy actual columns never become a measured value.
    /// </summary>
    /// <param name="table">The table the workspace returned for a stage plan.</param>
    public StageResultsParseResult ParseStageDrills(LogsTable table)
    {
        ArgumentNullException.ThrowIfNull(table);
        var indexes = table.Columns.Select((column, index) => (column.Name, index))
            .ToDictionary(pair => pair.Name, pair => pair.index, StringComparer.Ordinal);
        var latest = new Dictionary<string, (RecordedDrill Drill, LogsTableRow Row)>(StringComparer.Ordinal);
        var rejected = 0;
        foreach (var row in table.Rows)
        {
            if (!TryParseRow(row, indexes, out var drill, ref rejected))
            {
                rejected++;
                continue;
            }

            if (!latest.TryGetValue(drill.ValidationId, out var prior) || drill.TimeGenerated > prior.Drill.TimeGenerated)
            {
                latest[drill.ValidationId] = (drill, row);
            }
        }

        var drills = new List<RecordedStageDrill>(latest.Count);
        foreach (var (drill, row) in latest.Values)
        {
            drills.Add(ParseStageColumns(row, indexes, drill, ref rejected));
        }

        return new StageResultsParseResult(drills, rejected);
    }

    private static RecordedStageDrill ParseStageColumns(LogsTableRow row, Dictionary<string, int> indexes, RecordedDrill drill, ref int rejected)
    {
        var modules = ParseStageModules(Value(row, indexes, "StageModuleResults"), drill.ScanModules, ref rejected);
        var rto = ParseMeasured(Value(row, indexes, "MeasuredRto"), [MeasuredBases.RtoApp, MeasuredBases.RtoData], ref rejected);
        var rpo = ParseMeasured(Value(row, indexes, "MeasuredRpo"), [MeasuredBases.Rpo], ref rejected);
        var version = ParseScoreVersion(Value(row, indexes, "ScoreVersion"), ref rejected);
        return new RecordedStageDrill { Drill = drill, Modules = modules, Rto = rto, Rpo = rpo, ScoreVersion = version };
    }

    // One scan module is one module: with a scan engine column the scan modules are the ones of that column (read by ParseModules above) and
    // the scan entries of the stage column are not read; without one they are read from the stage column, with their reason tokens.
    private static ImmutableArray<RecordedStageModule> ParseStageModules(object? value, ImmutableArray<RecordedScanModule>? engine, ref int rejected)
    {
        var modules = new List<RecordedStageModule>();
        var seen = new HashSet<(string Stage, string Id)>();
        foreach (var scan in engine ?? [])
        {
            var module = new RecordedStageModule
            {
                Stage = ScoreStages.Scan, Id = scan.Id, Mode = scan.Mode, Required = scan.Required, State = scan.State, Reason = scan.Reason,
                Fraction = scan.Fraction, FindingCounts = scan.FindingCounts,
            };
            if (!Admit(modules, seen, module))
            {
                rejected++;
            }
        }

        using var document = Dynamic(value, ref rejected);
        if (document is not null && document.RootElement.ValueKind != JsonValueKind.Array)
        {
            rejected++;
        }
        else if (document is not null)
        {
            var entries = document.RootElement;
            var read = 0;
            foreach (var entry in entries.EnumerateArray())
            {
                if (read++ == MaxStageModules)
                {
                    rejected += entries.GetArrayLength() - MaxStageModules;
                    break;
                }

                if (engine is not null && entry.ValueKind == JsonValueKind.Object && StringProperty(entry, "stage") == ScoreStages.Scan)
                {
                    continue;
                }

                if (!TryStageModule(entry, out var module, ref rejected) || !Admit(modules, seen, module))
                {
                    rejected++;
                }
            }
        }

        modules.Sort(CompareModules);
        return [.. modules];
    }

    // A module is listed once for its stage and id, and a row lists at most MaxStageModules of them: the first one wins, and any other is dropped.
    private static bool Admit(List<RecordedStageModule> modules, HashSet<(string Stage, string Id)> seen, RecordedStageModule module)
    {
        if (modules.Count >= MaxStageModules || !seen.Add((module.Stage, module.Id)))
        {
            return false;
        }

        modules.Add(module);
        return true;
    }

    private static int CompareModules(RecordedStageModule left, RecordedStageModule right)
    {
        var byStage = StageNames.OrderOf(left.Stage).CompareTo(StageNames.OrderOf(right.Stage));
        return byStage != 0 ? byStage : string.CompareOrdinal(left.Id, right.Id);
    }

    private static bool TryStageModule(JsonElement entry, out RecordedStageModule module, ref int rejected)
    {
        module = null!;
        if (entry.ValueKind != JsonValueKind.Object)
        {
            return false;
        }

        var stage = StringProperty(entry, "stage");
        var id = StringProperty(entry, "id");
        var version = StringProperty(entry, "version");
        var mode = StringProperty(entry, "mode");
        if (!StageNames.Contains(stage) || id is null || !ScanTokens.Pattern().IsMatch(id)
            || version is null || !IsDottedNumber(version, 2, 3, MaxModuleVersionLength) || !ScanModes.Contains(mode)
            || !entry.TryGetProperty("required", out var required) || required.ValueKind is not (JsonValueKind.True or JsonValueKind.False)
            || !entry.TryGetProperty("coverage", out var coverage) || coverage.ValueKind != JsonValueKind.Object
            || !entry.TryGetProperty("findingCounts", out var counts) || counts.ValueKind != JsonValueKind.Object)
        {
            return false;
        }

        var state = StringProperty(coverage, "state");
        if (!ScanCoverageStates.Contains(state)
            || !coverage.TryGetProperty("fraction", out var fraction) || fraction.ValueKind != JsonValueKind.Number
            || !fraction.TryGetDouble(out var amount) || !double.IsFinite(amount) || amount is < 0 or > 1
            || !Count(counts, "critical", out var critical) || !Count(counts, "high", out var high)
            || !Count(counts, "medium", out var medium) || !Count(counts, "low", out var low) || !Count(counts, "info", out var info))
        {
            return false;
        }

        // The module is valid from here on, so what it still holds is counted when it is dropped: a reason that is not kept, a measurement that is not read.
        var reason = CoverageReason(coverage, state!, ref rejected);
        var (postureProtected, postureNeverDrilled) = ReadMeasurements(entry, PostureMeasurementNames.IsCarrier(stage, id), ref rejected);
        module = new RecordedStageModule
        {
            Stage = stage!, Id = id, Version = version, Mode = mode!, Required = required.GetBoolean(), State = state!, Reason = reason, Fraction = amount,
            FindingCounts = new ScanFindingCounts(critical, high, medium, low, info), PostureProtected = postureProtected, PostureNeverDrilled = postureNeverDrilled,
        };
        return true;
    }

    // A reason is a token, and only beside a coverage that is not complete; any other reason is dropped and counted, and the module stays.
    private static string? CoverageReason(JsonElement coverage, string state, ref int rejected)
    {
        if (!coverage.TryGetProperty("reason", out var reason) || reason.ValueKind == JsonValueKind.Null)
        {
            return null;
        }

        if (state != ScanCoverageStates.Complete && reason.ValueKind == JsonValueKind.String && reason.GetString() is { } text && ScanTokens.Pattern().IsMatch(text))
        {
            return text;
        }

        rejected++;
        return null;
    }

    // The measurements of an entry: at most MaxMeasurements are examined, and only the two canonical posture counts of the recoverability inventory
    // of stage protect are kept, as whole numbers of the unit count from 0 to MaxPostureCount. Every other measurement is dropped and counted.
    private static (int? Protected, int? NeverDrilled) ReadMeasurements(JsonElement entry, bool carriesPosture, ref int rejected)
    {
        if (!entry.TryGetProperty("measurements", out var measurements) || measurements.ValueKind == JsonValueKind.Null)
        {
            return (null, null);
        }

        if (measurements.ValueKind != JsonValueKind.Array)
        {
            rejected++;
            return (null, null);
        }

        int? protectedItems = null;
        int? neverDrilled = null;
        var examined = 0;
        foreach (var measurement in measurements.EnumerateArray())
        {
            if (examined++ == MaxMeasurements)
            {
                rejected += measurements.GetArrayLength() - MaxMeasurements;
                break;
            }

            var name = measurement.ValueKind == JsonValueKind.Object ? StringProperty(measurement, "name") : null;
            if (!carriesPosture || !PostureMeasurementNames.Contains(name) || StringProperty(measurement, "unit") != PostureMeasurementNames.Unit
                || !measurement.TryGetProperty("value", out var value) || !TryInt(value, MaxPostureCount, out var count)
                || (name == PostureMeasurementNames.Protected ? protectedItems : neverDrilled) is not null)
            {
                rejected++;
            }
            else if (name == PostureMeasurementNames.Protected)
            {
                protectedItems = count;
            }
            else
            {
                neverDrilled = count;
            }
        }

        return (protectedItems, neverDrilled);
    }

    // A measured object: its basis, source, confidence and bound must come from their closed lists or the whole object is refused; the seconds must be
    // whole numbers from 0 to MaxSeconds or are dropped; a verdict that is missing or not one of the three becomes unknown, never met.
    private static RecordedMeasured? ParseMeasured(object? value, string[] bases, ref int rejected)
    {
        using var document = Dynamic(value, ref rejected);
        if (document is null)
        {
            return null;
        }

        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object)
        {
            rejected++;
            return null;
        }

        var basis = StringProperty(root, "basis");
        var source = StringProperty(root, "source");
        var confidence = StringProperty(root, "confidence");
        var bound = StringProperty(root, "bound");
        if (basis is null || !bases.Contains(basis) || !MeasuredSources.Contains(source) || !MeasuredConfidences.Contains(confidence) || !MeasuredBounds.Contains(bound))
        {
            rejected++;
            return null;
        }

        var valueSeconds = Seconds(root, "valueSeconds", ref rejected);
        var targetSeconds = Seconds(root, "targetSeconds", ref rejected);
        var verdict = Verdict(root, ref rejected);
        var reason = MeasuredReason(root, verdict, ref rejected);
        return new RecordedMeasured
        {
            Basis = basis, ValueSeconds = valueSeconds, TargetSeconds = targetSeconds, Verdict = verdict, Reason = reason, Source = source!,
            Confidence = confidence!, Bound = bound!, ByWorkload = ParseWorkloads(root, ref rejected),
        };
    }

    private static string Verdict(JsonElement element, ref int rejected)
    {
        var verdict = StringProperty(element, "verdict");
        if (verdict is not null && ScoreVerdicts.All.Contains(verdict))
        {
            return verdict;
        }

        rejected++;
        return ScoreVerdicts.Unknown;
    }

    // The reason belongs to the verdict unknown and to no other: an unknown verdict with no reason of the list is counted, a reason beside any other verdict is dropped and counted.
    private static string? MeasuredReason(JsonElement root, string verdict, ref int rejected)
    {
        var given = root.TryGetProperty("reason", out var reason) && reason.ValueKind != JsonValueKind.Null;
        var kept = given && reason.ValueKind == JsonValueKind.String && MeasuredReasons.Contains(reason.GetString()) ? reason.GetString() : null;
        if (verdict == ScoreVerdicts.Unknown)
        {
            if (kept is null)
            {
                rejected++;
            }

            return kept;
        }

        if (given)
        {
            rejected++;
        }

        return null;
    }

    private static int? Seconds(JsonElement element, string name, ref int rejected)
    {
        if (!element.TryGetProperty(name, out var property) || property.ValueKind == JsonValueKind.Null)
        {
            return null;
        }

        if (TryInt(property, MaxSeconds, out var seconds))
        {
            return seconds;
        }

        rejected++;
        return null;
    }

    private static ImmutableArray<RecordedWorkloadMeasure> ParseWorkloads(JsonElement root, ref int rejected)
    {
        if (!root.TryGetProperty("byWorkload", out var list) || list.ValueKind == JsonValueKind.Null)
        {
            return [];
        }

        if (list.ValueKind != JsonValueKind.Array)
        {
            rejected++;
            return [];
        }

        var workloads = ImmutableArray.CreateBuilder<RecordedWorkloadMeasure>();
        var read = 0;
        foreach (var item in list.EnumerateArray())
        {
            if (read++ == MaxWorkloads)
            {
                rejected += list.GetArrayLength() - MaxWorkloads;
                break;
            }

            var workload = item.ValueKind == JsonValueKind.Object ? StringProperty(item, "workload") : null;
            if (workload is null || !ScanTokens.Pattern().IsMatch(workload))
            {
                rejected++;
                continue;
            }

            workloads.Add(new RecordedWorkloadMeasure(workload, Seconds(item, "valueSeconds", ref rejected), Seconds(item, "targetSeconds", ref rejected), Verdict(item, ref rejected)));
        }

        return workloads.ToImmutable();
    }

    // The version of the score definition is major.minor. An empty or absent one is no version and is not counted; any other that does not look like one is.
    private static string? ParseScoreVersion(object? value, ref int rejected)
    {
        if (value is null or JsonElement { ValueKind: JsonValueKind.Null })
        {
            return null;
        }

        var text = Text(value);
        if (text is { Length: 0 })
        {
            return null;
        }

        if (text is not null && IsDottedNumber(text, 2, 2, MaxScoreVersionLength))
        {
            return text;
        }

        rejected++;
        return null;
    }

    // Digits separated by single dots, with at least minParts and at most maxParts parts and no other character: the check of ^[0-9]+(\.[0-9]+){n}$ written
    // out, so a trailing line feed cannot pass and no expression has to be run on the text of a row.
    private static bool IsDottedNumber(string text, int minParts, int maxParts, int maxLength)
    {
        if (text.Length == 0 || text.Length > maxLength)
        {
            return false;
        }

        var parts = 1;
        var digits = 0;
        foreach (var character in text)
        {
            if (character is >= '0' and <= '9')
            {
                digits++;
            }
            else if (character == '.' && digits > 0)
            {
                parts++;
                digits = 0;
            }
            else
            {
                return false;
            }
        }

        return digits > 0 && parts >= minParts && parts <= maxParts;
    }
}
