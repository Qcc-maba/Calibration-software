/*
    OrderDetailsItems.ThermocoupleType                                                   MBA-1038
    ---------------------------------------------------------------------------------------------
    The thermocouple type (T, S, R, K, J, E) of the customer's sensor on this order line, chosen on
    page 1 of the calibration wizard. With a type, the sensors table takes the sensor's reading in
    mV (the additional measured value) and converts it to temperature with the type's ASTM E230
    table (dbo.ThermocoupleReferencePoints).

    NULL - every existing line - is "not a thermocouple read in mV": nothing changes for it, and its
    additional measured value stays the resistance in Ω (MBA-831).

    Stored per calibration, not per device: there is no device record to hang it on (MBA-996), and
    a new calibration of the same sensor is offered the type of its last one by
    dbo.GetPreviousThermocoupleType. Written by dbo.AssignProductIdentificationData, read by
    dbo.GetOrderDetailsDevices.

    Needs dbo.ThermocoupleTypes (procedures/dbo.ThermocoupleTypes.table.sql) for its foreign key.
*/
IF NOT EXISTS (SELECT 1 FROM sys.columns
               WHERE object_id = OBJECT_ID('dbo.OrderDetailsItems') AND name = 'ThermocoupleType')
    ALTER TABLE dbo.OrderDetailsItems ADD ThermocoupleType CHAR(1) NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.foreign_keys WHERE name = 'FK_OrderDetailsItems_ThermocoupleTypes')
    ALTER TABLE dbo.OrderDetailsItems WITH CHECK
        ADD CONSTRAINT FK_OrderDetailsItems_ThermocoupleTypes
        FOREIGN KEY (ThermocoupleType) REFERENCES dbo.ThermocoupleTypes (Code);
GO
/* The foreign key compares in the database's case-insensitive collation, so it would accept 'k' for 'K'
   and store it lowercase; the app compares the letter exactly (review of #124). */
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = 'CK_OrderDetailsItems_ThermocoupleType')
    ALTER TABLE dbo.OrderDetailsItems WITH CHECK
        ADD CONSTRAINT CK_OrderDetailsItems_ThermocoupleType
        CHECK (ThermocoupleType COLLATE Latin1_General_100_BIN2 LIKE '[A-Z]');
GO
