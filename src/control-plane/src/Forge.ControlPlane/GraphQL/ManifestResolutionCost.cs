namespace Forge.ControlPlane.GraphQL;

/// <summary>
/// The weight that HotChocolate's cost analysis gives a GraphQL field that reads the YAML of a stored manifest again each time it is asked
///. Such a field costs the same for every alias of it in one request, so without a weight of its own
/// it counts as 10, as any field with a resolver does, and a request of about a hundred aliases passed the limit of 1,000 and asked for about
/// a hundred copies of the answer. At 100 one request carries at most ten of them, in all, whichever fields they are, and the eleventh is refused
/// with the cost error (HC0047) before anything runs. The limit itself (<c>MaxAllowedFieldCost</c>, 1,000 by default) is not changed here.
/// </summary>
internal static class ManifestResolutionCost
{
    /// <summary>The weight of <c>scanProfile</c> and of <c>manifestValidation</c>.</summary>
    public const double Weight = 100;
}
