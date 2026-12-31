using System.Data;
using System.Text.Json;
using Maba.VCT.OrderAttachments.Data;
using Maba.VCT.ReportArchiveSync.OrderAttachments;
using Microsoft.Data.SqlClient;

namespace Maba.VCT.ReportArchiveSync.Tests;

/// <summary>
/// MBA-930 / MBA-804: what the sync sends the save procedures, and where it puts the PDFs, for the
/// order attachments and the customer files alike.
/// </summary>
public class AttachmentRepositoryTests
{
    private static readonly OrderAttachmentSource Source = new(
        109130, 1, @"\\maba-priority\Priority\Attachments\Documents\2026\10\202610051715552.msg",
        "msg", "OutlookMessage", "RE: quote");

    private static SqlParameterCollection Build(
        OrderAttachmentOutcome outcome, string? detail, string? merged, IReadOnlyList<SavedPart>? parts,
        AttachmentChannel? channel = null)
    {
        var command = new SqlCommand();
        AttachmentRepository.AddSaveParameters(
            command.Parameters, channel ?? AttachmentChannel.Orders, Source, outcome, detail, merged, parts);
        return command.Parameters;
    }

    [Fact]
    public void The_parts_json_uses_the_names_the_procedure_reads()
    {
        // The save procedures read $.partId, $.seq, $.name, $.kind, $.error, $.storageKey,
        // $.fileSize. A PascalCase name would arrive as NULL and fail the NOT NULLs.
        var parts = new[]
        {
            new SavedPart("body", 0, "RE: quote", "MailBody", null, "order-attachments/109130/1/body.pdf", 1200),
            new SavedPart("485e01bb86ab11f9", 1, "PO.docx", "Error", "LibreOffice is not installed", null, null),
        };

        var json = (string)Build(OrderAttachmentOutcome.Converted, null, "k", parts)["@PartsJson"].Value;
        var first = JsonDocument.Parse(json).RootElement[0];

        foreach (var name in new[] { "partId", "seq", "name", "kind", "error", "storageKey", "fileSize" })
            Assert.True(first.TryGetProperty(name, out _), $"missing {name} in {json}");
    }

    [Fact]
    public void A_failed_attempt_sends_typed_nulls()
    {
        var parameters = Build(OrderAttachmentOutcome.Unreadable, "IOException: locked", null, null);

        Assert.Equal((byte)2, parameters["@Outcome"].Value);
        Assert.Equal(SqlDbType.NVarChar, parameters["@PartsJson"].SqlDbType);
        Assert.Equal(DBNull.Value, parameters["@PartsJson"].Value);
        Assert.Equal(DBNull.Value, parameters["@MergedStorageKey"].Value);
        Assert.Equal(Source.FilePath, parameters["@SourcePath"].Value);
    }

    [Fact]
    public void Keys_are_per_order_file_and_part()
    {
        Assert.Equal("order-attachments/109130/1/body.pdf", AttachmentChannel.Orders.PartKey(109130, 1, "body"));
        Assert.Equal("order-attachments/109130/1/all.pdf", AttachmentChannel.Orders.MergedKey(109130, 1));
    }

    [Fact]
    public void Customer_files_go_under_their_own_prefix()
    {
        // The app's signed-link route accepts only this shape, so a customer file can never be
        // served through the order route or the other way round.
        Assert.Equal("customer-attachments/1123/20448560/body.pdf",
            AttachmentChannel.Customers.PartKey(1123, 20448560, "body"));
        Assert.Equal("customer-attachments/1123/20448560/all.pdf",
            AttachmentChannel.Customers.MergedKey(1123, 20448560));
    }

    [Fact]
    public void Each_channel_names_its_owner_as_its_procedure_does()
    {
        // dbo.SaveOrderAttachmentConversion takes @ORD, dbo.SaveCustomerAttachmentConversion @CUST.
        // A wrong name fails only at run time, on the first converted file.
        var order = Build(OrderAttachmentOutcome.NotFound, "gone", null, null, AttachmentChannel.Orders);
        var customer = Build(OrderAttachmentOutcome.NotFound, "gone", null, null, AttachmentChannel.Customers);

        Assert.True(order.Contains("@ORD"));
        Assert.False(order.Contains("@CUST"));
        Assert.True(customer.Contains("@CUST"));
        Assert.False(customer.Contains("@ORD"));
        Assert.Equal(Source.OwnerId, customer["@CUST"].Value);
    }

    [Fact]
    public void The_channels_call_their_own_procedures()
    {
        Assert.Equal("dbo.SaveCustomerAttachmentConversion", AttachmentChannel.Customers.SaveProcedure);
        Assert.Equal("dbo.GetCustomerAttachmentsToConvert", AttachmentChannel.Customers.ToConvertProcedure);
        Assert.Equal("dbo.RefreshCustomerAttachmentsCache", AttachmentChannel.Customers.RefreshProcedure);
        Assert.Equal("CUST", AttachmentChannel.Customers.OwnerColumn);

        // The customer refresh takes no @IncrementalOnly: sending it would fail with "too many
        // arguments".
        Assert.False(AttachmentChannel.Customers.RefreshTakesIncremental);
        Assert.True(AttachmentChannel.Orders.RefreshTakesIncremental);
    }
}
