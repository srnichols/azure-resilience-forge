using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Components.Grid;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The pending-confirmations grid on the Agents, Agent detail and Confirmation queue pages. An administrator's
/// decision is recorded once however often it's pressed, a failed decision becomes a toast rather than breaking
/// the page, and anyone else is refused.
/// </summary>
public sealed class ConfirmationsGridTests : PageTestBase
{
    private static readonly AgentConfirmation Pending = new()
    {
        Id = "conf-001",
        AgentSlug = "drift-sentinel",
        Action = "plugin_restart",
        ImpactSummary = "Restart litware-adapter",
        Status = "pending",
        CreatedAt = DateTimeOffset.UtcNow.AddHours(-1),
    };

    private int _decided;

    [Fact]
    public void Approve_RecordsTheDecision_AndTellsThePage()
    {
        var cut = RenderGrid();

        Button(cut, "Approve").Click();

        AgentCatalogServiceMock.Verify(s => s.ApproveConfirmationAsync("conf-001", It.IsAny<CancellationToken>()), Times.Once);
        Assert.Equal(1, _decided);
    }

    [Fact]
    public async Task WhileADecisionIsInFlight_TheButtonsAreDisabled_AndAnotherPressIsIgnored()
    {
        var approval = new TaskCompletionSource();
        AgentCatalogServiceMock
            .Setup(s => s.ApproveConfirmationAsync("conf-001", It.IsAny<CancellationToken>()))
            .Returns(approval.Task);
        var cut = RenderGrid();

        Button(cut, "Approve").Click();

        Assert.True(Button(cut, "Approve").HasAttribute("disabled"));
        Assert.True(Button(cut, "Reject").HasAttribute("disabled"));

        // A press that reaches the handler anyway (one already queued, say) is ignored too. The handler runs up
        // to the pending approval synchronously, so a second call to the service would already have happened.
        var approve = cut.FindComponents<FluentButton>().Single(b => b.Find("fluent-button").TextContent.Trim() == "Approve");
        await cut.InvokeAsync(() => { _ = approve.Instance.OnClick.InvokeAsync(new MouseEventArgs()); });
        AgentCatalogServiceMock.Verify(s => s.ApproveConfirmationAsync("conf-001", It.IsAny<CancellationToken>()), Times.Once);

        approval.SetResult();
        cut.WaitForAssertion(() => Assert.False(Button(cut, "Approve").HasAttribute("disabled")), DispatcherWait);
        Assert.Equal(1, _decided);
    }

    [Fact]
    public void AFailedDecision_ShowsAToast_AndTheGridCarriesOn()
    {
        AgentCatalogServiceMock
            .Setup(s => s.RejectConfirmationAsync("conf-001", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException("connection to cosmos-forge-dev refused"));
        var toasts = Render<FluentToastProvider>();
        var cut = RenderGrid();

        Button(cut, "Reject").Click();

        toasts.WaitForAssertion(() => Assert.Contains("Couldn't reject the confirmation.", toasts.Markup), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", toasts.Markup);
        Assert.False(Button(cut, "Reject").HasAttribute("disabled"));
        Assert.Equal(0, _decided);
    }

    [Fact]
    public void ADecisionAnotherAdministratorMadeFirst_ShowsWhy_AndTheGridReloads()
    {
        AgentCatalogServiceMock
            .Setup(s => s.ApproveConfirmationAsync("conf-001", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new ConflictException("Confirmation 'conf-001' has already been rejected."));
        var toasts = Render<FluentToastProvider>();
        var cut = RenderGrid();

        Button(cut, "Approve").Click();

        toasts.WaitForAssertion(() => Assert.Contains("Confirmation 'conf-001' has already been rejected.", toasts.Markup), DispatcherWait);
        Assert.Equal(1, _decided);
    }

    [Fact]
    public void AnUnexpectedFailure_ShowsAFixedToast_WhateverItsType()
    {
        AgentCatalogServiceMock
            .Setup(s => s.ApproveConfirmationAsync("conf-001", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new InvalidOperationException("Cosmos DB account cosmos-forge-dev rejected the request"));
        var toasts = Render<FluentToastProvider>();
        var cut = RenderGrid();

        Button(cut, "Approve").Click();

        toasts.WaitForAssertion(() => Assert.Contains("Couldn't approve the confirmation.", toasts.Markup), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", toasts.Markup);
        Assert.Equal(0, _decided);
    }

    [Fact]
    public void AnOperator_IsRefused()
    {
        var auth = this.AddAuthorization();
        auth.SetAuthorized("operator-user");
        auth.SetRoles(ForgeRoles.Operator);
        var toasts = Render<FluentToastProvider>();
        var cut = RenderGrid();

        Button(cut, "Approve").Click();

        toasts.WaitForAssertion(() => Assert.Contains("Only a platform administrator can approve the confirmation.", toasts.Markup), DispatcherWait);
        AgentCatalogServiceMock.Verify(s => s.ApproveConfirmationAsync(It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        Assert.Equal(0, _decided);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void TheAgentColumn_IsLeftOut_OnTheAgentsOwnPage(bool showAgent)
    {
        var cut = RenderGrid(showAgent);

        Assert.Equal(showAgent, cut.Markup.Contains("drift-sentinel", StringComparison.Ordinal));
        Assert.Contains("plugin_restart", cut.Markup, StringComparison.Ordinal);
    }

    // At 1440px with the navigation open, an fr share alone left the cell narrower than the two buttons and clipped
    // Reject ("Re"); the column has a floor now (GridColumns.TwoButtonsMinimum).
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void TheActionsColumn_KeepsRoomForBothButtons(bool showAgent)
    {
        var cut = RenderGrid(showAgent);

        Assert.Contains($"minmax({GridColumns.TwoButtonsMinimum}, 0.7fr)", cut.Markup, StringComparison.Ordinal);
    }

    private IRenderedComponent<ConfirmationsGrid> RenderGrid(bool showAgent = true) =>
        Render<ConfirmationsGrid>(p => p
            .Add(x => x.Items, new[] { Pending }.AsQueryable())
            .Add(x => x.ShowAgent, showAgent)
            .Add(x => x.OnDecided, () => _decided++));

    private static IElement Button(IRenderedComponent<ConfirmationsGrid> cut, string text) =>
        cut.FindAll("fluent-button").Single(b => b.TextContent.Trim() == text);
}
