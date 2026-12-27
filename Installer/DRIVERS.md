# Drivers bundled by the installer

The installer must set up not only the application but also the **hardware drivers** the calibration
system needs on the target machine.

## Required

| Driver | For | Why | Status |
|--------|-----|-----|--------|
| **NI-488.2** (National Instruments GPIB) | GPIB-USB-HS+ adapter → **Datron 9100** master | Without it the adapter is dead (Device-Manager **Code 28**); no GPIB device works | 🔀 **installed only when needed** (MBA-1131) — when the build carries NI's installer |
| **NI-VISA, 32-bit** (USBTMC) | USB instruments: **Keysight EDU-X 1002A**, **Siglent SDG6052X**, **GW Instek DAQ-9600** | Without it the instrument sits at Device-Manager **Code 28** and the ComServer never finds it — no error, an empty graph | 🔀 **installed only when needed** (MBA-1131); shipped in `{app}\drivers` since MBA-1058 |

"Only when needed" is explained in [Installing NI drivers only when needed](#installing-ni-drivers-only-when-needed-mba-1131).
Setup accepts NI's licence silently (`--accept-eulas`); why that was judged fine is under **Licence** in that section.

Serial instruments (e.g. Agilent 34401A) use the in-box Windows serial stack and need no extra driver
(a USB-serial adapter brings its own driver, e.g. Prolific).

## USB-serial adapters: power saving (MBA-987)

The loggers hang off a USB-serial adapter (Prolific PL2303 `VID_067B`, FTDI `VID_0403`, CH340
`VID_1A86`, CP210x `VID_10C4`).
- **What happened on station NOFAR (1.6.15).** That adapter dropped off the bus twice mid-run (MBA-967,
  7 and 8 Oct 2026):
  - USB selective suspend was enabled on AC and DC;
  - the station is a laptop that goes on battery;
  - the event that proves a drop (Kernel-PnP/Device Management **1010**, "surprise removed") had
    already been overwritten. A monitor that is "surprise removed" every ~9 s filled the default
    5 MB log within a day.
- **What Setup does now.** STEP 8 of `setup.iss` runs `assets\Set-StationUsbPower.ps1` as
  administrator on every install, upgrades included.

| Setting | Mechanism | Limits |
|---|---|---|
| USB selective suspend off, AC and DC | `powercfg /setacvalueindex` and `/setdcvalueindex` for subgroup `2a737441-…` setting `48e6b7a6-…` = 0, in **every** scheme; then `powercfg /setactive` on the active scheme | A Group Policy under `HKLM\SOFTWARE\Policies\Microsoft\Power\PowerSettings\48e6b7a6-…` overrides the plan. The script logs it but does not touch it |
| "Allow the computer to turn off this device to save power" off: adapters, USB hubs, root hubs and xHCI host controllers | Present devices: WMI `root\wmi` `MSPower_DeviceEnable.Enable = false`, which is what the Device Manager checkbox does. KMDF drivers (Prolific `ser2pl`, `USBHUB3`, `USBXHCI`), present or not: `Enum\<instance>\Device Parameters\WDF\IdleInWorkingState = 0`, where the framework stores that checkbox and reads it whenever the device starts | WDM drivers (FTDI `FTDIBUS`/`FTSER2K`, CH340) have no stored value, so an unplugged one is covered only once it is plugged in and the task runs. Per device instance: a new port or a new adapter is a new instance |
| Kernel-PnP/Device Management and System logs at least 50 MB, enabled | `EventLogConfiguration` (`Get-WinEvent -ListLog`), never shrunk | An estimate: ten times the one day the 5 MB default held on NOFAR, not yet measured |
| Adapters plugged in later | Scheduled task `MabaCalibration-UsbPower`, run as SYSTEM. Triggers: startup (+1 min), any logon (+30 s), and Kernel-PnP/Configuration event **400** "device configured" (+20 s), which Windows writes when it sets up a device instance it has not seen before. It re-runs the script into `logs\usb-power.log` | An adapter Windows already knows, plugged back into the same port, raises no 400 event. A KMDF adapter is covered by the stored value anyway; a WDM one waits for the next logon or startup |

**Why a task, not the launcher.** `start-all.bat` and `start-webapp.ps1` run as the operator,
without elevation, and none of these settings can be written without it. Event 400 was chosen over
410 ("started") and over the Device Management log, because both of those fire on every re-plug
and every flap of the monitor. The Configuration log held 356 events in six months on a dev laptop.

**Best effort.** Each setting is logged before and after in `install.log`, as lines tagged
`[USB-POWER]`, and ends with `done (apply): N change(s), M warning(s)`. The script never throws and
always exits 0, so a refusal from Windows cannot stop a station from installing.

**Uninstall** removes the scheduled task and leaves the power and event-log settings in place:
- they are harmless on any machine;
- the previous values exist only in `install.log`;
- putting USB power saving back on a machine with a logger still attached would bring back the drops.

**How to check it on a station.** Run `Collect-UsbEvents.ps1` (local-scripts; copy in
`F:\Eliran\Nofar`) as Administrator:
- "Power plan … every scheme" shows `AC=0x00000000 DC=0x00000000` for each scheme;
- "Per-device power saving" shows the adapter with `turn-off-to-save-power=False`;
- "Stored power choice" shows `IdleInWorkingState=0` for a KMDF adapter;
- the "Installer USB power task" section shows the task and its last result.

Without elevation, `Set-StationUsbPower.ps1 -ReportOnly -LogPath <file>` prints the same values and
changes nothing.

## Installing NI drivers only when needed (MBA-1131)

**History.**
- NI-488.2 was installed on every station in v1.6.3–v1.6.6 and taken out in **v1.6.7**. NI ships a
  ~9 MB *online* installer that downloads several hundred MB while it runs. On every machine, for
  hardware most stations do not have, it turned a **3-minute** installation into **15 minutes**.
- NI-VISA was then shipped but never run (MBA-1058). On the first laptop (2026-11-26) it took 30+
  minutes and installed 274 NI packages, two LabVIEW runtimes among them.

Since MBA-1131, Setup runs NI's installer only for a driver that is missing **and** needed.

| Driver state | Matching hardware connected | Operator ticked the option | Setup |
|---|---|---|---|
| present (32-bit) | – | – | nothing; not even the hardware check runs when both drivers are present, so a reinstall stays fast |
| missing | yes | – | installs it, without asking |
| missing | no | yes | installs it |
| missing | no | no (default) | nothing; `install.log` says how to install it by hand |

**What counts as present.** The checks the ComServer depends on, because it is x86:
- **NI-488.2:** `GpibDriverInstalled`, which looks for `gpib-32.dll` in **SysWOW64**. `{sys}` is
  System32 on x64 and does not hold it. NI's registry keys do not count, because an uninstall can
  leave them behind; the log only mentions them (`GpibRegistryLeftover`).
- **NI-VISA:** `VisaRuntime32Installed`, which looks for `SysWOW64\visa32.dll`. A 64-bit-only VISA
  counts as missing.

**What counts as the hardware.** `assets\Find-DriverHardware.ps1`, run in STEP 9:
- **USBTMC:** any present USB device whose compatible IDs carry class `FE` subclass `03`. That covers
  the EDU-X, the SDG6052X, the DAQ-9600, and any USBTMC instrument added later, with or without a
  driver.
- **NI GPIB adapter:** USB `VID_3923` with a known GPIB product ID (`702A` GPIB-USB-B, `702B`
  GPIB-USB-B before its firmware loads, `709B` GPIB-USB-HS, `7618` GPIB-USB-HS+), or an NI USB
  device whose name says GPIB. NI's vendor ID alone is not enough: it also covers NI's DAQ hardware.
  PCI GPIB cards are not detected: without a driver Windows gives them a generic name, and no
  station has one. Tick the option for one.
- **Bound or not.** Each line also carries the device's driver service; empty means no driver is
  bound. A USBTMC instrument with no driver also shows code 28. An NI GPIB adapter can show code 0
  with no driver bound (below).
- **Speed.** The script asks WMI for three columns and reads the IDs from the registry. Asking WMI
  for `CompatibleID` took 13–15 s on a dev laptop; this way it takes about 7 s. That is why the
  check runs in STEP 9, under its own status line, and not before the wizard opens.
- **Failure.** If the script fails, its `ERROR|` line goes into the log and nothing counts as
  connected.

**The option.** Two `[Tasks]` entries, both **unticked**:
- "Install NI-VISA for USB instruments - 30+ minutes, needs internet";
- "Install NI-488.2 for a GPIB adapter - 15+ minutes, needs internet".

Each is shown only when its driver is missing and the build carries its installer. ISPP looks for
the file in `Installer\drivers\` at compile time. Inno remembers a ticked task for the next install
on that machine, which matters only if the driver is still missing then. A silent install can
choose them with `/MERGETASKS="installvisa"`. Not `/TASKS`: that replaces the whole selection and
would also turn off the desktop icon and the autostart.

**How STEP 9 runs.** It is the last post-install step. By then the station itself is complete, and
nothing in this step can fail the install.
1. If both drivers are present, it logs that and stops.
2. Otherwise it runs the hardware check, and each device found becomes a `[DRIVERS]` line.
3. NI-488.2 goes first: it brings the 32-bit VISA with it, so NI-VISA is checked again afterwards
   and often has nothing left to do.
   - **The GPIB adapter's binding.** NI-488.2 installed while the adapter is plugged in often never
     binds to it. Device Manager shows it healthy (code 0), but it has no service, `ni488k` stays
     stopped and GPIB is dead (`transport-faults.md` in the `bringing-up-an-instrument` skill).
     So whenever an adapter is connected and NI-488.2 is present, STEP 9 runs the script again with
     `-RepairGpib`. That covers NI-488.2 installed in this run. An adapter left unbound by an earlier
     install is covered only while the 32-bit VISA is still missing: NI-488.2 brings `visa32.dll`,
     so on a later Setup run both DLLs are usually present and STEP 9 stops at step 1, before the
     repair. Then run it by hand, from an elevated prompt:
     `{app}\assets\Find-DriverHardware.ps1 -RepairGpib -OutFile <file>`, and read `<file>`. For an adapter with no service, it finds NI's staged
     `ni488.inf` in the driver store (the `oemNN.inf` under
     `HKLM\SYSTEM\DriverDatabase\DriverInfFiles`), runs `pnputil /add-driver <it> /install` and
     `pnputil /scan-devices`, then lists the devices again. `NI-488.2: OK` is logged only when the
     adapter has a service; otherwise `NOT WORKING` with the manual commands.
   - The same second run lists the USBTMC devices again, in case NI-488.2 just bound them.
   - **A USBTMC instrument with no driver, while `visa32.dll` is present** (it can come from
     NI-488.2 or Keysight IO Libraries without the USBTMC kernel driver): NI-VISA is installed
     anyway. The DLL proves nothing here, because it was there before, so the instrument is listed
     again afterwards: `NI-VISA: OK` only when it now has a driver, otherwise `NOT CONFIRMED` with
     the reboot check and the manual steps. When both DLLs are present at the start, the hardware
     check does not run, so this case is not seen then.
4. The installer runs from `{app}\drivers` with `--quiet --accept-eulas --prevent-reboot`
   (`NiInstallerArgs` at the top of `setup.iss`).
   - The window is shown, not hidden. With `--quiet`, NI shows nothing anyway. If a switch ever
     stops working, a hidden window waiting for a click would hang Setup where nobody can see it.
   - The progress bar turns to marquee, and the status line says how long it can take.
5. **The outcome is decided by checking the driver again, not by NI's exit code,** whose meanings
   are not documented here. The exit code is logged either way. An installer that did not start
   is always reported as `NOT INSTALLED`, with the file to run by hand.
   - If the driver is now present, an interactive Setup shows a message: restart Windows before the
     first measurement. It does not offer the reboot itself: Inno asks `NeedRestart` before the
     post-install steps, so STEP 9 always comes too late for it. A silent install shows nothing; the
     log says to reboot before the first measurement.
   - If it is still missing, the log names the file to run by hand. The station is installed
     regardless.
6. After an NI-VISA run for a connected instrument, it lists the hardware again, so the last lines
   describe the instrument as it is now.
7. It repeats the `GPIB:` and `USBTMC:` lines with the final state. If a USB instrument still has no
   driver, one more line follows, tagged `[DRIVERS]` so that the last `USBTMC:` line stays one that
   `README-NI-VISA.txt` explains: "no driver yet - reboot, then check Device Manager" after a run,
   otherwise "still has no driver".

What `install.log` shows:

```
GPIB: NI-488.2 absent - serial instruments work, GPIB masters will not until it is installed. Run C:\...\drivers\ni-488.2_26.5_online.exe as administrator (needs internet)
USBTMC: VISA absent - serial instruments work, USB instruments (EDU-X, SDG6052X, DAQ-9600) will not. ...
...
======== STEP 9 - Instrument drivers (NI-488.2, NI-VISA) ========
[DRIVERS] USBTMC|USB Test and Measurement Device|USB\VID_2184&PID_007F\...|28|
[DRIVERS] NI-488.2: missing, not installed - no NI GPIB adapter connected and the option was not chosen
[DRIVERS] NI-VISA: installing (a USBTMC instrument is connected). Downloads from NI while it runs.
[DRIVERS] NI-VISA - installer finished, exit code 0
[DRIVERS] NI-VISA - installed: driver files now present. NI asks for a reboot; reboot before the first measurement.
[DRIVERS] USBTMC|USB Test and Measurement Device (IVI)|USB\VID_2184&PID_007F\...|0|<service>
USBTMC: 32-bit VISA present - USB instruments (EDU-X, SDG6052X, DAQ-9600) can be used
```

If the instrument only gets its driver at the reboot, its second line still ends `|28|`, and the log
ends with `[DRIVERS] A USB instrument has no driver yet - reboot, then check Device Manager ...`.
Which service NI-VISA binds is not recorded yet; note it here after the first real run.

A hardware line ends with the Device Manager error code (**28** means no driver) and the bound
driver service (empty means none).

**The files.** NI's online installers go in `Installer\drivers\`, which is gitignored:
`ni-visa_<ver>_online.exe` (26.8 is ~9 MB, signed by National Instruments) and
`ni-488.2_<ver>_online.exe` (26.5 was used in 1.6.3–1.6.6).
- `[Files]` copies both to `{app}\drivers` with `skipifsourcedoesntexist`, so a fresh clone still
  builds. A build without a file cannot install that driver: the option is not offered, and the log
  sends whoever needs it to ni.com.
- `Build-Station-Installer.ps1` fails when either pattern matches two files. It warns when one is
  not bundled, and it records `installer.niVisaInstaller` and `installer.niGpibInstaller` (file name
  or `null`) in `.build-info.json`.
- `[InstallDelete]` removes the previous version's files on upgrade.

**Installing by hand** (an instrument added after the install, or a run that failed): run the file
in `{app}\drivers` as administrator, with internet. For NI-VISA, keep 32-bit (x86) support selected.
Steps: `{app}\drivers\README-NI-VISA.txt` (source: `Installer\assets\README-NI-VISA.txt`). Afterwards,
Device Manager should list a USBTMC instrument under *USB Test and Measurement Devices (IVI)*, and
the GPIB adapter as `NI GPIB-USB-HS+`, without code 28. If the adapter is still listed as plain
`GPIB-USB-HS+` after NI-488.2 was installed with it plugged in, see the `bringing-up-an-instrument`
skill (`transport-faults.md`); STEP 9's log says whether its automatic repair ran.

**Licence.** `--accept-eulas` accepts NI's licence on MABA's behalf, without anyone reading it on the
station. **Decided 2026-12-27: that is fine, no further follow-up with NI.** The station installer is
internal: MABA installs every station itself, on its own machines, and does not distribute it. NI's
terms on passing software on to third parties therefore do not apply. One clause may still apply:
NI's licence says copies of NI-VISA / NI-488.2 beyond backup need NI's written OK, and installing them
on several stations could count as copies. That was weighed on 2026-12-27 and **accepted as a known
risk, without asking NI**. If the installer is ever given to anyone outside MABA, or NI raises it,
look at this again.

### Still open

- **Switches not tried on the online installers.** `--quiet --accept-eulas --prevent-reboot` is
  what 1.6.3–1.6.6 used for NI-488.2. Whether the NI-VISA 26.8 online installer accepts the same
  switches, and whether its silent default includes the 32-bit runtime, has not been tried. The
  re-check after the run catches a missing `visa32.dll` either way.
- **Exit codes.** NI's codes for "done, reboot needed" are not recorded here. Setup does not depend
  on them, but note them in this file after the first real run.

## Alternative: bundle the offline package

The online installers need internet while they run. For a station without it, NI's full offline
packages would do, but they are ~GB each, so **do not commit them** either, and they would make
every installer that large. Not done. If it is ever needed:
- the offline file would replace the online one in `Installer\drivers\`;
- the `[Files]` patterns, the `Bundled*Installer` lookups and the ISPP `FindFirst` in `setup.iss`
  would need its name;
- STEP 9 would stay as it is.

Check NI's silent-install switches for the offline package before relying on them.

> Tracked as a requirement in the Datron 9100 work — see `docs/devices/electronics/Datron-9100/README.md`.
