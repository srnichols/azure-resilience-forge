using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The one classifier MCP, GraphQL, the HTTP API, the workflows and the portal share (Batch 10b-2 / arch-review
/// finding A-8). A service's deliberate refusal tells the caller what was wrong, in its own words and under a stable
/// code; any other exception can carry endpoints and other internals, so the caller is told only that something went
/// wrong.
/// </summary>
public sealed class ServiceErrorsTests
{
    private const string Message = "The message a caller reads.";

    [Theory]
    [InlineData(typeof(ArgumentException), ServiceErrorKind.Validation, "VALIDATION", 400)]
    [InlineData(typeof(NotFoundException), ServiceErrorKind.NotFound, "NOT_FOUND", 404)]
    [InlineData(typeof(ConflictException), ServiceErrorKind.Conflict, "CONFLICT", 409)]
    [InlineData(typeof(BusinessRuleException), ServiceErrorKind.BusinessRule, "BUSINESS_RULE", 422)]
    [InlineData(typeof(DependencyUnavailableException), ServiceErrorKind.Unavailable, "UNAVAILABLE", 503)]
    public void ARefusal_KeepsItsMessage_AndMapsToItsCodeAndStatus(Type exceptionType, ServiceErrorKind kind, string code, int status)
    {
        var exception = (Exception)Activator.CreateInstance(exceptionType, Message)!;

        var error = ServiceErrors.Describe(exception);

        Assert.Equal(new ServiceError(code, Message, status, kind), error);
        Assert.True(error.IsRefusal);
        Assert.True(ServiceErrors.IsRefusal(exception));
        Assert.Equal(kind, ServiceErrors.KindOf(exception));
    }

    [Theory]
    [InlineData(typeof(Exception))]
    [InlineData(typeof(InvalidOperationException))] // a library's, not one of ours
    [InlineData(typeof(System.Collections.Generic.KeyNotFoundException))] // a dictionary miss, not a NotFoundException
    [InlineData(typeof(HttpRequestException))]
    [InlineData(typeof(TimeoutException))]
    [InlineData(typeof(ObjectDisposedException))]
    [InlineData(typeof(InvalidCastException))]
    [InlineData(typeof(NotSupportedException))]
    public void AnyOtherException_SaysNothingAboutItsCause(Type exceptionType)
    {
        var exception = (Exception)Activator.CreateInstance(exceptionType, "connection to cosmos-forge-dev.documents.azure.com refused")!;

        var error = ServiceErrors.Describe(exception);

        Assert.Equal(new ServiceError(ServiceErrors.UnexpectedCode, ServiceErrors.UnexpectedMessage, 500, null), error);
        Assert.False(error.IsRefusal);
        Assert.False(ServiceErrors.IsRefusal(exception));
        Assert.Null(ServiceErrors.KindOf(exception));
        Assert.DoesNotContain("cosmos-forge-dev", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void ArgumentExceptionsOfEveryKind_AreValidationErrors()
    {
        Exception[] arguments =
        [
            new ArgumentNullException("name"),
            new ArgumentOutOfRangeException("size"),
            new ArgumentException(Message, "region"),
        ];

        Assert.All(arguments, e => Assert.Equal(ServiceErrorKind.Validation, ServiceErrors.KindOf(e)));
    }

    [Fact]
    public void TheTypedExceptions_StillBeCaughtAsTheBclTypesTheyReplace()
    {
        // Code that catches the BCL type keeps working: the typed exceptions refine it rather than replace it.
        Assert.IsAssignableFrom<System.Collections.Generic.KeyNotFoundException>(new NotFoundException(Message));
        Assert.IsAssignableFrom<InvalidOperationException>(new ConflictException(Message));
        Assert.IsAssignableFrom<InvalidOperationException>(new BusinessRuleException(Message));
        Assert.IsAssignableFrom<InvalidOperationException>(new DependencyUnavailableException(Message));
    }

    [Fact]
    public void EveryKind_HasItsOwnCodeAndStatus()
    {
        var kinds = Enum.GetValues<ServiceErrorKind>();

        Assert.Equal(kinds.Length, kinds.Select(ServiceErrors.CodeOf).Distinct().Count());
        Assert.Equal(kinds.Length, kinds.Select(ServiceErrors.StatusOf).Distinct().Count());
    }

    [Fact]
    public void AKindNobodyDefined_IsRefused()
    {
        var undefined = (ServiceErrorKind)99;

        Assert.Throws<ArgumentOutOfRangeException>(() => ServiceErrors.CodeOf(undefined));
        Assert.Throws<ArgumentOutOfRangeException>(() => ServiceErrors.StatusOf(undefined));
    }

    [Fact]
    public void TheInnerExceptionIsKept_ForTheLog()
    {
        var inner = new InvalidOperationException("the blob already exists");

        var conflict = new ConflictException(Message, inner);

        Assert.Same(inner, conflict.InnerException);
        Assert.Equal(Message, ServiceErrors.Describe(conflict).Message);
    }
}
