-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
-- MBA-1020 (2026-12-29): first committed copy, taken verbatim from PROD (identical on STAGE apart from
-- whitespace and keyword case), so the move to UTC can change it in the repo.
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE dbo.SaveSensorTableLockedColumns
      @LockedColumns     NVARCHAR(MAX),
      @LoggedInUserEmail NVARCHAR(50)
    AS
    BEGIN
      SET NOCOUNT ON;

      DECLARE @UserRoleId INT;
      DECLARE @UserId     INT;

      SELECT TOP 1
        @UserId     = ID,
        @UserRoleId = UserRoleId
      FROM dbo.Users
      WHERE Email = @LoggedInUserEmail AND IsActive = 1;

      -- Enforce manager-only access
      IF @UserRoleId NOT IN (1, 2, 4)
      BEGIN
        RAISERROR('Access denied: only managers can lock sensor table columns', 16, 1);
        RETURN;
      END

      IF EXISTS (SELECT 1 FROM dbo.UserSensorTablePreferences WHERE UserId IS NULL)
      BEGIN
        UPDATE dbo.UserSensorTablePreferences
        SET
          LockedColumns = @LockedColumns,
          UpdatedDate   = SYSUTCDATETIME(),
          UpdateUserID  = @UserId
        WHERE UserId IS NULL;
      END
      ELSE
      BEGIN
        -- First time: create the global row
        INSERT INTO dbo.UserSensorTablePreferences
          (UserId, LockedColumns, UpdatedDate, UpdateUserID)
        VALUES
          (NULL, @LockedColumns, SYSUTCDATETIME(), @UserId);
      END
    END
GO
