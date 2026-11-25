using Forge.ControlPlane.Seed;
using Xunit;

namespace Forge.ControlPlane.Tests.Seed;

/// <summary>
/// Unit tests for <see cref="CosmosSeeder"/> config resolution and prod-target refusal.
/// These cover the pure static helpers — no live Cosmos connection required.
/// </summary>
public class CosmosSeederResolutionTests
{
    [Fact]
    public void ResolveAccountName_PrefersCliArg_OverEnvAndDefault()
    {
        var (value, source) = CosmosSeeder.ResolveAccountName(argValue: "cosmos-from-arg", envValue: "cosmos-from-env");
        Assert.Equal("cosmos-from-arg", value);
        Assert.Equal(CosmosSeeder.ResolutionSource.CliArg, source);
    }

    [Fact]
    public void ResolveAccountName_UsesEnvVar_WhenArgIsNull()
    {
        var (value, source) = CosmosSeeder.ResolveAccountName(argValue: null, envValue: "cosmos-from-env");
        Assert.Equal("cosmos-from-env", value);
        Assert.Equal(CosmosSeeder.ResolutionSource.EnvVar, source);
    }

    [Fact]
    public void ResolveAccountName_UsesEnvVar_WhenArgIsWhitespace()
    {
        var (value, source) = CosmosSeeder.ResolveAccountName(argValue: "   ", envValue: "cosmos-from-env");
        Assert.Equal("cosmos-from-env", value);
        Assert.Equal(CosmosSeeder.ResolutionSource.EnvVar, source);
    }

    [Fact]
    public void ResolveAccountName_RequiresExplicitAccount_WhenArgAndEnvAreNull()
    {
        var error = Assert.Throws<InvalidOperationException>(
            () => CosmosSeeder.ResolveAccountName(argValue: null, envValue: null));

        Assert.Contains("--cosmos-account", error.Message, StringComparison.Ordinal);
        Assert.Contains("FORGE_COSMOS_ACCOUNT", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void ResolveDatabaseName_FallsBackToDefault_WhenArgAndEnvAreNull()
    {
        var (value, source) = CosmosSeeder.ResolveDatabaseName(argValue: null, envValue: null);
        Assert.Equal(CosmosSeeder.DefaultDatabaseName, value);
        Assert.Equal(CosmosSeeder.ResolutionSource.Default, source);
    }

    [Theory]
    [InlineData("cosmos-forge-prod-eastus2", "forge-control-plane")]
    [InlineData("cosmos-forge-dev-eastus2", "forge-production")]
    [InlineData("cosmos-forge-production-westus3", "forge-control-plane")]
    [InlineData("cosmos.prod.eastus2", "forge-control-plane")]
    [InlineData("prod-cosmos", "forge-control-plane")]
    [InlineData("cosmos-forge-dev-eastus2", "prod")]
    public void LooksLikeProductionTarget_MatchesProdTokens(string account, string database)
    {
        Assert.True(CosmosSeeder.LooksLikeProductionTarget(account, database),
            $"Expected '{account}' / '{database}' to be detected as production.");
    }

    [Theory]
    [InlineData("cosmos-forge-dev-eastus2", "forge-control-plane")]
    [InlineData("cosmos-forge-local-eastus2", "forge-local")]
    [InlineData("cosmos-forge-staging-eastus2", "forge-staging")]
    // The word "product" must NOT be treated as "prod" — avoid false positives.
    [InlineData("cosmos-product-catalog-dev", "forge-control-plane")]
    [InlineData("cosmos-forge-dev-eastus2", "approved-customers")]
    public void LooksLikeProductionTarget_DoesNotMatchNonProdTokens(string account, string database)
    {
        Assert.False(CosmosSeeder.LooksLikeProductionTarget(account, database),
            $"Expected '{account}' / '{database}' NOT to be detected as production.");
    }
}
