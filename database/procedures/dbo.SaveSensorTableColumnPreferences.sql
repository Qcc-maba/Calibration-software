-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE dbo.SaveSensorTableColumnPreferences
      @UserEmail        NVARCHAR(50),
      @ColumnVisibility NVARCHAR(MAX) = NULL,
      @ColumnOrder      NVARCHAR(MAX) = NULL
    AS
    BEGIN
      SET NOCOUNT ON;

      DECLARE @UserId INT;
      SELECT TOP 1 @UserId = ID
      FROM dbo.Users
      WHERE Email = @UserEmail AND IsActive = 1;

      IF @UserId IS NULL
      BEGIN
        RAISERROR('User not found: %s', 16, 1, @UserEmail);
        RETURN;
      END

      IF EXISTS (SELECT 1 FROM dbo.UserSensorTablePreferences WHERE UserId = @UserId)
      BEGIN
        UPDATE dbo.UserSensorTablePreferences
        SET
          ColumnVisibility = ISNULL(@ColumnVisibility, ColumnVisibility),
          ColumnOrder      = ISNULL(@ColumnOrder, ColumnOrder),
          UpdatedDate      = SYSUTCDATETIME(),
          UpdateUserID     = @UserId
        WHERE UserId = @UserId;
      END
      ELSE
      BEGIN
        INSERT INTO dbo.UserSensorTablePreferences
          (UserId, ColumnVisibility, ColumnOrder, UpdatedDate, UpdateUserID)
        VALUES
          (@UserId, @ColumnVisibility, @ColumnOrder, SYSUTCDATETIME(), @UserId);
      END
    END
GO
