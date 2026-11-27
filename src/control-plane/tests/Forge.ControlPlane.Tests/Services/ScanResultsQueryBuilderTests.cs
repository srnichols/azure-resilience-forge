using System.Globalization;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

public sealed class ScanResultsQueryBuilderTests
{
    private static string Fixture(string name) => Path.Combine(RepoRoot(), "tests", "fixtures", "scan-results", "queries", name);
    internal static string RepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null && !Directory.Exists(Path.Combine(dir.FullName, ".git")) && !File.Exists(Path.Combine(dir.FullName, ".git")))
            dir = dir.Parent;
        return dir?.FullName ?? throw new InvalidOperationException("Repository root not found.");
    }

    [Fact]
    public void QueryShapesMatchGoldenFiles()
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
            Assert.Equal(File.ReadAllText(Fixture(name)), plan.Kql);
            Assert.Equal(TimeSpan.FromDays(30), plan.Lookback);
            Assert.Equal(name is "detail.kql" or "probe.kql" ? 1 : 50, plan.Limit);
        }
    }

    [Fact]
    public void HostileIdsAreRejectedWithoutEcho()
    {
        var builder = new ScanResultsQueryBuilder(new ScanResultsOptions());
        var values = File.ReadAllLines(Fixture("hostile-ids.txt"));
        Assert.True(values.Length >= 40);
        foreach (var line in values)
        {
            var value = line == "(empty)" ? "" : JsonSerializer.Deserialize<string>($"\"{line}\"")!;
            var ex = Assert.Throws<ArgumentException>(() => builder.List(new ScanResultsQuery(value, 50)));
            Assert.Equal("The identifier must contain only permitted characters and be 1 to 128 characters long.", ex.Message);
            Assert.Equal(ex.Message, Assert.Throws<ArgumentException>(() => builder.Detail(value)).Message);
        }
        foreach (var id in new[] { "a", "A1", "val-20261022-001", "a.b_c:d-e", new string('a', 128) })
        {
            Assert.Contains($"\"{id}\"", builder.Detail(id).Kql, StringComparison.Ordinal);
            Assert.Contains($"\"{id}\"", builder.List(new ScanResultsQuery(id, 50)).Kql, StringComparison.Ordinal);
        }
    }

    [Fact]
    public void BoundsAreCultureIndependent()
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
                    var plan = builder.List(new ScanResultsQuery(null, requested));
                    Assert.Equal(expected, plan.Limit);
                    Assert.Contains($"| top {expected.ToString(CultureInfo.InvariantCulture)} by", plan.Kql, StringComparison.Ordinal);
                    Assert.Equal(TimeSpan.FromDays(90), plan.Lookback);
                }
                Assert.Equal(TimeSpan.FromDays(1), new ScanResultsQueryBuilder(new ScanResultsOptions { LookbackDays = 0 }).Probe().Lookback);
            }
        }
        finally { CultureInfo.CurrentCulture = original; }
    }
}
