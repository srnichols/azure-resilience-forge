using Microsoft.AspNetCore.Components;
using Microsoft.AspNetCore.Components.Rendering;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>A blade with nothing in it, for tests of the blade layer itself.</summary>
internal sealed class TestBlade : ComponentBase
{
    protected override void BuildRenderTree(RenderTreeBuilder builder)
    {
        builder.OpenElement(0, "div");
        builder.AddAttribute(1, "class", "forge-blade");
        builder.AddContent(2, "A blade");
        builder.CloseElement();
    }
}
