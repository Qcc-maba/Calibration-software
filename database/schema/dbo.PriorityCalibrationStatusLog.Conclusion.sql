/*
    dbo.PriorityCalibrationStatusLog.Conclusion                                          MBA-1074
    ---------------------------------------------------------------------------------------------
    The calibration conclusion Priority keeps on each step of its calibration log
    (amaba.dbo.MBA_CALIBSTATSLOG.MBA_STATUSNAME): 99, 37, 38, 39, 40 or 45, empty on most steps.

    Why: the customer portal and calibration history show each calibration's result
    (dbo.fnCalibrationConclusion). For a calibration done in the app the result is
    OrderDetailsItems.CalibrationConclusion. For one done in MABA 2000 nothing in this database holds
    it: on PROD, 6,935 of 6,949 lines created in the six months to 2026-12-28 that the app did not
    open have no device status at all. Priority has it - 119,263 of 123,598 GR steps carry a
    conclusion - so dbo.RefreshPriorityCalibrationStatus now mirrors it with the rest of the step.

    NULL until the refresh fetches the step again. After deploying, run one full refresh so every
    Doc's history gets it (database/procedures/dbo.RefreshPriorityCalibrationStatus.sql):
        EXEC dbo.RefreshPriorityCalibrationStatus @Apply = 1, @FullRefresh = 1;
    Replayable.
*/
IF COL_LENGTH('dbo.PriorityCalibrationStatusLog', 'Conclusion') IS NULL
    ALTER TABLE dbo.PriorityCalibrationStatusLog ADD Conclusion VARCHAR(16) NULL;
GO
