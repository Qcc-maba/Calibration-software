# Device unit identification

How the station can tell apart two physical units of the same model.

Research, 2026-12-29. Sources: the local docs and code, and the manufacturers' manuals.

Confidence tags:

- **M** = confirmed in the manufacturer's manual.
- **C** = community reports, or a manual for the same family.
- **U** = unverified.
- **Local** = seen in our own captures or docs.

## Summary

| Device (our units) | `*IDN?` gives a serial? | How to identify the unit | Confidence |
|---|---|---|---|
| Fluke Hydra 2625A (15 loggers) | **No**, `FLUKE,2625A,0,M5.5.1 A6.00 D1.0` | `SERIAL?` / `SERIAL xxxxxxx`: write-once 7-digit serial in EEPROM | M (service manual) + Local |
| Agilent/HP 34401A (5 + 2 baths) | **No**, `HEWLETT-PACKARD,34401A,0,10-5-2` | **Model only.** `CAL:STR` is secured and holds the calibration lab's note (checked 2026-12-29) | M + Local |
| Michell Optidew (21-711) | No `*IDN?` (Modbus) | Modbus holding registers 2–3 = instrument serial; legacy protocol `SER` | M |
| Isotech TTI-22 (21-422) | No `*IDN?` | `GET STATUS` reply includes `MAC: …` | M |
| HP 53181A | **No**, `HEWLETT-PACKARD,53181A,0,3703` | **None.** GPIB address + operator confirmation | M + Local |
| PRODIGIT 3111 (DC load) | **No**, bare `PRODIGIT_3111` | **None found.** Port binding only | U + Local |
| Transmille 3200A (not implemented) | No `*IDN?` | **None.** Serial is on the front-panel INFO screen only | M (3000A) |
| MBW 373HX (21-662, no driver) | **No**, model only (`DPM 373LX`) | **None.** Port binding only | M |
| Edgetech DewMaster ATDM (21-401, 21-503, no driver) | No | **None documented** (`ST` status contents unknown) | M / U |
| Fluke Hydra 2638A (5 loggers) | **Yes**, factory-set and read-only: `FLUKE,2638A,33570008,1.03+1.02+20130618` (21-474, matches the DB) | Also `SYST:CONF:MAC?` and the module serial (`SYST:MOD:CONF:SNUM?`) | M + Local |
| GW Instek DAQ-9600 (31-80/81/83) | **Yes** on our firmware M1.07 (`GEY150853`); the manual shows zeros | `SYST:SER?`, `SYST:COMM:LAN:MAC?`, USB serial in the VISA address | M + Local |
| Additel ADT286 (21-702) | **Yes**, non-standard 2-field reply: serial, firmware | Also junction-box and sensor serials | M |
| Fluke 5522A | **Yes** (`1972905`) | `*PUD`: 64-character user string, survives recalibration | M + Local |
| Wavetek/Datron 9100 | **Yes** (`40733`) | `*PUD`: 63-byte user string, needs calibration mode | M + Local |
| Fluke 5322A | **Yes** (`655320925`) | — | Local |
| Pendulum CNT-90 | **Yes** (`938636`) | — | Local |
| Siglent SDG6052X | **Yes** (`SDG6XEBD4R0879`) | USB serial in the VISA address | Local |
| Keysight EDUX1002A | **Yes** (`CN59280205`) | USB serial in the VISA address | Local |
| Meatest M-142 | Probably yes (`542111` decoded from a garbled GPIB reply) | Needs a clean RS-232 capture | U |
| MadgeTech loggers | n/a (file import) | Factory serial number + user-settable Device ID; reading them live needs the MadgeTech SDK | M (software manual) |
| uSensor / Pointer / DP30-SH-K2 | ? | Not identified online. A label photo or the vendor name is needed. | — |

## Devices without a usable serial

### Fluke Hydra 2625A

- `*IDN?` returns `FLUKE,2625A,0,M5.5.1 A6.00 D1.0`. The real capture is in the ComServer `server.log`.
- The service manual (§5-24) documents two commands:
  - **`SERIAL?`** returns the 7-digit serial, or `0` when none has been set.
  - **`SERIAL xxxxxxx`** writes it.
- How the number is stored:
  - Fluke does not set it at the factory.
  - It is stored with the calibration data in EEPROM, so it survives power-off.
  - **It can be written only once.** Leading zeros must be entered.
- Plan: write the serial from the rear label once, then read it with `SERIAL?`.
- **Test on a spare unit first** that `SERIAL` is accepted over RS-232 on firmware M5.5.1.
- **Seen 2026-12-29 (MBA-1129):**
  - **21-337, read on the laptop over RS-232, 9600 baud.**
    - `*IDN?` returns `FLUKE,2625A,0,M5.5.1 A6.00 D1.0`.
    - `SERIAL?` returns `0`, so its serial was never written.
    - `SERIAL?` works over RS-232 on M5.5.1.
    - It is the serial-`0` Hydra in NOFAR's ComServer logs, which show the same firmware string.
    - **Written 2026-12-29: `SERIAL 0021337`**, the same MABA-id rule as 21-357.
      - Read back: `SERIAL?` returns `0021337`.
      - `*IDN?` now returns `FLUKE,2625A,0021337,M5.5.1 A6.00 D1.0`, so M5.5.1 also reports the written serial in `*IDN?`.
      - Permanent: write-once EEPROM.
  - **21-297, seen in NOFAR's ComServer logs.**
    - `*IDN?` returns `FLUKE,2625A,5145612,M5.5 A4.7 D3.0`.
    - `5145612` is 21-297's serial in `MeasurementDevices`.
    - So a 2625A whose serial has been written reports it in the `*IDN?` serial field, at least on firmware A4.7.
    - To confirm on M5.5.1 after the first write: does `*IDN?` then show the serial, or only `SERIAL?`?
  - **21-357, read on the laptop (COM8).**
    - `*IDN?` returns `FLUKE,2625A,0,M5.5 A4.7 D1.0`.
    - `SERIAL?` returns `0`, so it was never written either.
    - So on A4.7, `*IDN?` shows the serial only once it has been written.
    - 21-337 and 21-357 both list `6170000` in the DB, and neither unit reports a serial. Only the rear labels can settle which one is which.
    - **Written 2026-12-29: `SERIAL 0021357`**, a MABA-id-based number, not the label serial.
      - The instrument accepted it over RS-232 with a plain `=>` prompt; no calibration mode was needed.
      - Read back: `SERIAL?` returns `0021357`.
      - `*IDN?` now returns `FLUKE,2625A,0021357,M5.5 A4.7 D1.0`.
      - This confirms the write path and that `*IDN?` reports the written serial.
      - Permanent: write-once EEPROM.
- Source: https://xdevs.com/doc/Fluke/FLUKE%202620A%2C%2025A%2C%2035A%20HYDRA%20Service.pdf

### Agilent/HP 34401A

- `*IDN?` returns serial `0`.
- **`CAL:STR "<text>"` / `CAL:STR?`** holds up to 40 characters; the front panel shows only the first 12.
  - It survives power-off and remote resets.
  - It can be written only from the remote interface.
  - The manual suggests storing the meter's serial number there.
- Risks:
  - Writing it may require the meter to be unsecured. To check on a unit.
  - It is the calibration message, so an outside calibration lab could overwrite it. Re-check it after every calibration.
- `CAL:COUN?` is **not** an identifier: it increments with every calibration and wraps around.
- The fourth `*IDN?` field (`11-5-2`) is the firmware version, not an identifier. It holds three revisions: the main (measurement) processor, the I/O processor and the front-panel processor.
- **Seen 2026-12-29 (MBA-1129) on an HP 34401A, read on the laptop over RS-232 at 9600 baud.** Which MABA unit it was is unknown.

  | Query | Reply |
  |---|---|
  | `*IDN?` | `HEWLETT-PACKARD,34401A,0,11-5-2` |
  | `CAL:STR?` | `" 9 JUN 2004 23.9C"` |
  | `CAL:SEC:STAT?` | `1` (secured) |

  - The calibration lab already uses the string.
  - Writing it needs the security code.
  - **So `CAL:STR` is not usable as an identity. The 34401A stays model-only.**
  - The station supports one 34401A per computer anyway (MBA-1127).
- Source: https://groups.spa.umn.edu/zudovlab/manuals/measurement/HP34401A_user_guide.pdf

### Michell Optidew

- It has no `*IDN?`: we talk to it over Modbus RTU, with the slave id fixed at 1.
- **Modbus holding registers 2–3 = instrument serial** (uint32, MS/LS). The other registers:
  - 0 = Modbus address
  - 4 = firmware version
  - 5 = register-map version
- The legacy serial protocol has `SER` (returns `#0000123`) and `IDD` (returns the model id).
- Source: https://www.processsensing.com/docs/manual/Michell_Instruments_Optidew_Manual_v4-3.pdf (App. B/D)

### Isotech TTI-22

- It is a 2-channel Pt100 reference thermometer. It has no `*IDN?`; we already identify it with `GET STATUS`.
- The `GET STATUS` reply includes **`MAC: 000DD9010764`**, which is unique per unit even over RS-232.
- Our code keeps only the first 6 characters of the reply, so the MAC is lost today.
- `GET CONFIG` returns the probe serial numbers (`N:007833`). Those identify the probes, not the unit.
- Source: https://core.instrumart.com/assets/TTI22-manual.pdf (Table 8.1)

### HP 53181A

- `*IDN?` always returns serial `0`.
- There is no writable memory that survives power-off: macros (`*DMC`) are lost at power-off.
- **The unit can't be identified from the device.** Bind it by GPIB address and have the operator confirm it.
- Source: https://xdevs.com/doc/HP_Agilent_Keysight/HP%2053181A%20Programming.pdf

### PRODIGIT 3111

- It replies with a bare `PRODIGIT_3111`. `VER?` returns `MF r0.2`. No other query answers.
- No programming manual found online. **Bind it by port.**

### Transmille 3200A, MBW 373HX, Edgetech DewMaster

- **Transmille 3200A:** proprietary command dialect with no `*IDN?`. The serial is shown only on the front-panel INFO screen.
- **MBW 373HX:** `IDN?` returns the model (`DPM 373LX`). No serial query is documented.
- **Edgetech DewMaster:** no ID or serial command in the RS-232 menu.
- **Bind all three by port**, with operator confirmation.

## Devices with a serial, checked on the bench

### Fluke Hydra 2638A (Hydra Series III)

- **The manual says the serial can't be changed.** 2638A Remote Programmers Guide (July 2013), p. 27, `*IDN?`: "The response contains the name of the manufacturer, model number, serial number, firmware version, and OS build date of the product. The product information cannot be changed." Its example reply is `FLUKE,2638A,12345678,1.00+1.00+20130618`.
- There is no `SERIAL` command like the 2625A's. `SYST:MOD:CONF:SNUM? <slot>` returns a plug-in module's serial, not the instrument's.
- **21-474, read on the laptop on 2026-12-30:**
  - Reply: `FLUKE,2638A,33570008,1.03+1.02+20130618<CR><LF>`. The serial is **33570008**, exactly as in `MeasurementDevices`.
  - Link: USB, `USB Serial Device` (VID 1772, PID CDCD), COM9, **9600 baud**.
  - **The USB port is silent until the front panel's *Instrument Setup → Remote Port* is set to USB.** With it set to LAN, `*IDN?` got zero bytes at every baud rate, line ending and DTR/RTS setting.
  - Standby also disables remote operation (user manual).

## Writable asset tags that survive power-off

| Device | Command | Limits |
|---|---|---|
| Fluke 2625A | `SERIAL` | 7 digits, **write-once** |
| Agilent 34401A | `CAL:STR` | 40 characters; may need unsecuring; a calibration lab may overwrite it |
| Fluke 5522A | `*PUD` | 64 characters; rear CAL switch must be on ENABLE; survives recalibration |
| Wavetek 9100 | `*PUD` | 63 bytes; needs calibration mode (switch + password) |
| GW DAQ-9600 | `SYST:SLOT:LABel` | 10 characters per slot; persistence unverified |
| HP 53181A | — | none |

## USB-serial adapters

- **Older Prolific PL2303 chips** (and clones) report no serial, so two adapters can't be told apart.
- **FTDI** and the newer **PL2303GT/GS** chips have a unique serial.
- Even a unique adapter serial identifies the **cable**, not the instrument. Use it only as a hint, never as the unit's identity.

## What our code does today

- [HardwareDeviceHost.cs:1570-1691](../../Systems/VCT/VCT/VCT.Core/Device/HardwareDeviceHost.cs) cuts every `*IDN?` reply down to a model name: `FLUKE,2625A`, `5522A`, `CNT-90`, `34401A`, … **The DAQ-9600 is the only family whose name includes the serial** (`DAQ-9600_GEY150853`).
- The server uses that name as the device key ([ServerCore.cs:2433-2446](../../Systems/VCT/VCT/VCT.Core/ServerCore.cs)). **Two units of the same model on one station replace each other.**
- The MABA id comes only from the operator's choice in the app (`LoggerConfiguration`), plus the COM port or IP stored for each station (MBA-1122 / MBA-1126). Nothing compares the choice with the physical unit.
- [docs/master-devices-channels.csv](../master-devices-channels.csv) already lists the manufacturer serial for every MABA logger. That is the reference to check the device's reply against.

## Data problems found

- **21-337 and 21-357** both list serial `6170000` (`master-devices-channels.csv:9-10`).
- **The DAQ-9600 serial is stored as `GEY 150853`** (with a space) in `MeasurementDevices`; the device reports `GEY150853`.
- **Loggers appear more than once in `MeasurementDevices`.** 31-83 has three rows (IDs 794, 830, 866), and so do 31-80 and 31-81. The handover (§13) says all 36 loggers are duplicated.

## Proposed approach (not ticketed yet)

1. **Read the real serial for each family:**

   | Where the serial comes from | Families |
   |---|---|
   | The `*IDN?` serial field | Families where it is real |
   | `SERIAL?` | 2625A |
   | None, model only (`CAL:STR` is unusable, see above) | 34401A |
   | Modbus registers 2–3 | Optidew |
   | MAC in the `GET STATUS` reply | TTI-22 |
   | `*IDN?` field 1 | Additel |

2. **Put the serial into the device key** (as the DAQ-9600 already does), so units of the same model no longer collide.
3. **Match the serial against `MeasurementDevices` / the CSV** to bind the MABA id automatically. Keep the operator's choice only for devices with no serial (53181A, PRODIGIT, Transmille, MBW 373, DewMaster), bound by port.
4. **Clean the data problems above first.**

## Open checks

- **Bench:**
  - ~~`SERIAL` over RS-232 on a 2625A with M5.5.1.~~
    - Done 2026-12-29: written on 21-337 (M5.5.1) and 21-357, and `*IDN?` reports both.
  - ~~Whether `CAL:STR` can be written on the 34401A without unsecuring it.~~
    - Answered 2026-12-29: it can't. The meter is secured, and the string holds the calibration lab's note.
  - Optidew registers 2–3 on 21-711.
  - The `GET STATUS` reply on the TTI-22.
  - A clean `*IDN?` from the M-142.
- **Identify:** uSensor, Pointer and DP30-SH-K2 (a label photo is needed).
- **Doc fixes:**
  - `docs/devices/temperature/Additel/README.md` calls the ADT286 a pressure instrument. It is a PRT/TC reference thermometer.
  - `docs/devices/temperature/TTI/README.md` calls the TTI a power supply. It is the Isotech TTI-22 thermometer.
