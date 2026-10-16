using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Tests.Hosting;
using Xunit;

namespace Forge.ControlPlane.Tests.GraphQL;

/// <summary>
/// Agents and API clients learn the GraphQL API through introspection, so every root field and every
/// argument a caller supplies carries a description. Hot Chocolate takes them from the resolvers' XML doc
/// comments, which reach the schema only because the app's build emits its XML doc file
/// (<c>GenerateDocumentationFile</c> in Forge.ControlPlane.csproj).
/// </summary>
public sealed class GraphQLSchemaDescriptionTests
{
    private const string RootFieldsQuery = """
        {"query":"{ __schema { queryType { ...root } mutationType { ...root } subscriptionType { ...root } } } fragment root on __Type { name fields { name description args { name description } } }"}
        """;

    // Paging, filtering and sorting arguments come from Hot Chocolate's middleware, not from resolver parameters.
    private static readonly HashSet<string> MiddlewareArguments = ["first", "after", "last", "before", "where", "order"];

    [Fact]
    public async Task EveryRootFieldAndArgument_HasADescription()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();
        using var content = new StringContent(RootFieldsQuery, Encoding.UTF8, "application/json");

        using var response = await client.PostAsync("/graphql", content, TestContext.Current.CancellationToken);
        using var document = JsonDocument.Parse(await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken));

        var schema = document.RootElement.GetProperty("data").GetProperty("__schema");
        string[] rootTypes = ["queryType", "mutationType", "subscriptionType"];
        var undocumented = rootTypes.SelectMany(root => Undocumented(schema.GetProperty(root))).ToList();

        Assert.NotEmpty(schema.GetProperty("queryType").GetProperty("fields").EnumerateArray());
        Assert.Empty(undocumented);
    }

    private static IEnumerable<string> Undocumented(JsonElement type)
    {
        var typeName = type.GetProperty("name").GetString();
        foreach (var field in type.GetProperty("fields").EnumerateArray())
        {
            var fieldName = $"{typeName}.{field.GetProperty("name").GetString()}";
            if (IsBlank(field.GetProperty("description")))
            {
                yield return fieldName;
            }

            foreach (var argument in field.GetProperty("args").EnumerateArray())
            {
                var argumentName = argument.GetProperty("name").GetString()!;
                if (!MiddlewareArguments.Contains(argumentName) && IsBlank(argument.GetProperty("description")))
                {
                    yield return $"{fieldName}({argumentName})";
                }
            }
        }
    }

    private static bool IsBlank(JsonElement description) =>
        description.ValueKind != JsonValueKind.String || string.IsNullOrWhiteSpace(description.GetString());
}
