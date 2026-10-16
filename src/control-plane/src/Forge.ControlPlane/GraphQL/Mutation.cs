namespace Forge.ControlPlane.GraphQL;

// The fields come from [ExtendObjectType("Mutation")] classes in Mutations/. This summary is the
// public description of the Mutation type in the GraphQL schema, so it's written for API callers.

/// <summary>
/// Changes Forge data: customers, CELLs, DR validation runs, manifests and clean room recovery
/// sessions. Every field needs the <c>platform.admin</c> role.
/// </summary>
public class Mutation;
