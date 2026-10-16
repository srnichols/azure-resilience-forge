using System.Text.RegularExpressions;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The status and key strings that have constants (<c>PluginStatus</c>, <c>CleanRoomStatus</c>, <c>WorkflowStepStatus</c>,
/// <c>WorkflowStatus</c> and <c>PartnerKeys</c>) are typed once, in those classes (Batch 10c-3a / clean-code finding
/// CC-6, and the architecture Temper Guard on hand-typed values from a small set). A literal typed anywhere else drifts
/// silently: this scans the app's source, so the next one is a failing test with its file and line instead of a review
/// comment. Only words that mean one of these values wherever they stand alone in a string are listed; a word that is
/// also ordinary text ("error", "completed", "active") is left to review.
/// </summary>
public sealed class NoHandTypedStatusValuesTests
{
    private static readonly string[] Words =
    [
        "healthy", "degraded", "failed", "restarting",
        "attesting", "attested", "attestation-failed", "activating",
        "skipped-dry-run", "region-full", "no-drift", "existing-cell",
        "litware", "tailspin", "proseware", "wingtip",
    ];

    // The files that define them (PlatformHealthStatus is the platform's overall health, a different set that shares
    // the words "healthy" and "degraded").
    private static readonly string[] Homes =
    [
        "PluginStatus.cs", "CleanRoomStatus.cs", "PartnerKeys.cs", "WorkflowStepStatus.cs", "WorkflowStatus.cs", "PlatformHealthStatus.cs",
    ];

    [Fact]
    public void TheStatusValues_AreTypedOnceInTheirConstants_AndUsedEverywhereElse()
    {
        var root = Path.Combine(AppContext.BaseDirectory, "Source");
        Assert.True(Directory.Exists(root), $"The app's source wasn't copied next to the tests ({root}); see the Source item in the test project.");
        var literal = new Regex("\"(" + string.Join("|", Words.Select(Regex.Escape)) + ")\"", RegexOptions.CultureInvariant);

        var offenders = new List<string>();
        var scanned = 0;
        foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)
                     .Where(f => f.EndsWith(".cs", StringComparison.Ordinal) || f.EndsWith(".razor", StringComparison.Ordinal))
                     .Where(f => !Homes.Contains(Path.GetFileName(f))))
        {
            scanned++;
            var lines = File.ReadAllLines(file);
            for (var i = 0; i < lines.Length; i++)
            {
                var line = lines[i].TrimStart();
                if (!line.StartsWith("//", StringComparison.Ordinal) && literal.IsMatch(line))
                {
                    offenders.Add($"{Path.GetRelativePath(root, file)}:{i + 1}: {line}");
                }
            }
        }

        Assert.True(scanned > 100, $"Only {scanned} source files were scanned; the source item of the test project is broken.");
        Assert.True(offenders.Count == 0, "Use the constants (PluginStatus, CleanRoomStatus, WorkflowStepStatus, WorkflowStatus, PartnerKeys) instead of typing the value:" + Environment.NewLine + string.Join(Environment.NewLine, offenders));
    }
}
