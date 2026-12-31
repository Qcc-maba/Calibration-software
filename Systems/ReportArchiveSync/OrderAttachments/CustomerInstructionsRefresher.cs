using System.Data;
using Maba.VCT.ReportArchiveSync.Options;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;

namespace Maba.VCT.ReportArchiveSync.OrderAttachments;

/// <summary>
/// Keeps dbo.CrmCustomerInstructions, the cached "הוראות טכניות" tab of every customer, in step with
/// Priority (MBA-804). The text behind the "client remark" column and the identification screen.
/// </summary>
/// <remarks>
/// All the work is dbo.RefreshCustomerInstructionsCache, on the database side: Priority computes a
/// fingerprint per customer (~5 s) and only changed customers' lines cross the link. It lives here
/// because this service already runs every hour against the same database, and the app login has
/// no right to create a SQL Agent job. It does not need the share, so it runs even where the file
/// conversion is off. DryRun skips it, like every other write.
/// </remarks>
public sealed class CustomerInstructionsRefresher(
    IOptions<ReportArchiveSyncOptions> options,
    ILogger<CustomerInstructionsRefresher> logger)
{
    private readonly ReportArchiveSyncOptions _options = options.Value;
    private DateTime? _lastRunUtc;

    // Counted from the service's start, not from its first run: a full rebuild takes minutes, and
    // a restart should not pay for one.
    private DateTime _lastFullUtc = DateTime.UtcNow;

    /// <summary>Off when <see cref="ReportArchiveSyncOptions.CustomerInstructionsRefreshInterval"/> is zero.</summary>
    public bool IsEnabled => _options.CustomerInstructionsRefreshInterval > TimeSpan.Zero;

    public async Task RunCycleAsync(CancellationToken ct)
    {
        if (!IsEnabled || _options.DryRun)
        {
            return;
        }

        if (_lastRunUtc is not null && DateTime.UtcNow - _lastRunUtc < _options.CustomerInstructionsRefreshInterval)
        {
            return;
        }

        await using var connection = new SqlConnection(_options.ConnectionString);
        await connection.OpenAsync(ct);

        await using var command = new SqlCommand("dbo.RefreshCustomerInstructionsCache", connection)
        {
            CommandType = CommandType.StoredProcedure,
            // The first run rebuilds every customer: ~46 MB of HTML over the link and a strip of each
            // (1.3 s for the largest). Later runs take seconds.
            CommandTimeout = 1800,
        };

        // Now and then rebuild everyone, not only the customers whose fingerprint changed: a
        // checksum can miss an edit, and a change to dbo.fnStripHtml reaches cached texts only
        // this way (review of #185).
        var full = _options.CustomerInstructionsFullRefreshInterval > TimeSpan.Zero
                   && DateTime.UtcNow - _lastFullUtc >= _options.CustomerInstructionsFullRefreshInterval;
        command.Parameters.Add("@Full", SqlDbType.Bit).Value = full;

        await using var reader = await command.ExecuteReaderAsync(ct);
        if (await reader.ReadAsync(ct))
        {
            logger.LogInformation(
                "Customer instructions ({Kind}): {Cached} cached, {Rebuilt} rebuilt, {Removed} removed",
                full ? "full" : "changed only",
                reader.GetInt32(reader.GetOrdinal("CachedCustomers")),
                reader.GetInt32(reader.GetOrdinal("Rebuilt")),
                reader.GetInt32(reader.GetOrdinal("Removed")));
        }

        _lastRunUtc = DateTime.UtcNow;
        if (full) _lastFullUtc = _lastRunUtc.Value;
    }
}
