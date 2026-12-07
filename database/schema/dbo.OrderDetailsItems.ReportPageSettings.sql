/*
    dbo.OrderDetailsItems.ReportPageSettings                                               MBA-1005
    ---------------------------------------------------------------------------------------------
    The Report screen choices the report was last generated with that have no column of their own:
    Type (calibration / test, the report title), Conclusion type, and the Drawing, Graph, Drift and
    Colors checkboxes. A JSON object written by the app, for example
        {"calibrationType":"<the Test option>","conclusionType":"K=2","showDrawing":false,
         "showGraph":true,"showDrift":true,"showColors":true}
    The app reads only keys and values it still knows, so an old or partial object is safe.

    Why: the approver opens the report to put the second signature on it, and must sign it as
    Calibrator 1 left it (review of app PR #243). Until this column those choices were page state
    only, so the approver's session started from the defaults: a Test report came back titled
    "Calibration Certificate", and an unchecked Drawing came back. Accreditation has its own column
    (ShouldShowCertificateIcon) and is not repeated here.

    Written by dbo.AssignProductIdentificationData (@ReportPageSettings, refused unless valid JSON);
    read by dbo.GetOrderDetailsDevices. NULL = never generated from the MBA-1005 screen. Replayable.
*/
IF COL_LENGTH('dbo.OrderDetailsItems', 'ReportPageSettings') IS NULL
    ALTER TABLE dbo.OrderDetailsItems ADD ReportPageSettings NVARCHAR(1000) NULL;
GO
