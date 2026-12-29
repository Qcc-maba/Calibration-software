-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
/*
    dbo.AssignValidatedStatusToOrderDevice                                             MBA-1025
    ---------------------------------------------------------------------------------------------
    Marks or unmarks an order line item's checkbox (OrderDetailsItems.IsChecked). Only an active
    user may do it.

    Written down from the STAGE definition on 2026-12-28; it had no file in git. STAGE and PROD
    held the same body that day. Author of the original: Eduard Kudlaiev, 19/11/2025 (MABA-41).

    MBA-1025: the user is looked up with TOP (1), the active row first, then the lowest id.
    Users.Email has no unique index (PROD had 38 shared addresses on 2026-12-28), and the old scalar
    subquery failed with error 512 "Subquery returned more than 1 value" for a shared address.
    The active row has to come first here: the id is checked for IsActive = 1 below, so picking
    an inactive duplicate would refuse an active user. Otherwise this is the STAGE body as it was.
*/
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
CREATE OR ALTER PROCEDURE [dbo].[AssignValidatedStatusToOrderDevice]
@UserEmail NVARCHAR(50),
@OrderDetailsItemId INT,
@IsChecked BIT
/*
EXEC [dbo].[AssignValidatedStatusToOrderDevice]
@UserEmail ='sinova_super_admin@gmail.com',
@OrderDetailsItemId = 1309,
@IsChecked = 0
*/
AS
BEGIN
SET NOCOUNT ON;

DECLARE @UserId INT = (SELECT TOP (1) ID FROM [dbo].[Users] WHERE Email = @UserEmail ORDER BY IsActive DESC, ID);

IF NOT EXISTS (
SELECT 1 FROM [dbo].[Users] as u
LEFT JOIN [dbo].[UserRoles] as ur ON u.UserRoleId = ur.UserRoleId
WHERE u.ID = @UserId AND u.IsActive = 1
)
THROW 51000, 'Provided user is not active', 1;

UPDATE [dbo].[OrderDetailsItems]
SET IsChecked = @IsChecked,
	UpdateUserID = @UserId,
	UpdatedDate = SYSUTCDATETIME()
WHERE OrderDetailsItemId = @OrderDetailsItemId

END
GO
