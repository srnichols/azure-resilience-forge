using Bunit;
using Bunit.TestDoubles;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Time.Testing;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// Base class providing common bUnit test context setup for Forge page tests.
/// Registers FluentUI services and mock service implementations.
/// </summary>
public abstract class PageTestBase : BunitContext
{
    /// <summary>The clock pages and components read: starts at the real time and moves only when a test advances it.</summary>
    protected FakeTimeProvider Clock { get; } = new(DateTimeOffset.UtcNow);

    /// <summary>
    /// How long to wait for work the clock has already released, such as a poll or a finished delay, to run on
    /// the renderer's dispatcher. A condition that holds returns at once; the margin is for a busy machine that is
    /// slow to give the dispatcher a thread, where bUnit's one-second default fails tests that aren't wrong.
    /// </summary>
    protected static readonly TimeSpan DispatcherWait = TimeSpan.FromSeconds(10);

    protected Mock<ICellService> CellServiceMock { get; } = new();
    protected Mock<ICustomerService> CustomerServiceMock { get; } = new();
    protected Mock<IDrValidationService> DrServiceMock { get; } = new();
    protected Mock<IPluginService> PluginServiceMock { get; } = new();
    protected Mock<IRecoveryService> RecoveryServiceMock { get; } = new();
    protected Mock<IManifestService> ManifestServiceMock { get; } = new();
    protected Mock<IInfrastructureDiscoveryService> InfraServiceMock { get; } = new();
    protected Mock<IAgentCatalogService> AgentCatalogServiceMock { get; } = new();
    protected Mock<IMemoryExplorerService> MemoryExplorerServiceMock { get; } = new();
    protected Mock<IScanCatalogService> ScanCatalogServiceMock { get; } = new();
    protected Mock<IScenarioService> ScenarioServiceMock { get; } = new();

    protected PageTestBase()
    {
        // Allow FluentUI JS interop calls to pass through
        JSInterop.Mode = JSRuntimeMode.Loose;

        // Register FluentUI services
        Services.AddFluentUIComponents();

        Services.AddSingleton<TimeProvider>(Clock);

        // Register mock services
        Services.AddSingleton(CellServiceMock.Object);
        Services.AddSingleton(CustomerServiceMock.Object);
        Services.AddSingleton(DrServiceMock.Object);
        Services.AddSingleton(PluginServiceMock.Object);
        Services.AddSingleton(RecoveryServiceMock.Object);
        Services.AddSingleton(ManifestServiceMock.Object);
        Services.AddSingleton(InfraServiceMock.Object);
        Services.AddSingleton(AgentCatalogServiceMock.Object);
        Services.AddSingleton(MemoryExplorerServiceMock.Object);
        Services.AddSingleton(ScanCatalogServiceMock.Object);
        Services.AddSingleton(ScenarioServiceMock.Object);
        Services.AddSingleton<IScanResultsReader, DemoScanResultsReader>();

        // Blade primitives require IBladeService for pages that open blades.
        // Use the real implementation — it's parameterless and stateful per-test-instance.
        Services.AddSingleton<IBladeService, BladeService>();

        // Setup default return values
        AgentCatalogServiceMock
            .Setup(s => s.ListAgentsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<ForgeAgent>());

        AgentCatalogServiceMock
            .Setup(s => s.ListConfirmationsAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<AgentConfirmation>());

        AgentCatalogServiceMock
            .Setup(s => s.GetRecentAuditAsync(It.IsAny<int>(), It.IsAny<string?>(), It.IsAny<string?>(), It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<AgentAuditEntry>());

        MemoryExplorerServiceMock
            .Setup(s => s.ListNamespacesAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<MemoryNamespaceSummary>());

        MemoryExplorerServiceMock
            .Setup(s => s.SearchAsync(It.IsAny<string?>(), It.IsAny<IReadOnlyList<string>?>(), It.IsAny<string?>(), It.IsAny<int>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<MemoryThought>());

        MemoryExplorerServiceMock
            .Setup(s => s.GetTopicPrefixesAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<string>());

        MemoryExplorerServiceMock
            .Setup(s => s.ListQuarantineAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<QuarantinedThought>());

        MemoryExplorerServiceMock
            .Setup(s => s.GetQuarantineBacklogAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync((0, (TimeSpan?)null));

        // Setup default return values
        CustomerServiceMock
            .Setup(s => s.ListAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<Customer>());

        CellServiceMock
            .Setup(s => s.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<Cell>());

        DrServiceMock
            .Setup(s => s.ListAllAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<Operation>());

        PluginServiceMock
            .Setup(s => s.ListAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<PluginInstance>());

        RecoveryServiceMock
            .Setup(s => s.ListAllAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<CleanRoomSession>());

        // The scan catalog is empty unless a test sets it up, so a page that shows the scan panel renders the panel's empty state.
        ScanCatalogServiceMock
            .Setup(s => s.Modules)
            .Returns(Array.Empty<ScanModuleDetail>());

        ScenarioServiceMock
            .Setup(service => service.ListAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(Array.Empty<ScenarioSummary>());

        // Add fake authorization (no-auth in tests)
        var authContext = this.AddAuthorization();
        authContext.SetAuthorized("test-user");
        authContext.SetRoles("platform.admin");
    }
}
