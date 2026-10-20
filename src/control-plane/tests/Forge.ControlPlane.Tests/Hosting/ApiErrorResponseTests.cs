using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Services;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging.Abstractions;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// What an HTTP API caller is told when a request fails (Batch 10b-2 / arch-review finding A-8). The portal's error
/// page is HTML, which no API client can use, so a failure on an API path (<c>/api</c>, <c>/mcp</c>,
/// <c>/graphql</c>, <c>/.well-known</c>) is answered as RFC 9457 problem details: a service's deliberate refusal
/// with its own message, status and a stable <c>code</c>, and anything else as a 500 that says nothing about the
/// cause. Pages keep the error page.
/// </summary>
public sealed class ApiErrorResponseTests
{
    private const string ProblemJson = "application/problem+json";

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Theory]
    [InlineData("/api/scenarios/switch")]
    [InlineData("/mcp")]
    [InlineData("/graphql")]
    [InlineData("/.well-known/forge.json")]
    public async Task ARefusalOnAnApiPath_IsProblemJson_WithItsStatusAndCode(string path)
    {
        var (handler, context) = Arrange(path);

        var handled = await handler.TryHandleAsync(context, new ConflictException("The scenario is already being applied."), Ct);

        Assert.True(handled);
        Assert.Equal(StatusCodes.Status409Conflict, context.Response.StatusCode);
        var problem = await ReadProblemAsync(context);
        Assert.Equal(409, problem.GetProperty("status").GetInt32());
        Assert.Equal("The scenario is already being applied.", problem.GetProperty("detail").GetString());
        Assert.Equal("CONFLICT", problem.GetProperty("code").GetString());
        Assert.False(string.IsNullOrEmpty(problem.GetProperty("traceId").GetString()));
    }

    [Theory]
    [InlineData(typeof(ArgumentException), 400, "VALIDATION")]
    [InlineData(typeof(NotFoundException), 404, "NOT_FOUND")]
    [InlineData(typeof(ConflictException), 409, "CONFLICT")]
    [InlineData(typeof(BusinessRuleException), 422, "BUSINESS_RULE")]
    [InlineData(typeof(DependencyUnavailableException), 503, "UNAVAILABLE")]
    public async Task EachKindOfRefusal_HasItsOwnStatusAndCode(Type exceptionType, int status, string code)
    {
        var (handler, context) = Arrange("/api/anything");

        await handler.TryHandleAsync(context, (Exception)Activator.CreateInstance(exceptionType, "Why it was refused.")!, Ct);

        Assert.Equal(status, context.Response.StatusCode);
        var problem = await ReadProblemAsync(context);
        Assert.Equal(code, problem.GetProperty("code").GetString());
        Assert.Equal("Why it was refused.", problem.GetProperty("detail").GetString());
    }

    [Fact]
    public async Task AnArgumentRefusal_IsShownWithoutTheFrameworksAdditions()
    {
        var (handler, context) = Arrange("/api/anything");

        await handler.TryHandleAsync(context, new ArgumentOutOfRangeException("limit", 0, "limit must be between 1 and 100."), Ct);

        Assert.Equal(StatusCodes.Status400BadRequest, context.Response.StatusCode);
        var problem = await ReadProblemAsync(context);
        Assert.Equal("limit must be between 1 and 100.", problem.GetProperty("detail").GetString());
        Assert.Equal("VALIDATION", problem.GetProperty("code").GetString());
    }

    [Fact]
    public async Task AnUnexpectedFailureOnAnApiPath_IsA500_ThatSaysNothingAboutTheCause()
    {
        var (handler, context) = Arrange("/api/anything");

        await handler.TryHandleAsync(context, new InvalidOperationException("connection to cosmos-forge-dev.documents.azure.com refused"), Ct);

        Assert.Equal(StatusCodes.Status500InternalServerError, context.Response.StatusCode);
        var problem = await ReadProblemAsync(context);
        Assert.Equal("INTERNAL_ERROR", problem.GetProperty("code").GetString());
        Assert.Equal(ServiceErrors.UnexpectedMessage, problem.GetProperty("detail").GetString());
        Assert.DoesNotContain("cosmos-forge-dev", problem.ToString(), StringComparison.Ordinal);
    }

    [Theory]
    [InlineData("/")]
    [InlineData("/cells")]
    [InlineData("/_blazor")]
    [InlineData("/apiary")] // starts with "/api" but isn't under it
    public async Task APageRequest_IsLeftToTheErrorPage(string path)
    {
        var (handler, context) = Arrange(path);

        var handled = await handler.TryHandleAsync(context, new InvalidOperationException("boom"), Ct);

        Assert.False(handled);
        Assert.Equal(0, context.Response.Body.Length);
    }

    [Fact]
    public async Task WithoutTheMiddlewaresPathFeature_TheRequestPathDecides()
    {
        var (handler, context) = Arrange("/api/anything");
        context.Features.Set<IExceptionHandlerPathFeature>(null);
        context.Request.Path = "/api/anything";

        var handled = await handler.TryHandleAsync(context, new NotFoundException("Nothing there."), Ct);

        Assert.True(handled);
        Assert.Equal(StatusCodes.Status404NotFound, context.Response.StatusCode);
    }

    [Fact]
    public async Task ABlankScenarioId_IsAValidationProblem()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        using var client = factory.CreateClient();

        using var response = await client.PostAsJsonAsync("/api/scenarios/switch", new { scenarioId = " " }, Ct);

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        Assert.Equal(ProblemJson, response.Content.Headers.ContentType?.MediaType);
        using var problem = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        Assert.Equal("VALIDATION", problem.RootElement.GetProperty("code").GetString());
        Assert.Equal("scenarioId is required.", problem.RootElement.GetProperty("detail").GetString());
    }

    [Fact]
    public async Task ARefusalFromAnApiEndpoint_IsProblemJson_ThroughTheRealPipeline()
    {
        var switcher = new Mock<IScenarioSwitcher>();
        switcher.Setup(s => s.ApplyAsync("busy", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new ConflictException("Another scenario is being applied. Try again."));
        await using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.ConfigureTestServices(services => services.AddSingleton(switcher.Object)));
        using var client = factory.CreateClient();

        using var response = await client.PostAsJsonAsync("/api/scenarios/switch", new { scenarioId = "busy" }, Ct);

        Assert.Equal(HttpStatusCode.Conflict, response.StatusCode);
        Assert.Equal(ProblemJson, response.Content.Headers.ContentType?.MediaType);
        using var problem = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        Assert.Equal("CONFLICT", problem.RootElement.GetProperty("code").GetString());
        Assert.Equal("Another scenario is being applied. Try again.", problem.RootElement.GetProperty("detail").GetString());
    }

    [Fact]
    public async Task AGuardClauseRefusalFromAnApiEndpoint_NamesTheArgument_ThroughTheRealPipeline()
    {
        var switcher = new Mock<IScenarioSwitcher>();
        switcher.Setup(s => s.ApplyAsync("odd", It.IsAny<CancellationToken>()))
            .ThrowsAsync(FrameworkGuards.Blank("scenarioId"));
        await using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.ConfigureTestServices(services => services.AddSingleton(switcher.Object)));
        using var client = factory.CreateClient();

        using var response = await client.PostAsJsonAsync("/api/scenarios/switch", new { scenarioId = "odd" }, Ct);

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        Assert.Equal(ProblemJson, response.Content.Headers.ContentType?.MediaType);
        using var problem = JsonDocument.Parse(await response.Content.ReadAsStringAsync(Ct));
        Assert.Equal("VALIDATION", problem.RootElement.GetProperty("code").GetString());
        Assert.Equal("scenarioId is required.", problem.RootElement.GetProperty("detail").GetString());
    }

    [Fact]
    public async Task AnUnexpectedFailureFromAnApiEndpoint_IsAGenericProblem_ThroughTheRealPipeline()
    {
        var switcher = new Mock<IScenarioSwitcher>();
        switcher.Setup(s => s.ApplyAsync("broken", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Cosmos DB account cosmos-forge-dev rejected the request"));
        await using var factory = TestHosts.Create("Staging", demoMode: true)
            .WithWebHostBuilder(builder => builder.ConfigureTestServices(services => services.AddSingleton(switcher.Object)));
        using var client = factory.CreateClient();

        using var response = await client.PostAsJsonAsync("/api/scenarios/switch", new { scenarioId = "broken" }, Ct);

        Assert.Equal(HttpStatusCode.InternalServerError, response.StatusCode);
        Assert.Equal(ProblemJson, response.Content.Headers.ContentType?.MediaType);
        var body = await response.Content.ReadAsStringAsync(Ct);
        Assert.DoesNotContain("cosmos-forge-dev", body, StringComparison.Ordinal);
        using var problem = JsonDocument.Parse(body);
        Assert.Equal("INTERNAL_ERROR", problem.RootElement.GetProperty("code").GetString());
    }

    // Mirrors the exception-handling middleware, which moves Request.Path to the error page and records the path that
    // failed on a feature before it calls a handler.
    private static (ApiExceptionHandler Handler, DefaultHttpContext Context) Arrange(string failedPath)
    {
        var services = new ServiceCollection().AddLogging().AddProblemDetails().BuildServiceProvider();
        var context = new DefaultHttpContext { RequestServices = services };
        context.Request.Path = "/Error";
        context.Features.Set<IExceptionHandlerPathFeature>(new ExceptionHandlerFeature { Path = failedPath, Error = new InvalidOperationException() });
        context.Response.Body = new MemoryStream();
        var handler = new ApiExceptionHandler(services.GetRequiredService<IProblemDetailsService>(), NullLogger<ApiExceptionHandler>.Instance);
        return (handler, context);
    }

    private static async Task<JsonElement> ReadProblemAsync(DefaultHttpContext context)
    {
        Assert.Equal(ProblemJson, context.Response.ContentType?.Split(';')[0]);
        context.Response.Body.Position = 0;
        using var document = await JsonDocument.ParseAsync(context.Response.Body, cancellationToken: Ct);
        return document.RootElement.Clone();
    }
}
