using Maba.VCT.OrderAttachments.Data;

namespace Maba.VCT.OrderAttachments.Tests;

public class AttachmentShareMapTests
{
    // A real row from EXTFILES on priority-test (order 109130's neighbourhood), which a clone of
    // the live server stores with the live server's name.
    private const string Stored = @"\\maba-priority\Priority\Attachments\Documents\2026\10\202610051830123.msg";

    [Fact]
    public void Stage_reads_the_test_server_copy_of_a_file_priority_stored_on_the_live_share()
    {
        var map = new AttachmentShareMap(@"\\priority-test\Priority\Attachments");

        Assert.Equal(@"\\priority-test\Priority\Attachments\Documents\2026\10\202610051830123.msg",
                     map.Resolve(Stored));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData(@"\\maba-priority\Priority\Attachments")]
    [InlineData(@"\\maba-priority\Priority\Attachments\")]
    public void Prod_paths_are_unchanged(string? configured)
    {
        Assert.Equal(Stored, new AttachmentShareMap(configured).Resolve(Stored));
    }

    [Fact]
    public void The_stored_root_matches_whatever_case_priority_used()
    {
        var map = new AttachmentShareMap(@"\\priority-test\Priority\Attachments");

        Assert.Equal(@"\\priority-test\Priority\Attachments\Documents\a.msg",
                     map.Resolve(@"\\MABA-PRIORITY\priority\attachments\Documents\a.msg"));
    }

    [Theory]
    [InlineData(@"K:\folder\file.pdf")]
    [InlineData(@"P:/Tomax/Archives/DOC_N/Out/2021/PO210.pdf")]
    public void Paths_on_no_server_are_left_alone(string stored)
    {
        Assert.Equal(stored, new AttachmentShareMap(@"\\priority-test\Priority\Attachments").Resolve(stored));
    }

    [Theory]
    [InlineData(@"\\maba-priority\Priority\AttachmentsOld\a.msg")]
    [InlineData(@"\\maba-priority\Priority\Attachments")]
    [InlineData(@"\\maba-priority\Priority\system\mail\26\9\x.msg")]
    [InlineData(@"\\MABA-PRIORITY\other\a.pdf")]
    public void Stage_never_opens_any_other_path_on_the_live_server(string stored)
    {
        // MBA-1028: a STAGE install must never read production's files, not even outside the
        // folder it maps (review of PR #69).
        Assert.Null(new AttachmentShareMap(@"\\priority-test\Priority\Attachments").Resolve(stored));
    }

    [Fact]
    public void Prod_opens_other_live_server_paths_as_stored()
    {
        const string stored = @"\\maba-priority\Priority\system\mail\26\9\x.msg";
        Assert.Equal(stored, new AttachmentShareMap(@"\\maba-priority\Priority\Attachments").Resolve(stored));
    }

    // MBA-1150: a real priority-test row (ORD 110379-110385 have such files), which the 31/12/2026
    // STAGE run opened as C:\Users\skulas\dev\system\mail\... and recorded as not found.
    private const string Relative = @"..\..\system\mail\26\12\8\p\onr9kc\p0598000497.pdf";

    [Fact]
    public void Stage_resolves_a_relative_path_against_the_test_servers_priority_root()
    {
        var map = new AttachmentShareMap(@"\\priority-test\Priority\Attachments");

        Assert.Equal(@"\\priority-test\Priority", map.PriorityRoot);
        Assert.Equal(@"\\priority-test\Priority\system\mail", map.MailFolder);
        Assert.Equal(@"\\priority-test\Priority\system\mail\26\12\8\p\onr9kc\p0598000497.pdf",
                     map.Resolve(Relative));
    }

    [Theory]
    [InlineData(null)]
    [InlineData(@"\\maba-priority\Priority\Attachments\")]
    public void Prod_resolves_a_relative_path_against_the_live_priority_root(string? configured)
    {
        Assert.Equal(@"\\maba-priority\Priority\system\mail\26\12\8\p\onr9kc\p0598000497.pdf",
                     new AttachmentShareMap(configured).Resolve(Relative));
    }

    [Theory]
    [InlineData(@"../../system/mail/26/12/8/p/onr9kc/p0598000497.pdf")]
    [InlineData(@"..\system\mail\26\12\8\p\onr9kc\p0598000497.pdf")]
    [InlineData(@"..\..\..\system\mail\26\12\8\p\onr9kc\p0598000497.pdf")]
    [InlineData(@"  ..\..\system\mail\26\12\8\p\onr9kc\p0598000497.pdf  ")]
    public void Any_number_of_leading_hops_and_either_slash_lead_to_the_same_file(string stored)
    {
        Assert.Equal(@"\\priority-test\Priority\system\mail\26\12\8\p\onr9kc\p0598000497.pdf",
                     new AttachmentShareMap(@"\\priority-test\Priority\Attachments").Resolve(stored));
    }

    [Theory]
    [InlineData(@"..\..\system\..\..\other\x.pdf")]          // climbs out after the leading hops
    [InlineData(@"..\..\system\mail\..\..\..\x.pdf")]
    [InlineData(@"..\..\C:\Windows\win.ini")]                // a drive letter
    [InlineData(@"..\..\\\maba-priority\Priority\x.pdf")]    // another share
    [InlineData(@"..\..\")]                                  // nothing after the hops
    public void A_relative_path_that_leaves_the_priority_root_is_refused(string stored)
    {
        Assert.Null(new AttachmentShareMap(@"\\priority-test\Priority\Attachments").Resolve(stored));
    }

    [Fact]
    public void A_folder_with_two_dots_in_its_name_is_not_a_climb()
    {
        Assert.Equal(@"\\priority-test\Priority\system\v1..2\a.pdf",
                     new AttachmentShareMap(@"\\priority-test\Priority\Attachments").Resolve(@"..\..\system\v1..2\a.pdf"));
    }

    [Theory]
    [InlineData(@"\\priority-test\Priority\Documents")]
    [InlineData(@"\\priority-test\Attachments")]   // a UNC share root has no parent folder
    public void Without_the_attachments_leaf_relative_paths_are_refused(string configured)
    {
        var map = new AttachmentShareMap(configured);

        Assert.Null(map.PriorityRoot);
        Assert.Null(map.MailFolder);
        Assert.Null(map.Resolve(Relative));
    }

    [Theory]
    [InlineData(Relative, true)]
    [InlineData(@"../../system/mail/a.pdf", true)]
    [InlineData(Stored, false)]
    [InlineData(@"K:\folder\file.pdf", false)]
    [InlineData(@"system\mail\a.pdf", false)]
    public void Recognises_a_path_stored_relative_to_priority(string stored, bool expected)
    {
        Assert.Equal(expected, AttachmentShareMap.IsRelativeToPriority(stored));
    }
}
