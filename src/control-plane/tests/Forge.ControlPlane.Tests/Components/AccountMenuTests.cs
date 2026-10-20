using System.Security.Claims;
using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.AspNetCore.Components.Authorization;
using Microsoft.AspNetCore.Components.Forms;
using Microsoft.AspNetCore.Components.Web;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using Microsoft.FluentUI.AspNetCore.Components;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The header's account menu, Azure portal style: who is signed in, the directory and the roles,
/// and the sign-out that fits how the user got in. Display only; it grants nothing.
/// </summary>
public sealed class AccountMenuTests : BunitContext
{
    private const string Domain = "contoso.example";
    private const string TriggerSelector = "#account-menu-button";

    public AccountMenuTests()
    {
        JSInterop.Mode = JSRuntimeMode.Loose;
        Services.AddFluentUIComponents();
        Services.AddSingleton<IConfiguration>(new ConfigurationBuilder()
            .AddInMemoryCollection([new KeyValuePair<string, string?>("AzureAd:Domain", Domain)])
            .Build());
        Services.AddSingleton<AntiforgeryStateProvider, TestAntiforgeryStateProvider>();
    }

    [Fact]
    public void Button_ShowsInitialsNameAndDirectory()
    {
        var menu = RenderFor(TestPlatformPrincipal.DemoModeUser(), demoMode: true);

        var button = menu.Find(TriggerSelector);
        Assert.Equal($"Account: {TestPlatformPrincipal.Name}", button.GetAttribute("aria-label"));
        Assert.Equal("AL", button.QuerySelector("fluent-avatar")?.GetAttribute("initials"));
        Assert.Equal(TestPlatformPrincipal.Name, button.QuerySelector(".forge-account-trigger__name")?.TextContent);
        Assert.Equal(Domain, button.QuerySelector(".forge-account-trigger__directory")?.TextContent);
    }

    [Fact]
    public void Panel_ShowsWhoIsSignedIn()
    {
        var menu = RenderFor(TestPlatformPrincipal.DemoModeUser(), demoMode: true);

        var panel = menu.Find("#account-menu-panel");
        Assert.Contains(TestPlatformPrincipal.UserName, panel.TextContent);
        Assert.Contains(Domain, panel.TextContent);
        Assert.Equal(
            [TestPlatformPrincipal.TenantId, TestPlatformPrincipal.ObjectId],
            panel.QuerySelectorAll("code").Select(c => c.TextContent));
        Assert.Contains("Microsoft Entra ID (platform sign-in)", panel.TextContent);
        Assert.Equal(DemoAuthHandler.DemoRoles, panel.QuerySelectorAll("fluent-badge").Select(b => b.TextContent.Trim()));
        Assert.Contains("Granted by demo mode", panel.TextContent);
    }

    [Fact]
    public void PlatformSignIn_SignsOutThroughThePlatform_WithAFullPageLoad()
    {
        var menu = RenderFor(TestPlatformPrincipal.DemoModeUser(), demoMode: true);

        var signOut = menu.Find("fluent-anchor-button.forge-account-panel__signout");
        Assert.Equal(ForgeAuthentication.PlatformSignOutPath, signOut.GetAttribute("href"));
        Assert.Equal("true", signOut.GetAttribute("force-load"));
        Assert.Empty(menu.FindAll("form"));
    }

    [Fact]
    public void EntraIdSignIn_SignsOutWithAnAntiforgeryProtectedPost()
    {
        var menu = RenderFor(EntraIdUser(), demoMode: false);

        var form = menu.Find("form.forge-account-panel__signout");
        Assert.Equal("post", form.GetAttribute("method"));
        Assert.Equal(ForgeAuthentication.SignOutPath, form.GetAttribute("action"));
        Assert.NotNull(form.QuerySelector("input[type=hidden][name=__RequestVerificationToken]"));
        Assert.Equal("submit", form.QuerySelector("fluent-button")?.GetAttribute("type"));
        Assert.Empty(menu.FindAll("fluent-anchor-button"));
        Assert.DoesNotContain("Granted by demo mode", menu.Markup);
    }

    [Fact]
    public void LocalDemo_ShowsTheDemoOperator_WithoutSignOut()
    {
        var menu = RenderFor(LocalDemoUser(), demoMode: true);

        Assert.Equal("Account: Demo Operator", menu.Find(TriggerSelector).GetAttribute("aria-label"));
        Assert.Equal("Local demo", menu.Find(".forge-account-trigger__directory").TextContent);
        Assert.Contains("Local demo identity", menu.Markup);
        Assert.DoesNotContain("<dt>Directory</dt>", menu.Markup);
        Assert.Empty(menu.FindAll(".forge-account-panel__signout"));
    }

    [Fact]
    public void AnonymousVisitor_SeesNoMenu()
    {
        var menu = RenderFor(new ClaimsPrincipal(new ClaimsIdentity()), demoMode: true);

        Assert.Empty(menu.FindAll(TriggerSelector));
    }

    [Fact]
    public void Button_OpensAndClosesThePanel()
    {
        var menu = RenderFor(TestPlatformPrincipal.DemoModeUser(), demoMode: true);

        menu.Find(TriggerSelector).Click();
        AssertOpen(menu, open: true);

        menu.Find(TriggerSelector).Click();
        AssertOpen(menu, open: false);
    }

    [Fact]
    public void Escape_ClosesThePanel_AndReturnsFocusToTheButton()
    {
        var menu = RenderFor(TestPlatformPrincipal.DemoModeUser(), demoMode: true);
        menu.Find(TriggerSelector).Click();

        menu.Find("#account-menu-panel").KeyDown(new KeyboardEventArgs { Key = "Escape" });

        AssertOpen(menu, open: false);
        JSInterop.VerifyFocusAsyncInvoke();
    }

    [Fact]
    public void OtherKeys_LeaveThePanelOpen()
    {
        var menu = RenderFor(TestPlatformPrincipal.DemoModeUser(), demoMode: true);
        menu.Find(TriggerSelector).Click();

        menu.Find("#account-menu-panel").KeyDown(new KeyboardEventArgs { Key = "Tab" });

        AssertOpen(menu, open: true);
    }

    [Fact]
    public void CopyButton_CopiesTheValue_AndAnnouncesIt()
    {
        var menu = RenderFor(TestPlatformPrincipal.DemoModeUser(), demoMode: true);

        menu.Find("fluent-button[aria-label='Copy Object ID']").Click();

        var copy = JSInterop.VerifyInvoke("navigator.clipboard.writeText");
        Assert.Equal(TestPlatformPrincipal.ObjectId, copy.Arguments[0]);
        Assert.Equal("Object ID copied", menu.Find("[role=status]").TextContent);
    }

    private IRenderedComponent<AccountMenu> RenderFor(ClaimsPrincipal user, bool demoMode)
    {
        Services.AddSingleton(Options.Create(new ForgeOptions { DemoMode = demoMode }));
        return Render<AccountMenu>(parameters =>
            parameters.AddCascadingValue(Task.FromResult(new AuthenticationState(user))));
    }

    private static void AssertOpen(IRenderedComponent<AccountMenu> menu, bool open)
    {
        var expected = open ? "true" : "false";
        Assert.Equal(expected, menu.Find(TriggerSelector).GetAttribute("aria-expanded"));
        Assert.Equal(expected, menu.Find("fluent-popover-b").GetAttribute("opened"));
    }

    private static ClaimsPrincipal EntraIdUser() => new(new ClaimsIdentity(
        [
            new Claim("name", "Grace Hopper"),
            new Claim("preferred_username", "grace@contoso.example"),
            new Claim("oid", "00000000-0000-0000-0000-0000000000d1"),
            new Claim("tid", "00000000-0000-0000-0000-0000000000e1"),
            new Claim(ClaimTypes.Role, ForgeRoles.Operator),
        ],
        "AuthenticationTypes.Federation"));

    private static ClaimsPrincipal LocalDemoUser()
    {
        var identity = new ClaimsIdentity([new Claim(ClaimTypes.Name, "Demo Operator")], DemoAuthHandler.SchemeName);
        DemoAuthHandler.AddDemoRoles(identity);
        return new ClaimsPrincipal(identity);
    }

    // The app's provider hands out the token issued with the page; any token will do for rendering.
    private sealed class TestAntiforgeryStateProvider : AntiforgeryStateProvider
    {
        public override AntiforgeryRequestToken? GetAntiforgeryToken() => new("test-token", "__RequestVerificationToken");
    }
}
