using Microsoft.JSInterop;

namespace Forge.ControlPlane.Components;

/// <summary>
/// Calls the portal's own browser scripts (wwwroot/js) for something the page can do without, such as keyboard handling or a
/// remembered preference. What can go wrong is told apart. A script that is missing or throws (<see cref="JSException"/>) is a
/// deploy or code problem, so it is logged as a warning and the caller carries on. A circuit that has ended
/// (<see cref="JSDisconnectedException"/>, <see cref="OperationCanceledException"/>) is routine, so nothing is logged. Any other
/// exception is a bug and is thrown, which a bare <c>catch</c> would have hidden.
/// </summary>
/// <remarks>
/// A call made while a page is rendered statically throws <see cref="InvalidOperationException"/>, because there is no browser
/// yet. That is not caught here, since it means the caller is in the wrong place: make calls from <c>OnAfterRenderAsync</c> or
/// an event handler, and from <c>DisposeAsync</c> only if the component got that far.
/// </remarks>
public static class BrowserScript
{
    /// <summary>Calls a script function that returns nothing.</summary>
    /// <param name="js">The JavaScript runtime.</param>
    /// <param name="log">The calling component's logger.</param>
    /// <param name="function">The function, as the runtime names it: <c>forgeBlades.open</c>.</param>
    /// <param name="action">What it was for, as it reads after "couldn't": <c>make the blade layer modal</c>.</param>
    /// <param name="args">The function's arguments.</param>
    /// <returns><see langword="true"/> if the call went through, <see langword="false"/> if it could not be made.</returns>
    public static async Task<bool> TryCallAsync(this IJSRuntime js, ILogger log, string function, string action, params object?[] args)
    {
        try
        {
            await js.InvokeVoidAsync(function, args);
            return true;
        }
        catch (JSException ex)
        {
            PortalErrors.BrowserScriptUnavailable(log, action, ex);
            return false;
        }
        catch (Exception ex) when (ex is JSDisconnectedException or OperationCanceledException)
        {
            return false;
        }
    }

    /// <summary>Calls a script function that returns a value.</summary>
    /// <typeparam name="T">The type the function returns.</typeparam>
    /// <param name="js">The JavaScript runtime.</param>
    /// <param name="log">The calling component's logger.</param>
    /// <param name="function">The function, as the runtime names it: <c>forgeShortcuts.getDensity</c>.</param>
    /// <param name="action">What it was for, as it reads after "couldn't": <c>read the saved density</c>.</param>
    /// <param name="args">The function's arguments.</param>
    /// <returns>What the function returned, or <see langword="default"/> if the call could not be made.</returns>
    public static async Task<T?> TryReadAsync<T>(this IJSRuntime js, ILogger log, string function, string action, params object?[] args)
    {
        try
        {
            return await js.InvokeAsync<T>(function, args);
        }
        catch (JSException ex)
        {
            PortalErrors.BrowserScriptUnavailable(log, action, ex);
            return default;
        }
        catch (Exception ex) when (ex is JSDisconnectedException or OperationCanceledException)
        {
            return default;
        }
    }
}
