using Microsoft.Graph;
using Microsoft.Graph.Models.ODataErrors;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Production directory validator that resolves a UPN against Entra ID via
/// Microsoft Graph, using the control plane's managed identity. Requires the
/// <c>User.ReadBasic.All</c> application permission granted to that identity.
/// </summary>
/// <remarks>
/// Fail-closed: any Graph failure other than a definitive "not found" (404)
/// propagates, so a customer is never created with an owner whose existence
/// could not be confirmed — matching Azure RBAC role-assignment behaviour.
/// </remarks>
public sealed partial class GraphDirectoryValidator : IDirectoryValidator
{
    private readonly GraphServiceClient _graph;
    private readonly ILogger<GraphDirectoryValidator> _logger;

    public GraphDirectoryValidator(GraphServiceClient graph, ILogger<GraphDirectoryValidator> logger)
    {
        _graph = graph;
        _logger = logger;
    }

    public async Task<bool> UserExistsAsync(string userPrincipalName, CancellationToken ct = default)
    {
        try
        {
            var user = await _graph.Users[userPrincipalName]
                .GetAsync(cfg => cfg.QueryParameters.Select = ["id"], ct);
            return user is not null;
        }
        catch (ODataError e) when (e.ResponseStatusCode == 404)
        {
            // Definitive negative: the directory has no such user.
            return false;
        }
        catch (ODataError e)
        {
            LogLookupFailed(e, e.ResponseStatusCode);
            throw new DependencyUnavailableException(
                "Unable to verify the owner against Entra ID at this time. Please retry.", e);
        }
    }

    // The UPN is deliberately left out: it identifies a person.
    [LoggerMessage(Level = LogLevel.Error, Message = "Graph directory lookup failed for owner UPN (status {Status}); failing closed.")]
    private partial void LogLookupFailed(Exception exception, int status);
}
