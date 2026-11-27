using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

public static class ScanTelemetryCoverageMapper
{
    public const string UnknownCellType = "unknown";

    public static DrScanCoverage? ToCoverage(
        RecordedDrill drill,
        CellType? fallbackCellType = null,
        IReadOnlyDictionary<string, ScanCellDefault>? defaults = null)
    {
        ArgumentNullException.ThrowIfNull(drill);
        if (drill.ScanModules is not { } recordedModules || recordedModules.IsDefaultOrEmpty)
        {
            return null;
        }

        var modulesById = new Dictionary<string, ScanModuleCoverage>(StringComparer.Ordinal);
        foreach (var recorded in recordedModules)
        {
            modulesById.TryAdd(recorded.Id, ToModuleCoverage(recorded));
        }

        var modules = modulesById.Values
            .OrderBy(module => module.Id, StringComparer.Ordinal)
            .ToArray();
        var cellType = CellTypeName(drill.CellType ?? fallbackCellType);
        var recommendedNotRun = cellType is null
            ? Array.Empty<string>()
            : RecommendedNotRun(modulesById.Keys, defaults);

        return new DrScanCoverage
        {
            OperationId = drill.ValidationId,
            CellType = cellType ?? UnknownCellType,
            Overall = drill.OverallResult,
            SecurityHealth = drill.SecurityHealthScore,
            Modules = modules,
            RecommendedNotRun = recommendedNotRun,
        };
    }

    internal static string? CellTypeName(CellType? cellType) => cellType switch
    {
        CellType.ValidationTwin => ScanCellTypes.ValidationTwin,
        CellType.RecoveryTwinEphemeral => ScanCellTypes.RecoveryTwinEphemeral,
        CellType.RecoveryTwinPersistent => ScanCellTypes.RecoveryTwinPersistent,
        CellType.Forensic => ScanCellTypes.Forensic,
        CellType.Analytics => ScanCellTypes.Analytics,
        _ => null,
    };

    private static ScanModuleCoverage ToModuleCoverage(RecordedScanModule module) => new()
    {
        Id = module.Id,
        Mode = module.Mode,
        Required = module.Required,
        State = module.State,
        Fraction = module.Fraction,
        Reason = ReasonOf(module),
        FindingCounts = module.FindingCounts,
    };

    private static string? ReasonOf(RecordedScanModule module) =>
        module.State == ScanCoverageStates.Complete
            ? null
            : module.Reason is { } reason && ScanTokens.Pattern().IsMatch(reason)
                ? reason
                : ScanCoverageMapper.NotRecordedReason;

    private static string[] RecommendedNotRun(
        IEnumerable<string> presentIds,
        IReadOnlyDictionary<string, ScanCellDefault>? defaults)
    {
        if (defaults is null)
        {
            return [];
        }

        var present = presentIds.ToHashSet(StringComparer.Ordinal);
        return defaults
            .Where(pair => pair.Value.Enabled && !present.Contains(pair.Key))
            .Select(pair => pair.Key)
            .Order(StringComparer.Ordinal)
            .ToArray();
    }
}
