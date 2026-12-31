namespace Maba.VCT.OrderAttachments.Data;

/// <summary>
/// Maps the path Priority stored for a file onto the share this installation reads.
///
/// Priority writes an absolute UNC path into EXTFILES.EXTFILENAME, and the server STAGE reads
/// (priority-test) is a clone of the live one, so its rows carry the same
/// <c>\\maba-priority\Priority\Attachments\...</c> as PROD's. Opening that path as written would
/// make a STAGE service read the live share for every document. priority-test has its own copy
/// of the files, in the same layout (checked 22/11/2026: 300 of the newest rows and 100 from
/// 2023, all found under <c>\\priority-test\Priority\Attachments</c>).
///
/// So the stored root is swapped for <c>OrderAttachments:AttachmentShare</c>, which is the
/// share /health already reports. On PROD the two are the same and nothing changes.
///
/// Some files are stored relative to Priority's own folder instead:
/// <c>..\..\system\mail\26\12\8\p\onr9kc\p0598000497.pdf</c> (3 order files on live Priority in
/// 2026, 11 on priority-test). Opened as written, Windows resolved them against the process's
/// working folder and every one was recorded as not found (MBA-1150). They are resolved against
/// the Priority root, the folder that holds the share (<see cref="PriorityRoot"/>), as
/// <c>ReportArchiveSync/Invoices/InvoiceFileLocator</c> does for invoices: the leading <c>..\</c>
/// hops are dropped and the rest joined to the root. The root is taken from this installation's
/// own share, so STAGE resolves them on priority-test, never the live server (MBA-1028).
///
/// Any other path outside the stored root (old <c>K:\</c>, <c>P:\Tomax</c> or <c>C:/Users/...</c>
/// rows, a few dozen in all) is left as is: it cannot be opened on either server, and the
/// conversion reports that.
/// </summary>
public sealed class AttachmentShareMap
{
    /// <summary>The root Priority writes into EXTFILES, on the live server and on its clones.</summary>
    public const string PriorityStoredRoot = @"\\maba-priority\Priority\Attachments";

    /// <summary>The share's folder name under the Priority root, in Priority's own layout.</summary>
    private const string AttachmentsFolder = "Attachments";

    public AttachmentShareMap(string? shareRoot)
    {
        ShareRoot = string.IsNullOrWhiteSpace(shareRoot)
            ? PriorityStoredRoot
            : shareRoot.Trim().TrimEnd('\\', '/');

        // Only when the share is <root>\Attachments is its parent known to be Priority's root.
        // Configured any other way, relative paths are refused rather than joined to a guess.
        var parent = Path.GetDirectoryName(ShareRoot);
        PriorityRoot = !string.IsNullOrEmpty(parent)
                       && string.Equals(Path.GetFileName(ShareRoot), AttachmentsFolder, StringComparison.OrdinalIgnoreCase)
            ? parent
            : null;
    }

    /// <summary>The share this installation reads.</summary>
    public string ShareRoot { get; }

    /// <summary>
    /// Priority's own folder on the server this installation reads (the share's parent), which
    /// relative paths such as <c>..\..\system\mail\...</c> point into; null when the share is not
    /// configured as <c>&lt;root&gt;\Attachments</c>.
    /// </summary>
    public string? PriorityRoot { get; }

    /// <summary>
    /// Priority's <c>system\mail</c>, where the relative paths lead; null when
    /// <see cref="PriorityRoot"/> is unknown. The sync probes it before recording a relative file
    /// as missing, as InvoiceFileLocator.RootIsReachable does for invoices.
    /// </summary>
    public string? MailFolder => PriorityRoot is null ? null : Path.Combine(PriorityRoot, "system", "mail");

    private const string LiveServerPrefix = @"\\maba-priority\";

    /// <summary>Whether this installation reads the live Priority server (PROD).</summary>
    public bool ReadsLiveServer => ShareRoot.StartsWith(LiveServerPrefix, StringComparison.OrdinalIgnoreCase);

    /// <summary>
    /// The path to open, or null when it must not be opened: the stored path is on the live server
    /// and this installation reads another share (a STAGE install must never read production's
    /// files, MBA-1028, and a row naming any other <c>\\maba-priority\...</c> folder would otherwise
    /// be opened as is), or a relative path does not stay inside the Priority root.
    /// </summary>
    public string? Resolve(string storedPath)
    {
        ArgumentNullException.ThrowIfNull(storedPath);

        // Only a whole path segment matches: \\maba-priority\Priority\AttachmentsOld is not
        // under the root.
        if (storedPath.Length > PriorityStoredRoot.Length
            && storedPath.StartsWith(PriorityStoredRoot, StringComparison.OrdinalIgnoreCase)
            && storedPath[PriorityStoredRoot.Length] is '\\' or '/')
        {
            return ShareRoot + storedPath[PriorityStoredRoot.Length..];
        }

        if (IsRelativeToPriority(storedPath))
        {
            return ResolveRelative(storedPath);
        }

        if (!ReadsLiveServer && storedPath.StartsWith(LiveServerPrefix, StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        return storedPath;
    }

    /// <summary>Whether Priority stored the path relative to its own folder (<c>..\..\system\...</c>).</summary>
    public static bool IsRelativeToPriority(string storedPath)
    {
        var trimmed = storedPath.TrimStart();
        return trimmed.StartsWith(@"..\", StringComparison.Ordinal)
               || trimmed.StartsWith("../", StringComparison.Ordinal);
    }

    private string? ResolveRelative(string storedPath)
    {
        if (PriorityRoot is null)
        {
            return null;
        }

        var cleaned = storedPath.Trim().Replace('/', '\\');

        while (cleaned.StartsWith(@"..\", StringComparison.Ordinal))
        {
            cleaned = cleaned[3..];
        }

        // Anything still climbing, or rooted (a drive letter or another share), is not under the
        // root and is not followed. A ".." segment, not any name with two dots in it.
        if (cleaned.Length == 0
            || cleaned.Split('\\').Contains("..")
            || Path.IsPathRooted(cleaned)
            || cleaned.Contains(':'))
        {
            return null;
        }

        var full = Path.GetFullPath(Path.Combine(PriorityRoot, cleaned));
        var inside = Path.GetRelativePath(PriorityRoot, full);

        return inside == "." || inside.StartsWith("..", StringComparison.Ordinal) || Path.IsPathRooted(inside)
            ? null
            : full;
    }
}
