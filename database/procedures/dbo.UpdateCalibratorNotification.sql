-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 19/12/2025
-- Description:	Mark notification as read or delete it
-- =============================================

CREATE OR ALTER PROCEDURE dbo.UpdateCalibratorNotification
@CalibratorId INT,
@CalibratorNotificationId INT,
@IsRead BIT = NULL,
@IsDelete BIT = NULL

AS

IF @IsRead IS NOT NULL

UPDATE [dbo].[CalibratorNotifications] 
SET [IsRead] = @IsRead,
    [UpdatedDate] = SYSUTCDATETIME()
WHERE [CalibratorId] = @CalibratorId AND  [CalibratorNotificationId] = @CalibratorNotificationId


IF @IsDelete IS NOT NULL

UPDATE [dbo].[CalibratorNotifications] 
SET [IsDeleted] = @IsDelete,
    [UpdatedDate] = SYSUTCDATETIME()
WHERE [CalibratorId] = @CalibratorId AND  [CalibratorNotificationId] = @CalibratorNotificationId
GO
