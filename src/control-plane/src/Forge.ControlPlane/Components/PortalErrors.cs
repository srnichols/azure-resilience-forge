using Forge.ControlPlane.Services;

namespace Forge.ControlPlane.Components;

/// <summary>
/// How portal pages and components report a failure: the exception goes to the log (Application Insights),
/// and the user sees a message written for them.
/// </summary>
/// <remarks>
/// Logging goes through these source-generated methods because analyzer CA1848 forbids <c>ILogger.LogX</c>
/// calls, and the logging generator can't see Razor's generated code.
/// </remarks>
public static partial class PortalErrors
{
    /// <summary>Logs a failed load and returns a message for the page's error bar.</summary>
    /// <param name="logger">The page's logger.</param>
    /// <param name="what">What failed to load, as it reads after "Couldn't load": <c>customers</c>, <c>the dashboard</c>.</param>
    /// <param name="exception">What went wrong.</param>
    public static string LoadFailed(ILogger logger, string what, Exception exception)
    {
        LogLoadFailed(logger, what, exception);
        return $"Couldn't load {what}. Try again, and tell your platform administrator if it keeps happening.";
    }

    /// <summary>
    /// Logs a failed load the page can do without, such as the customer names it shows in place of IDs.
    /// The page carries on with less detail, so the user sees no error.
    /// </summary>
    /// <param name="logger">The page's logger.</param>
    /// <param name="what">What failed to load, as it reads after "Couldn't load": <c>customer names</c>.</param>
    /// <param name="exception">What went wrong.</param>
    public static void OptionalLoadFailed(ILogger logger, string what, Exception exception) =>
        LogOptionalLoadFailed(logger, what, exception);

    /// <summary>
    /// Logs a failed action and returns a message for the user. A refusal the service made on purpose (invalid input,
    /// something not found, a conflict, a business rule, an unavailable dependency) explains itself, so its message
    /// is shown; anything else, whatever its type, gets a fixed message, because its own text can carry internals
    /// (<see cref="ServiceErrors"/> decides which exceptions are refusals).
    /// </summary>
    /// <param name="logger">The page's logger.</param>
    /// <param name="action">The action, as it reads after "Couldn't": <c>approve the confirmation</c>.</param>
    /// <param name="exception">What went wrong.</param>
    public static string ActionFailed(ILogger logger, string action, Exception exception)
    {
        if (ServiceErrors.IsRefusal(exception))
        {
            LogActionRefused(logger, action, exception);
            return ServiceErrors.MessageOf(exception);
        }

        LogActionFailed(logger, action, exception);
        return $"Couldn't {action}. Try again, and tell your platform administrator if it keeps happening.";
    }

    /// <summary>
    /// Logs that the browser's storage couldn't be read or written, or that the circuit ended first. Storage is a
    /// nicety here (a one-time hint, a remembered choice), so the component carries on without it and the user sees no error.
    /// </summary>
    /// <param name="logger">The component's logger.</param>
    /// <param name="action">What it was doing, as it reads after "couldn't": <c>read whether the welcome note was dismissed</c>.</param>
    /// <param name="exception">What went wrong.</param>
    public static void BrowserStorageUnavailable(ILogger logger, string action, Exception exception) =>
        LogBrowserStorageUnavailable(logger, action, exception);

    /// <summary>
    /// Logs that a script a component leans on for a nicety isn't available, so the component carries on without it:
    /// the script didn't load (a page cached from an older deploy, say) or failed.
    /// </summary>
    /// <param name="logger">The component's logger.</param>
    /// <param name="action">What it was doing, as it reads after "couldn't": <c>make the blade layer modal</c>.</param>
    /// <param name="exception">What went wrong.</param>
    public static void BrowserScriptUnavailable(ILogger logger, string action, Exception exception) =>
        LogBrowserScriptUnavailable(logger, action, exception);

    [LoggerMessage(Level = LogLevel.Error, Message = "The portal couldn't load {What}")]
    private static partial void LogLoadFailed(ILogger logger, string what, Exception exception);

    [LoggerMessage(Level = LogLevel.Warning, Message = "The portal couldn't load {What}; the page shows less detail")]
    private static partial void LogOptionalLoadFailed(ILogger logger, string what, Exception exception);

    [LoggerMessage(Level = LogLevel.Error, Message = "The portal couldn't {Action}")]
    private static partial void LogActionFailed(ILogger logger, string action, Exception exception);

    [LoggerMessage(Level = LogLevel.Information, Message = "The portal refused to {Action}: a service rule rejected it")]
    private static partial void LogActionRefused(ILogger logger, string action, Exception exception);

    [LoggerMessage(Level = LogLevel.Debug, Message = "The portal couldn't {Action}: browser storage is unavailable or the circuit ended")]
    private static partial void LogBrowserStorageUnavailable(ILogger logger, string action, Exception exception);

    [LoggerMessage(Level = LogLevel.Warning, Message = "The portal couldn't {Action}: its browser script is missing or failed")]
    private static partial void LogBrowserScriptUnavailable(ILogger logger, string action, Exception exception);
}
