using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.GraphQL.Types;

/// <summary>
/// Type extension for <see cref="Customer"/> — adds computed fields
/// and schema metadata.
/// </summary>
[ExtendObjectType(typeof(Customer))]
public class CustomerTypeExtension
{
    /// <summary>Human-readable tier display name.</summary>
    public string GetTierDisplayName([Parent] Customer customer)
        => customer.Tier switch
        {
            RecoveryTier.Gold => "Gold — Premium SLA",
            RecoveryTier.Silver => "Silver — Standard SLA",
            RecoveryTier.Bronze => "Bronze — Basic SLA",
            _ => customer.Tier.ToString()
        };
}
