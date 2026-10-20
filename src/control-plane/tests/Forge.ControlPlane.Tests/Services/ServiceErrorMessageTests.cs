using System.Globalization;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// What a caller reads of a refusal (open item oi-error-text-polish). The message of an <see cref="ArgumentException"/>
/// is the service's own words plus what the framework adds for a developer: <c> (Parameter 'size')</c> on the end and,
/// for a range check, a second line, <c>Actual value was 0.</c>. "Parameter" is a C# word, the second line is noise to
/// an agent, and the name can differ from the one the caller used. <see cref="ServiceErrors.MessageOf"/> removes both,
/// once, for MCP, GraphQL, the HTTP API, the workflows and the portal. The framework's generic wording for a missing
/// value ("Value cannot be null.") only said which value in that suffix, so it becomes "name is required.". These tests
/// call the framework's real guard clauses, so a change in its wording fails here instead of reaching a caller.
/// </summary>
public sealed class ServiceErrorMessageTests
{
    [Fact]
    public void TheParameterSuffix_IsRemovedFromAMessageTheServiceWrote()
    {
        var refusal = new ArgumentException("Unknown region 'mars'. Valid values: eastus2, westus3.", "region");
        Assert.Contains("(Parameter 'region')", refusal.Message, StringComparison.Ordinal);

        Assert.Equal("Unknown region 'mars'. Valid values: eastus2, westus3.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void OnlyTheSuffixTheFrameworkAdded_IsRemoved()
    {
        var refusal = new ArgumentException("Choose one of (Parameter 'size') or 'type'.", "size");
        Assert.EndsWith("or 'type'. (Parameter 'size')", refusal.Message, StringComparison.Ordinal);

        Assert.Equal("Choose one of (Parameter 'size') or 'type'.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void AMessageWithoutAParameterName_IsLeftAsWritten()
    {
        var refusal = new ArgumentException("Invalid recovery tier: 'platinum'. Valid values: Bronze, Silver, Gold.");

        Assert.Equal("Invalid recovery tier: 'platinum'. Valid values: Bronze, Silver, Gold.", ServiceErrors.MessageOf(refusal));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-5)]
    [InlineData(1000)]
    [InlineData(100.5)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData("a value that isn't a number")]
    public void ARangeCheck_LosesBothTheSuffixAndTheActualValueLine(object actual)
    {
        var refusal = new ArgumentOutOfRangeException(nameof(actual), actual, "threshold must be between 0 and 100.");
        Assert.Contains("Actual value was", refusal.Message, StringComparison.Ordinal);

        Assert.Equal("threshold must be between 0 and 100.", ServiceErrors.MessageOf(refusal));
    }

    [Fact]
    public void TheActualValueLine_IsRemovedInAnyCulture()
    {
        var original = CultureInfo.CurrentCulture;
        try
        {
            CultureInfo.CurrentCulture = new CultureInfo("fr-FR");
            var refusal = new ArgumentOutOfRangeException("threshold", 100.5, "threshold must be between 0 and 100.");
            if (!refusal.Message.Contains("100,5", StringComparison.Ordinal))
            {
                Assert.Skip("This environment has no culture that writes a decimal comma (invariant globalization).");
            }

            Assert.Equal("threshold must be between 0 and 100.", ServiceErrors.MessageOf(refusal));
        }
        catch (CultureNotFoundException)
        {
            Assert.Skip("The French culture isn't available here (invariant globalization).");
        }
        finally
        {
            CultureInfo.CurrentCulture = original;
        }
    }

    [Fact]
    public void AGuardClauseForAMissingValue_SaysWhichArgumentIsRequired()
    {
        Assert.Equal("attachmentPoints is required.", ServiceErrors.MessageOf(FrameworkGuards.Null("attachmentPoints")));
        Assert.Equal("name is required.", ServiceErrors.MessageOf(FrameworkGuards.Blank("name")));
        Assert.Equal("name is required.", ServiceErrors.MessageOf(FrameworkGuards.BlankButNull("name")));
        Assert.Equal("reason is required.", ServiceErrors.MessageOf(FrameworkGuards.Empty("reason")));
    }

    [Fact]
    public void AGuardClauseForANumberOutOfRange_KeepsTheFrameworksSentence_WithoutItsAdditions()
    {
        Assert.Equal("size ('0') must be a non-zero value.", ServiceErrors.MessageOf(FrameworkGuards.Zero("size")));
        Assert.Equal("n ('5') must be less than or equal to '3'.", ServiceErrors.MessageOf(FrameworkGuards.TooBig("n", 5, 3)));
    }

    [Fact]
    public void AnOutOfRangeArgumentWithoutAMessage_SaysWhichArgument()
    {
        Assert.Equal("limit is out of range.", ServiceErrors.MessageOf(new ArgumentOutOfRangeException("limit")));
    }

    [Fact]
    public void AGenericMessageWithNoParameterName_IsKeptAsTheFrameworkWroteIt()
    {
        // Without a name there is nothing better to say.
        Assert.Equal("Value cannot be null.", ServiceErrors.MessageOf(new ArgumentNullException()));
        Assert.Equal("Value cannot be null.", ServiceErrors.MessageOf(new ArgumentNullException(string.Empty)));
    }

    [Theory]
    [InlineData(typeof(NotFoundException))]
    [InlineData(typeof(ConflictException))]
    [InlineData(typeof(BusinessRuleException))]
    [InlineData(typeof(DependencyUnavailableException))]
    public void ATypedRefusal_IsShownExactlyAsWritten(Type refusalType)
    {
        var text = "Region 'eastus2' is full (Parameter 'region')" + Environment.NewLine + "Actual value was 0.";
        var refusal = (Exception)Activator.CreateInstance(refusalType, text)!;

        Assert.Equal(text, ServiceErrors.MessageOf(refusal));
    }

    [Theory]
    [InlineData(typeof(Exception))]
    [InlineData(typeof(InvalidOperationException))]
    [InlineData(typeof(HttpRequestException))]
    [InlineData(typeof(System.Collections.Generic.KeyNotFoundException))]
    public void AnythingElse_IsNeverShown(Type failureType)
    {
        var failure = (Exception)Activator.CreateInstance(failureType, "connection to cosmos-forge-dev.documents.azure.com refused")!;

        Assert.Equal(ServiceErrors.UnexpectedMessage, ServiceErrors.MessageOf(failure));
    }

    [Fact]
    public void Describe_CarriesTheCleanedText_WithTheValidationCodeAndStatus()
    {
        var error = ServiceErrors.Describe(FrameworkGuards.Blank("name"));

        Assert.Equal(new ServiceError("VALIDATION", "name is required.", 400, ServiceErrorKind.Validation), error);
    }
}
