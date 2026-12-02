using System.Globalization;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The stage plans of the results reader: the same table, de-duplication and id rules as the four
/// plans of the scan listing, a projection that adds the columns of the stage modules and of the measured recovery, and golden files of their own
/// under <c>tests/stage-surfaces/fixtures/queries</c>. The four plans that exist stay equal to their golden files.
/// </summary>
public sealed class ScanResultsQueryBuilderStageTests
{
    private const string HostileIdMessage = "The identifier must contain only permitted characters and be 1 to 128 characters long.";

    private static string StageFixture(string name) => Path.Combine(StageFixtures.Root, "queries", name);

    private static string ScanFixture(string name) => Path.Combine(ScanResultsQueryBuilderTests.RepoRoot(), "tests", "fixtures", "scan-results", "queries", name);

    // The golden files are checked out with the line ending of the machine and the builder writes the one of the machine it runs on.
    private static string Lf(string text) => text.Replace("\r\n", "\n", StringComparison.Ordinal);

    [Fact]
    public void StagePlans_MatchTheirGoldenFiles()
    {
        var builder = new ScanResultsQueryBuilder(new ScanResultsOptions());
        var plans = new Dictionary<string, (ScanResultsQueryPlan Plan, int Limit)>
        {
            ["stage-list.kql"] = (builder.StageList(new ScanResultsQuery(null, 50)), 50),
            ["stage-list-cell.kql"] = (builder.StageList(new ScanResultsQuery("vtwin-dev-001", 50)), 50),
            ["stage-detail.kql"] = (builder.StageDetail("val-20260418-abc"), 1),
        };

        foreach (var (name, (plan, limit)) in plans)
        {
            Assert.Equal(Lf(File.ReadAllText(StageFixture(name))), Lf(plan.Kql));
            Assert.Equal(TimeSpan.FromDays(30), plan.Lookback);
            Assert.Equal(limit, plan.Limit);
        }
    }

    [Fact]
    public void TheFourPlansOfPhase12G_StillEqualTheirGoldenFiles()
    {
        var builder = new ScanResultsQueryBuilder(new ScanResultsOptions());
        var plans = new Dictionary<string, ScanResultsQueryPlan>
        {
            ["list.kql"] = builder.List(new ScanResultsQuery(null, 50)),
            ["list-cell.kql"] = builder.List(new ScanResultsQuery("vtwin-dev-001", 50)),
            ["detail.kql"] = builder.Detail("val-20260418-abc"),
            ["probe.kql"] = builder.Probe(),
        };

        foreach (var (name, plan) in plans)
        {
            Assert.Equal(Lf(File.ReadAllText(ScanFixture(name))), Lf(plan.Kql));
        }
    }

    [Fact]
    public void StagePlans_FollowTheRulesOfTheResultsFeed()
    {
        var builder = new ScanResultsQueryBuilder(new ScanResultsOptions());
        var scanList = Lf(builder.List(new ScanResultsQuery("vtwin-dev-001", 50)).Kql);
        var stageList = Lf(builder.StageList(new ScanResultsQuery("vtwin-dev-001", 50)).Kql);
        var lines = stageList.Split('\n', StringSplitOptions.RemoveEmptyEntries);

        // A constant table, never configuration or request text.
        Assert.Equal("BCDRValidationResult_CL", lines[0]);

        // The time bound is the timespan of the API call, so no line of the text bounds the time.
        Assert.DoesNotContain("ago(", stageList, StringComparison.Ordinal);
        Assert.DoesNotContain("| where TimeGenerated", stageList, StringComparison.Ordinal);

        // De-duplicated by ValidationId, then limited, then projected, exactly as the scan plans are.
        Assert.Contains("| summarize arg_max(TimeGenerated, *) by ValidationId", lines);
        Assert.Contains("| top 50 by TimeGenerated desc", lines);

        // The projection is the scan projection with the four new columns, each through column_ifexists, so a row written before them still reads.
        var stageProjection = lines[^1];
        var scanProjection = scanList.Split('\n', StringSplitOptions.RemoveEmptyEntries)[^1];
        Assert.StartsWith(scanProjection + ", ", stageProjection, StringComparison.Ordinal);
        foreach (var column in new[] { "StageModuleResults", "MeasuredRto", "MeasuredRpo", "ScoreVersion" })
        {
            Assert.Contains($", {column} = column_ifexists(\"{column}\", ", stageProjection, StringComparison.Ordinal);
        }

        // Outside the projection the only string literal is the id the caller gave, written once.
        Assert.Equal(2, lines[..^1].Sum(line => line.Count(character => character == '"')));
        Assert.Contains("| where CellId == \"vtwin-dev-001\"", lines);
    }

    [Fact]
    public void HostileIds_AreRejectedByTheStagePlansWithoutEcho()
    {
        var builder = new ScanResultsQueryBuilder(new ScanResultsOptions());
        var lines = File.ReadAllLines(ScanFixture("hostile-ids.txt"));

        // The corpus belongs to the scan listing tests and its size is never pinned here: every string it holds must be refused.
        Assert.NotEmpty(lines);
        foreach (var line in lines)
        {
            var value = line == "(empty)" ? string.Empty : JsonSerializer.Deserialize<string>($"\"{line}\"")!;
            Assert.Equal(HostileIdMessage, Assert.Throws<ArgumentException>(() => builder.StageList(new ScanResultsQuery(value, 50))).Message);
            Assert.Equal(HostileIdMessage, Assert.Throws<ArgumentException>(() => builder.StageDetail(value)).Message);
        }

        foreach (var id in new[] { "a", "A1", "val-20261022-001", "a.b_c:d-e", new string('a', 128) })
        {
            Assert.Contains($"\"{id}\"", builder.StageDetail(id).Kql, StringComparison.Ordinal);
            Assert.Contains($"\"{id}\"", builder.StageList(new ScanResultsQuery(id, 50)).Kql, StringComparison.Ordinal);
        }
    }

    [Fact]
    public void StageBounds_AreTheOnesOfThePlansOfPhase12G()
    {
        var original = CultureInfo.CurrentCulture;
        try
        {
            foreach (var culture in new[] { CultureInfo.InvariantCulture, CultureInfo.GetCultureInfo("ar-SA") })
            {
                CultureInfo.CurrentCulture = culture;
                var builder = new ScanResultsQueryBuilder(new ScanResultsOptions { MaxRows = 100, LookbackDays = 100 });
                foreach (var (requested, expected) in new[] { (500, 100), (0, 1), (-5, 1), (50, 50) })
                {
                    var plan = builder.StageList(new ScanResultsQuery(null, requested));
                    Assert.Equal(expected, plan.Limit);
                    Assert.Contains($"| top {expected.ToString(CultureInfo.InvariantCulture)} by", plan.Kql, StringComparison.Ordinal);
                    Assert.Equal(TimeSpan.FromDays(90), plan.Lookback);
                }

                Assert.Equal(1, builder.StageDetail("val-1").Limit);
            }
        }
        finally
        {
            CultureInfo.CurrentCulture = original;
        }
    }

    [Fact]
    public void StageAndRecordedPlans_NeverShareACacheKey()
    {
        var builder = new ScanResultsQueryBuilder(new ScanResultsOptions());

        Assert.NotEqual(builder.List(new ScanResultsQuery(null, 50)), builder.StageList(new ScanResultsQuery(null, 50)));
        Assert.NotEqual(builder.Detail("val-1"), builder.StageDetail("val-1"));
    }
}
