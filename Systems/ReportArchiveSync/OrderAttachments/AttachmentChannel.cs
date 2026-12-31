namespace Maba.VCT.ReportArchiveSync.OrderAttachments;

/// <summary>
/// Which Priority files an <see cref="AttachmentMirror"/> converts: the SQL objects it calls, the
/// name of the owner's key in them, and where the PDFs go in S3.
/// </summary>
/// <remarks>
/// The conversion itself does not care whose file it is, only where the file is and what kind it
/// is, so the order files (MBA-930) and the customer-form files (MBA-804) share one mirror and one
/// converter. Each has its own tables and procedures, with the same columns apart from the owner's
/// key (ORD or CUST), so neither can disturb the other.
/// </remarks>
/// <param name="Name">For the log: "Order attachments", "Customer files".</param>
/// <param name="OwnerColumn">The owner's key in the to-convert result: ORD or CUST.</param>
/// <param name="OwnerParameter">The owner's key in the save procedure: @ORD or @CUST.</param>
/// <param name="RefreshProcedure">Tops up the channel's cache from Priority.</param>
/// <param name="RefreshTakesIncremental">
/// Whether the refresh procedure takes @IncrementalOnly. The order cache does, because a full pull
/// is the whole EXTFILES order set; the customer cache is ~2,000 rows and is always pulled whole.
/// </param>
/// <param name="ToConvertProcedure">Lists the files due this cycle.</param>
/// <param name="SaveProcedure">Records one attempt and its parts.</param>
/// <param name="KeyRoot">First segment of every S3 key, e.g. <c>order-attachments</c>.</param>
public sealed record AttachmentChannel(
    string Name,
    string OwnerColumn,
    string OwnerParameter,
    string RefreshProcedure,
    bool RefreshTakesIncremental,
    string ToConvertProcedure,
    string SaveProcedure,
    string KeyRoot)
{
    /// <summary>The documents Priority attaches to an order (MBA-930).</summary>
    public static readonly AttachmentChannel Orders = new(
        "Order attachments",
        "ORD",
        "@ORD",
        "dbo.RefreshOrderAttachmentsCache",
        RefreshTakesIncremental: true,
        "dbo.GetOrderAttachmentsToConvert",
        "dbo.SaveOrderAttachmentConversion",
        "order-attachments");

    /// <summary>The files attached to the customer form itself, CUSTEXTFILE with CUSTNOTE = 0 (MBA-804).</summary>
    public static readonly AttachmentChannel Customers = new(
        "Customer files",
        "CUST",
        "@CUST",
        "dbo.RefreshCustomerAttachmentsCache",
        RefreshTakesIncremental: false,
        "dbo.GetCustomerAttachmentsToConvert",
        "dbo.SaveCustomerAttachmentConversion",
        "customer-attachments");

    /// <summary><c>&lt;root&gt;/&lt;owner&gt;/&lt;file&gt;/</c>; the app accepts only keys of this shape.</summary>
    public string KeyPrefix(int ownerId, int fileNumber) => $"{KeyRoot}/{ownerId}/{fileNumber}/";

    public string PartKey(int ownerId, int fileNumber, string partId) => KeyPrefix(ownerId, fileNumber) + partId + ".pdf";

    public string MergedKey(int ownerId, int fileNumber) => KeyPrefix(ownerId, fileNumber) + "all.pdf";
}
