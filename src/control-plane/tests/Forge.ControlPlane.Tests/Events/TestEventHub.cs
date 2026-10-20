using Forge.ControlPlane.Events;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;

namespace Forge.ControlPlane.Tests.Events;

/// <summary>Builds a <see cref="ForgeEventHub"/> for tests, with production defaults unless overridden.</summary>
internal static class TestEventHub
{
    public static ForgeEventHub Create(ForgeEventHubOptions? options = null, TimeProvider? time = null) =>
        new(Options.Create(options ?? new ForgeEventHubOptions()), NullLogger<ForgeEventHub>.Instance, time ?? TimeProvider.System);
}
