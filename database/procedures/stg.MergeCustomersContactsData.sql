-- MBA-1020: moments are written in UTC (SYSUTCDATETIME), not in the server's local time.
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO
/*
    stg.MergeCustomersContactsData                                  MBA-922, MBA-1085, MBA-1115
    ---------------------------------------------------------------------------------------------
    Carries IsPrimary, DoNotMail and IsActive through from staging, and fixes the match test.
    IsActive is Priority's INACTIVE flag inverted: the row is kept and updated like any other,
    so nothing is ever deleted on either side.

    The WHEN MATCHED clause ANDed every field comparison together, so a row only updated when EVERY
    field had changed at once - which never happens. One of those lines even tested for equality
    rather than difference. In practice nothing was ever updated; only inserts worked. It is an OR
    now, which is what was meant.

    MBA-1085 - an EMPTY IsActive in staging means "not known", not "active"
    ---------------------------------------------------------------------------------------------
    Two loaders fill stg.stg_CustomerContacts. stg.LoadCustomerContactsFromPriority sets IsActive;
    the hourly SSIS load leaves it NULL. This procedure used to read NULL as 1, so every hour it
    re-activated the ~2,500 primary contacts the SSIS load carries - including the ones Priority
    had deactivated - and undid whatever the flag sync had just written. NULL now keeps the row's
    current value; a new row with NULL is still inserted active. The flag itself is kept in step
    by stg.SyncCustomerContactsActiveFromPriority every 5 minutes.

    When this merge does deactivate a row (the full loader ran) or moves an e-mail off a row
    (Priority changed the contact's address), the old address is handed to
    dbo.RevokeCustomerPortalAccess, which revokes its portal sessions if nothing active is left.

    MBA-1115 - the same for IsPrimary and DoNotMail
    ---------------------------------------------------------------------------------------------
    The two flags were still read as ISNULL(staging, 0), so every hourly SSIS run reset them to 0
    on the contacts it carries. Measured 2026-12-21 against Priority's PHONEBOOK:
        PROD   2,511 ORDFLAG contacts with IsPrimary = 0 (only 220 IsPrimary rows in all);
               49 MBA_NOTMAIL contacts with DoNotMail = 0, all live and active - people who asked
               not to be mailed, whom dbo.GetOrderApprovalDetails could pick as the recipient.
        STAGE  2,510 and 49.
    Now an empty flag keeps the row's value, and only a staged 0/1 (the MBA-922 full loader)
    changes it; a new row with an empty flag is still inserted as 0. The damage already done is
    repaired once by database/data/Reload-CustomerContactsPrimaryDoNotMail.sql, and from then on
    stg.SyncCustomerContactsActiveFromPriority keeps both flags in step every 5 minutes.
*/
CREATE OR ALTER PROCEDURE [stg].[MergeCustomersContactsData]
-- =============================================
-- Author:		Eduard Kudlaiev
-- Create date: 04/06/2025
-- Description:	Merge customer contact data and create user for them to be able login to app
-- JiraLink: 
-- =============================================
AS
BEGIN

	SET NOCOUNT ON;
	SET XACT_ABORT ON;

	/* MBA-1085: what the merge changed, so a lost portal access can be revoked below. */
	CREATE TABLE #MergeChanges
	(
		OldEmail    NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
		NewEmail    NVARCHAR(100) COLLATE DATABASE_DEFAULT NULL,
		OldIsActive BIT           NULL,
		NewIsActive BIT           NULL
	);

	BEGIN TRANSACTION;

	MERGE INTO [dbo].[CustomerContacts] AS dest
	USING (
		SELECT 
			 c.[CustomerId]
			,cc.[CustomerContactName]
			,cc.[CustomerContactPersonRole]
			,cc.[CustomerContactPhone]
			,cc.[CustomerContactAdditionalPhoneNumber]
			,cc.[CustomerContactEmail]
			,cc.[CustomerContactIdFromSource]
			,ss.SourceId as [SourceId]
			,0 [UpdateUserID]
			/* MBA-1115: NULL on purpose, like IsActive below. The hourly SSIS load does not carry
			   either flag; NULL keeps the row's current value instead of resetting it to 0. */
			,cc.[IsPrimary] as [IsPrimary]
			,cc.[DoNotMail] as [DoNotMail]
			/* Priority's INACTIVE. A contact who has left stays in both systems and keeps this
			   flag; the portal simply will not resolve a visitor to them.
			   MBA-1085: left NULL here on purpose. The hourly SSIS load does not carry the flag,
			   and NULL must keep the row's current value rather than re-activate it. */
			,cc.[IsActive] as [IsActive]
		FROM stg.stg_CustomerContacts as cc
		JOIN dbo.Source as ss ON cc.SourceSystem = ss.SourceName
		JOIN [dbo].[Customers] as c ON cc.[CustomerId] = c.[CustomerIdFromSource] AND c.[SourceId] = ss.SourceId 
		) AS source
		ON dest.CustomerContactIdFromSource = source.CustomerContactIdFromSource
			AND dest.[SourceId] = source.[SourceId]
	/* This used to AND every comparison together, so a row only updated when EVERY field had
	   changed at once - which never happens, and one of the lines even tested for equality.
	   OR is what was meant: update when anything differs. */
	WHEN MATCHED
		AND (   ISNULL(dest.[CustomerContactName],N'')                  <> ISNULL(source.[CustomerContactName],N'')
			 OR ISNULL(dest.[CustomerContactPersonRole],N'')            <> ISNULL(source.[CustomerContactPersonRole],N'')
			 OR ISNULL(dest.[CustomerContactPhone],N'')                 <> ISNULL(source.[CustomerContactPhone],N'')
			 OR ISNULL(dest.[CustomerContactAdditionalPhoneNumber],N'') <> ISNULL(source.[CustomerContactAdditionalPhoneNumber],N'')
			 OR ISNULL(dest.[CustomerContactEmail],N'')                 <> ISNULL(source.[CustomerContactEmail],N'')
			 OR (source.[IsPrimary] IS NOT NULL AND dest.[IsPrimary]    <> source.[IsPrimary])
			 OR (source.[DoNotMail] IS NOT NULL AND dest.[DoNotMail]    <> source.[DoNotMail])
			 OR (source.[IsActive] IS NOT NULL AND dest.[IsActive]      <> source.[IsActive]))
		THEN
			UPDATE
			SET  dest.[CustomerId] = source.[CustomerId]
				,dest.[CustomerContactName] = source.[CustomerContactName]
				,dest.[CustomerContactPersonRole] = source.[CustomerContactPersonRole]
				,dest.[CustomerContactPhone] = source.[CustomerContactPhone]
				,dest.[CustomerContactAdditionalPhoneNumber] = source.[CustomerContactAdditionalPhoneNumber]
				,dest.[CustomerContactEmail] = source.[CustomerContactEmail]
				,dest.[CustomerContactIdFromSource] = source.[CustomerContactIdFromSource]
				,dest.[IsPrimary] = ISNULL(source.[IsPrimary], dest.[IsPrimary])
				,dest.[DoNotMail] = ISNULL(source.[DoNotMail], dest.[DoNotMail])
				,dest.[IsActive] = ISNULL(source.[IsActive], dest.[IsActive])
				,dest.[UpdatedDate] = SYSUTCDATETIME()
				,dest.[UpdateUserID] = 0
	WHEN NOT MATCHED
		THEN
			INSERT (
				 [CustomerId]
				,[CustomerContactName]
				,[CustomerContactPersonRole]
				,[CustomerContactPhone]
				,[CustomerContactAdditionalPhoneNumber]
				,[CustomerContactEmail]
				,[CustomerContactIdFromSource]
				,[SourceId]
				,[UpdateUserID]
				,[IsPrimary]
				,[DoNotMail]
				,[IsActive]
				)
			VALUES (
				 source.[CustomerId]
				,source.[CustomerContactName]
				,source.[CustomerContactPersonRole]
				,source.[CustomerContactPhone]
				,source.[CustomerContactAdditionalPhoneNumber]
				,source.[CustomerContactEmail]
				,source.[CustomerContactIdFromSource]
				,source.[SourceId]
				,source.[UpdateUserID]
				,ISNULL(source.[IsPrimary], 0)
				,ISNULL(source.[DoNotMail], 0)
				,ISNULL(source.[IsActive], 1)
				)
	OUTPUT LOWER(LTRIM(RTRIM(deleted.[CustomerContactEmail])))
	      ,LOWER(LTRIM(RTRIM(inserted.[CustomerContactEmail])))
	      ,deleted.[IsActive]
	      ,inserted.[IsActive]
	INTO #MergeChanges (OldEmail, NewEmail, OldIsActive, NewIsActive);

	/* MBA-1085: an address that was just deactivated, or that Priority moved off its contact row,
	   loses its portal sessions if it has no active row left. */
	CREATE TABLE #PortalRevokeCandidates (Email NVARCHAR(100) COLLATE DATABASE_DEFAULT);

	INSERT INTO #PortalRevokeCandidates (Email)
	SELECT DISTINCT m.OldEmail
	FROM #MergeChanges AS m
	WHERE m.OldEmail IS NOT NULL
	  AND (   (m.OldIsActive = 1 AND m.NewIsActive = 0)
	       OR m.OldEmail <> ISNULL(m.NewEmail, N''));

	EXEC dbo.RevokeCustomerPortalAccess @Reason = N'Merge';

	COMMIT TRANSACTION;
/*
--Add customer contact as a user
	DECLARE @UserRoleId INT
	SELECT @UserRoleId = UserRoleId FROM UserRoles
	WHERE UserRoleDescriptionENG = N'Customer'

	MERGE INTO [dbo].[Users] AS dest
	USING (
		SELECT 
			 IIF(CHARINDEX(N' ', c.CustomerContactName) > 0,LEFT(c.CustomerContactName, CHARINDEX(N' ', c.CustomerContactName) - 1),'') as [FirstName]
			,IIF(CHARINDEX(N' ', REVERSE(c.CustomerContactName)) > 0,RIGHT(c.CustomerContactName,CHARINDEX(N' ', REVERSE(c.CustomerContactName)) - 1),'') as [LastName]
			,c.[CustomerContactEmail] as [Email]
			,1234 AS [Password]
			,IIF(LEN(c.[CustomerContactPhone]) > 0,c.[CustomerContactPhone], c.[CustomerContactAdditionalPhoneNumber]) as [Phone]
			,1 as [IsActive]
			,0 as [UpdateUserID]
			,@UserRoleId as[UserRoleId]
			,c.[SourceId]
	FROM [dbo].[CustomerContacts] as c
	WHERE LEN(c.[CustomerContactEmail]) > 0
		) AS source
		ON dest.[Email] = source.[Email]
	/*WHEN MATCHED
		THEN
			UPDATE
			SET  dest.[FirstName] = source.[FirstName]
				,dest.[LastName] = source.[LastName]
				,dest.[Password] = source.[Password]
				,dest.[Phone] = source.[Phone]
				,dest.[IsActive] = source.[IsActive]
				,dest.[UpdateUserID] = source.[UpdateUserID]
				,dest.[UserRoleId] = source.[UserRoleId]
				,dest.[SourceId] = source.[SourceId]*/
	WHEN NOT MATCHED BY TARGET
		THEN
			INSERT (
				 [FirstName]
				,[LastName]
				,[Email]
				,[Password]
				,[Phone]
				,[IsActive]
				,[UpdateUserID]
				,[UserRoleId]
				,[SourceId]
				)
			VALUES (
				 source.[FirstName]
				,source.[LastName]
				,source.[Email]
				,source.[Password]
				,source.[Phone]
				,source.[IsActive]
				,source.[UpdateUserID]
				,source.[UserRoleId]
				,source.[SourceId]
				);
				*/

END
