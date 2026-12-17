/*
    MeasurmentPointsToOrderDetailsItems.ClientRowId                                     MBA-1094
    ---------------------------------------------------------------------------------------------
    A row typed into the sensors table on a calibration station is journaled on the station (MBA-1012)
    and saved to this table, now or - when the station cannot reach the database - later, by the
    station's uploader. A new row has no MeasurmentPointsToOrderDetailsItemId until it is inserted, and
    dbo.AssignMeasurmentPointsToOrderDetailsItemsV2 inserts every row that comes without one. So a save
    sent twice (an answer lost on the way back, or the uploader delivering what the page already saved)
    inserted the row twice.

    ClientRowId is the id the page gives a row when it creates it (a GUID). V2 stores it on insert and,
    when a row arrives without a stored id but with a ClientRowId the device already has, updates that
    row instead of inserting another. The read procedures return it, so the station's journal can match
    its rows with the stored ones.

    NULL on every row created before this (and on rows written by anything other than the sensors
    table). No index: V2 looks it up among one device's rows (OrderDetailsItemId), and a filtered unique
    index would make every write from a module created with QUOTED_IDENTIFIER OFF fail (error 1934).
    V2 keeps it unique per device itself, under an application lock per device.
*/
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE object_id = OBJECT_ID('dbo.MeasurmentPointsToOrderDetailsItems') AND name = 'ClientRowId')
    ALTER TABLE dbo.MeasurmentPointsToOrderDetailsItems ADD ClientRowId UNIQUEIDENTIFIER NULL;
GO
