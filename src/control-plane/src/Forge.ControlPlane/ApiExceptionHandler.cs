using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Mvc;

namespace Forge.ControlPlane;

/// <summary>
/// Answers an exception from an API request (<c>/api</c>, <c>/mcp</c>, <c>/graphql</c>, <c>/.well-known</c>) as
/// RFC 9457 problem details instead of the portal's HTML error page: a service's deliberate refusal with its own
/// message, status and a stable <c>code</c> (<see cref="ServiceErrors"/>), anything else as a 500 that says nothing
/// about the cause. Every response carries the trace id, so a report can be matched to the log.
/// </summary>
/// <remarks>
/// Requests for pages aren't handled here (<see cref="TryHandleAsync"/> returns false), so they still render the
/// error page.
/// </remarks>
internal sealed partial class ApiExceptionHandler(IProblemDetailsService problemDetails, ILogger<ApiExceptionHandler> logger)
    : IExceptionHandler
{
    private static readonly string[] ApiPaths = ["/api", "/mcp", "/graphql", "/.well-known"];

    public async ValueTask<bool> TryHandleAsync(HttpContext httpContext, Exception exception, CancellationToken cancellationToken)
    {
        var path = FailedPath(httpContext);
        if (!ApiPaths.Any(apiPath => path.StartsWithSegments(apiPath)))
        {
            return false;
        }

        var error = ServiceErrors.Describe(exception);
        if (error.IsRefusal)
        {
            LogRefused(logger, path, error.Code, exception);
        }
        else
        {
            LogFailed(logger, path, exception);
        }

        httpContext.Response.StatusCode = error.Status;
        return await problemDetails.TryWriteAsync(new ProblemDetailsContext
        {
            HttpContext = httpContext,
            Exception = exception,
            ProblemDetails = new ProblemDetails
            {
                Status = error.Status,
                Title = TitleOf(error.Kind),
                Detail = error.Message,
                Extensions = { ["code"] = error.Code },
            },
        });
    }

    // The exception-handling middleware moves Request.Path to the error page before it calls a handler, and keeps
    // the path that failed on this feature, so Request.Path alone would send every API failure to the error page.
    private static PathString FailedPath(HttpContext httpContext) =>
        httpContext.Features.Get<IExceptionHandlerPathFeature>()?.Path is { Length: > 0 } original
            ? new PathString(original)
            : httpContext.Request.Path;

    private static string TitleOf(ServiceErrorKind? kind) => kind switch
    {
        ServiceErrorKind.Validation => "The request isn't valid.",
        ServiceErrorKind.NotFound => "Not found.",
        ServiceErrorKind.Conflict => "The request conflicts with the current state.",
        ServiceErrorKind.BusinessRule => "The request can't be done in the current state.",
        ServiceErrorKind.Unavailable => "A service this request needs is unavailable.",
        _ => "An unexpected error occurred.",
    };

    [LoggerMessage(Level = LogLevel.Warning, Message = "The API refused a request to {Path}: {Code}")]
    private static partial void LogRefused(ILogger logger, PathString path, string code, Exception exception);

    [LoggerMessage(Level = LogLevel.Error, Message = "An API request to {Path} failed unexpectedly")]
    private static partial void LogFailed(ILogger logger, PathString path, Exception exception);
}
