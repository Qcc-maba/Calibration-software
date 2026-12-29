-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 19/12/2025
-- Description:	Create notification
-- =============================================

CREATE OR ALTER PROCEDURE dbo.CreateCalibratorNotification
@CalibratorId INT,
@OrderWorkPlanId INT = NULL,
@OrderDetailId INT = NULL,
@OrderDetailItemId INT = NULL,
@NotificationText NVARCHAR(200),
@NotificationTypeId INT,
@LoggedInUserEmail NVARCHAR(100),
@RedirectPage NVARCHAR(200)
AS

DECLARE @LoggedInUserId INT 
DECLARE @SourceId TINYINT

SELECT 
 @LoggedInUserId  = d.UserId 
,@SourceId = d.SourceId
FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d

INSERT INTO [dbo].[CalibratorNotifications]
           ([CalibratorId]
           ,[OrderWorkPlanId]
           ,[OrderDetailId]
           ,[OrderDetailItemId]
           ,[NotificationText]
           ,[NotificationTypeId]
           ,[CreatedDate]
           ,[CreateUserId]
           ,[RedirectPage])
     VALUES
           (
            @CalibratorId,
            @OrderWorkPlanId,
            @OrderDetailId,
            @OrderDetailItemId,
            @NotificationText,
            @NotificationTypeId,
            SYSUTCDATETIME(),
            @LoggedInUserId,
            @RedirectPage
           )
GO
