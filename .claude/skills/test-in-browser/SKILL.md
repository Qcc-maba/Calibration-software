---
name: test-in-browser
description: Test the ticket in context by clicking through its scenarios in a dedicated Claude in Chrome tab - turn the ticket and the review of its changes into scenarios, prepare the local Docker database so each scenario can happen (start Docker Desktop and the container if they are down, apply the ticket's DB objects, set up accounts and data), run the PR head against it, read the console and network after every step, report pass/fail per scenario, and tear it all down on request. Reads what earlier runs learned from learnings.local.md at the start and adds this run's discoveries at the end. Use when asked to "test in browser", "test the ticket", "click through it", or to check a reviewed PR end to end rather than by reading the diff.
---

# Testing a ticket in the browser

The ticket in context and the review just made of its changes are the input. The output is a
per-scenario pass/fail table backed by what the UI showed, what the console and the network said,
and what the database returned. Nothing leaves the session: no Jira comment, no PR comment, no
approval, unless the user asks for it afterwards.

This skill is the *driving* half. Bringing up the app, the WebSocket and the portal API is
**`starting-a-test-environment`**; what "a screen works" means is **`verifying-ui-work`**; the app
repo's traps are **`working-on-the-app-repo`**. Read those for anything not repeated here.

**Local database only.** Every change this skill makes to data goes into the local Docker container.
Never STAGE, never PROD, not even a read-back "to restore something". Getting an object to STAGE is
**`changing-a-database`**, and that is a different task.

## 0. Read what earlier runs learned

Open **`learnings.local.md`** beside this file before anything else. Earlier runs on this machine
added what they found there: a role that cannot reach a screen, a toast that closes too fast, an
account that is wired for one feature, a trap in the local data. Apply every entry that touches this
ticket's screens, procedures or roles, and say in the scenario list which ones you used.

If the file is missing, create it from `learnings.local.example.md`. It is gitignored (like
`credentials.local.md`), so it holds this machine's experience and never needs a ticket to grow.
Section 6b says what goes in and how it gets promoted into this skill.

## 1. Turn the ticket into scenarios - before touching anything

Read the ticket, its comments (later ones override earlier ones) and the review findings. Then write
the scenario matrix down in the chat first:

| Scenario | Account (role, company/state) | Screen(s) | Expected |
|---|---|---|---|

Find the screens from the code, not from memory:

- **Which procedures and routers changed:** `git diff <base>...<pr-head> --stat` in the app, and the
  CS PR's `database/` files.
- **Which screens reach them:** grep the router procedure (`orders.getMany`, `cars.getExternalCarSchedule`, ...)
  across `src/components` and `src/app`.
- **Which role can open which screen:** `src/lib/constants/role-permissions.ts`, and the role's
  landing page in `role-default-paths.ts`. A role without the permission is redirected away and
  never calls the procedure. That is not a pass: pick a role that reaches the screen.
  *(MBA-927: CustomerSupport only has the dashboard, which never calls `GetWorkPlanData`, so it could
  not show the denial. A TeamLeader with no company could.)*

Add one scenario per review finding that is checkable in the browser (a retry count, a duplicate
toast, a bundle size).

## 2. The local database

### Make sure it is running

```bash
docker info >/dev/null 2>&1 || "/c/Program Files/Docker/Docker/Docker Desktop.exe" &   # engine down -> start Docker Desktop
# wait until `docker info` succeeds (it takes 30-90 s), then, from Calibration-software:
(cd DBA/docker && docker compose up -d)      # NEVER `down -v`: it wipes every local database
docker logs calibrator-test-sql 2>&1 | grep -c 'SQL Server is now ready for client connections'
```

`DBA/docker/docker-compose.yml` brings up the SQL container and Mailpit (see `DBA/docker/README.md`).
Mail the app sends while testing lands in Mailpit at `http://localhost:8025`, which is also where a
scenario that sends mail is checked. Remember whether **you** started the engine or the container:
teardown stops only what this session started.

Test in **`CalibratorStageTest`**, the test copy of STAGE. Never change `CalibratorStage`: it is
the baseline the test copy is restored from (see **`starting-a-test-environment`** section 3).
`CalibratorTest` (PROD-derived, scrambled e-mails) is used only when the user asks for it.

### Querying it from Git Bash

```bash
SAPW=$(grep -E '^MSSQL_SA_PASSWORD=' DBA/.env | cut -d= -f2- | tr -d '"')
export MSYS_NO_PATHCONV=1      # otherwise Git Bash rewrites /opt/... into C:/Program Files/Git/opt/...
docker exec calibrator-test-sql /opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -P "$SAPW" \
  -d <Database> -b -W -f 65001 -Q "SET NOCOUNT ON; ..."
```

For a file: `docker cp <file> calibrator-test-sql:/tmp/<file>` then `-i /tmp/<file>`. Keep `-f 65001`
because files with Hebrew comments are mangled without it.

### Bring in the ticket's DB objects

Check first: the local copy can be older or newer than the PR expects, and other sessions apply
objects to it too. Test for the thing the PR depends on, such as a parameter (`sys.parameters`), a
column (`sys.columns`) or a table.

When something is missing:

1. **Save the current definition** to the scratchpad:
   `SELECT OBJECT_DEFINITION(OBJECT_ID('dbo.<Name>'))` with `-y 0` (unlimited width).
2. Apply the objects from the CS branch the ticket names, or `origin/develop` once merged
   (`git show origin/develop:database/procedures/<file>.sql`), **in the order the ticket or STATUS.md
   gives** (a function before the procedure that reads it). On the user's machine the helper is
   `C:\Users\skulas\dev\local-scripts\Invoke-CalibratorStageLocalSqlFile.ps1 -Path <file> -Database CalibratorStageTest`.
   **Always pass `-Database CalibratorStageTest`**, because the script defaults to the
   `CalibratorStage` baseline, which nobody may change. Without the script, use `sqlcmd` as `sa` with
   `-f 65001` as above.
   The copies have no Priority linked server. If the ticket needs an object that cannot exist here,
   say so rather than working around it. Refreshing the copy from STAGE between the weekly runs
   (`Sync-CalibratorStageLocal.ps1`) needs the user's OK.
3. Run the ticket's own test file from `database/tests/` if it has one. It proves the DB side before
   you blame the UI.

Another test server on the same database (say, a paused one on :3000) now runs against the new
objects. Say so in the setup report.

### Create the conditions each scenario needs

Find accounts with a query rather than guessing. For example, staff by role and company:

```sql
SELECT u.ID, u.FirstNameEng, u.LastNameEng, ur.UserRoleName, u.SourceId, u.IsActive, u.Email
FROM dbo.Users u JOIN dbo.UserRoles ur ON ur.UserRoleId = u.UserRoleId
WHERE ur.UserRoleName <> N'Customer' AND u.IsActive = 1 ORDER BY ur.UserRoleName, u.ID;
```

- **Scrambled e-mails change behaviour.** Local addresses are rewritten (`user<ID>@example.test`,
  hashes, or `+u<ID>@` aliases, depending on the copy). Any rule that reads the e-mail *domain*
  behaves differently than on STAGE. Re-check what each account resolves to locally.
- **When no account fits, change a local row** (a `SourceId`, a role, a status) rather than giving up
  on the scenario. Back it up first, as below, and list every change in the report.

**Passwords: never type a real one.** `dbo.Users.Password` in a local copy holds the real STAGE or
PROD values. Generate a test password, put it on just the accounts the scenarios use, and keep it
only in the test worktree's gitignored `.env` (as `TEST_SESSION_PASSWORD=`). Don't write it in the
chat.

Back up and change **in one transaction with `XACT_ABORT`**, into a table with plain columns. A
`SELECT ... INTO` copies the `IDENTITY` property, a later `INSERT` into it fails, and without the
transaction the `UPDATE` still runs and the originals are gone. (That happened on MBA-927.)

```sql
SET XACT_ABORT ON; BEGIN TRAN;
IF OBJECT_ID('dbo.zz_TestBackup_<yyyymmdd>_MBA<n>') IS NULL
  CREATE TABLE dbo.zz_TestBackup_<yyyymmdd>_MBA<n> (ID INT PRIMARY KEY, Password NVARCHAR(50));
INSERT dbo.zz_TestBackup_<yyyymmdd>_MBA<n> (ID, Password)
  SELECT ID, Password FROM dbo.Users
  WHERE ID IN (<ids>) AND ID NOT IN (SELECT ID FROM dbo.zz_TestBackup_<yyyymmdd>_MBA<n>);
UPDATE dbo.Users SET Password = N'<generated>' WHERE ID IN (<ids>);
COMMIT;
```

Back up other columns you change the same way, in the same table or one beside it.

## 3. The app at the PR head

Follow **`starting-a-test-environment`** sections 1-2 and 6, with these choices:

- Worktree under `~/dev/worktrees/app-mba<n>-test`, **detached at the PR head**
  (`git worktree add --detach <path> origin/<pr-branch>`). Note whether the branch is behind its
  base, because it goes in the report.
- Copy a `.env` that already points `REMOTE_DATABASE_URL_STAGE` at the local container, or edit the
  copy. Confirm with `git check-ignore -q .env`.
- `pnpm install --frozen-lockfile` (in the background), then
  `NODE_ENV=development pnpm exec next dev -p <port>` in the background. The shared `.env` carries
  `NODE_ENV=production`. Use **3001** when another test server holds 3000.
- The first request compiles for 15-30 s, and the first page shows "Compiling...". Wait for it
  rather than calling it broken.

## 4. The dedicated Chrome tab

Load the Claude in Chrome tools in **one** ToolSearch: `tabs_context_mcp`, `tabs_create_mcp`,
`tabs_close_mcp`, `navigate`, `computer`, `find`, `read_page`, `form_input`, `get_page_text`,
`javascript_tool`, `read_console_messages`, `read_network_requests` (plus `gif_creator` if a
recording is wanted). Then call `tabs_context_mcp` with `createIfEmpty: true` and work only in
that tab.

If the extension is not connected, say so and stop. The user's fix is the **Reconnect extension**
button in the Claude in Chrome panel, or starting their message with `@browser`. Don't retry in a
loop.

**Sign in and out.** Use `find` for the username (`שם משתמש`) and password (`סיסמא`) fields, type
into them, then press Enter. To sign out, open the avatar button in the header and choose `להתנתק`.
Between accounts, sign out through the UI rather than clearing storage, so the session cookie is
really dropped.

**Never click** delete, confirm or anything else that opens a browser `alert`/`confirm`, because it
freezes the extension. If a scenario needs one, ask the user first.

## 5. Every step: UI, console, network, data

Before each step, clear the network and console buffers (`clear: true`). After it:

1. **Screenshot** at `scale: 0.5-0.6`. **Toasts close after a few seconds**, so screenshot 2-3 s after
   the action, or read them from the DOM:
   `[...document.querySelectorAll('li,[role=status],[role=alert]')].map(e=>e.innerText)`.
2. **Network:** `read_network_requests` with `urlPattern: '/api/trpc'`. tRPC batches, so one
   request carries several procedures. `ERR_ABORTED, canceled` on a navigation is the old page's
   requests being dropped, not a failure.
3. **Console:** `read_console_messages` with `onlyErrors: true` and a pattern. In dev, the tRPC
   logger prints every failed query as a console `ERROR` (`<< query #N <proc>`), and Next shows an
   "N Issue" badge for it. On a scenario that is *supposed* to fail, that is the expected signal.
   Count how many times the `>> query #N <proc>` line appears to see retries.
4. **Data, not just pixels.** A page shows one page of rows. To prove "nothing from company X", call
   the same procedure from the page with the session's own cookie and count:

   ```js
   const call = async (proc, json) => {
     const r = await fetch(`/api/trpc/${proc}?batch=1&input=${encodeURIComponent(JSON.stringify({0:{json}}))}`);
     const t = await r.text();
     return { status: r.status, LA: new Set(t.match(/LA\d{8}/g)||[]).size, SO: new Set(t.match(/SO\d{6,}/g)||[]).size,
              err: (t.match(/"message":"([^"]+)"/)||[])[1] };
   };
   await call('orders.getMany', {pageName:'coordinator-orders', page:1, size:2000, filters:{}, globalSearch:''})
   ```

   Read the error payload this way too: `httpStatus`, `code` and `message` show whether the server
   mapped a SQL error (e.g. 51270 → `FORBIDDEN`) or leaked a 500.
5. **An empty screen needs a reason.** Before reporting "no items" as a pass, run the procedure
   directly in the DB with the same arguments and confirm the DB also returns nothing. Procedures
   that `PRINT` their dynamic SQL put the text before the rows, so filter the output to result lines
   (use a separator such as `-s'¦'` and keep lines that contain it).

Review findings that live in the bundle (an import that bloats every page) can be checked from the
page too. Fetch each loaded script from `performance.getEntriesByType('resource')` and search it.
Confirm against the source with `git diff <base>...HEAD`.

## 6. Report

Start with a setup line: database (name, host), the PR head commit and whether it is behind its
base, which DB objects were applied, and which rows were changed.

Then one row per scenario: account, screen, expected, observed (counts, status codes, the toast text),
**pass/fail**. Then the review findings, each one fixed, not fixed or not checkable here. Then console
and network in two lines. Then anything seen along the way that is outside the ticket, labelled as
such, and **unverified** where it is. End with what was changed locally and is still in place.

Report failures with the evidence: the request, its status and payload, and the console line. A
scenario that could not run is "not run" with the reason, never a pass.

## 6b. Record what this run learned

Before the report goes out, add to `learnings.local.md` everything the next run would otherwise
have to discover again. That covers anything that cost a detour, a wrong turn or a second attempt:

- a role, account or row that does or does not reach a screen, and why;
- data the local copy lacks or holds in an unexpected shape (scrambled e-mails, missing objects,
  ids that differ from STAGE);
- a UI behaviour that misleads a check (a toast that closes, a filter that persists between users,
  a page that redirects);
- a tool or command trap (an extension quirk, a script default, a path rewrite);
- a mistake made in this run and what prevents it.

One entry per lesson, at the top of its section. Use this format:

```
- 2026-12-17 MBA-927 [verified] CustomerSupport only has the dashboard, which never calls
  GetWorkPlanData: use a TeamLeader or Coordinator for coordinator-orders scenarios.
```

Mark an entry `[verified]` only when this run proved it, otherwise `[unverified]`. When an
existing entry turned out wrong, correct it in place and add the date, rather than adding a second
entry that contradicts it. Never write a secret: no passwords, keys or tokens, only where they
are kept.

Say in the report which entries were added or corrected. **Promote** an entry when it has held in
two runs, or clearly applies to every ticket: suggest moving it into this `SKILL.md`. That change
goes through a ticket and a PR like any other, and it is how the lesson reaches other developers.
Then delete it from the local file.

## 7. Tear down, when asked

Offer it when the testing is over, and do it in this order:

1. **Stop the dev server.** Find the PID listening on the port and check its command line contains
   the test worktree's path before killing it. The background task then reports exit code 127,
   which is expected.
2. **Restore the DB objects** from the saved definitions: change the leading `CREATE` to
   `CREATE OR ALTER` and apply them. Verify the thing you tested for in 2 is gone again.
3. **Restore the rows** from the backup table in one transaction, then `DROP` the backup table. It
   holds copies of real passwords. Report anything that could not be restored.

   Instead of steps 2 and 3, the whole test copy can be reset from the baseline
   (`Reset-CalibratorStageTest.ps1`). That drops every other session's changes too, so do it only
   when the user agrees that nobody else is testing in `CalibratorStageTest`.
4. **Remove the worktree:** `git worktree remove`, then `git worktree prune`. A `.next` folder can
   survive the removal, so delete the leftover folder too. Its `.env`, with the test password, goes
   with it.
5. **Close the tab** (`tabs_close_mcp`).
6. Stop the container or Docker Desktop **only if this session started them**.

Finish with what was restored, what was removed, and anything left behind.
