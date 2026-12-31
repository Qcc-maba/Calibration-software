using Amazon.S3;
using Maba.VCT.OrderAttachments.Convert;
using Maba.VCT.OrderAttachments.Data;
using Maba.VCT.ReportArchiveSync.Options;
using Maba.VCT.ReportArchiveSync.Storage;
using Microsoft.Extensions.Options;

namespace Maba.VCT.ReportArchiveSync.OrderAttachments;

/// <summary>
/// Converts files Priority keeps on its attachment share into PDFs and puts them in S3, so the app
/// can show them: the documents of an order on the work-assignment screen (MBA-930), and the files
/// on the customer form in the "client remark" column and on the identification screen (MBA-804).
/// One instance per <see cref="AttachmentChannel"/>.
/// </summary>
/// <remarks>
/// The app runs on Vercel, which cannot reach Priority's share, so the conversion happens here,
/// on-prem, ahead of time - the same reason invoices are copied (MBA-998). One cycle:
/// <list type="number">
/// <item>refresh the channel's cache from Priority (orders: full once a day, else new orders only;
/// customer files: whole every cycle, ~2,000 rows);</item>
/// <item>take the files not converted yet, newest first;</item>
/// <item>convert each into its parts (mail body + each enclosed document), upload every PDF and
/// the merged one, then record the file and its parts - including parts that failed, with their
/// reason (AC #6 of MBA-930).</item>
/// </list>
/// DryRun, the service default, converts and logs but neither uploads nor writes, the cache
/// refresh included.
/// </remarks>
public sealed class AttachmentMirror(
    AttachmentRepository repository,
    AttachmentConverter converter,
    AttachmentShareMap shares,
    ReportBlobStore blobStore,
    IOptions<ReportArchiveSyncOptions> options,
    ILogger<AttachmentMirror> logger)
{
    private readonly ReportArchiveSyncOptions _options = options.Value;
    private readonly AttachmentChannel _channel = repository.Channel;
    private DateTime? _lastFullRefreshUtc;

    private const int MaxS3FailuresInARow = 3;

    public AttachmentChannel Channel => _channel;

    /// <summary>
    /// Needs the share. Customer files can also be switched off on their own
    /// (<see cref="ReportArchiveSyncOptions.CustomerFilesEnabled"/>).
    /// </summary>
    public bool IsEnabled =>
        !string.IsNullOrWhiteSpace(_options.OrderAttachmentShare)
        && (_channel != AttachmentChannel.Customers || _options.CustomerFilesEnabled);

    public async Task RunCycleAsync(CancellationToken ct)
    {
        if (!IsEnabled)
        {
            return;
        }

        if (!Directory.Exists(shares.ShareRoot))
        {
            // Judging files against a share that cannot be seen would record every one as missing.
            logger.LogWarning(
                "{Channel}: {Share} is not reachable; cycle skipped, nothing recorded", _channel.Name, shares.ShareRoot);
            return;
        }

        if (!_options.DryRun)
        {
            var full = !_channel.RefreshTakesIncremental
                       || _lastFullRefreshUtc is null
                       || DateTime.UtcNow - _lastFullRefreshUtc >= _options.OrderAttachmentFullRefreshInterval;
            var (owners, files) = await repository.RefreshCacheAsync(incrementalOnly: !full, ct);
            if (full) _lastFullRefreshUtc = DateTime.UtcNow;
            logger.LogInformation(
                "{Channel}: cache {Kind} refresh, {Owners} owners / {Files} files",
                _channel.Name, full ? "full" : "incremental", owners, files);
        }

        var pending = await repository.GetPendingAsync(ct);
        if (pending.Count == 0)
        {
            logger.LogInformation("{Channel}: nothing pending", _channel.Name);
            return;
        }

        int converted = 0, partsOk = 0, partsFailed = 0, uploaded = 0, unreadable = 0, notFound = 0;
        int unavailable = 0, failedOther = 0, mailUnreachable = 0;
        int s3Failed = 0, s3FailedInARow = 0;

        foreach (var source in pending)
        {
            ct.ThrowIfCancellationRequested();

            ConvertedAttachment result;
            try
            {
                result = await converter.ConvertAsync(source, ct);
            }
            catch (AttachmentSourceUnreadableException ex)
            {
                if (!Directory.Exists(shares.ShareRoot))
                {
                    logger.LogWarning(
                        "{Channel}: {Share} stopped being reachable at {Owner} {OwnerId}; cycle stopped",
                        _channel.Name, shares.ShareRoot, _channel.OwnerColumn, source.OwnerId);
                    break;
                }

                // A relative path lives under Priority's system\mail, not the share checked above.
                // When that folder cannot be seen (no rights there, host down), the file is skipped
                // and left unrecorded, as the invoice locator does, instead of parked for days as
                // not found (review of #187).
                if (AttachmentShareMap.IsRelativeToPriority(source.FilePath)
                    && shares.MailFolder is { } mail
                    && !Directory.Exists(mail))
                {
                    mailUnreachable++;
                    logger.LogWarning(
                        "{Channel}: {Mail} is not reachable; {Owner} {OwnerId} file {File} skipped, nothing recorded",
                        _channel.Name, mail, _channel.OwnerColumn, source.OwnerId, source.FileNumber);
                    continue;
                }

                var outcome = ex.NotFound ? OrderAttachmentOutcome.NotFound : OrderAttachmentOutcome.Unreadable;
                if (ex.NotFound) notFound++; else unreadable++;
                logger.LogInformation(
                    "{Owner} {OwnerId} file {File}: {Outcome} - {Detail}",
                    _channel.OwnerColumn, source.OwnerId, source.FileNumber, outcome, ex.Message);

                if (!_options.DryRun)
                    await repository.SaveAsync(source, outcome, ex.Message, null, null, ct);
                continue;
            }
            catch (AttachmentConversionUnavailableException ex)
            {
                // No converter, so nothing converted: retried after hours, not recorded as done.
                unavailable++;
                logger.LogWarning(
                    "{Owner} {OwnerId} file {File}: no converter available - {Detail}",
                    _channel.OwnerColumn, source.OwnerId, source.FileNumber, ex.Message);

                if (!_options.DryRun)
                    await repository.SaveAsync(source, OrderAttachmentOutcome.Unreadable, ex.Message, null, null, ct);
                continue;
            }
            catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
            {
                // Anything else is this file's problem, never the batch's: recorded as a retryable
                // failure so the next file still gets its turn. Unhandled, it aborted the cycle on
                // the same newest file every hour and nothing older ever converted (review of #69).
                failedOther++;
                logger.LogWarning(ex, "{Owner} {OwnerId} file {File}: conversion failed",
                    _channel.OwnerColumn, source.OwnerId, source.FileNumber);

                if (!_options.DryRun)
                    await repository.SaveAsync(
                        source, OrderAttachmentOutcome.Unreadable, $"{ex.GetType().Name}: {ex.Message}", null, null, ct);
                continue;
            }

            partsOk += result.Parts.Count(p => p.Pdf is not null);
            partsFailed += result.Parts.Count(p => p.Pdf is null);

            if (_options.DryRun)
            {
                logger.LogInformation(
                    "[dry run] {Owner} {OwnerId} file {File} ({Name}): {Parts}",
                    _channel.OwnerColumn, source.OwnerId, source.FileNumber, source.FileName,
                    string.Join("; ", result.Parts.Select(p => p.Error is null
                        ? $"{p.Kind} '{p.Name}' {p.Pdf!.Length:N0} B"
                        : $"ERROR '{p.Name}': {p.Error}")));
                converted++;
                continue;
            }

            try
            {
                var saved = new List<SavedPart>(result.Parts.Count);
                foreach (var part in result.Parts)
                {
                    if (part.Pdf is null)
                    {
                        saved.Add(new SavedPart(part.PartId, part.Seq, part.Name, "Error", part.Error, null, null));
                        continue;
                    }

                    var upload = await blobStore.MirrorBytesAsync(
                        part.Pdf, _channel.PartKey(source.OwnerId, source.FileNumber, part.PartId), ct);
                    if (upload.Uploaded) uploaded++;
                    saved.Add(new SavedPart(part.PartId, part.Seq, part.Name, part.Kind, null,
                        upload.StorageKey, upload.Length));
                }

                string? mergedKey = null;
                if (result.MergedPdf is not null)
                {
                    var upload = await blobStore.MirrorBytesAsync(
                        result.MergedPdf, _channel.MergedKey(source.OwnerId, source.FileNumber), ct);
                    if (upload.Uploaded) uploaded++;
                    mergedKey = upload.StorageKey;
                }
                else if (saved.Count(p => p.StorageKey is not null) == 1)
                {
                    // Exactly one part opens: that part already is the whole attachment. With more,
                    // the merge failed, and offering one of them as "all" would hide the others.
                    mergedKey = saved.Single(p => p.StorageKey is not null).StorageKey;
                }

                s3FailedInARow = 0;

                // Recorded only after every blob is in place.
                await repository.SaveAsync(source, OrderAttachmentOutcome.Converted, null, mergedKey, saved, ct);
                converted++;
            }
            catch (AmazonS3Exception ex)
            {
                // Not recorded: S3 trouble says nothing about the document, so it stays pending.
                s3Failed++;
                logger.LogWarning(
                    "{Owner} {OwnerId} file {File}: S3 refused the upload: {Status} {Code}",
                    _channel.OwnerColumn, source.OwnerId, source.FileNumber, (int)ex.StatusCode, ex.ErrorCode);

                if (++s3FailedInARow >= MaxS3FailuresInARow)
                {
                    logger.LogError("{Channel}: {Count} S3 failures in a row; cycle stopped", _channel.Name, s3FailedInARow);
                    break;
                }
            }
        }

        logger.LogInformation(
            "{Channel} cycle done. Examined={Examined} Converted={Converted} PartsOk={PartsOk} "
            + "PartsFailed={PartsFailed} Uploaded={Uploaded} Unreadable={Unreadable} NotFound={NotFound} "
            + "NoConverter={NoConverter} FailedOther={FailedOther} MailUnreachable={MailUnreachable} "
            + "S3Failed={S3Failed} DryRun={DryRun}",
            _channel.Name, pending.Count, converted, partsOk, partsFailed, uploaded, unreadable, notFound,
            unavailable, failedOther, mailUnreachable, s3Failed, _options.DryRun);
    }
}
