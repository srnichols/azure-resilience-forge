using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The input rules of the services other than the CELL service: a manifest
/// is only created for a customer that exists and has a bounded size, a plugin only on a CELL that exists, a schedule
/// or a restore point only for a CELL that exists, a history only for a sensible page size, and an enum value must
/// be a member's name and not a number that names nothing.
/// </summary>
public sealed class InputValidationTests
{
    private readonly CellService _cells;
    private readonly CustomerService _customers;

    public InputValidationTests()
    {
        _cells = new CellService(TimeProvider.System);
        _customers = new CustomerService(_cells, new PermissiveDirectoryValidator(), TimeProvider.System);
    }

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ── manifests ──────────────────────────────────────────────────────────

    [Fact]
    public async Task Manifest_CreateAsync_ForACustomerThatDoesntExist_IsNotFound()
    {
        var manifests = NewManifestService();

        var refusal = await Assert.ThrowsAsync<NotFoundException>(() => manifests.CreateAsync("cust-nobody", "Plan", "recovery:\n  mode: basic", Ct));

        Assert.Equal("Customer 'cust-nobody' not found.", refusal.Message);
    }

    [Fact]
    public async Task Manifest_CreateFromTemplateAsync_ForACustomerThatDoesntExist_IsNotFound()
    {
        var manifests = NewManifestService();

        await Assert.ThrowsAsync<NotFoundException>(() => manifests.CreateFromTemplateAsync("tmpl-basic", "cust-nobody", Ct));
    }

    [Fact]
    public async Task Manifest_ForAnExistingCustomer_IsCreated()
    {
        var customer = await NewCustomerAsync();
        var manifests = NewManifestService();

        var custom = await manifests.CreateAsync(customer.Id, "Plan", "recovery:\n  mode: basic", Ct);
        var fromTemplate = await manifests.CreateFromTemplateAsync("tmpl-basic", customer.Id, Ct);

        Assert.Equal(customer.Id, custom.CustomerId);
        Assert.Equal(customer.Id, fromTemplate.CustomerId);
    }

    [Fact]
    public async Task Manifest_ANameOrContentOverTheLimit_IsRefused_AndOneAtTheLimitIsNot()
    {
        var customer = await NewCustomerAsync();
        var manifests = NewManifestService();

        var longName = await Assert.ThrowsAsync<ArgumentException>(() =>
            manifests.CreateAsync(customer.Id, new string('n', ManifestService.MaxNameLength + 1), "recovery:\n  mode: basic", Ct));
        var longContent = await Assert.ThrowsAsync<ArgumentException>(() =>
            manifests.CreateAsync(customer.Id, "Plan", new string('y', ManifestService.MaxYamlContentLength + 1), Ct));
        var atTheLimit = await manifests.CreateAsync(customer.Id, new string('n', ManifestService.MaxNameLength), new string('y', ManifestService.MaxYamlContentLength), Ct);

        Assert.Equal("name", longName.ParamName);
        Assert.Equal("yamlContent", longContent.ParamName);
        Assert.Contains("262,144", longContent.Message, StringComparison.Ordinal);
        Assert.Equal(ManifestService.MaxYamlContentLength, atTheLimit.YamlContent!.Length);
    }

    // ── plugins ────────────────────────────────────────────────────────────

    [Fact]
    public async Task Plugin_RegisterAsync_OnACellThatDoesntExist_IsNotFound()
    {
        var plugins = new PluginService(TimeProvider.System, _cells);

        var refusal = await Assert.ThrowsAsync<NotFoundException>(() => plugins.RegisterAsync("cell-nobody", "litware", PluginStage.Scan, Ct));

        Assert.Equal("Cell 'cell-nobody' not found.", refusal.Message);
        Assert.Empty(await plugins.ListAsync(ct: Ct));
    }

    [Fact]
    public async Task Plugin_RegisterAsync_OnAnExistingCell_Succeeds()
    {
        var cell = await _cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var plugins = new PluginService(TimeProvider.System, _cells);

        var plugin = await plugins.RegisterAsync(cell.Id, "Litware", PluginStage.Scan, Ct);

        Assert.Equal((cell.Id, "litware"), (plugin.CellId, plugin.PartnerName));
    }

    [Fact]
    public async Task Plugin_RegisterAsync_RefusesAStageThatNamesNoMember()
    {
        var plugins = new PluginService(TimeProvider.System);

        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => plugins.RegisterAsync("cell-1", "litware", (PluginStage)99, Ct));

        Assert.Equal("stage", refusal.ParamName);
        Assert.Contains("Ingest, Scan, Forensics, Validate, Recover", refusal.Message, StringComparison.Ordinal);
    }

    // ── DR drills ──────────────────────────────────────────────────────────

    [Fact]
    public async Task Dr_ScheduleAsync_ForACellThatDoesntExist_IsNotFound()
    {
        var dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);

        var refusal = await Assert.ThrowsAsync<NotFoundException>(() => dr.ScheduleAsync("cell-nobody", "0 2 * * 0", DrTestProfiles.Smoke, Ct));

        Assert.Equal("Cell 'cell-nobody' not found.", refusal.Message);
        Assert.Empty(await dr.ListAllAsync(ct: Ct));
    }

    [Fact]
    public async Task Dr_ScheduleAsync_ForAnExistingCell_RecordsTheCellsCustomer()
    {
        var cell = await _cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        var dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);

        var scheduled = await dr.ScheduleAsync(cell.Id, "0 2 * * 0", "SMOKE", Ct);

        Assert.Equal((cell.Id, "cust-1", OperationStatus.Pending), (scheduled.CellId, scheduled.CustomerId, scheduled.Status));
        Assert.Equal("dr-scheduled-smoke", scheduled.OperationType);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    [InlineData(IDrValidationService.MaxHistoryLimit + 1)]
    [InlineData(int.MaxValue)]
    public async Task Dr_GetHistoryAsync_RefusesALimitOutsideTheRange(int limit)
    {
        var dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);

        var refusal = await Assert.ThrowsAsync<ArgumentOutOfRangeException>(() => dr.GetHistoryAsync("cell-1", limit, Ct));

        Assert.Equal("limit", refusal.ParamName);
        Assert.Contains("between 1 and 100", refusal.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(1)]
    [InlineData(IDrValidationService.MaxHistoryLimit)]
    public async Task Dr_GetHistoryAsync_AcceptsTheEndsOfTheRange(int limit)
    {
        var dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);

        Assert.Empty(await dr.GetHistoryAsync("cell-1", limit, Ct));
    }

    // ── recovery ───────────────────────────────────────────────────────────

    [Fact]
    public async Task Recovery_SelectRestorePointAsync_ForACellThatDoesntExist_IsNotFound()
    {
        var recovery = new RecoveryService(_cells, TimeProvider.System);

        var refusal = await Assert.ThrowsAsync<NotFoundException>(() => recovery.SelectRestorePointAsync("cell-nobody", ct: Ct));

        Assert.Equal("Cell 'cell-nobody' not found.", refusal.Message);
    }

    // ── customers ──────────────────────────────────────────────────────────

    [Theory]
    [InlineData("99")]
    [InlineData("1")]
    [InlineData("-1")]
    [InlineData("Gold,Silver")]
    [InlineData("Platinum")]
    public async Task Customer_CreateAndUpdate_RefuseATierThatIsNotAName(string tier)
    {
        var customer = await NewCustomerAsync();

        var onCreate = await Assert.ThrowsAsync<ArgumentException>(() => _customers.CreateAsync("Northwind", tier, "us", "saas-managed", "ops@northwind.example", Ct));
        var onUpdate = await Assert.ThrowsAsync<ArgumentException>(() => _customers.UpdateAsync(customer.Id, tier: tier, ct: Ct));

        Assert.Contains("Valid values: Bronze, Silver, Gold", onCreate.Message, StringComparison.Ordinal);
        Assert.Contains("Valid values: Bronze, Silver, Gold", onUpdate.Message, StringComparison.Ordinal);
        Assert.Equal(RecoveryTier.Gold, (await _customers.GetByIdAsync(customer.Id, Ct))!.Tier);
    }

    [Fact]
    public async Task Customer_ANameOverTheLimit_IsRefused_AndOneAtTheLimitIsNot()
    {
        var customer = await NewCustomerAsync();
        var tooLong = new string('c', 201);

        var onCreate = await Assert.ThrowsAsync<ArgumentException>(() => _customers.CreateAsync(tooLong, "Gold", "us", "saas-managed", "ops@northwind.example", Ct));
        var onUpdate = await Assert.ThrowsAsync<ArgumentException>(() => _customers.UpdateAsync(customer.Id, name: tooLong, ct: Ct));
        var atTheLimit = await _customers.CreateAsync(new string('c', 200), "Gold", "us", "saas-managed", "ops@northwind.example", Ct);

        Assert.Equal("name", onCreate.ParamName);
        Assert.Equal("name", onUpdate.ParamName);
        Assert.Equal(200, atTheLimit.Name.Length);
    }

    // ── helpers ────────────────────────────────────────────────────────────

    private ManifestService NewManifestService() =>
        new(Mock.Of<IManifestSigner>(), Mock.Of<IManifestSealStore>(), TimeProvider.System, _customers);

    private Task<Customer> NewCustomerAsync() =>
        _customers.CreateAsync("Fabrikam", "Gold", "eu", "saas-managed", "admin@fabrikam.com", Ct);
}
