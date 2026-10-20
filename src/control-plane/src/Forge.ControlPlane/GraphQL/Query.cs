namespace Forge.ControlPlane.GraphQL;

// The fields come from [ExtendObjectType("Query")] classes in Queries/. This summary is the
// public description of the Query type in the GraphQL schema, so it's written for API callers.

/// <summary>
/// Reads Forge data: customers, CELLs, DR operations, plugins, manifests and clean room recovery
/// sessions. Every field needs a signed-in caller.
/// </summary>
public class Query;
