using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Components.Blades;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// A test context that opens blades the way the portal does: pushed onto the blade service and shown by the blade host,
/// so a blade is built from the same parameters a page passes it (they are matched by name when the blade is created, so
/// a misspelt one fails here and not in a user's browser). Forms are read and filled as a user does, by label and by
/// button text.
/// </summary>
public abstract class BladeTestBase : PageTestBase
{
    protected IBladeService Blades => Services.GetRequiredService<IBladeService>();

    /// <summary>Pushes a blade and renders the host that shows it.</summary>
    protected async Task<IRenderedComponent<BladeHost>> OpenAsync<TBlade>(object? parameters = null)
        where TBlade : ComponentBase
    {
        await Blades.PushAsync<TBlade>(parameters);
        return Render<BladeHost>();
    }

    protected static Task TypeAsync(IRenderedComponent<IComponent> cut, string label, string value) =>
        cut.InvokeAsync(() => cut.FindComponents<FluentTextInput>().Single(input => input.Instance.Label == label).Instance.ValueChanged.InvokeAsync(value));

    protected static Task TypeInAreaAsync(IRenderedComponent<IComponent> cut, string label, string value) =>
        cut.InvokeAsync(() => cut.FindComponents<FluentTextArea>().Single(area => area.Instance.Label == label).Instance.ValueChanged.InvokeAsync(value));

    protected static Task PickAsync(IRenderedComponent<IComponent> cut, string label, string value) =>
        cut.InvokeAsync(() => Select(cut, label).Instance.ValueChanged.InvokeAsync(value));

    /// <summary>The value the select with this label currently holds.</summary>
    protected static string? SelectedOf(IRenderedComponent<IComponent> cut, string label) => Select(cut, label).Instance.Value;

    protected static List<string> OptionValues(IRenderedComponent<IComponent> cut, string label) =>
        OptionsOf(cut, label).Select(option => option.GetAttribute("value")!).ToList();

    protected static List<string> OptionTexts(IRenderedComponent<IComponent> cut, string label) =>
        OptionsOf(cut, label).Select(option => option.TextContent.Trim()).ToList();

    protected static IElement Button(IRenderedComponent<IComponent> cut, string text) =>
        cut.FindAll("fluent-button").Single(button => button.TextContent.Trim() == text);

    protected static bool IsDisabled(IElement button) => button.HasAttribute("disabled");

    private static IRenderedComponent<FluentSelect<string, string>> Select(IRenderedComponent<IComponent> cut, string label) =>
        cut.FindComponents<FluentSelect<string, string>>().Single(select => select.Instance.Label == label);

    private static IEnumerable<IElement> OptionsOf(IRenderedComponent<IComponent> cut, string label) =>
        cut.FindAll("fluent-field")
            .Single(field => field.QuerySelector("label")?.TextContent.Trim() == label)
            .QuerySelectorAll("fluent-option");
}
