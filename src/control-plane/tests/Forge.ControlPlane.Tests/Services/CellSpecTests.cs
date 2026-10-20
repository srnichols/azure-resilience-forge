using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The lists a CELL's region, size and pairing mode come from (Batch 10b-3 / arch-review finding CR-2). One list
/// each, so the service, the tools, the GraphQL mutations, the onboarding wizard and the demo data can't disagree
/// about what is allowed: before, the service accepted any text, and gave capacity to a region called "mars".
/// </summary>
public sealed class CellSpecTests
{
    [Fact]
    public void Regions_AreTheTwelveTheWizardOffers_WithNoDuplicates()
    {
        Assert.Equal(12, CellRegions.All.Count);
        Assert.Equal(CellRegions.All.Count, CellRegions.All.Distinct().Count());
        Assert.Equal(CellRegions.Names, string.Join(", ", CellRegions.All));
        Assert.All(CellRegions.All, region => Assert.Equal(region.ToLowerInvariant(), region));
    }

    [Fact]
    public void EveryRegion_HasAPair_ThatIsAnotherRegion_AndPairsBack()
    {
        foreach (var region in CellRegions.All)
        {
            var pair = CellRegions.PairOf(region);

            Assert.NotEqual(region, pair);
            Assert.Contains(pair, CellRegions.All);
            Assert.Equal(region, CellRegions.PairOf(pair));
        }
    }

    [Theory]
    [InlineData("eastus2", "eastus2")]
    [InlineData("EastUS2", "eastus2")]
    [InlineData("  WESTEUROPE ", "westeurope")]
    public void ARegion_IsNormalizedToLowerCase(string given, string expected) =>
        Assert.Equal(expected, CellRegions.Normalize(given));

    [Theory]
    [InlineData("mars")]
    [InlineData("westus")] // an Azure region, but not one a CELL can be placed in
    [InlineData("east us 2")]
    [InlineData("eastus2; drop")]
    public void AnUnknownRegion_IsRefused_ListingTheValidOnes(string region)
    {
        var refusal = Assert.Throws<ArgumentException>(() => CellRegions.Normalize(region, "secondaryRegion"));

        Assert.Equal("secondaryRegion", refusal.ParamName);
        Assert.Contains($"Unknown region '{region}'", refusal.Message, StringComparison.Ordinal);
        Assert.Contains(CellRegions.Names, refusal.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    public void ABlankRegion_IsRefused(string region) =>
        Assert.Throws<ArgumentException>(() => CellRegions.Normalize(region));

    [Theory]
    [InlineData("standard", "standard")]
    [InlineData("Large", "large")]
    [InlineData(" XLARGE ", "xlarge")]
    public void ASize_IsNormalizedToLowerCase(string given, string expected) =>
        Assert.Equal(expected, CellSizes.Normalize(given));

    [Theory]
    [InlineData("huge")]
    [InlineData("xl")]
    [InlineData("medium")]
    public void AnUnknownSize_IsRefused_ListingTheValidOnes(string size)
    {
        var refusal = Assert.Throws<ArgumentException>(() => CellSizes.Normalize(size));

        Assert.Equal("size", refusal.ParamName);
        Assert.Contains($"Unknown CELL size '{size}'", refusal.Message, StringComparison.Ordinal);
        Assert.Contains("standard, large, xlarge", refusal.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("warm-standby")]
    [InlineData("Active-Passive")]
    [InlineData(" active-sync ")]
    public void APairingMode_IsNormalizedToLowerCase(string given) =>
        Assert.Equal(given.Trim().ToLowerInvariant(), PairingModes.Normalize(given));

    [Theory]
    [InlineData("none")] // no pairing isn't a way to pair
    [InlineData("active-active")]
    [InlineData("warm")]
    public void AnUnknownPairingMode_IsRefused_ListingTheValidOnes(string mode)
    {
        var refusal = Assert.Throws<ArgumentException>(() => PairingModes.Normalize(mode));

        Assert.Equal("pairingMode", refusal.ParamName);
        Assert.Contains($"Unknown pairing mode '{mode}'", refusal.Message, StringComparison.Ordinal);
        Assert.Contains("warm-standby, active-passive, active-sync", refusal.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("Gold", true)]
    [InlineData("gold", true)]
    [InlineData("Gold ", true)] // Enum.TryParse trims the end, so the value still names a member
    [InlineData("Platinum", false)]
    [InlineData("99", false)] // a number that names no member, which Enum.TryParse accepts
    [InlineData("1", false)] // a number, even one that names a member
    [InlineData("-1", false)]
    [InlineData(" Gold", false)]
    [InlineData("Gold,Silver", false)] // a list, which Enum.TryParse reads as flags
    [InlineData("Bronze,Silver", false)] // a list that adds up to 1, which is Silver: the one that looks like a valid value
    [InlineData("", false)]
    [InlineData(null, false)]
    public void EnumNames_AcceptOnlyAMembersName(string? value, bool named)
    {
        Assert.Equal(named, EnumNames.TryParse<RecoveryTier>(value, out var tier));
        if (named)
        {
            Assert.Equal(RecoveryTier.Gold, tier);
        }
    }

    [Fact]
    public void EnumNames_RefuseANumberThatEnumTryParseWouldAccept()
    {
        // The reason the helper exists: the framework's parse takes a number that names nothing.
        Assert.True(Enum.TryParse<RecoveryTier>("99", out _));

        Assert.False(EnumNames.TryParse<RecoveryTier>("99", out _));
    }

    [Fact]
    public void EveryDemoScenario_UsesOnlyWhatTheServiceAccepts_AndPairsItsCellsBothWays()
    {
        var sizes = new[] { CellSizes.Standard, CellSizes.Large, CellSizes.XLarge };

        foreach (var scenario in DemoScenarios.All(DateTimeOffset.UtcNow))
        {
            var customers = scenario.Customers.Select(c => c.Id).ToHashSet();
            var cells = scenario.Cells.ToDictionary(c => c.Id);
            foreach (var cell in scenario.Cells)
            {
                Assert.True(CellRegions.All.Contains(cell.Region), $"{scenario.Id}/{cell.Id}: region '{cell.Region}'");
                Assert.True(sizes.Contains(cell.Size), $"{scenario.Id}/{cell.Id}: size '{cell.Size}'");
                Assert.True(customers.Contains(cell.CustomerId), $"{scenario.Id}/{cell.Id}: customer '{cell.CustomerId}'");

                if (cell.PairedCellId is null)
                {
                    Assert.Null(cell.PairingMode);
                    continue;
                }

                var partner = cells[cell.PairedCellId];
                Assert.Equal(cell.Id, partner.PairedCellId);
                Assert.Equal(partner.Region, cell.PairedRegion);
                Assert.Equal(PairingModes.Normalize(cell.PairingMode!), cell.PairingMode);
                Assert.Equal(cell.PairingMode, partner.PairingMode);
            }
        }
    }
}
