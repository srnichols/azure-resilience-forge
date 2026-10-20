using Forge.ControlPlane.Data;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Hosted service that creates the Cosmos database and every container in
/// <see cref="CosmosContainerFactory"/> on startup. Registered only when demo mode is off.
/// Failure to initialize is fatal: the control plane can't serve requests without its containers.
/// </summary>
public sealed partial class CosmosInitializerHostedService : IHostedService
{
    private readonly CosmosContainerFactory _factory;
    private readonly ILogger<CosmosInitializerHostedService> _logger;

    public CosmosInitializerHostedService(
        CosmosContainerFactory factory,
        ILogger<CosmosInitializerHostedService> logger)
    {
        _factory = factory;
        _logger = logger;
    }

    public async Task StartAsync(CancellationToken cancellationToken)
    {
        LogInitializing();
        await _factory.InitializeAsync(cancellationToken);
        LogInitialized(_factory.ContainerNames);
    }

    public Task StopAsync(CancellationToken cancellationToken) => Task.CompletedTask;

    [LoggerMessage(Level = LogLevel.Information, Message = "Initializing Cosmos database and containers...")]
    private partial void LogInitializing();

    // The formatter lists the names comma-separated, and only when the level is on.
    [LoggerMessage(Level = LogLevel.Information, Message = "Cosmos initialization complete: {Containers}")]
    private partial void LogInitialized(IEnumerable<string> containers);
}
