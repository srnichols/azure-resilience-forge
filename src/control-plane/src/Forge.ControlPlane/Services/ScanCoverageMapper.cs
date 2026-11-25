using System.Text.Json;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Reads what the scan station covered in a drill out of the two pipeline artifacts that describe it: the
/// stage 4 result v2, which holds one row for each module (<c>engines[]</c>) and the recommended set (<c>coverage.recommended</c>), and
/// the stage 6 artifact, which holds the verdict (<c>overallResult</c>) and the coverage-aware security health.
/// </summary>
/// <remarks>
/// <para>
/// A pure function of its two texts. A result that is not v2 has no coverage and maps to <see langword="null"/>, never to one that
/// was made up. An artifact is untrusted input: every value this reads is checked against its closed set, shape or range, and a
/// result that fails a check is refused whole with a fixed message that names the field and never echoes what was in it, because
/// dropping a row would read as a pass by absence. What reaches the read model is the module id, the mode, the required flag, the
/// state, the fraction, a reason token and the count of findings of each severity. A finding's title, resource reference and
/// evidence reference, and every other member, are never read: a canary test proves it.
/// </para>
/// <para>
/// <see cref="DrScanCoverage.RecommendedNotRun"/> is the recommended set minus the modules that have a row. A recommended module a
/// profile switched off has a row (skipped, with the reason <c>disabled</c>), so it shows in <see cref="DrScanCoverage.Modules"/> and
/// not twice.
/// </para>
/// </remarks>
public static partial class ScanCoverageMapper
{
    /// <summary>The schema version of the stage 4 result this reads; a result of any other version has no scan coverage to read.</summary>
    public const string ResultSchemaVersion = "2.0";

    /// <summary>
    /// The reason of an incomplete module whose result gave none, or gave one that is not a token. The rows of recorded drills written
    /// before the engines recorded a reason carry the same token.
    /// </summary>
    public const string NotRecordedReason = "not-recorded";

    /// <summary>The row and recommendation limits enforced by the scan coverage contract.</summary>
    public const int MaxModules = 32;

    private const string Stage4 = "stage 4";
    private const string Stage6 = "stage 6";
    private const string ModuleIdRule = "a module id: lowercase letters, digits and hyphens, at most 64 characters, starting with a letter or digit";
    private const string OperationIdRule = "The operation id must be 1 to 128 letters, digits or . _ : -, starting with a letter or digit.";
    private const string NoUsableRunId = "it has no usable runId, and no operation id was given";

    [GeneratedRegex(@"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z", RegexOptions.CultureInvariant)]
    private static partial Regex OperationIdPattern();

    /// <summary>Maps the artifacts of one drill to what its scan station covered.</summary>
    /// <param name="stage4ResultJson">The stage 4 (security scan) result of the drill.</param>
    /// <param name="stage6ResultJson">The stage 6 (scoring) artifact of the same drill; it is read only when the stage 4 result is v2.</param>
    /// <param name="operationId">
    /// The id of the drill's operation, which the artifacts do not carry; when it is omitted the <c>runId</c> of the stage 4 result stands for it.
    /// </param>
    /// <returns>The coverage, or <see langword="null"/> when the stage 4 result is not a v2 result.</returns>
    /// <exception cref="ArgumentNullException">An artifact is <see langword="null"/>.</exception>
    /// <exception cref="ArgumentException">
    /// An artifact is blank or is not valid JSON, or breaks a rule this reads (the message names the field and never repeats the value), the two
    /// artifacts are not of the same run, or <paramref name="operationId"/> is not an id.
    /// </exception>
    public static DrScanCoverage? FromArtifacts(string stage4ResultJson, string stage6ResultJson, string? operationId = null)
    {
        ArgumentNullException.ThrowIfNull(stage4ResultJson);
        using var stage4 = Parse(stage4ResultJson, Stage4);
        var result = stage4.RootElement;
        if (!IsResultV2(result))
        {
            return null;
        }

        ArgumentNullException.ThrowIfNull(stage6ResultJson);
        using var stage6 = Parse(stage6ResultJson, Stage6);
        var scoring = stage6.RootElement;
        if (scoring.ValueKind != JsonValueKind.Object)
        {
            throw Refusal(Stage6, "it must be a JSON object");
        }

        var runId = StringMember(result, "runId");
        var scoredRunId = StringMember(scoring, "runId");
        if (runId is not null && scoredRunId is not null && !string.Equals(runId, scoredRunId, StringComparison.Ordinal))
        {
            throw Refusal(Stage6, "it is not the result of the run in the stage 4 result");
        }

        var id = OperationIdOf(operationId, runId);
        var cellType = result.TryGetProperty("profile", out var profile) ? StringMember(profile, "cellType") : null;
        if (cellType is null || !ScanCellTypes.Contains(cellType))
        {
            throw Refusal(Stage4, "profile.cellType must be one of: " + ScanCellTypes.Names);
        }

        var overall = StringMember(scoring, "overallResult");
        if (overall is null || !ScanOverallResults.Contains(overall))
        {
            throw Refusal(Stage6, "overallResult must be one of: " + ScanOverallResults.Names);
        }

        if (!TryFraction(scoring, "securityHealth", out var securityHealth))
        {
            throw Refusal(Stage6, "securityHealth must be a number from 0 to 1");
        }

        var modules = ReadModules(result);
        var present = modules.Select(module => module.Id).ToHashSet(StringComparer.Ordinal);
        var notRun = ReadRecommended(result).Where(recommended => !present.Contains(recommended)).Order(StringComparer.Ordinal).ToList();

        return new DrScanCoverage
        {
            OperationId = id,
            CellType = cellType,
            Overall = overall,
            SecurityHealth = securityHealth,
            Modules = modules.AsReadOnly(),
            RecommendedNotRun = notRun.AsReadOnly(),
        };
    }

    private static JsonDocument Parse(string json, string stage)
    {
        try
        {
            return JsonDocument.Parse(json);
        }
        catch (JsonException)
        {
            throw new ArgumentException($"The {stage} result is not valid JSON.");
        }
    }

    private static ArgumentException Refusal(string stage, string reason) => new($"The {stage} result can't be mapped: {reason}.");

    private static bool IsResultV2(JsonElement root) =>
        root.ValueKind == JsonValueKind.Object
        && root.TryGetProperty("schemaVersion", out var version)
        && version.ValueKind == JsonValueKind.String
        && version.ValueEquals(ResultSchemaVersion);

    private static string OperationIdOf(string? operationId, string? runId)
    {
        if (operationId is not null)
        {
            return OperationIdPattern().IsMatch(operationId) ? operationId : throw new ArgumentException(OperationIdRule, nameof(operationId));
        }

        return runId is not null && OperationIdPattern().IsMatch(runId) ? runId : throw Refusal(Stage4, NoUsableRunId);
    }

    private static List<ScanModuleCoverage> ReadModules(JsonElement result)
    {
        if (!result.TryGetProperty("engines", out var engines) || engines.ValueKind != JsonValueKind.Array)
        {
            throw Refusal(Stage4, "engines must be an array");
        }

        if (engines.GetArrayLength() > MaxModules)
        {
            throw Refusal(Stage4, $"it holds more than {MaxModules} modules");
        }

        var modules = new List<ScanModuleCoverage>(engines.GetArrayLength());
        var positions = new Dictionary<string, int>(StringComparer.Ordinal);
        var index = 0;
        foreach (var engine in engines.EnumerateArray())
        {
            var module = ReadModule(engine, index);
            if (!positions.TryAdd(module.Id, index))
            {
                throw Refusal(Stage4, $"engines[{index}] repeats the module id of engines[{positions[module.Id]}]");
            }

            modules.Add(module);
            index++;
        }

        modules.Sort((left, right) => string.CompareOrdinal(left.Id, right.Id));
        return modules;
    }

    private static ScanModuleCoverage ReadModule(JsonElement engine, int index)
    {
        var at = $"engines[{index}]";
        if (engine.ValueKind != JsonValueKind.Object)
        {
            throw Refusal(Stage4, $"{at} must be an object");
        }

        var id = engine.TryGetProperty("engine", out var identity) ? StringMember(identity, "id") : null;
        if (id is null || !ScanTokens.Pattern().IsMatch(id))
        {
            throw Refusal(Stage4, $"{at}.engine.id must be {ModuleIdRule}");
        }

        var mode = StringMember(engine, "mode");
        if (mode is null || !ScanModes.Contains(mode))
        {
            throw Refusal(Stage4, $"{at}.mode must be one of: {ScanModes.Names}");
        }

        var required = BooleanMember(engine, "required") ?? throw Refusal(Stage4, $"{at}.required must be true or false");

        var coverage = engine.TryGetProperty("coverage", out var found) ? found : default;
        var state = StringMember(coverage, "state");
        if (state is null || !ScanCoverageStates.Contains(state))
        {
            throw Refusal(Stage4, $"{at}.coverage.state must be one of: {ScanCoverageStates.Names}");
        }

        if (!TryFraction(coverage, "fraction", out var fraction))
        {
            throw Refusal(Stage4, $"{at}.coverage.fraction must be a number from 0 to 1");
        }

        return new ScanModuleCoverage
        {
            Id = id,
            Mode = mode,
            Required = required,
            State = state,
            Fraction = fraction,
            Reason = state == ScanCoverageStates.Complete ? null : ReasonOf(coverage),
            FindingCounts = CountFindings(engine, at),
        };
    }

    // A reason is a display token: kept when it has the shape of one, and replaced by a fixed token when it has not.
    private static string ReasonOf(JsonElement coverage)
    {
        var recorded = StringMember(coverage, "reason");
        return recorded is not null && ScanTokens.Pattern().IsMatch(recorded) ? recorded : NotRecordedReason;
    }

    private static ScanFindingCounts CountFindings(JsonElement engine, string at)
    {
        if (!engine.TryGetProperty("findings", out var findings) || findings.ValueKind != JsonValueKind.Array)
        {
            throw Refusal(Stage4, $"{at}.findings must be an array");
        }

        int critical = 0, high = 0, medium = 0, low = 0, info = 0;
        var index = 0;
        foreach (var finding in findings.EnumerateArray())
        {
            switch (StringMember(finding, "severity"))
            {
                case ScanFindingSeverities.Critical:
                    critical++;
                    break;
                case ScanFindingSeverities.High:
                    high++;
                    break;
                case ScanFindingSeverities.Medium:
                    medium++;
                    break;
                case ScanFindingSeverities.Low:
                    low++;
                    break;
                case ScanFindingSeverities.Info:
                    info++;
                    break;
                default:
                    throw Refusal(Stage4, $"{at}.findings[{index}].severity must be one of: {ScanFindingSeverities.Names}");
            }

            index++;
        }

        return new ScanFindingCounts(critical, high, medium, low, info);
    }

    private static HashSet<string> ReadRecommended(JsonElement result)
    {
        if (!result.TryGetProperty("coverage", out var coverage)
            || coverage.ValueKind != JsonValueKind.Object
            || !coverage.TryGetProperty("recommended", out var recommended)
            || recommended.ValueKind != JsonValueKind.Array)
        {
            throw Refusal(Stage4, "coverage.recommended must be an array");
        }

        if (recommended.GetArrayLength() > MaxModules)
        {
            throw Refusal(Stage4, $"coverage.recommended holds more than {MaxModules} ids");
        }

        var ids = new HashSet<string>(StringComparer.Ordinal);
        var index = 0;
        foreach (var element in recommended.EnumerateArray())
        {
            var id = element.ValueKind == JsonValueKind.String ? element.GetString() : null;
            if (id is null || !ScanTokens.Pattern().IsMatch(id))
            {
                throw Refusal(Stage4, $"coverage.recommended[{index}] must be {ModuleIdRule}");
            }

            ids.Add(id);
            index++;
        }

        return ids;
    }

    private static string? StringMember(JsonElement parent, string name) =>
        parent.ValueKind == JsonValueKind.Object && parent.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    // The two readers below are only called on an object that an earlier check has already found to be one.
    private static bool? BooleanMember(JsonElement parent, string name)
    {
        if (!parent.TryGetProperty(name, out var value))
        {
            return null;
        }

        return value.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            _ => null,
        };
    }

    private static bool TryFraction(JsonElement parent, string name, out double fraction)
    {
        fraction = 0;
        return parent.TryGetProperty(name, out var value)
            && value.ValueKind == JsonValueKind.Number
            && value.TryGetDouble(out fraction)
            && fraction is >= 0 and <= 1;
    }
}
