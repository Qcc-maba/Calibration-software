# Installer — the calibration station installer

Claude Code loads this file when working under `Installer/`. The build itself is driven by
`scripts/Build-Station-Installer.ps1`, outside this directory. Skills: **`shipping-a-station-installer`**
to build and hand over a version; **`diagnosing-a-station`** when a station is reported broken —
including why "the station does not work" usually means "not yet", and how to verify a station
honestly.

## The calibration station installer

`Installer/setup.iss` (Inno Setup 6) packages the ComServer, the built web app and the launcher
scripts into one `CalibrationSoftware-Setup-vX.Y.Z.exe`. Build it with
`scripts/Build-Station-Installer.ps1 -DbPassword <pw>`, which does config → MSBuild → ISCC →
payload check in one pass and restores `App.config` to its committed default afterwards.

**Where the data comes from.** The topology is
`Priority → on-prem (priority_kyul / kyulan on the PRI instance, via SQL Agent jobs) → AWS (which
*pulls* over a linked server) → calibration station`. **The station reads from AWS.** Do not point
it at the on-prem `Calibrator` database: that is a frozen legacy carcass with none of the app's
tables. See `docs/session1-decisions.md`.

**`App.config` in the repo points at STAGE on purpose.** The build script rewrites it to PROD for
the duration of the compile and puts STAGE back. Never commit it pointing at PROD.

**STAGE/PROD on a station (MBA-1012 6c-2, Jira 38973).**
- **Production builds carry only PROD.** The `.exe.config` has `REMOTE_DATABASE_URL`, and the `.env` has
  `REMOTE_DATABASE_URL_PROD`. The build fails if a STAGE entry slips in.
- **A test build** (`Build-Station-Installer.ps1 -IncludeStage`) also ships:
  - `REMOTE_DATABASE_URL_STAGE` in the `.exe.config` (the committed `App.config`'s STAGE string);
  - `REMOTE_DATABASE_URL_STAGE` in the `.env` (from `app\.env`).
- **A test build is named `CalibrationSoftware-Setup-v<version>-TEST.exe`,** records `includeStage: true` in its
  build-info, and `Tag-StationRelease.ps1` refuses it. It never overwrites the production installer of its version.
- **Switching a test bench:** `setx /M MABA_DB_TARGET STAGE` (or `PROD`, or delete it), then restart the station
  software. The ComServer runs as a service, so it reads the **machine** value (the registry, current), not the
  environment the service inherited at boot: no Windows reboot needed.
  - The ComServer re-points `REMOTE_DATABASE_URL` at startup (`StationDatabase.Apply`, logged as
    `[STARTUP] Database: ...`).
  - `start-webapp.ps1` picks `_STAGE` and exports `MABA_DB_TARGET`, which `env.js` follows.
- **On a production build,** `MABA_DB_TARGET=STAGE` makes the web app refuse to start ("not found in
  .env"), and the ComServer logs an ERROR and stays on PROD.
- **Each journal session records the database it began on** (`SessionStarted.db`) and is copied only to
  that one. A session resumed after a switch is closed ("database changed to ..."), and so is one begun before
  6c-2, which records none.

**Relay builds (MBA-1079).** The database accepts whitelisted addresses only, so a station at a customer cannot
reach it. `Build-Station-Installer.ps1 -Relay` (no `-DbPassword`) builds `CalibrationSoftware-Setup-v<version>-RELAY.exe`:
- **No login on the station.** The `.exe.config` has no connection string (the build fails if one is left), and the
  `.env` has `MABA_RELAY_URL_PROD=https://cal.qcc.co.il` instead of `REMOTE_DATABASE_URL_PROD`, and no AWS keys.
- **The web app passes every call on to Vercel** with the signed-in calibrator's session; VCT, having no connection
  string, reads certificates and loggers through the web app (`/api/station/read`, `StationAppReader`).
- `-Relay -IncludeStage` also ships `MABA_RELAY_URL_STAGE`; `MABA_DB_TARGET=STAGE` switches a bench, as above.
- `start-webapp.ps1` starts relay mode when the `.env` names a relay, and refuses to start when the target's line
  is missing.
- **The flag is temporary, by decision (2026-12-30):** the plain build stays as it is until a relay build has
  passed on a bench; relay is then meant to become the only build.

Things that cost a day each and will not be obvious:

- **The web app cannot be built inside OneDrive.** Build it in a plain local folder with a hoisted
  `node_modules`, then pass the paths to ISCC as `/DWebAppStandalone=`, `/DWebAppStatic=`,
  `/DWebAppPublic=`. A good payload is **~2,600 files**; ~18 means the web app silently did not
  make it in, which is why the build script fails below 2,000.
- **There is one AppId and one service name for every version.** Installing to a different folder
  therefore does not give you two working stations — it gives you one station and one orphan whose
  ComServer can still wake up and take a COM port or port 3000 from the real one. Seven of those
  accumulated on the bench in a single day. Setup now detects and removes a previous install found
  in another folder; do not defeat that.
- **The station `.env` is generated, not copied.** `scripts/New-StationEnv.ps1` keeps a whitelist of
  the settings a station actually reads, because shipping `app\.env` verbatim put staging DB
  passwords, SMTP credentials and test accounts on every customer machine. **Adding a required env
  var to the app means adding it to that whitelist**, or the station starts and fails every request.
  The one exception is a secret that must differ per station: `STAFF_SESSION_SECRET` (MBA-1080) is
  made on first launch by `assets\start-webapp.ps1` and kept in `%LOCALAPPDATA%\MabaCalibration\`,
  never shipped. Without it no one can sign in to the station's web app.
- **`start-all.bat` must launch the web app through `assets\start-webapp.ps1`, never `node
  server.js` directly.** The shipped `.env` carries only `REMOTE_DATABASE_URL_PROD` (and `_STAGE` in a test build), and
  that script is what derives the plain `REMOTE_DATABASE_URL` the app requires. Bypassing it gives a
  node process that starts cleanly and then answers **every** request with "Invalid environment
  variables" — the service and the WebSocket look perfectly healthy while the site is dead.
- **A silent install does not start the web app.** The `[Run]` entry is `postinstall skipifsilent`,
  so `/VERYSILENT` leaves only the Windows service running. Interactive installs offer a "Launch
  now" checkbox; from v1.6.7 a Startup shortcut also brings the station up after a reboot.
- **NI-488.2 and NI-VISA are installed only when missing and needed** (MBA-1131; MBA-1058 before
  it). Never run NI's installers on every station: that is what made 1.6.3–1.6.6 take 15 minutes
  instead of 3.
  - **When.** STEP 9 runs one only when its 32-bit driver is missing **and** either its hardware is
    connected (`assets\Find-DriverHardware.ps1`) or the operator ticked the unticked `[Tasks]` option.
  - **Failure.** A failure is a `[DRIVERS]` line in `install.log`, never a failed install.
  - **The files.** NI's online installers come from the gitignored `Installer\drivers\`, so a build
    may carry neither. The build script warns, and `.build-info.json` records `niVisaInstaller` /
    `niGpibInstaller`. Two versions of one there fail the build; `[InstallDelete]` removes the
    previous version's.
  - **GPIB binding.** NI-488.2 installed with the adapter plugged in often never binds to it, so
    STEP 9 checks the adapter and re-binds it from NI's staged `ni488.inf` (`-RepairGpib`).
  - **Licence.** `--accept-eulas` is fine as decided 2026-12-27: the installer is internal (MABA
    installs every station itself), not distributed. Details: `Installer/DRIVERS.md`.
- **A new BL core never reaches an upgraded station through `assets\Settings\ComServerSettings.json`**
  — Setup copies it `onlyifdoesntexist`. Also add the module to
  `ComServerSettings.ModulesAddedOnUpgrade`, which adds it to a station's file on load (and saves it,
  since `Read()` always saves). `Daq9600BLCore` is the first; the cores added before it (5322A, M-142,
  ...) are still only in fresh installs.
- **`{app}` cannot be expanded in `InitializeSetup`** — the install folder is not known yet, and
  Setup aborts. Code that both the prerequisite check and the post-install step use takes the path
  as a parameter (see `VisaStatusLine`).
- **Setup keeps the logger's USB-serial adapter powered** (STEP 8, `assets\Set-StationUsbPower.ps1`,
  MBA-987). It turns off USB selective suspend and per-device power-down, enlarges the Kernel-PnP
  log, and registers the SYSTEM task `MabaCalibration-UsbPower`, which covers adapters plugged in
  later. It runs on every install, upgrades included, and it is best effort: the script always exits
  0. Mechanism, limits and how to check it: `Installer/DRIVERS.md`, "USB-serial adapters: power
  saving".

## Inno Setup gotchas (`Installer/setup.iss`)

The Pascal Script dialect is small and its failures are compile-time but cryptic. All three of
these were hit in one session:

- **A brace-delimited constant inside a `{ ... }` comment ends the comment.** Writing `{sys}` in a
  Pascal comment closes it at that point and the rest becomes code. Spell the constant out in words.
- **`AppProcessMessages` does not exist**, and neither does `WizardForm.Refresh`. You do not need
  them: `Exec` runs its own message loop, so a `WizardForm.StatusLabel.Caption` set just before a
  step is painted when that step starts.
- **`SetupSetting("AppId")` returns the brace-escaped `[Setup]` value** (`{{8F3A…`). Emitting it
  into a Pascal string literal produces a registry path with a doubled brace that matches nothing
  and fails silently. Write the GUID out.

`ISCC` error text is truncated when it comes back through PowerShell's `NativeCommandError`. Run
`ISCC.exe` directly and read its stderr when a compile fails; the real message is one line and
usually names the exact identifier.

