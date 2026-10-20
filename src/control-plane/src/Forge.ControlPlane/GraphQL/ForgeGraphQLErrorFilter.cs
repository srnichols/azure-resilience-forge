using Forge.ControlPlane.Services;
using HotChocolate.Execution;

namespace Forge.ControlPlane.GraphQL;

/// <summary>
/// Tells a GraphQL caller why a request failed. Hot Chocolate answers every resolver exception with
/// "Unexpected Execution Error", which gives a client nothing to correct, so a service's deliberate refusal
/// (<see cref="ServiceErrors"/> decides which exceptions are deliberate) is reported with its own message and a
/// stable <c>extensions.code</c>: <c>NOT_FOUND</c>, <c>VALIDATION</c>, <c>CONFLICT</c>, <c>BUSINESS_RULE</c> or
/// <c>UNAVAILABLE</c>.
/// </summary>
/// <remarks>
/// Any other exception keeps Hot Chocolate's generic message, so internals never reach the caller, and gets the
/// code <c>INTERNAL_ERROR</c>. The exception stays on the error, so diagnostics still see it.
/// </remarks>
internal sealed class ForgeGraphQLErrorFilter : IErrorFilter
{
    public IError OnError(IError error)
    {
        if (error.Exception is not { } exception)
        {
            return error;
        }

        return ServiceErrors.KindOf(exception) is { } kind
            ? ErrorBuilder.FromError(error).SetMessage(ServiceErrors.MessageOf(exception)).SetCode(ServiceErrors.CodeOf(kind)).Build()
            : ErrorBuilder.FromError(error).SetCode(ServiceErrors.UnexpectedCode).Build();
    }
}
