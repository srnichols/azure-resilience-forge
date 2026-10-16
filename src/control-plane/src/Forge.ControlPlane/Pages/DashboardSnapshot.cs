using Forge.ControlPlane.Branding;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Pages;

/// <summary>
/// What the dashboard shows. Prerendering builds it, and [PersistentState] hands it to the
/// interactive render, so the page loads its data once and doesn't flash back to a spinner.
/// Persisted state travels back in the message that starts the circuit, which SignalR caps
/// at 32 KB (dotnet/aspnetcore#65101), so nothing here grows with the number of CELLs:
/// counts, two distributions over small enums, and at most <see cref="MaxAlerts"/> alerts.
/// </summary>
public sealed record DashboardSnapshot(
    int CustomerCount,
    int CellCount,
    IReadOnlyList<CellTypeCount> CellsByType,
    IReadOnlyList<ChartSlice> HealthDistribution,
    IReadOnlyList<DashboardAlert> Alerts,
    int MoreAlerts)
{
    /// <summary>The most alerts the dashboard lists; the rest are counted in <see cref="MoreAlerts"/>.</summary>
    public const int MaxAlerts = 10;

    /// <summary>Summarizes the fleet: failed CELLs alert before degraded ones.</summary>
    public static DashboardSnapshot From(IReadOnlyCollection<Customer> customers, IReadOnlyCollection<Cell> cells)
    {
        ArgumentNullException.ThrowIfNull(customers);
        ArgumentNullException.ThrowIfNull(cells);

        var alerts = cells.Where(c => c.Status == CellStatus.Failed)
            .Select(c => new DashboardAlert(c.Id, c.Region, IsFailed: true))
            .Concat(cells.Where(c => c.Status == CellStatus.Degraded)
                .Select(c => new DashboardAlert(c.Id, c.Region, IsFailed: false)))
            .ToList();

        return new DashboardSnapshot(
            customers.Count,
            cells.Count,
            [.. cells.GroupBy(c => c.Type).Select(g => new CellTypeCount(g.Key, g.Count()))],
            [.. cells.GroupBy(c => HealthLabel(c.Status)).Select(g => new ChartSlice(g.Key, g.Count()))],
            [.. alerts.Take(MaxAlerts)],
            Math.Max(0, alerts.Count - MaxAlerts));
    }

    private const string HealthyLabel = "Healthy";
    private const string DegradedLabel = "Degraded";
    private const string FailedLabel = "Failed";

    private static string HealthLabel(CellStatus status) => status switch
    {
        CellStatus.Active => HealthyLabel,
        CellStatus.Degraded => DegradedLabel,
        CellStatus.Failed => FailedLabel,
        _ => "Other",
    };

    /// <summary>
    /// The colour of a health slice, by what the slice says. A chart takes its colours in slice order, and the slices come
    /// out in the order the fleet's CELLs list their statuses, so a colour list of its own would put Healthy in amber
    /// whenever a degraded CELL happens to be listed first.
    /// </summary>
    public static string HealthColor(string label) => label switch
    {
        HealthyLabel => StatusColors.Success,
        DegradedLabel => StatusColors.Warning,
        FailedLabel => StatusColors.Error,
        _ => StatusColors.Neutral,
    };
}

/// <summary>How many CELLs of one type there are.</summary>
public sealed record CellTypeCount(CellType Type, int Count);

/// <summary>A slice of a donut chart: the health or the type distribution.</summary>
public sealed record ChartSlice(string Label, int Count);

/// <summary>A failed or degraded CELL.</summary>
public sealed record DashboardAlert(string CellId, string Region, bool IsFailed);
