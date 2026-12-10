using Maba.VCT.CustomerPortalApi.Mail;
using Maba.VCT.CustomerPortalApi.Options;

namespace Maba.VCT.CustomerPortalApi.Tests;

public class SmtpGuardTests
{
    [Theory]
    [InlineData("localhost")]
    [InlineData("LOCALHOST")]
    [InlineData("127.0.0.1")]
    [InlineData("::1")]
    public void Allows_a_local_catcher_on_loopback_in_development(string host)
    {
        Assert.Null(SmtpGuard.Check(new SmtpOptions { LocalCatcher = true, Host = host }, isDevelopment: true));
    }

    /// <summary>The reason the guard exists: LocalCatcher drops TLS and the login.</summary>
    [Fact]
    public void Refuses_a_local_catcher_outside_development()
    {
        var reason = SmtpGuard.Check(new SmtpOptions { LocalCatcher = true, Host = "localhost" }, isDevelopment: false);

        Assert.NotNull(reason);
        Assert.Contains("Development", reason);
    }

    [Theory]
    [InlineData("smtp.office365.com")]
    [InlineData("10.0.0.5")]
    [InlineData("localhost.example.com")]
    public void Refuses_a_local_catcher_towards_a_remote_host(string host)
    {
        var reason = SmtpGuard.Check(new SmtpOptions { LocalCatcher = true, Host = host }, isDevelopment: true);

        Assert.NotNull(reason);
        Assert.Contains(host, reason);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Leaves_the_real_relay_alone(bool isDevelopment)
    {
        Assert.Null(SmtpGuard.Check(new SmtpOptions(), isDevelopment));
    }

    [Fact]
    public void A_local_catcher_counts_as_configured_without_an_account()
    {
        Assert.True(new SmtpOptions { LocalCatcher = true }.IsConfigured);
        Assert.False(new SmtpOptions().IsConfigured);
        Assert.True(new SmtpOptions { User = "zimun@mba.co.il" }.IsConfigured);
    }
}
