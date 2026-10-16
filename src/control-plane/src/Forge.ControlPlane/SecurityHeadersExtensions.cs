namespace Forge.ControlPlane;

/// <summary>Response headers that are safe for every response the portal serves.</summary>
public static class SecurityHeadersExtensions
{
    // Browser features the portal never uses; denying them limits what injected content could do.
    private const string PermissionsPolicy = "camera=(), microphone=(), geolocation=(), payment=(), usb=()";

    /// <summary>
    /// Adds <c>X-Content-Type-Options: nosniff</c>, a strict <c>Referrer-Policy</c> and a
    /// <c>Permissions-Policy</c> to every response. Framing is already restricted by Blazor's
    /// <c>frame-ancestors 'self'</c>; HSTS comes from <c>UseHsts</c>.
    /// </summary>
    public static IApplicationBuilder UseSecurityHeaders(this IApplicationBuilder app)
    {
        ArgumentNullException.ThrowIfNull(app);
        return app.Use(static (context, next) =>
        {
            var headers = context.Response.Headers;
            headers.XContentTypeOptions = "nosniff";
            headers["Referrer-Policy"] = "strict-origin-when-cross-origin";
            headers["Permissions-Policy"] = PermissionsPolicy;
            return next(context);
        });
    }
}
