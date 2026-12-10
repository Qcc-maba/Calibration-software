#!/bin/bash
# Bootstraps the local test SQL Server: restore a CalibratorProd backup if one is provided,
# otherwise create an empty schema shell, then apply the cross-environment safety toggles.
set -uo pipefail

SQLCMD=/opt/mssql-tools18/bin/sqlcmd
SERVER=sqlserver
# -C trusts the server's self-signed cert (mssql-tools18 defaults to encrypt).
CONN=(-S "$SERVER" -U sa -P "$MSSQL_SA_PASSWORD" -C -b)

echo "[init] waiting for SQL Server to accept connections..."
for i in $(seq 1 40); do
  if "$SQLCMD" "${CONN[@]}" -Q "SELECT 1" >/dev/null 2>&1; then break; fi
  sleep 3
done
if ! "$SQLCMD" "${CONN[@]}" -Q "SELECT 1" >/dev/null 2>&1; then
  echo "[init] ERROR: SQL Server did not become ready." >&2; exit 1
fi
echo "[init] SQL Server is ready."

# Already initialised? (the safety script creates the calib_test login as a marker)
# The marker only skips the restore/bootstrap. The safety toggles below run on every start: they
# are idempotent, and a run that failed partway (or a volume set up by an older 10_safety.sql)
# must not be left holding real e-mail addresses.
FIRST_RUN=1
if "$SQLCMD" "${CONN[@]}" -h -1 -Q "SET NOCOUNT ON; SELECT COUNT(*) FROM sys.sql_logins WHERE name='calib_test'" | grep -q '^\s*1'; then
  echo "[init] Environment already initialised - re-applying the safety toggles only."
  FIRST_RUN=0
fi

BAK=$(ls /backup/*.bak 2>/dev/null | head -1)
if [ "$FIRST_RUN" = 0 ]; then
  :
elif [ -n "$BAK" ]; then
  echo "[init] Found backup: $BAK — restoring as CalibratorTest..."
  "$SQLCMD" "${CONN[@]}" -v BAK="$BAK" -i /init/sql/20_restore.sql || { echo "[init] restore failed"; exit 1; }
else
  echo "[init] No backup in /backup — creating an empty schema shell (CalibratorTest)."
  "$SQLCMD" "${CONN[@]}" -i /init/sql/00_bootstrap.sql || { echo "[init] bootstrap failed"; exit 1; }
fi

echo "[init] applying safety toggles..."
# sqlcmd pastes -v values into the script verbatim, inside an N'...' literal: double any quote.
Q="'"
"$SQLCMD" "${CONN[@]}" -v CALIB_TEST_PASSWORD="${CALIB_TEST_PASSWORD//$Q/$Q$Q}" -i /init/sql/10_safety.sql || exit 1

# 03 is applied once, not on every start: it also ALTERs stg procedures, which would overwrite a
# newer version deployed into this database since. "Once" means until etl.SyncRunLog exists, so a
# first run that failed before reaching this point still gets it on the next start.
if "$SQLCMD" "${CONN[@]}" -h -1 -Q "SET NOCOUNT ON; SELECT COUNT(*) FROM CalibratorTest.sys.tables t JOIN CalibratorTest.sys.schemas s ON s.schema_id = t.schema_id WHERE s.name = 'etl' AND t.name = 'SyncRunLog'" | grep -q '^\s*1'; then
  echo "[init] DONE (safety toggles re-applied; etl logging framework already present)."
  exit 0
fi

echo "[init] applying the etl logging framework (DBA/sql/03)..."
"$SQLCMD" "${CONN[@]}" -d CalibratorTest -i /project-sql/03_etl_logging_framework.sql || \
  echo "[init] WARN: 03_etl_logging_framework did not apply cleanly (ok if it needs base tables)."

echo "[init] DONE. Connect: sqlserver=localhost,14330  db=CalibratorTest  login=calib_test"
