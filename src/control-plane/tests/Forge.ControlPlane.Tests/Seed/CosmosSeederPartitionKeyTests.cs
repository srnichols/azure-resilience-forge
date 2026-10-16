using System.Text.Json.Nodes;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Seed;
using Xunit;

namespace Forge.ControlPlane.Tests.Seed;

/// <summary>
/// The seed CLI writes each document with the partition key its container uses, read from
/// <see cref="CosmosContainerFactory"/> (the app's copy of what Bicep deploys). It once had its own copy, which
/// keyed CELLs by cellId in a container partitioned by customerId, so every CELL upsert failed.
/// </summary>
public sealed class CosmosSeederPartitionKeyTests
{
    [Fact]
    public void Cells_ArePartitionedByTheirCustomer()
    {
        var cell = new JsonObject { ["id"] = "cell-con-eus-01", ["customerId"] = "cust-contoso" };

        Assert.Equal("cust-contoso", CosmosSeeder.PreparePartitionKey("cells", cell));
    }

    [Fact]
    public void Customers_ArePartitionedByTheirOwnId()
    {
        var customer = new JsonObject { ["id"] = "cust-contoso" };

        Assert.Equal("cust-contoso", CosmosSeeder.PreparePartitionKey("customers", customer));
        Assert.Equal("cust-contoso", customer["customerId"]?.GetValue<string>());
    }

    [Fact]
    public void Agents_GoToTheCatalogsAgentPartition_WithTheSlugAsTheirId()
    {
        var agent = new JsonObject { ["slug"] = "dart-cert" };

        Assert.Equal("agent", CosmosSeeder.PreparePartitionKey("agents", agent));
        Assert.Equal("dart-cert", agent["id"]?.GetValue<string>());
    }

    [Fact]
    public void EverySeedCollection_GoesToAContainerTheAppKnows()
    {
        Assert.NotEmpty(CosmosSeeder.EntityKeys);
        foreach (var entityKey in CosmosSeeder.EntityKeys)
        {
            var doc = new JsonObject { ["id"] = "id-1", ["customerId"] = "cust-1", ["cellId"] = "cell-1", ["slug"] = "slug-1" };

            // An unknown container would throw ArgumentException here.
            Assert.False(string.IsNullOrEmpty(CosmosSeeder.PreparePartitionKey(entityKey, doc)));
        }
    }

    [Fact]
    public void ADocumentWithoutItsPartitionKey_IsRefused()
    {
        var cell = new JsonObject { ["id"] = "cell-con-eus-01" };

        var error = Assert.Throws<InvalidOperationException>(() => CosmosSeeder.PreparePartitionKey("cells", cell));

        Assert.Contains("customerId", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void AnUnknownContainer_HasNoPartitionKey()
    {
        Assert.Throws<ArgumentException>(() => CosmosContainerFactory.PartitionKeyPathFor("audit"));
    }
}
