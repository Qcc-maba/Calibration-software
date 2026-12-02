/*
    Drop-UnusedCorrectionProcedures.sql                                                  MBA-950
    ---------------------------------------------------------------------------------------------
    Drops two procedures over dbo.MeasurementDevicesCorrections that nothing calls, before that
    table is retired.

    dbo.CreateMeasurementDevicesCorrectionsRecord
        One correction row per call. Its duplicate check compares Value1/Value2/Deviation across
        the WHOLE table, not per device, so two masters sharing a point could not both be saved.
        Superseded by dbo.SaveMasterSensorCorrectionsBatch (MBA-816).
    dbo.GetSensorByName
        Referenced only in commented-out, archived and unit-test code.

    Callers searched 2026-12-02: the app repo, Calibration-software (C#, SQL, scripts) and both
    WebSocket repos - none. Execution statistics could not be read (the logins lack VIEW SERVER
    PERFORMANCE STATE). The definitions, identical on STAGE and PROD, are kept in
    database/_rollback/BOTH.dbo.<name>.before-MBA-950.sql.

    @Apply = 0 (default) only reports which of the two exist.
*/
DECLARE @Apply BIT = 0;

SELECT Name = o.name, o.create_date, o.modify_date,
       Action = CASE WHEN @Apply = 1 THEN N'dropped' ELSE N'would drop' END
FROM sys.objects AS o
WHERE o.object_id IN (OBJECT_ID('dbo.CreateMeasurementDevicesCorrectionsRecord'), OBJECT_ID('dbo.GetSensorByName'));

IF @Apply = 1
BEGIN
    DROP PROCEDURE IF EXISTS dbo.CreateMeasurementDevicesCorrectionsRecord;
    DROP PROCEDURE IF EXISTS dbo.GetSensorByName;
END;
