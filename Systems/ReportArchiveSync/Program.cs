using Amazon.S3;
using Maba.VCT.ReportArchiveSync;
using Maba.VCT.ReportArchiveSync.Archive;
using Maba.VCT.ReportArchiveSync.Data;
using Maba.VCT.ReportArchiveSync.Invoices;
using Maba.VCT.OrderAttachments.Convert;
using Maba.VCT.OrderAttachments.Data;
using Maba.VCT.OrderAttachments.Msg;
using Maba.VCT.ReportArchiveSync.OrderAttachments;
using Maba.VCT.ReportArchiveSync.Options;
using Maba.VCT.ReportArchiveSync.Storage;
using Microsoft.Extensions.Options;

// Priority's .msg files carry Windows-1255 and .NET ships only Unicode code pages (MBA-930).
// First thing, before any thread can open a mail.
MsgEncoding.EnsureRegistered();

var builder = Host.CreateApplicationBuilder(args);

// Runs as a Windows service in production and as a console app during development.
builder.Services.AddWindowsService(service => service.ServiceName = "MabaReportArchiveSync");

builder.Services
    .AddOptions<ReportArchiveSyncOptions>()
    .Bind(builder.Configuration.GetSection(ReportArchiveSyncOptions.SectionName))
    .Validate(
        options => !string.IsNullOrWhiteSpace(options.ConnectionString),
        "ReportArchiveSync:ConnectionString is required.")
    .Validate(
        options => !string.IsNullOrWhiteSpace(options.ArchiveRoot),
        "ReportArchiveSync:ArchiveRoot is required.")
    .Validate(
        // A drive letter here would work when a developer runs the console app and then silently
        // find nothing once installed as a service, because drive mappings are per-user.
        options => !(options.ArchiveRoot.Length > 1 && options.ArchiveRoot[1] == ':'),
        "ReportArchiveSync:ArchiveRoot must be a UNC path, not a mapped drive letter — "
        + "a Windows service account has no drive mappings.")
    .Validate(
        options => options.SourceId is 1 or 2,
        "ReportArchiveSync:SourceId must be 1 (MABA) or 2 (SEPHARM).")
    .Validate(
        // Empty turns invoice mirroring off (MBA-998). A value must really be UNC: a drive letter
        // does not exist for a service account, and a relative path would resolve against the
        // service's working directory and quietly skip every cycle.
        options => string.IsNullOrWhiteSpace(options.InvoiceRoot)
                   || options.InvoiceRoot.StartsWith(@"\\", StringComparison.Ordinal),
        @"ReportArchiveSync:InvoiceRoot must be a UNC path (\\server\share), not a drive letter or a relative path.")
    .Validate(
        // MBA-1054: the pending sweep pages by BatchSize and wraps on a short page; zero would
        // make every page short and the sweep would never move.
        options => options.BatchSize > 0,
        "ReportArchiveSync:BatchSize must be positive.")
    .Validate(
        options => options.InvoiceBatchSize > 0 && options.InvoiceRetryAfterDays > 0,
        "ReportArchiveSync:InvoiceBatchSize and InvoiceRetryAfterDays must be positive.")
    .Validate(
        // Same rule as InvoiceRoot (MBA-930): empty turns it off, a value must really be UNC.
        options => string.IsNullOrWhiteSpace(options.OrderAttachmentShare)
                   || options.OrderAttachmentShare.StartsWith(@"\\", StringComparison.Ordinal),
        @"ReportArchiveSync:OrderAttachmentShare must be a UNC path (\\server\share), not a drive letter or a relative path.")
    .Validate(
        options => options.OrderAttachmentBatchSize > 0 && options.OrderAttachmentRetryAfterHours > 0
                   && options.OrderAttachmentRetryNotFoundDays > 0 && options.OrderAttachmentRetryErrorPartsDays > 0,
        "ReportArchiveSync:OrderAttachmentBatchSize and the three retry settings must be positive.")
    .ValidateOnStart();

builder.Services
    .AddOptions<ReportArchiveSyncOptions>()
    .Validate(
        options => options.DryRun || !string.IsNullOrWhiteSpace(options.BucketName),
        "ReportArchiveSync:BucketName is required once DryRun is off.");

builder.Services.AddSingleton<CalibrationReportRepository>();

// Credentials come from the standard AWS environment variables (AWS_ACCESS_KEY_ID /
// AWS_SECRET_ACCESS_KEY), the same ones the web app uses; the region is configured explicitly.
//
// Wrapped in Lazy so a dry run starts on a machine with no AWS configuration at all. Resolving
// this eagerly made the whole service fail at startup with "No RegionEndpoint or ServiceURL
// configured" even though DryRun never touches S3.
builder.Services.AddSingleton(provider => new Lazy<IAmazonS3>(() =>
{
    var region = provider.GetRequiredService<IOptions<ReportArchiveSyncOptions>>().Value.Region;
    return new AmazonS3Client(Amazon.RegionEndpoint.GetBySystemName(region));
}));

builder.Services.AddSingleton<ReportBlobStore>();

builder.Services.AddSingleton(provider => new ArchiveLocator(
    provider.GetRequiredService<IOptions<ReportArchiveSyncOptions>>().Value.ArchiveRoot,
    provider.GetRequiredService<ILogger<ArchiveLocator>>()));

builder.Services.AddSingleton<InvoiceDocumentRepository>();
builder.Services.AddSingleton<InvoiceMirror>();

// MBA-930: order attachments to PDF in S3. The converters are registered even when
// OrderAttachmentShare is empty; nothing launches Chromium until a file is converted.
var syncOptions = builder.Configuration.GetSection(ReportArchiveSyncOptions.SectionName);

// Our browser directory, for this process and the driver it spawns only. Machine-wide, the
// variable redirected another project's Playwright, which pins a different build (07/09/2026).
Environment.SetEnvironmentVariable(
    "PLAYWRIGHT_BROWSERS_PATH",
    syncOptions["BrowsersPath"] is { Length: > 0 } browsers ? browsers : new ReportArchiveSyncOptions().BrowsersPath);

builder.Services.AddSingleton(new AttachmentShareMap(syncOptions["OrderAttachmentShare"]));
builder.Services.AddSingleton<MsgExtractor>();
builder.Services.AddSingleton<ChromiumRenderer>();

// Order matters: the first converter that claims an extension wins, so the passthrough sits
// ahead of anything that would re-render a PDF that is already fine.
builder.Services.AddSingleton<IPdfConverter, PdfPassthroughConverter>();
builder.Services.AddSingleton<IPdfConverter>(sp => new ImagePdfConverter(sp.GetRequiredService<ChromiumRenderer>()));
builder.Services.AddSingleton<IPdfConverter>(sp => new TextPdfConverter(sp.GetRequiredService<ChromiumRenderer>()));
builder.Services.AddSingleton<IPdfConverter>(sp => new OfficePdfConverter(
    sp.GetRequiredService<IOptions<ReportArchiveSyncOptions>>().Value.LibreOfficePath,
    sp.GetRequiredService<ILogger<OfficePdfConverter>>()));
builder.Services.AddSingleton<PdfConverterRegistry>();
builder.Services.AddSingleton<PdfCombiner>();
builder.Services.AddSingleton<AttachmentConverter>();

// One mirror per channel: order attachments (MBA-930), then customer files (MBA-804). They share
// the converter and the share; each has its own tables, procedures and S3 prefix.
foreach (var channel in new[] { AttachmentChannel.Orders, AttachmentChannel.Customers })
{
    builder.Services.AddSingleton(sp => new AttachmentMirror(
        new AttachmentRepository(sp.GetRequiredService<IOptions<ReportArchiveSyncOptions>>(), channel),
        sp.GetRequiredService<AttachmentConverter>(),
        sp.GetRequiredService<AttachmentShareMap>(),
        sp.GetRequiredService<ReportBlobStore>(),
        sp.GetRequiredService<IOptions<ReportArchiveSyncOptions>>(),
        sp.GetRequiredService<ILogger<AttachmentMirror>>()));
}

// MBA-804: the customers' instructions text, cached for the "client remark" column.
builder.Services.AddSingleton<CustomerInstructionsRefresher>();

builder.Services.AddHostedService<SyncWorker>();

await builder.Build().RunAsync();
