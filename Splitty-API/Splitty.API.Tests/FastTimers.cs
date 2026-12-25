using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;

namespace Splitty.API.Tests;

public static class FastTimers
{
    private static readonly TimeSpan Period = TimeSpan.FromMilliseconds(50);

    /// Runs the host's periodic work every 50 milliseconds, whatever period it asks for.
    public static WebApplicationFactory<Program> WithFastTimers(this WebApplicationFactory<Program> factory) =>
        factory.WithWebHostBuilder(builder =>
            builder.ConfigureTestServices(services =>
                services.AddSingleton<TimeProvider, FastTimeProvider>()));

    private sealed class FastTimeProvider : TimeProvider
    {
        public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period) =>
            base.CreateTimer(callback, state, Period, Period);
    }
}
