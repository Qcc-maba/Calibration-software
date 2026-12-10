using System.Net;
using Maba.VCT.CustomerPortalApi.Options;

namespace Maba.VCT.CustomerPortalApi.Mail;

/// <summary>
/// <see cref="SmtpOptions.LocalCatcher"/> drops TLS and the login, which is only acceptable when
/// the mail never leaves the machine. Checked at startup, so a stray setting stops the service
/// instead of sending sign-in codes in plain text.
/// </summary>
public static class SmtpGuard
{
    /// <returns>Why the service must not start, or null when the SMTP settings are acceptable.</returns>
    public static string? Check(SmtpOptions smtp, bool isDevelopment)
    {
        if (!smtp.LocalCatcher)
        {
            return null;
        }

        if (!isDevelopment)
        {
            return "CustomerPortal:Smtp:LocalCatcher is set outside Development. It sends without TLS "
                + "or a login and is meant only for a local mail catcher; remove it.";
        }

        return IsLoopback(smtp.Host)
            ? null
            : $"CustomerPortal:Smtp:LocalCatcher is set but Smtp:Host '{smtp.Host}' is not loopback. "
                + "A local mail catcher listens on localhost (Mailpit: localhost:1025).";
    }

    private static bool IsLoopback(string host) =>
        string.Equals(host, "localhost", StringComparison.OrdinalIgnoreCase)
        || (IPAddress.TryParse(host, out var address) && IPAddress.IsLoopback(address));
}
