using System.Globalization;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>A bounded query and its API time range.</summary>
public sealed record ScanResultsQueryPlan(string Kql, TimeSpan Lookback, int Limit);

/// <summary>Builds only the approved recorded-drill query shapes.</summary>
public sealed partial class ScanResultsQueryBuilder
{
    private const string Table = "BCDRValidationResult_CL";
    private const string Projection = "| project TimeGenerated, CellId, CustomerId, ValidationId, OverallResult, RTOActualSeconds, RTOTargetSeconds, RPOActualSeconds, RPOTargetSeconds, RTOMet, RPOMet, SmokeTestResults, ConfidenceScore, DataHealthScore, InfraHealthScore, RecoveryHealthScore, SecurityHealthScore, ScanEngineResults = column_ifexists(\"ScanEngineResults\", dynamic(null))";
    private readonly int maxRows;
    private readonly TimeSpan lookback;

    public ScanResultsQueryBuilder(ScanResultsOptions options)
    {
        ArgumentNullException.ThrowIfNull(options);
        maxRows = Math.Clamp(options.MaxRows, 1, 100);
        lookback = TimeSpan.FromDays(Math.Clamp(options.LookbackDays, 1, 90));
    }

    [GeneratedRegex(@"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z", RegexOptions.CultureInvariant)]
    private static partial Regex IdPattern();

    internal static bool IsValidId(string? id) => id is not null && IdPattern().IsMatch(id);

    public ScanResultsQueryPlan List(ScanResultsQuery query)
    {
        ArgumentNullException.ThrowIfNull(query);
        return Build(query.CellId is null ? null : Filter("CellId", query.CellId), query.Limit);
    }

    public ScanResultsQueryPlan Detail(string validationId) => Build(Filter("ValidationId", validationId), 1);
    public ScanResultsQueryPlan Probe() => Build(null, 1);

    /// <summary>
    /// The plan of the list with the stage columns: the plan of <see cref="List"/> in every rule (constant table, the lookback as the
    /// API time range, de-duplication by validation id, the id allow-list), with the four stage columns added to its projection, each through
    /// <c>column_ifexists</c> so a row written before them still reads.
    /// </summary>
    /// <param name="query">An optional CELL and a limit.</param>
    public ScanResultsQueryPlan StageList(ScanResultsQuery query) => WithStageColumns(List(query));

    /// <summary>The plan of the detail with the stage columns: the plan of <see cref="Detail"/> with the same four columns added.</summary>
    /// <param name="validationId">The validation id.</param>
    public ScanResultsQueryPlan StageDetail(string validationId) => WithStageColumns(Detail(validationId));

    // The only text this adds is the projection constant below, so nothing a caller gave can reach it; the plan differs from the plan of the scan listing
    // in its text and so is never the cache key of one.
    private const string StageProjection = Projection + ", StageModuleResults = column_ifexists(\"StageModuleResults\", dynamic(null)), MeasuredRto = column_ifexists(\"MeasuredRto\", dynamic(null)), MeasuredRpo = column_ifexists(\"MeasuredRpo\", dynamic(null)), ScoreVersion = column_ifexists(\"ScoreVersion\", \"\")";

    private static ScanResultsQueryPlan WithStageColumns(ScanResultsQueryPlan plan) =>
        plan with { Kql = plan.Kql.Replace(Projection, StageProjection, StringComparison.Ordinal) };

    private static string Filter(string column, string? id)
    {
        if (!IsValidId(id)) throw new ArgumentException("The identifier must contain only permitted characters and be 1 to 128 characters long.");
        return $"| where {column} == \"{id}\"{Environment.NewLine}";
    }

    private ScanResultsQueryPlan Build(string? filter, int requested)
    {
        var limit = Math.Clamp(requested, 1, maxRows);
        var newLine = Environment.NewLine;
        var text = $"{Table}{newLine}{filter}| summarize arg_max(TimeGenerated, *) by ValidationId{newLine}| top {limit.ToString(CultureInfo.InvariantCulture)} by TimeGenerated desc{newLine}{Projection}{newLine}";
        return new ScanResultsQueryPlan(text, lookback, limit);
    }
}
