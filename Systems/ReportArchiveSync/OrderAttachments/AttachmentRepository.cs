using System.Data;
using System.Text.Json;
using Maba.VCT.OrderAttachments.Data;
using Maba.VCT.ReportArchiveSync.Options;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Options;

namespace Maba.VCT.ReportArchiveSync.OrderAttachments;

/// <summary>
/// What dbo.CrmOrderAttachmentConversion.Outcome and dbo.CrmCustomerAttachmentConversion.Outcome
/// record for one attempt (MBA-930, MBA-804).
/// </summary>
public enum OrderAttachmentOutcome : byte
{
    Converted = 1,
    Unreadable = 2,
    NotFound = 3,
}

/// <summary>One part as the save procedure receives it in @PartsJson.</summary>
public sealed record SavedPart(
    string PartId, int Seq, string Name, string Kind, string? Error, string? StorageKey, long? FileSize);

/// <summary>
/// Reads and records the conversions of one <see cref="AttachmentChannel"/>: order attachments
/// (MBA-930) or customer files (MBA-804). The procedures of both have the same shape.
/// </summary>
public sealed class AttachmentRepository(IOptions<ReportArchiveSyncOptions> options, AttachmentChannel channel)
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    private readonly ReportArchiveSyncOptions _options = options.Value;

    public AttachmentChannel Channel => channel;

    /// <summary>
    /// Tops up the channel's cache from Priority. For orders, incremental adds orders not cached
    /// yet and a full run also drops files Priority removed (one OPENQUERY either way, ~6 s on
    /// PROD). Customer files are always refreshed whole (~2,000 rows, 0.2 s); the flag is ignored.
    /// </summary>
    /// <returns>Owners and files in the cache after the refresh, as the procedure reports them.</returns>
    public async Task<(int Owners, int Files)> RefreshCacheAsync(bool incrementalOnly, CancellationToken ct)
    {
        await using var connection = new SqlConnection(_options.ConnectionString);
        await connection.OpenAsync(ct);

        await using var command = new SqlCommand(channel.RefreshProcedure, connection)
        {
            CommandType = CommandType.StoredProcedure,
            CommandTimeout = 300,
        };
        if (channel.RefreshTakesIncremental)
            command.Parameters.Add("@IncrementalOnly", SqlDbType.Bit).Value = incrementalOnly;

        await using var reader = await command.ExecuteReaderAsync(ct);
        // The two procedures name their counts differently (CachedOrders, CachedCustomers);
        // both report the owners first and the files second.
        return await reader.ReadAsync(ct)
            ? (reader.GetInt32(0), reader.GetInt32(1))
            : (0, 0);
    }

    public async Task<IReadOnlyList<OrderAttachmentSource>> GetPendingAsync(CancellationToken ct)
    {
        await using var connection = new SqlConnection(_options.ConnectionString);
        await connection.OpenAsync(ct);

        await using var command = new SqlCommand(channel.ToConvertProcedure, connection)
        {
            CommandType = CommandType.StoredProcedure,
            CommandTimeout = 120,
        };
        command.Parameters.Add("@BatchSize", SqlDbType.Int).Value = _options.OrderAttachmentBatchSize;
        command.Parameters.Add("@RetryAfterHours", SqlDbType.Int).Value = _options.OrderAttachmentRetryAfterHours;
        command.Parameters.Add("@RetryNotFoundDays", SqlDbType.Int).Value = _options.OrderAttachmentRetryNotFoundDays;
        command.Parameters.Add("@RetryErrorPartsDays", SqlDbType.Int).Value = _options.OrderAttachmentRetryErrorPartsDays;

        var pending = new List<OrderAttachmentSource>();
        await using var reader = await command.ExecuteReaderAsync(ct);
        while (await reader.ReadAsync(ct))
        {
            pending.Add(new OrderAttachmentSource(
                reader.GetInt32(reader.GetOrdinal(channel.OwnerColumn)),
                reader.GetInt32(reader.GetOrdinal("EXTFILENUM")),
                reader.GetString(reader.GetOrdinal("FilePath")),
                Str(reader, "FileExtension"),
                reader.GetString(reader.GetOrdinal("SourceKind")),
                Str(reader, "Description")));
        }

        return pending;
    }

    /// <summary>
    /// Records one attempt. For <see cref="OrderAttachmentOutcome.Converted"/> it is called only
    /// after every PDF is in S3, so the screen never offers a part that opens nothing.
    /// </summary>
    public async Task SaveAsync(
        OrderAttachmentSource source,
        OrderAttachmentOutcome outcome,
        string? detail,
        string? mergedStorageKey,
        IReadOnlyList<SavedPart>? parts,
        CancellationToken ct)
    {
        await using var connection = new SqlConnection(_options.ConnectionString);
        await connection.OpenAsync(ct);

        await using var command = new SqlCommand(channel.SaveProcedure, connection)
        {
            CommandType = CommandType.StoredProcedure,
        };
        AddSaveParameters(command.Parameters, channel, source, outcome, detail, mergedStorageKey, parts);

        await command.ExecuteNonQueryAsync(ct);
    }

    /// <summary>
    /// Typed, not AddWithValue, for the reason MBA-998 found: a null sent untyped goes out as
    /// NVARCHAR and does not always convert to the parameter's type.
    /// </summary>
    public static void AddSaveParameters(
        SqlParameterCollection parameters,
        AttachmentChannel channel,
        OrderAttachmentSource source,
        OrderAttachmentOutcome outcome,
        string? detail,
        string? mergedStorageKey,
        IReadOnlyList<SavedPart>? parts)
    {
        parameters.Add(channel.OwnerParameter, SqlDbType.Int).Value = source.OwnerId;
        parameters.Add("@EXTFILENUM", SqlDbType.Int).Value = source.FileNumber;
        parameters.Add("@SourcePath", SqlDbType.NVarChar, 200).Value = source.FilePath;
        parameters.Add("@Outcome", SqlDbType.TinyInt).Value = (byte)outcome;
        parameters.Add("@Detail", SqlDbType.NVarChar, 400).Value = (object?)Truncate(detail, 400) ?? DBNull.Value;
        parameters.Add("@MergedStorageKey", SqlDbType.NVarChar, 400).Value = (object?)mergedStorageKey ?? DBNull.Value;
        parameters.Add("@PartsJson", SqlDbType.NVarChar, -1).Value =
            parts is null ? DBNull.Value : JsonSerializer.Serialize(parts, Json);
    }

    private static string? Str(SqlDataReader reader, string column)
    {
        var i = reader.GetOrdinal(column);
        return reader.IsDBNull(i) ? null : reader.GetString(i).Trim();
    }

    private static string? Truncate(string? value, int length) =>
        value is null || value.Length <= length ? value : value[..length];
}
