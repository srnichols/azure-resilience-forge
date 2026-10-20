using System.Text.RegularExpressions;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Which words of an exception a caller may read is decided in one place, <c>ServiceErrors.MessageOf</c> (open item
/// oi-error-text-polish): a refusal's own words without the framework's additions, and for anything else a fixed
/// message, because its text can carry endpoints and other internals. A surface that reads <c>exception.Message</c>
/// itself skips both rules, which is how MCP, GraphQL, the HTTP API, the workflows and the portal had each shown the
/// framework's "(Parameter 'x')". This scans the app's source, so the next one is a failing test with its file and line
/// instead of a review comment. Writing the exception to the log is unaffected: the log takes the exception itself.
/// </summary>
public sealed class ExceptionTextSourceTests
{
    private static readonly Regex ReadsAnExceptionsText = new(@"\b(ex|exception)\.Message\b", RegexOptions.CultureInvariant);

    // ServiceErrors picks what may be shown; ArgumentRefusalText cleans an argument exception's text for it.
    private static readonly string[] Homes = ["ServiceErrors.cs", "ArgumentRefusalText.cs"];

    [Fact]
    public void OnlyServiceErrors_ReadsTheTextOfAnException()
    {
        var root = Path.Combine(AppContext.BaseDirectory, "Source");
        Assert.True(Directory.Exists(root), $"The app's source wasn't copied next to the tests ({root}); see the Source item in the test project.");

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
                if (!line.StartsWith("//", StringComparison.Ordinal) && ReadsAnExceptionsText.IsMatch(line))
                {
                    offenders.Add($"{Path.GetRelativePath(root, file)}:{i + 1}: {line}");
                }
            }
        }

        Assert.True(scanned > 100, $"Only {scanned} source files were scanned; the source item of the test project is broken.");
        Assert.True(offenders.Count == 0, "Show an exception's text through ServiceErrors.MessageOf (or ServiceErrors.Describe), not exception.Message:" + Environment.NewLine + string.Join(Environment.NewLine, offenders));
    }
}
