---
name: bringing-up-an-instrument
description: Add a measurement instrument or logger to the VCT server and prove it works against real hardware - the full touch-list in order (identification, settings family, BL core and BL, installer, transport including network instruments, logger channels, tests, protocol.md, the MBA-1071 device checklist) with the trap each file hides, the safety rule every signal source obeys, and how to tell an instrument fault from a transport fault. Use when adding or verifying an instrument, a logger or another unit of a known model, or when a connected instrument is not identified, returns corrupted replies, or measures nothing.
---

# Bringing up an instrument

Nine electronics instruments and the GW Instek DAQ-9600 logger have gone through this. The pattern is
stable; the failures are not in the code, they are in the transport, in the station's kept settings
files, and in what the manual does not say.

**Another unit of a model the VCT already supports needs no code** - only step 6 (its transport) and
step 9 (its records). Steps 1-8 are for a new family.

## The touch-list, in order

The worked example is the DAQ-9600: PR #76 (identification, BL, settings, installer, USB) and PR #87
(the network transport). Read their diffs beside this list - they are the real thing.
`docs/architecture.md` §4 is the short Hebrew form of the same list.

### 1. Identification - `Systems/VCT/VCT/VCT.Core/Device/HardwareDeviceHost.cs`

- **An `internal static bool IsXxx(string reply)` helper** that requires the vendor **and** the model,
  case-insensitive, with spaces, hyphens and underscores stripped: `IsGwInstekDaq9600`,
  `IsMeatestM142`, `IsKeysight1000XSeries`. `InternalsVisibleTo` lets the tests call it.
- **Its branch in `handlePacket` goes above every vendor-wide branch.** `res.Contains("FLUKE")`,
  `"HEWLETT"`, `"TAU"`, `"TTI"` and `"Instek"` are case-sensitive, greedy, and cut the SN with a fixed
  `Substring` (11 characters for `FLUKE`, 15 for `HEWLETT`), so every HP instrument below them gets the
  same SN `HEWLETT-PACKARD`. That is why the 53181A (`53181A`) and the 34401A (`IsHp34401a`, `34401A`)
  have their own branches above it, and why no BL core may claim a vendor-wide token: until MBA-1127
  the 34401A's core claimed `HEWLETT` and so took every other HP instrument. The generic `"Instek"`
  branch hands the instrument to `InstekBLCore`, a BL that was never
  finished and whose `READ?` never returns. The **last** branch is the Datron 9100, and it claims any
  reply that merely contains `9100` - a serial or firmware number will do. Never add a branch after it.
- **Put the serial in the SN when the lab has more than one unit** (`Daq9600Sn`:
  `DAQ-9600_GEY150853`). `BaseBLCore` keeps one BL per SN, so with one SN for all, two units on a
  station share one BL, one scan and one polling loop. Keep only letters and digits of the serial: the
  SN travels inside the `E,SN,...` packet and the WebSocket line, where a comma breaks both.
- **The SN must contain the family token** of step 4, and no other family's token. A BL core claims a
  device with `SN.Contains(DeviceIdToken)` - ordinal, case-sensitive - and the first core in
  `ComServerSettings.Modules` order that matches wins.

### 2. Packets - `Systems/VCT/VCT/VCT.Common/Protocol Parser/HydraProtocolHelper.cs`, only if needed

`HydraProtocolHelper`'s `Build_*` methods build the Hydra-shaped packets. A SCPI family usually needs
none: the DAQ-9600 builds its commands in `Daq9600Readings` and sends `new HardwarePacket(cmd, true)`.

**The trap is on the reply side.** `LogsResponse`
(`VCT.Common/API/RemoteProtocolService/LogsResponse.cs`) picks the parser by the first substring the
**command** contains - `SCAN:DATA:Last?`, `MEAS`, `GET DATA`, `DATA`, `READ`, `SOUR:` - in that order.
A command spelled with `MEAS` in it is parsed as a `MEAS` reply. `READ` takes comma-separated numbers,
all-or-nothing and culture-invariant (#76: a single mangled digit used to throw inside the session and
reach the BL as a timeout). Choose command spellings against that chain, or parse `RawText` yourself.

### 3. Settings family - `Systems/VCT/VCT/VCT.Common/Settings/HardwareBL_Settings.cs`

Five places, all in this file:

1. the property (`public HardwareBL_DeviceType Daq9600 { get; private set; }`);
2. the constructor (`Daq9600 = new HardwareBL_DeviceType();`);
3. `CreateDefaultSettings()` - the real defaults: channels, interval, rate, sensor, `MaxNumOfChannels`,
   `Masters`;
4. `ResolveFamilyBySN` - the token, **above** any broader token that would also match (the DAQ-9600
   line sits above `HEWLETT`, `TAU` and the rest). It also decides the units broadcast when the app has
   sent no sensor (`DefaultUnitsForDeviceSN`): a family missing here is reported in Celsius;
5. `Families()` - the name the WebSocket configuration is routed by. It must equal the BL's
   `SettingsFamily`.

A logger whose channels are each compensated with their own sensor also goes into
`ChannelMasterFamilies` (step 7).

**An upgraded station gets an empty bucket for a new family.** `HydraBL_Settings.json` is copied by
Setup `onlyifdoesntexist`, and `Read()` deserialises the station's own file, so a family that file
predates is the constructor's empty object: no channels, no sensor, interval 0, and `MeasurementRate`
0 - which is `SLOW`, a value that cannot be told from "missing". The BL must fill the gaps from
`CreateDefaultSettings()` before it uses the family: `Daq9600BL.FillMissingFromDefaults`, which takes
the rate from the defaults only when the whole bucket is empty. Test it (`Daq9600ReviewFixesTests`).

### 4. BL core and BL - `Systems/Hydra-Group/ComServer/ComServerBL/`

- `BLCore/<Electronics|Temperature>/XxxBLCore.cs`: derives `BaseBLCore`; `DeviceIdToken` (the token
  of steps 1 and 3); `CreateDeviceBL()`; and `CreateDeviceBL(string sn)` when the BL should name its
  log lines after the unit (`Daq9600BLCore` passes the SN, so two units' lines can be told apart).
- `Device/<Electronics|Temperature>/XxxBL.cs`: derives `BaseBLDevice`; `SettingsFamily` = the
  `Families()` name; `OnCreateStates()` calls `HardwareBL_Settings.RegisterActiveFamily`, which is how
  the server learns which family is plugged in today. A logger also overrides `CanStopScanning` /
  `StopScanning` (the app's Stop Scan, `Systems/VCT/CLAUDE.md`), and keeps its poll period **below
  60 s**: the data watchdog declares a device silent for 60 s dead and power-cycles it
  (`Daq9600BL.MaximumInterval` = 50 s).
- `Device/<...>/XxxReadings.cs`: pure command building and reply parsing. It is the only part
  testable without hardware, and it is where the value of the tests is.
- **`ComServer.BL.csproj` lists every file explicitly.** Add all three `<Compile Include>` lines. A file
  missing there compiles nowhere and the instrument is identified and then claimed by nothing, with no
  error.

The folders are organisational only: namespaces stay `...HydraDevices.BLCore` /
`...HydraDevices.Device`, so the `TypeName` of step 5 does not change when a file moves.

### 5. Installer - `Installer/`

- `assets/Settings/ComServerSettings.json`: the module, `AssemblyName`
  `Maba.VCT.CommServer.BL.HydraDevices`, `TypeName` `Maba.VCT.CommServer.BL.HydraDevices.BLCore.XxxBLCore`.
- **and** `ComServerSettings.ModulesAddedOnUpgrade`
  (`Systems/VCT/ComServer/ComServer.Core/Settings/ComServerSettings.cs`). Setup copies the asset
  `onlyifdoesntexist`, so an upgraded station never sees the new module and its instrument is claimed by
  nothing. That list adds a missing module on load and saves the file back. `Daq9600BLCore` was the
  first; the cores before it (5322A, M-142, ...) still reach fresh installs only.
- `assets/Settings/HydraBL_Settings.json`: the family, for fresh installs. Upgraded stations rely on
  step 3's fill-from-defaults.
- A USB (USBTMC) instrument needs the 32-bit VISA runtime, which Setup ships but never runs - see
  `Installer/DRIVERS.md` and `Installer/CLAUDE.md`.

### 6. Transport - which one, and what each needs

| Transport | Found how | What to do |
|---|---|---|
| Serial | discovered: each port probed with `*IDN?` across `SerialBaudCandidates` | nothing; Bluetooth ports are never probed |
| GPIB, USB (VISA) | discovered: `viFindRsrc` | the driver (NI-488.2 / 32-bit VISA) on the station |
| Network | **never discovered** | its `IP:port` in `MeasurementDevices.IP` with `Connection` `IP` (step 9); the station its setup was last saved on in the app dials it |

Discovery is described under "VCT runtime" in `Systems/VCT/CLAUDE.md`. For a network instrument:

- **The station dials the address from the database** (MBA-1071): every network logger whose setup was
  last saved on this station (`dbo.LoggerLastStation`, by computer name) becomes an in-memory tunnel with
  `TcpClientAddress` and `TcpClientPort`, dialled through `TcpInstrumentCom` (#87). Why by station and
  not by calibrator, and how a logger moves: "Network loggers" in
  `Systems/VCT/CLAUDE.md`. A hand-written tunnel with those two fields in `Settings\VCT.json` still
  works, for a bench test with no database. The listening tunnel (`Address`/`Ports`) only waits for a
  device to dial in - it never reaches a LAN instrument. A tunnel is connected and reconnected on every
  rediscovery pass while its link is down, so `RediscoverIntervalSeconds` must stay above 0.
- **The port is the one in the instrument's own menu, not the manual's.** The DAQ-9600 ships with
  **3490** ("TCP port number"); nothing listens on the 5025 its manual gives. MABA's Hydra III 2638A
  units are listed on 3490 too, but no Hydra has been tried over the network yet. Confirm with `*IDN?`
  on the port before writing the tunnel.
- **Never touch the instrument's Telnet port.** It locks after three wrong passwords.
- **Replies end in a bare `\n` over a socket.** `TcpInstrumentCom` cuts them on `\n`
  (`ScpiLineFramer`) and hands each on ending `\r\n`, because the shared parser only cuts a packet on
  `=>` or `\r\n` - the same normalisation `VisaCom` and `GpibCom` do. A new transport must do the same.
- **A station reaches a `10.3.x.x` logger on a direct cable with nothing changed**: its Ethernet card is
  fixed at `10.3.4.x/16`. Addresses, the cable case and where loggers are recorded:
  "Network loggers" in `Systems/VCT/CLAUDE.md`.
- **Only one interface is live at a time** on most instruments (USB / GPIB / LAN, chosen in a menu).
  The others are silently dead.

### 7. Loggers - per-channel certificates and disconnects

A multi-channel logger compensates each channel with the sensor the operator associated with it, and
reports each channel that goes quiet. Use the two classes in
`Device/Temperature/ChannelCertificates.cs` rather than writing either again:

- **`ChannelCertificates`**: which sensor's certificate compensates each channel (`SensorFor`), loading
  missing certificates in the background (never on the poll thread - a load can take 60 s, the
  watchdog's whole budget), and alerting `CorrectionUnavailable` once per channel, sensor and reason
  (`ReportHeldBack`).
- **`ChannelDisconnects`**: `Disconnected` / `Restored` per channel, and `ForgetNotScanned` after a new
  channel list.
- Add the family to `HardwareBL_Settings.ChannelMasterFamilies`.

`Hydra2DeviceBL` still carries its own copy of these rules. The rules themselves - and why - are in
`Systems/Hydra-Group/CLAUDE.md` ("The three ways a logger disconnects", "Each Hydra 2625A channel is
compensated with its own sensor"); what an alert line must carry is in `Systems/VCT/CLAUDE.md`.

### 8. Tests and `protocol.md`

- **Tests on captured replies** in `Systems/VCT/VCT/VCT.Core.Tests` (SDK-style, `dotnet test`):
  identification with the real `*IDN?` string, the SN, the settings fill, the parsing in `XxxReadings`
  (`Daq9600Tests`, `Daq9600ReviewFixesTests`, `TcpInstrumentTests`). Parsing helpers return `bool`
  with an `out` value - see "Parsing: return false, never zero" below. `Run-VCT-Core-Coverage.ps1`
  gates at 95%.
- **`docs/devices/<electronics|temperature>/<Vendor-Model>/protocol.md`**, in Hebrew, from
  `docs/devices/_template/README.md`. Its **status header** says what was verified, when, against which
  unit (serial, firmware, transport), and in the same words what was **not**: the DAQ-9600's says PT-100
  and DC volts were accepted by the instrument but never read with a sensor attached. Include the live
  capture: the `*IDN?` reply, the line endings, one full scan.
- Add the device to `docs/devices/README.md` and its family's `README.md`.

A BL written from a manual is **not verified**. Say "written from the manual, never connected" in
those words, and make the status header say it too. Trust the header, and do not promote a device
without a capture.

### 9. Records - MBA-1071's per-device checklist

Every new unit, of a new family or a known one, also gets:

- a `dbo.MeasurementDevices` row on **STAGE and PROD**: manufacturer, model, serial, the address
  (`IP:port`) or COM port, connection (`IP` for a network instrument - anything else makes the app's
  logger setup write `COM1` over the address) - through a `database/data/` script per the
  `changing-a-database` skill, found by `MabaID`, never by `ID`;
- a fixed address from IT's list or a DHCP reservation, unique per instrument - never one that merely
  looks free (10.3.3.74 was already taken);
- a line on MBA-1071: device, address, result. The ticket stays In Progress.

## The safety rule, which is not negotiable

Six of the nine instruments *source* rather than measure — to 1000 V, 20 A, hipot levels, and with
one option 1000 A through a coil.

**The command that energises an output is built, documented with a warning at every layer, and never
issued from an init sequence or a read loop.** Only an explicit commanded target may do it. Init
sequences drive the other way and end de-energised as a stated intention, not as a side effect of
`*RST`. Every source has tests asserting exactly this: no init step is the energise command, the init
ends de-energised, and a setpoint command carries no output-enable. Copy that shape.

When an instrument needs its output on to be useful — a counter needs a signal — **ask the operator
to press the button on the panel.** Offer to send it, do not send it unasked.

## What manuals get wrong or leave out

Every one of these cost hours and none is in a datasheet:

- **`?` is not always the last character.** `:MEASure:VPP? CHANnel1` is a query with an argument.
  Detecting queries with `EndsWith("?")` means the reply is never read and the session stalls after
  one measurement.
- **A query can have side effects.** On the Fluke 5322A, `SAF:<function>?` *selects* that function.
  Read the mode first and ask only for the mode the instrument is already in, or the poll overrides
  the operator's front-panel choice every tick.
- **`*IDN?` can change with a menu setting.** The 5322A answers `5322A` or `5320A` depending on an
  emulation option. Match every spelling the instrument can produce and normalise to one SN.
- **Only one interface is live at a time** on most of these. Selecting GPIB leaves the serial and USB
  ports *silently dead* — total silence, never an error.
- **A counter with no input blocks forever.** It waits for edges and never returns a terminator,
  wedging the session. Guard by measuring voltage first — a query that always answers — and skip the
  frequency query when the input is dead.
- **Terminators vary.** The Pendulum CNT-90 ends replies with `\n` only; code expecting CRLF reports
  a corruption that does not exist.
- **Model tokens are not literal.** The Keysight scope answers `EDU-X 1002A` while everything else
  says `EDUX1002A`. Match with spaces, hyphens and underscores stripped — and require the vendor name
  too, or a loose model match claims something unrelated.

## Parsing: return false, never zero

Reading helpers return `bool` with an `out` value. On a calibrator `0 V` is a legitimate setpoint, so
a parser that returns 0 on failure produces a number indistinguishable from a real reading. This pays
off in an unexpected place: when a bus corrupts digits into letters, the parse fails and the reading
is *discarded* rather than broadcast as a plausible wrong number.

## When it does not answer

Do not start editing the BL. `transport-faults.md` in this directory covers the transport layer:
which of the four `SerialPort.Open()` errors you have, how a GPIB adapter enumerates with no driver
bound, why removing NI-488.2 also kills USB instruments, and how to decide whether a corrupted reply
is the bus or the one instrument on it.

The single most useful habit: **change one variable at a time.** A bit-level corruption measured on
two instruments was blamed on the shared adapter, with real numbers behind it — and the attribution
was wrong, because a broken driver had changed at the same time. Reading the suspect instrument back
on a proven adapter is what settled it, after the user had been told to replace working hardware.
