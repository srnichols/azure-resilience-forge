using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Settings for the optional recorded-drill feed.</summary>
public sealed class ScanResultsOptions
{
    public const string SectionName = "ScanResults";
    public string Source { get; set; } = string.Empty;
    public string WorkspaceId { get; set; } = string.Empty;
    public int LookbackDays { get; set; } = 30;
    public int MaxRows { get; set; } = 50;
    public int QueryTimeoutSeconds { get; set; } = 30;
    public int CacheSeconds { get; set; } = 30;
    public int MaxConcurrentQueries { get; set; } = 4;

    public string ResolveSource(bool demoMode)
    {
        var source = Source?.Trim() ?? string.Empty;
        if (source.Length != 0
            && !source.Equals(ScanResultsSources.Demo, StringComparison.OrdinalIgnoreCase)
            && !source.Equals(ScanResultsSources.Workspace, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException("ScanResults:Source must be empty, 'demo' or 'workspace'.");
        }

        CheckRange(nameof(LookbackDays), LookbackDays, 1, 90);
        CheckRange(nameof(MaxRows), MaxRows, 1, 100);
        CheckRange(nameof(QueryTimeoutSeconds), QueryTimeoutSeconds, 5, 120);
        CheckRange(nameof(CacheSeconds), CacheSeconds, 0, 300);
        CheckRange(nameof(MaxConcurrentQueries), MaxConcurrentQueries, 1, 8);

        if (demoMode)
        {
            if (source.Equals(ScanResultsSources.Workspace, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("ScanResults:Source 'workspace' can't be used while Forge:DemoMode is on. Turn demo mode off, or leave ScanResults:Source empty.");
            return ScanResultsSources.Demo;
        }

        if (source.Equals(ScanResultsSources.Demo, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("ScanResults:Source 'demo' needs Forge:DemoMode. Turn demo mode on, or use 'workspace'.");
        if (source.Length == 0 && string.IsNullOrWhiteSpace(WorkspaceId))
            return ScanResultsSources.Unconfigured;
        if (!Guid.TryParse(WorkspaceId, out _))
            throw new InvalidOperationException("ScanResults:WorkspaceId must be the workspace ID (a GUID) when ScanResults:Source is 'workspace'.");
        return ScanResultsSources.Workspace;
    }

    private static void CheckRange(string name, int value, int min, int max)
    {
        if (value < min || value > max)
            throw new InvalidOperationException($"ScanResults:{name} must be between {min} and {max}.");
    }
}
