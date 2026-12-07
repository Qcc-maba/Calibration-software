/*
    MeasurmentPointsToOrderDetailsItems.MasterValueIsCompensated                        MBA-895
    ---------------------------------------------------------------------------------------------
    MBA-895 lets the calibrator send a value from the sensor graph to a report. The graph shows the
    master's reading AFTER its certificate offset: the station compensates the master channels
    itself (MBA-1007), and Nofar confirmed the sent value is already after the offset (Jira 38484).
    The value is stored in MasterValue, and every reader worked out "master after offset" from
    MasterValue by applying the certificate again - so a sent value would be offset twice.

    1 = MasterValue is already after the master's offset. The readers
    (dbo.GetCalibrationValuesForOrderDetailItem, ...ForManyOrderDetailItems and
    dbo.GetMasterValuesAfterCorrection) then return MasterValue itself as the value after offset
    and do not apply the certificate. 0 = a raw master reading, compensated as before.

    The writers clear it when MasterValue, the master, the channel or the unit changes and the caller
    does not say otherwise: a value the calibrator types over a sent one is a normal reading again
    (Jira 38657), and a value moved to another master was not compensated by it.

    The certificate-coverage columns (BeyondCertificateRange and friends) are still worked out for a
    flagged row: a sent value past the certificate is as far outside it as a typed one.

    NOT NULL DEFAULT 0, so every existing row keeps its current meaning, and an app build that
    does not know the column behaves exactly as before.
*/
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE object_id = OBJECT_ID('dbo.MeasurmentPointsToOrderDetailsItems')
                 AND name = 'MasterValueIsCompensated')
    ALTER TABLE dbo.MeasurmentPointsToOrderDetailsItems
        ADD MasterValueIsCompensated BIT NOT NULL
            CONSTRAINT DF_MeasurmentPointsToOrderDetailsItems_MasterValueIsCompensated DEFAULT (0);
GO
