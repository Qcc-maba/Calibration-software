-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1079: one external comment per line, edited in place - see the comment above the INSERT.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 28/01/2027
-- Description:	Procedure to assign calibration process comment 
-- JiraLink: 
-- =============================================
CREATE OR ALTER PROCEDURE [dbo].[AssignCalibrationProcessComments]
@LoggedInUserEmail NVARCHAR(50),
@OrderDetailsItemId INT,
@CalibrationProcessCommentId INT = NULL,
@CalibrationProcessComment NVARCHAR(MAX) = NULL,
@IsInternal BIT = 1,
@CalibrationProcessCommentIdToDelete NVARCHAR(MAX) = NULL
AS
BEGIN

SET NOCOUNT ON;

DECLARE @LoggedInUserId INT 
DECLARE @SourceId TINYINT

SELECT 
 @LoggedInUserId  = d.UserId 
,@SourceId = d.SourceId
FROM dbo.GetSourceFilterByEmail(@LoggedInUserEmail) as d

-- MBA-1079: the external comment is one per device line, edited in place. The wizard and the report read only the
-- first one; every save used to insert another copy (and also update the row it named), so a save sent twice - an
-- offline station's outbox resends after a lost answer - added rows. Now: with an id, that row is updated; without
-- one, the line's oldest live external comment (the one the readers show first) is updated, and a row is inserted
-- only when the line has none. Internal comments keep their rule (one per line, inserted once).
  IF @CalibrationProcessComment IS NOT NULL AND @IsInternal = 0 AND @CalibrationProcessCommentId IS NULL
		SELECT TOP (1) @CalibrationProcessCommentId = CalibrationProcessCommentId
		FROM [dbo].[CalibrationProcessComments]
		WHERE OrderDetailsItemId = @OrderDetailsItemId AND IsInternal = 0 AND IsDeleted = 0
		ORDER BY CalibrationProcessCommentId;

-- Insert or update internal calibration process comment
  IF @CalibrationProcessComment IS NOT NULL
		  INSERT [dbo].[CalibrationProcessComments]
			(
			   [OrderDetailsItemId]
			  ,[CalibrationProcessComment]
			  ,[TextHash]
			  ,[CreateDate]
			  ,[UpdateUserID]
			  ,[IsDeleted]
			  ,[IsInternal]
		   )
		   SELECT
			@OrderDetailsItemId,
			COMPRESS(@CalibrationProcessComment),
			BINARY_CHECKSUM(@CalibrationProcessComment),
			SYSUTCDATETIME(),
			@LoggedInUserId,
			0,
			@IsInternal
			WHERE (@IsInternal = 0 AND @CalibrationProcessCommentId IS NULL) OR
			(@IsInternal = 1 AND NOT EXISTS (SELECT 1 FROM [dbo].[CalibrationProcessComments] 
				WHERE [OrderDetailsItemId] = @OrderDetailsItemId AND LEN(LTRIM(RTRIM(@CalibrationProcessComment))) > 1 AND IsInternal = 1))

	IF @CalibrationProcessCommentId IS NOT NULL
		UPDATE [dbo].[CalibrationProcessComments]
			SET [CalibrationProcessComment] = IIF(@CalibrationProcessComment IS NULL,[CalibrationProcessComment],COMPRESS(@CalibrationProcessComment))
			  ,[TextHash] = BINARY_CHECKSUM(IIF(@CalibrationProcessComment IS NULL,[CalibrationProcessComment],@CalibrationProcessComment))
			  ,[UpdatedDate] = SYSUTCDATETIME()
			  ,[UpdateUserID] = @LoggedInUserId
		WHERE OrderDetailsItemId = @OrderDetailsItemId  AND CalibrationProcessCommentId = @CalibrationProcessCommentId
	
	IF @CalibrationProcessCommentIdToDelete IS NOT NULL
	UPDATE [dbo].[CalibrationProcessComments]
		SET [IsDeleted] = 1,
		[UpdateUserID] = @LoggedInUserId
	WHERE OrderDetailsItemId = @OrderDetailsItemId AND CalibrationProcessCommentId IN (SELECT value FROM STRING_SPLIT(@CalibrationProcessCommentIdToDelete,','))

END
GO
