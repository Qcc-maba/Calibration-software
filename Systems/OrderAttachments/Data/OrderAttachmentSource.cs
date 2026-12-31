namespace Maba.VCT.OrderAttachments.Data;

/// <summary>
/// One file Priority attached to an order or to a customer, as the to-convert procedure returns it
/// (dbo.GetOrderAttachmentsToConvert, dbo.GetCustomerAttachmentsToConvert). The conversion reads
/// only the path and the kind; the owner is carried through for the S3 key and the record.
/// </summary>
/// <param name="OwnerId">
/// ORDERS.ORD (= OrderWorkPlans.OrderSourceId) for an order's file (MBA-930), CUSTOMERS.CUST for a
/// file on the customer form (MBA-804).
/// </param>
/// <param name="FileNumber">EXTFILENUM, the file's key within its owner. Not LINE.</param>
/// <param name="FilePath">The path as the cache stores it.</param>
/// <param name="FileExtension">Lower case, without the dot. Null when the path cannot be trusted.</param>
/// <param name="SourceKind">OutlookMessage | Pdf | Image | Document | Other.</param>
/// <param name="Description">Priority's description, un-reversed.</param>
public sealed record OrderAttachmentSource(
    int OwnerId,
    int FileNumber,
    string FilePath,
    string? FileExtension,
    string SourceKind,
    string? Description)
{
    public string FileName => Path.GetFileName(FilePath.Replace('/', '\\').TrimEnd('\\'));
}
