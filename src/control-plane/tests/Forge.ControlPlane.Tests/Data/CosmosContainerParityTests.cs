using System.Text.RegularExpressions;
using Forge.ControlPlane.Data;
using Xunit;

namespace Forge.ControlPlane.Tests.Data;

/// <summary>
/// Bicep deploys every Cosmos container the control plane uses, so each template's list must match
/// <see cref="CosmosContainerFactory"/>. Drift only surfaces when a real deployment fails to start: signed in
/// with Entra ID the app can't create a missing container, and a container's partition key can't change.
/// The test project copies both templates into its output folder (Forge.ControlPlane.Tests.csproj).
/// </summary>
public sealed partial class CosmosContainerParityTests
{
    // Matches each { name: '…', partitionKey: '…' } entry, written on one line or over several.
    [GeneratedRegex(@"name:\s*'(?<name>[^']+)'\s*,?\s*partitionKey:\s*'(?<partitionKey>[^']+)'")]
    private static partial Regex ContainerEntry();

    [Theory]
    [InlineData("control-plane.bicep")]
    [InlineData("dev-data-plane.bicep")]
    public void Template_DeploysTheContainersTheAppExpects(string template)
    {
        var source = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Bicep", template));

        var deployed = ContainerEntry().Matches(source)
            .Select(match => $"{match.Groups["name"].Value} {match.Groups["partitionKey"].Value}")
            .Order(StringComparer.Ordinal);
        var expected = CosmosContainerFactory.PartitionKeyPaths
            .Select(container => $"{container.Key} {container.Value}")
            .Order(StringComparer.Ordinal);

        Assert.Equal(expected, deployed);
    }
}
