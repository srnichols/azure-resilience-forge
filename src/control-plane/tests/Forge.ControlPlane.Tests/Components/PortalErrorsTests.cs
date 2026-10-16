using Forge.ControlPlane.Components;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Services;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// Portal pages report a failure through <see cref="PortalErrors"/>: the exception goes to the log, and the user
/// reads a message written for them. Only a refusal the service made on purpose (a typed service exception, or an
/// <see cref="ArgumentException"/>) explains itself; any other exception's text stays out of the page, because it
/// can carry internal detail such as endpoints.
/// </summary>
public sealed class PortalErrorsTests
{
    private const string InternalDetail = "connection to cosmos-forge-dev.documents.azure.com refused";

    private readonly RecordingLogger<PortalErrorsTests> _log = new();

    [Fact]
    public void LoadFailed_LogsTheError_AndKeepsItsTextOutOfTheMessage()
    {
        var failure = new HttpRequestException(InternalDetail);

        var message = PortalErrors.LoadFailed(_log, "customers", failure);

        Assert.StartsWith("Couldn't load customers.", message, StringComparison.Ordinal);
        Assert.DoesNotContain(InternalDetail, message, StringComparison.Ordinal);
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Error, entry.Level);
        Assert.Same(failure, entry.Exception);
    }

    [Fact]
    public void OptionalLoadFailed_LogsAWarning()
    {
        var failure = new HttpRequestException(InternalDetail);

        PortalErrors.OptionalLoadFailed(_log, "customer names", failure);

        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Warning, entry.Level);
        Assert.Same(failure, entry.Exception);
    }

    [Fact]
    public void BrowserStorageUnavailable_LogsADebugEntry_NotAWarning()
    {
        var blocked = new InvalidOperationException("storage is blocked");

        PortalErrors.BrowserStorageUnavailable(_log, "read whether the welcome note was dismissed", blocked);

        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Debug, entry.Level);
        Assert.Same(blocked, entry.Exception);
        Assert.Contains("read whether the welcome note was dismissed", entry.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(typeof(ArgumentException))]
    [InlineData(typeof(NotFoundException))]
    [InlineData(typeof(ConflictException))]
    [InlineData(typeof(BusinessRuleException))]
    [InlineData(typeof(DependencyUnavailableException))]
    public void ActionFailed_ShowsTheRuleTheServiceEnforced(Type ruleViolation)
    {
        var violation = (Exception)Activator.CreateInstance(ruleViolation, "A suspended partner can't submit modules.")!;

        var message = PortalErrors.ActionFailed(_log, "submit the module", violation);

        Assert.Equal(violation.Message, message);
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Information, entry.Level);
        Assert.Same(violation, entry.Exception);
    }

    [Fact]
    public void ActionFailed_ShowsAnArgumentRefusalWithoutTheFrameworksAdditions_AndLogsTheExceptionWhole()
    {
        var refusal = new ArgumentOutOfRangeException("limit", 0, "limit must be between 1 and 100.");

        var message = PortalErrors.ActionFailed(_log, "load the history", refusal);

        Assert.Equal("limit must be between 1 and 100.", message);
        Assert.Same(refusal, Assert.Single(_log.Entries).Exception);
        Assert.Contains("(Parameter 'limit')", refusal.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void ActionFailed_SaysWhichArgumentAGuardClauseFoundMissing()
    {
        var message = PortalErrors.ActionFailed(_log, "submit the module", FrameworkGuards.Blank("version"));

        Assert.Equal("version is required.", message);
    }

    [Theory]
    [InlineData(typeof(Exception))]
    [InlineData(typeof(HttpRequestException))]
    [InlineData(typeof(TimeoutException))]
    [InlineData(typeof(InvalidOperationException))] // a library's, not one of ours
    [InlineData(typeof(System.Collections.Generic.KeyNotFoundException))] // a dictionary miss, not a NotFoundException
    [InlineData(typeof(ObjectDisposedException))] // an InvalidOperationException too, and not a rule
    public void ActionFailed_KeepsAnUnexpectedFailureOutOfTheMessage_AndLogsItAsAnError(Type unexpected)
    {
        var failure = (Exception)Activator.CreateInstance(unexpected, InternalDetail)!;

        var message = PortalErrors.ActionFailed(_log, "approve the confirmation", failure);

        Assert.StartsWith("Couldn't approve the confirmation.", message, StringComparison.Ordinal);
        Assert.DoesNotContain(InternalDetail, message, StringComparison.Ordinal);
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Error, entry.Level);
        Assert.Same(failure, entry.Exception);
    }
}
