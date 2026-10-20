using System.Text.RegularExpressions;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The status colour tokens are named once, in <c>StatusColors</c> (Batch 10c-3b / clean-code finding CC-6), and a page
/// asks it for the colour of a status. This scans the app's source (copied next to the tests by the test project) for a
/// token typed as a whole string, such as <c>BackgroundColor="var(--status-error)"</c> or <c>"var(--status-info)"</c> in
/// code, and fails with the file and line. CSS inside a <c>style</c> attribute (<c>style="color: var(--status-error)"</c>)
/// is CSS, not a mapping, and is left alone.
/// </summary>
public sealed class NoHandTypedStatusColorsTests
{
    private static readonly Regex WholeToken = new("\"var\\(--status-[a-z]+\\)\"", RegexOptions.CultureInvariant);

    [Fact]
    public void TheStatusColourTokens_AreNamedOnceInStatusColors_AndUsedEverywhereElse()
    {
        var root = Path.Combine(AppContext.BaseDirectory, "Source");
        Assert.True(Directory.Exists(root), $"The app's source wasn't copied next to the tests ({root}); see the Source item in the test project.");

        var offenders = new List<string>();
        var scanned = 0;
        foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)
                     .Where(f => f.EndsWith(".cs", StringComparison.Ordinal) || f.EndsWith(".razor", StringComparison.Ordinal))
                     .Where(f => Path.GetFileName(f) != "StatusColors.cs"))
        {
            scanned++;
            var lines = File.ReadAllLines(file);
            for (var i = 0; i < lines.Length; i++)
            {
                var line = lines[i].TrimStart();
                if (!line.StartsWith("//", StringComparison.Ordinal) && WholeToken.IsMatch(line))
                {
                    offenders.Add($"{Path.GetRelativePath(root, file)}:{i + 1}: {line}");
                }
            }
        }

        Assert.True(scanned > 100, $"Only {scanned} source files were scanned; the source item of the test project is broken.");
        Assert.True(offenders.Count == 0, "Use StatusColors (a constant, or the rule for the status) instead of typing the token:" + Environment.NewLine + string.Join(Environment.NewLine, offenders));
    }
}
