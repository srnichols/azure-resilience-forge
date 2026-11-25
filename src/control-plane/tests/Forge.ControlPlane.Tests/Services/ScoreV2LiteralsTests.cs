using System.Reflection;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Models;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The words of the score definition (stages, dimensions, coverage states, verdicts, overall results, grades, severities,
/// engines and the rest of the <c>Score*</c> constants classes of <c>Models/ScoreModels.cs</c>) are typed once, in that file,
/// and used everywhere else, in the pattern of <see cref="NoHandTypedStatusValuesTests"/>: a literal typed anywhere else
/// drifts silently, and this scans the app's source, so the next one is a failing test with its file and line. The engine,
/// the input source, the simulated source, the service and the options are scanned. Comment lines are skipped.
/// </summary>
public sealed class ScoreV2LiteralsTests
{
    private static readonly string[] Scanned =
    [
        "Services/ScoreV2.cs",
        "Services/IScoreInputSource.cs",
        "Services/SimulatedScoreInputSource.cs",
        "Services/DrValidationService.cs",
        "ForgeScoringOptions.cs",
    ];

    private static string SourceRoot => Path.Combine(AppContext.BaseDirectory, "Source");

    /// <summary>Every <c>const string</c> of every public static class <c>Score*</c> in <c>Forge.ControlPlane.Models</c>.</summary>
    private static List<string> ScoreWords() =>
        typeof(ScoreStages).Assembly.GetTypes()
            .Where(type => type.Namespace == typeof(ScoreStages).Namespace && type.IsPublic && type.IsAbstract && type.IsSealed && type.Name.StartsWith("Score", StringComparison.Ordinal))
            .SelectMany(type => type.GetFields(BindingFlags.Public | BindingFlags.Static | BindingFlags.FlattenHierarchy))
            .Where(field => field is { IsLiteral: true, IsInitOnly: false } && field.FieldType == typeof(string))
            .Select(field => (string)field.GetRawConstantValue()!)
            .Distinct(StringComparer.Ordinal)
            .OrderBy(word => word, StringComparer.Ordinal)
            .ToList();

    private static Regex LiteralOf(IEnumerable<string> words) =>
        new("\"(" + string.Join("|", words.Select(Regex.Escape)) + ")\"", RegexOptions.CultureInvariant);

    private static List<string> Offenders(string name, IEnumerable<string> lines, Regex literal)
    {
        var offenders = new List<string>();
        var number = 0;
        foreach (var line in lines)
        {
            number++;
            var trimmed = line.TrimStart();
            if (!trimmed.StartsWith("//", StringComparison.Ordinal) && literal.IsMatch(trimmed))
            {
                offenders.Add($"{name}:{number}: {trimmed}");
            }
        }

        return offenders;
    }

    [Fact]
    public void TheScoreWords_AreTypedOnceInTheirConstants_AndUsedEverywhereElse()
    {
        Assert.True(Directory.Exists(SourceRoot), $"The app's source wasn't copied next to the tests ({SourceRoot}); see the Source item in the test project.");
        var literal = LiteralOf(ScoreWords());

        var offenders = new List<string>();
        var found = 0;
        foreach (var relative in Scanned)
        {
            var path = Path.Combine(SourceRoot, relative);
            Assert.True(File.Exists(path), $"{relative} was not found in the copied source; the scan would pass without reading it.");
            found++;
            offenders.AddRange(Offenders(relative, File.ReadAllLines(path), literal));
        }

        Assert.Equal(Scanned.Length, found);
        Assert.True(offenders.Count == 0, "Use the constants of Models/ScoreModels.cs instead of typing the word:" + Environment.NewLine + string.Join(Environment.NewLine, offenders));
    }

    [Fact]
    public void TheScoreWords_AreTheValuesOfTheConstantsClasses_AndIncludeEveryWordOfTheDefinition()
    {
        var words = ScoreWords();

        // The eight classes of the plan and the rest: a class that lost its words would shrink the scan without a failure.
        foreach (var word in new[] { "restore", "dataHealth", "complete", "met", "pass", "Excellent", "critical", "interim", "v2", "gate", "rto", "module", "forge-timer", "wara-benchmark", "incomplete:<module>", "drill", "2.0", "not-measured", "exact" })
        {
            Assert.Contains(word, words);
        }

        Assert.True(words.Count >= 60, $"Only {words.Count} words were found.");
    }

    [Fact]
    public void TheScan_FindsAPlantedWord_AndSkipsCommentsAndLongerWords()
    {
        var literal = LiteralOf(["met", "scan"]);

        var found = Offenders(
            "planted.cs",
            [
                "var verdict = \"met\";",
                "    // \"met\" in a comment",
                "/// <summary>\"scan\" in a doc comment</summary>",
                "var other = \"metric\";",
                "var upper = \"Met\";",
                "Run(\"scan\", 1);",
            ],
            literal);

        Assert.Equal(["planted.cs:1: var verdict = \"met\";", "planted.cs:6: Run(\"scan\", 1);"], found);
    }

    [Fact]
    public void TheScoringFiles_NeitherReferenceNorDuplicateTheLegacyResultsReader()
    {
        // public contract: IScoreInputSource serves simulated demo operations only and is never connected to the one results reader.
        foreach (var relative in new[] { "Services/ScoreV2.cs", "Services/IScoreInputSource.cs", "Services/SimulatedScoreInputSource.cs", "ForgeScoringOptions.cs" })
        {
            var path = Path.Combine(SourceRoot, relative);
            Assert.True(File.Exists(path), $"{relative} was not found in the copied source.");
            var text = File.ReadAllText(path);
            Assert.DoesNotContain("ScanResultsReader", text, StringComparison.Ordinal);
            Assert.DoesNotContain("IScanResults", text, StringComparison.Ordinal);
        }
    }
}
