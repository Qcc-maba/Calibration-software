-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.AssignAdditionalEquipmentForOrderDetailsItems                                  MBA-1025
    ---------------------------------------------------------------------------------------------
    Saves the additional equipment of order line items: a MERGE of @json into
    AdditionalEquipmentForOrderDetailsItems, and a soft delete of @IdsToBeDeleted.

    Written down from the STAGE definition on 2026-12-28; it had no file in git. STAGE and PROD
    held the same body that day. Author of the original: Eduard Kudlaiev, 19/01/2026 (MABA-565).

    MBA-1025: the user is looked up with TOP (1), the active row first, then the lowest id.
    Users.Email has no unique index (PROD had 38 shared addresses on 2026-12-28), and the old scalar
    subquery failed with error 512 "Subquery returned more than 1 value" for a shared address.
    The id is only written to UpdateUserID. Otherwise this is the STAGE body as it was.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE [dbo].[AssignAdditionalEquipmentForOrderDetailsItems]
@UserEmail NVARCHAR(50),
@json NVARCHAR(MAX) = NULL,
@IdsToBeDeleted NVARCHAR(MAX) = NULL
AS
BEGIN
SET NOCOUNT ON;

	DECLARE @OrderDetailItemIdInserted INT
	DECLARE @UserId INT = (SELECT TOP (1) ID FROM [dbo].[Users] WHERE Email = @UserEmail ORDER BY IsActive DESC, ID);


	MERGE INTO [dbo].[AdditionalEquipmentForOrderDetailsItems] AS dest
	USING (
		SELECT
			a.OrderDetailsItemId,
			j.EquipmentNumber,
			j.EquipmentName
		FROM OPENJSON(@json)
		WITH
		(
			OrderDetailsItemId INT '$.OrderDetailsItemId',
			Equipment       nvarchar(max) '$.Equipment' AS JSON
		) a
		OUTER APPLY OPENJSON(a.Equipment)
		WITH
		(
			EquipmentNumber nvarchar(50) '$.EquipmentNumber',
			EquipmentName nvarchar(100) '$.EquipmentName'
		) j
		) AS source
		ON dest.[OrderDetailsItemId] = source.[OrderDetailsItemId]
		AND dest.[EquipmentNumber] = source.[EquipmentNumber]
	WHEN MATCHED AND dest.[EquipmentName] <> source.[EquipmentName]
		THEN
			UPDATE
			SET  dest.[EquipmentName] = source.[EquipmentName]
				,dest.[UpdatedDate] = SYSUTCDATETIME()
				,dest.[UpdateUserID] = @UserId
	WHEN NOT MATCHED BY TARGET
		THEN
			INSERT (
				[OrderDetailsItemId]
				,[EquipmentNumber]
				,[EquipmentName]
				,[CreateDate]
				)
			VALUES (
				source.[OrderDetailsItemId]
				,source.[EquipmentNumber]
				,source.[EquipmentName]
				,SYSUTCDATETIME()
				);

	IF @IdsToBeDeleted IS NOT NULL

	UPDATE d
	SET IsDeleted = 1,
	    [UpdateUserID] = @UserId
	FROM [dbo].[AdditionalEquipmentForOrderDetailsItems] AS d
	JOIN STRING_SPLIT(@IdsToBeDeleted,',') as s ON d.OrderDetailsItemId > 0 AND d.AdditionalEquipmentForOrderDetailsItemsId = s.Value

END
GO
