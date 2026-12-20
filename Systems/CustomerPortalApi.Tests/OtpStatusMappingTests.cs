using Maba.VCT.CustomerPortalApi.Data;

namespace Maba.VCT.CustomerPortalApi.Tests;

/// <summary>
/// MBA-1085: the database's 'Inactive' must reach the web front end as "inactive", which it shows as
/// "You can no longer access your account." - not as "unknown address" or "no open code".
/// </summary>
public class OtpStatusMappingTests
{
    private static CreateOtpResult Created(string status, int? retryAfter = null) =>
        new(status, null, retryAfter, null, null, null, null, 0, null);

    [Fact]
    public void ToRefusal_MapsInactiveToInactive()
    {
        Assert.Equal("inactive", CustomerAuthService.ToRefusal(Created("Inactive"))?.Status);
    }

    [Theory]
    [InlineData("EmailNotFound", "emailNotFound")]
    [InlineData("RateLimited", "rateLimited")]
    public void ToRefusal_KeepsTheOtherRefusals(string databaseStatus, string expected)
    {
        Assert.Equal(expected, CustomerAuthService.ToRefusal(Created(databaseStatus, 60))?.Status);
    }

    [Fact]
    public void ToRefusal_ReturnsNullForAnIssuedCode()
    {
        Assert.Null(CustomerAuthService.ToRefusal(Created("Created")));
    }

    [Theory]
    [InlineData("Inactive", "inactive")]
    [InlineData("Invalid", "invalid")]
    [InlineData("Expired", "expired")]
    [InlineData("TooManyAttempts", "tooManyAttempts")]
    [InlineData("NotFound", "notFound")]
    [InlineData("SomethingNew", "notFound")]
    public void ToVerifyStatus_MapsEveryDatabaseStatus(string databaseStatus, string expected)
    {
        Assert.Equal(expected, CustomerAuthService.ToVerifyStatus(databaseStatus));
    }
}
