namespace Forge.ControlPlane.Services;

/// <summary>
/// What kind of refusal a service made. MCP, GraphQL, the HTTP API, the workflows and the portal each report the
/// kinds the same way (a code, and for HTTP a status), so a caller can tell them apart and act on them.
/// </summary>
public enum ServiceErrorKind
{
    /// <summary>An argument is missing, malformed or out of range. The caller can correct it and ask again.</summary>
    Validation,

    /// <summary>Something the caller named doesn't exist.</summary>
    NotFound,

    /// <summary>The request clashes with what already exists: a name taken, an item already onboarded or sealed.</summary>
    Conflict,

    /// <summary>The request is well formed, but a rule forbids it in the current state: a region is full, a CELL isn't paired.</summary>
    BusinessRule,

    /// <summary>A dependency the request needs, such as the Entra ID directory, can't be reached right now. Trying again later may work.</summary>
    Unavailable,
}

/// <summary>
/// Something the caller named doesn't exist. It derives from <see cref="System.Collections.Generic.KeyNotFoundException"/>,
/// so code that already catches that keeps working.
/// </summary>
public sealed class NotFoundException : System.Collections.Generic.KeyNotFoundException
{
    public NotFoundException(string message)
        : base(message)
    {
    }

    public NotFoundException(string message, Exception? innerException)
        : base(message, innerException)
    {
    }
}

/// <summary>The request clashes with what already exists (a duplicate, or something done twice).</summary>
public sealed class ConflictException : InvalidOperationException
{
    public ConflictException(string message)
        : base(message)
    {
    }

    public ConflictException(string message, Exception? innerException)
        : base(message, innerException)
    {
    }
}

/// <summary>The request is well formed, but a business rule forbids it in the current state.</summary>
public sealed class BusinessRuleException : InvalidOperationException
{
    public BusinessRuleException(string message)
        : base(message)
    {
    }

    public BusinessRuleException(string message, Exception? innerException)
        : base(message, innerException)
    {
    }
}

/// <summary>A dependency the request needs can't be reached right now, so trying again later may work.</summary>
public sealed class DependencyUnavailableException : InvalidOperationException
{
    public DependencyUnavailableException(string message)
        : base(message)
    {
    }

    public DependencyUnavailableException(string message, Exception? innerException)
        : base(message, innerException)
    {
    }
}

/// <summary>What a caller is told about a failure: a stable code, a message safe to show, and an HTTP status.</summary>
/// <param name="Code">A stable machine-readable code, such as <c>NOT_FOUND</c>.</param>
/// <param name="Message">The message to show. For an unexpected failure it says nothing about the cause.</param>
/// <param name="Status">The HTTP status that fits the failure.</param>
/// <param name="Kind">The kind of refusal, or <see langword="null"/> for an unexpected failure.</param>
public readonly record struct ServiceError(string Code, string Message, int Status, ServiceErrorKind? Kind)
{
    /// <summary>
    /// Whether a service refused the request on purpose (an expected outcome, logged as a warning), as opposed to
    /// something breaking (logged as an error).
    /// </summary>
    public bool IsRefusal => Kind is not null;
}

/// <summary>
/// The one place that decides which exceptions are a service's deliberate answer and what each surface may tell
/// the caller. Only the typed exceptions above, and <see cref="ArgumentException"/> for a bad argument, are
/// deliberate: their messages are written for callers (an argument exception's is shown without the framework's own
/// additions, see <see cref="MessageOf"/>). Everything else (a library's
/// <see cref="InvalidOperationException"/>, an <see cref="HttpRequestException"/>, a bug) can carry endpoints or
/// internals, so a caller is told only that something went wrong, and the exception goes to the log.
/// </summary>
public static class ServiceErrors
{
    /// <summary>The code for a failure that isn't a deliberate refusal.</summary>
    public const string UnexpectedCode = "INTERNAL_ERROR";

    /// <summary>What a caller is told about a failure that isn't a deliberate refusal.</summary>
    public const string UnexpectedMessage =
        "Something went wrong on our side. Try again, and tell your platform administrator if it keeps happening.";

    /// <summary>
    /// The kind of refusal an exception stands for, or <see langword="null"/> when it isn't a deliberate refusal.
    /// </summary>
    public static ServiceErrorKind? KindOf(Exception exception) => exception switch
    {
        NotFoundException => ServiceErrorKind.NotFound,
        ConflictException => ServiceErrorKind.Conflict,
        BusinessRuleException => ServiceErrorKind.BusinessRule,
        DependencyUnavailableException => ServiceErrorKind.Unavailable,
        ArgumentException => ServiceErrorKind.Validation,
        _ => null,
    };

    /// <summary>Whether the exception is a service's deliberate refusal, whose message is written for callers.</summary>
    public static bool IsRefusal(Exception exception) => KindOf(exception) is not null;

    /// <summary>
    /// The words of an exception a caller may read. A typed refusal's message was written for callers and is returned as
    /// written. An <see cref="ArgumentException"/>'s is returned without what the framework adds for a developer, the
    /// <c> (Parameter 'size')</c> on its end and, for a range check, a second line (<c>Actual value was 0.</c>), so a
    /// service's message must say what is wrong with which value itself. For anything else it is
    /// <see cref="UnexpectedMessage"/>, because that text can carry internals.
    /// </summary>
    /// <remarks>
    /// MCP, GraphQL, the HTTP API, the workflows and the portal each show an exception's words through this method (or
    /// <see cref="Describe"/>), never <c>exception.Message</c>, so a rule added here reaches all of them.
    /// </remarks>
    public static string MessageOf(Exception exception) => exception switch
    {
        ArgumentException argument => ArgumentRefusalText.Of(argument),
        _ when IsRefusal(exception) => exception.Message,
        _ => UnexpectedMessage,
    };

    /// <summary>The stable machine-readable code for a kind of refusal.</summary>
    public static string CodeOf(ServiceErrorKind kind) => kind switch
    {
        ServiceErrorKind.Validation => "VALIDATION",
        ServiceErrorKind.NotFound => "NOT_FOUND",
        ServiceErrorKind.Conflict => "CONFLICT",
        ServiceErrorKind.BusinessRule => "BUSINESS_RULE",
        ServiceErrorKind.Unavailable => "UNAVAILABLE",
        _ => throw new ArgumentOutOfRangeException(nameof(kind), kind, "Unknown service error kind."),
    };

    /// <summary>The HTTP status that fits a kind of refusal.</summary>
    public static int StatusOf(ServiceErrorKind kind) => kind switch
    {
        ServiceErrorKind.Validation => StatusCodes.Status400BadRequest,
        ServiceErrorKind.NotFound => StatusCodes.Status404NotFound,
        ServiceErrorKind.Conflict => StatusCodes.Status409Conflict,
        ServiceErrorKind.BusinessRule => StatusCodes.Status422UnprocessableEntity,
        ServiceErrorKind.Unavailable => StatusCodes.Status503ServiceUnavailable,
        _ => throw new ArgumentOutOfRangeException(nameof(kind), kind, "Unknown service error kind."),
    };

    /// <summary>
    /// What to tell a caller about an exception: a deliberate refusal's own message and code, or, for anything else,
    /// a fixed message that says nothing about the cause.
    /// </summary>
    public static ServiceError Describe(Exception exception) =>
        KindOf(exception) is { } kind
            ? new ServiceError(CodeOf(kind), MessageOf(exception), StatusOf(kind), kind)
            : new ServiceError(UnexpectedCode, UnexpectedMessage, StatusCodes.Status500InternalServerError, null);
}
