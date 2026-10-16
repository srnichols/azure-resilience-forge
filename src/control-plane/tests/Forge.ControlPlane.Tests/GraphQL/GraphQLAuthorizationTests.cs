using System.Security.Claims;
using System.Text.Json;
using Forge.ControlPlane.GraphQL;
using Forge.ControlPlane.GraphQL.Queries;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate;
using HotChocolate.Execution;
using Microsoft.Extensions.DependencyInjection;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.GraphQL;

/// <summary>
/// [Authorize] on GraphQL resolvers must reject anonymous callers. Development runs a
/// permissive auth handler, so these tests are the only coverage of production behaviour.
/// </summary>
public class GraphQLAuthorizationTests
{
    private const string CellByIdQuery = """{ cellById(cellId: "cell-1") { id } }""";

    private static async Task<IRequestExecutor> BuildExecutorAsync()
    {
        var cells = new Mock<ICellService>();
        cells.Setup(s => s.GetByIdAsync("cell-1", It.IsAny<CancellationToken>()))
            .ReturnsAsync(new Cell
            {
                Id = "cell-1",
                CustomerId = "cust-1",
                Region = "westus",
                Type = CellType.RecoveryTwinPersistent,
                Status = CellStatus.Active,
                Size = "standard",
            });

        return await new ServiceCollection()
            .AddLogging()
            .AddAuthorizationCore()
            .AddSingleton(cells.Object)
            .AddGraphQLServer()
            .AddQueryType<Query>()
            .AddTypeExtension<CellQueries>()
            .AddAuthorization()
            .AddFiltering()
            .AddSorting()
            .AddJsonTypeConverter()
            .BuildRequestExecutorAsync();
    }

    private static async Task<JsonElement> ExecuteAsync(ClaimsPrincipal user)
    {
        var executor = await BuildExecutorAsync();
        var request = OperationRequestBuilder.New()
            .SetDocument(CellByIdQuery)
            .SetUser(user)
            .Build();

        var result = await executor.ExecuteAsync(request);
        using var document = JsonDocument.Parse(result.ToJson());
        return document.RootElement.Clone();
    }

    [Fact]
    public async Task AuthorizedField_RejectsAnonymousCaller()
    {
        // ASP.NET Core hands GraphQL an unauthenticated principal for anonymous HTTP requests
        var response = await ExecuteAsync(new ClaimsPrincipal(new ClaimsIdentity()));
        var raw = response.GetRawText();

        Assert.True(response.TryGetProperty("errors", out var errors), raw);
        var error = Assert.Single(errors.EnumerateArray());
        Assert.True(error.TryGetProperty("extensions", out var extensions), raw);
        Assert.True(extensions.TryGetProperty("code", out var code), raw);
        Assert.Equal("AUTH_NOT_AUTHENTICATED", code.GetString());
        var leaked = response.TryGetProperty("data", out var data)
            && data.ValueKind == JsonValueKind.Object
            && data.TryGetProperty("cellById", out var cell)
            && cell.ValueKind != JsonValueKind.Null;
        Assert.False(leaked, raw);
    }

    [Fact]
    public async Task AuthorizedField_ResolvesForAuthenticatedCaller()
    {
        var user = new ClaimsPrincipal(new ClaimsIdentity(
            [new Claim(ClaimTypes.Name, "operator")], authenticationType: "Test"));

        var response = await ExecuteAsync(user);

        Assert.False(response.TryGetProperty("errors", out _));
        Assert.Equal("cell-1", response.GetProperty("data").GetProperty("cellById").GetProperty("id").GetString());
    }
}
