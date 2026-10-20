using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// What <see cref="CellService"/> accepts (Batch 10b-3 / arch-review finding CR-2). It used to take any text as a
/// region or a size, invent capacity for a region that doesn't exist, and create a CELL for a customer that doesn't
/// exist. It now checks each against what is known, and says what was wrong.
/// </summary>
public sealed class CellServiceValidationTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ── region, size and type ──────────────────────────────────────────────

    [Theory]
    [InlineData("mars")]
    [InlineData("westus")]
    [InlineData("")]
    public async Task Create_RefusesAnUnknownRegion_AndUsesNoCapacity(string region)
    {
        var cells = new CellService(TimeProvider.System);

        await Assert.ThrowsAsync<ArgumentException>(() => cells.CreateAsync("cust-1", region, CellType.ValidationTwin, "standard", Ct));

        Assert.Empty(await cells.ListAsync(ct: Ct));
    }

    [Theory]
    [InlineData("huge")]
    [InlineData("")]
    public async Task Create_RefusesAnUnknownSize(string size)
    {
        var cells = new CellService(TimeProvider.System);

        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, size, Ct));

        Assert.Equal("size", refusal.ParamName);
        Assert.Empty(await cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Create_RefusesATypeThatNamesNoMember()
    {
        var cells = new CellService(TimeProvider.System);

        // A number in a tool call binds to any CellType value, defined or not.
        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => cells.CreateAsync("cust-1", "eastus2", (CellType)99, "standard", Ct));

        Assert.Equal("type", refusal.ParamName);
        Assert.Contains("RecoveryTwinPersistent", refusal.Message, StringComparison.Ordinal);
        Assert.Empty(await cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Create_StoresTheRegionAndSizeInLowerCase_AndCountsThemInOneBucket()
    {
        var cells = new CellService(TimeProvider.System);

        var first = await cells.CreateAsync("cust-1", "EastUS2", CellType.ValidationTwin, "XLarge", Ct);
        var second = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        Assert.Equal(("eastus2", "xlarge"), (first.Region, first.Size));
        Assert.Equal("eastus2", second.Region);
        var capacity = await cells.GetCapacityAsync("EASTUS2", Ct);
        Assert.Equal((2, "eastus2"), (capacity.Used, capacity.Region));
    }

    // ── capacity ───────────────────────────────────────────────────────────

    [Fact]
    public async Task Capacity_OfARegionThatDoesntExist_IsRefused_NotInvented()
    {
        var cells = new CellService(TimeProvider.System);

        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => cells.GetCapacityAsync("mars", Ct));

        Assert.Equal("region", refusal.ParamName);
        Assert.Contains(CellRegions.Names, refusal.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task Capacity_OfEveryListedRegion_IsTheDefaultWhenNothingIsInIt()
    {
        var cells = new CellService(TimeProvider.System);

        foreach (var region in CellRegions.All)
        {
            var capacity = await cells.GetCapacityAsync(region, Ct);

            Assert.Equal((region, 50, 0), (capacity.Region, capacity.Available, capacity.Used));
        }
    }

    // ── assign ─────────────────────────────────────────────────────────────

    [Theory]
    [InlineData("mars")]
    [InlineData("westus")]
    public async Task Assign_RefusesAnUnknownRegion(string region)
    {
        var cells = new CellService(TimeProvider.System);

        await Assert.ThrowsAsync<ArgumentException>(() => cells.AssignAsync("cust-1", region, "gold", Ct));

        Assert.Empty(await cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Assign_WhenTheRegionIsFull_PlacesTheCellInItsPair()
    {
        var cells = new CellService(TimeProvider.System);
        for (var i = 0; i < 50; i++)
        {
            await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        }

        var assigned = await cells.AssignAsync("cust-2", "EastUS2", "silver", Ct);

        Assert.Equal(CellRegions.PairOf("eastus2"), assigned.Region);
        Assert.Equal(50, (await cells.GetCapacityAsync("eastus2", Ct)).Used);
    }

    [Fact]
    public async Task Assign_BuildsTheCellFromTheTier()
    {
        var cells = new CellService(TimeProvider.System);

        var gold = await cells.AssignAsync("cust-1", "eastus2", "Gold", Ct);
        var bronze = await cells.AssignAsync("cust-1", "eastus2", "bronze", Ct);

        Assert.Equal((CellType.RecoveryTwinPersistent, CellSizes.Large), (gold.Type, gold.Size));
        Assert.Equal((CellType.ValidationTwin, CellSizes.Standard), (bronze.Type, bronze.Size));
    }

    // ── pairing ────────────────────────────────────────────────────────────

    [Fact]
    public async Task Pair_RecordsTheModeOnBothCells_AndReportsIt()
    {
        var cells = new CellService(TimeProvider.System);
        var primary = await cells.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);

        var secondary = await cells.PairAsync(primary.Id, "WestUS3", "Active-Sync", Ct);

        Assert.Equal(("westus3", PairingModes.ActiveSync, primary.Id), (secondary.Region, secondary.PairingMode, secondary.PairedCellId));
        var updatedPrimary = await cells.GetByIdAsync(primary.Id, Ct);
        Assert.Equal((secondary.Id, "westus3", PairingModes.ActiveSync), (updatedPrimary!.PairedCellId, updatedPrimary.PairedRegion, updatedPrimary.PairingMode));
        var status = System.Text.Json.JsonSerializer.SerializeToElement(await cells.GetPairStatusAsync(primary.Id, Ct));
        Assert.Equal(PairingModes.ActiveSync, status.GetProperty("PairingMode").GetString());
    }

    [Theory]
    [InlineData("none")]
    [InlineData("active-active")]
    [InlineData("")]
    public async Task Pair_RefusesAnUnknownMode_BeforeChangingAnything(string mode)
    {
        var cells = new CellService(TimeProvider.System);
        var primary = await cells.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);

        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => cells.PairAsync(primary.Id, "westus3", mode, Ct));

        Assert.Equal("pairingMode", refusal.ParamName);
        Assert.Null((await cells.GetByIdAsync(primary.Id, Ct))!.PairedCellId);
        Assert.Single(await cells.ListAsync(ct: Ct));
        Assert.Equal(0, (await cells.GetCapacityAsync("westus3", Ct)).Used);
    }

    [Fact]
    public async Task Pair_RefusesAnUnknownSecondaryRegion_AndTheSameRegionInAnyCase()
    {
        var cells = new CellService(TimeProvider.System);
        var primary = await cells.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinPersistent, "standard", Ct);

        var unknown = await Assert.ThrowsAsync<ArgumentException>(() => cells.PairAsync(primary.Id, "mars", PairingModes.WarmStandby, Ct));
        var same = await Assert.ThrowsAsync<ArgumentException>(() => cells.PairAsync(primary.Id, "EASTUS2", PairingModes.WarmStandby, Ct));

        Assert.Equal("secondaryRegion", unknown.ParamName);
        Assert.Contains("must differ", same.Message, StringComparison.Ordinal);
        Assert.Single(await cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Pair_OfACellThatDoesntExist_IsStillNotFound()
    {
        var cells = new CellService(TimeProvider.System);

        await Assert.ThrowsAsync<NotFoundException>(() => cells.PairAsync("cell-nobody", "westus3", PairingModes.WarmStandby, Ct));
    }

    // ── the customer must exist ────────────────────────────────────────────

    [Fact]
    public async Task Create_ForACustomerThatDoesntExist_IsNotFound_AndUsesNoCapacity()
    {
        var customers = new Mock<ICustomerService>();
        customers.Setup(c => c.GetByIdAsync("cust-nobody", It.IsAny<CancellationToken>())).ReturnsAsync((Customer?)null);
        var cells = new CellService(TimeProvider.System, () => customers.Object);

        var refusal = await Assert.ThrowsAsync<NotFoundException>(() => cells.CreateAsync("cust-nobody", "eastus2", CellType.ValidationTwin, "standard", Ct));

        Assert.Equal("Customer 'cust-nobody' not found.", refusal.Message);
        Assert.Empty(await cells.ListAsync(ct: Ct));
        Assert.Equal(0, (await cells.GetCapacityAsync("eastus2", Ct)).Used);
    }

    [Fact]
    public async Task Assign_ForACustomerThatDoesntExist_IsNotFound()
    {
        var customers = new Mock<ICustomerService>();
        customers.Setup(c => c.GetByIdAsync(It.IsAny<string>(), It.IsAny<CancellationToken>())).ReturnsAsync((Customer?)null);
        var cells = new CellService(TimeProvider.System, () => customers.Object);

        await Assert.ThrowsAsync<NotFoundException>(() => cells.AssignAsync("cust-nobody", "eastus2", "gold", Ct));

        Assert.Empty(await cells.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Create_ForAnExistingCustomer_Succeeds_AndOnboardingStillWorksThroughTheSameCheck()
    {
        // The wiring Program.cs uses: the cell service finds the customer service when it first needs it, because
        // the customer service is built from the cell service.
        CustomerService? customers = null;
        var cells = new CellService(TimeProvider.System, () => customers!);
        customers = new CustomerService(cells, new PermissiveDirectoryValidator(), TimeProvider.System);
        var customer = await customers.CreateAsync("Fabrikam", "Gold", "eu", "saas-managed", "admin@fabrikam.com", Ct);

        var direct = await cells.CreateAsync(customer.Id, "westeurope", CellType.Forensic, "large", Ct);
        var onboarded = await customers.OnboardAsync(customer.Id, ct: Ct);

        Assert.Equal(customer.Id, direct.CustomerId);
        Assert.Equal(customer.Id, onboarded.Cell.CustomerId);
        Assert.Equal(2, (await cells.ListAsync(ct: Ct)).Count());
    }

    [Fact]
    public async Task Onboarding_WithAnUnknownRegion_IsRefused_AndLeavesTheCustomerNotOnboarded()
    {
        CustomerService? customers = null;
        var cells = new CellService(TimeProvider.System, () => customers!);
        customers = new CustomerService(cells, new PermissiveDirectoryValidator(), TimeProvider.System);
        var customer = await customers.CreateAsync("Fabrikam", "Gold", "eu", "saas-managed", "admin@fabrikam.com", Ct);

        await Assert.ThrowsAsync<ArgumentException>(() => customers.OnboardAsync(customer.Id, "mars", Ct));

        Assert.False((await customers.GetByIdAsync(customer.Id, Ct))!.IsOnboarded);
        Assert.Empty(await cells.ListAsync(ct: Ct));
    }
}
