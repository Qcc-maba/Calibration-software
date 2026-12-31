# Agilent 34401A — פרוטוקול תקשורת (מאומת מול מכשיר חי)

מאומת ב-2026-07-16 מול יחידה פיזית (firmware `10-5-2`) דרך מתאם USB-to-Serial (Prolific PL2303).

## הגדרות פורט (RS-232)
| פרמטר | ערך |
|-------|-----|
| Baud | **9600** |
| Data / Parity / Stop | 8 / None / 1 |
| Flow control | **DTR/DSR** — חובה `DtrEnable=true`, `RtsEnable=true`. **לא** XON/XOFF. |
| Command terminator | `\r\n` |
| Response terminator | `\r\n` |
| זיהוי (`*IDN?`) | `HEWLETT-PACKARD,34401A,0,10-5-2` → SN `34401A`, טוקן זיהוי `34401A` (MBA-1127) |

**זיהוי לפי דגם, לא לפי יצרן (MBA-1127).** `HardwareDeviceHost.IsHp34401a` דורש יצרן (`HEWLETT` או `AGILENT`) **וגם** דגם `34401A`. עד MBA-1127 הטוקן היה `HEWLETT`, ולכן כל מכשיר HP אחר (חוץ מה-53181A) היה נתפס כ-34401A ומקבל `*RST` ו-`CONF:...`. היום מכשיר HP אחר מקבל SN `HEWLETT-PACKARD` ואף BL לא תופס אותו. התשובה עם `Agilent` כיצרן מתקבלת, אבל לא נראתה מעולם על יחידה אמיתית.

## רצף פקודות מאומת
```
*RST                      # reset
*CLS                      # clear status
SYST:REM                  # חובה! בלי זה כל קריאה מחזירה שגיאה 550 "Command not allowed in local"
CONF:VOLT:DC              # או CONF:RES (2W) / CONF:FRES (4W)
VOLT:DC:RANG:AUTO ON      # autorange (בלי רווחים! "VOLT: DC:..." לא חוקי)
READ?                     # מחזיר את הערך הנמדד
```

## תגובות READ? מאומתות
| מצב | פקודות | תגובה |
|-----|--------|-------|
| מתח DC (מובילים פתוחים) | `CONF:VOLT:DC` + `READ?` | `-1.72140000E-05` |
| התנגדות 2W (מעגל פתוח) | `CONF:RES` + `READ?` | `+9.90000000E+37` ← **OL/overload** |
| התנגדות 4W | `CONF:FRES` + `READ?` | `+4.35600000E-03` |
| תור שגיאות | `SYST:ERR?` | `+0,"No error"` |

## הערות מימוש ל-BL
- הערך חוזר ב-**scientific notation** (`±d.ddddddddE±dd`). לפרסר: `double.Parse(..., InvariantCulture)`.
- **`9.9E37` = overload / open** (מעל טווח) — לטפל כ-OL, לא כערך אמיתי.
- **טמפרטורה**: ה-34401A אינו מודד טמפ' ישירות — מודדים `FRES`/`RES` של RTD וממירים Ohm→°C (ראה `HydraCalculations.CalcConversionUnits`).
- פקודת הקריאה הנכונה היא `READ?` (לא `DATA:POIN?` — זו מחזירה מספר נקודות בזיכרון, לא ערך).
- לחזרה מהירה אפשר `INIT` ואז `FETC?`, או `READ?` בכל מחזור.
- **`*RST` ב-init דורס את הפונקציה שהמפעיל בחר בפאנל הקדמי.** המכשיר תמיד יעבוד במצב שבקובץ ההגדרות, לא במה שמוצג על המסך לפני החיבור. זו התנהגות מכוונת.

## מעבר בין PRT למתח DC בעמדה (MBA-1127)

המצב נקבע ע"י `Agilent.Sensor` בקובץ `Settings\HydraBL_Settings.json` של העמדה (תיקיית ה-ComServer). הקובץ נשמר בשדרוגים ו-Setup לא דורס אותו, לכן המעבר נעשה ידנית בעמדה:

| מצב | `MeasureType` | `SensType` | פקודות init | יחידה | המרה |
|-----|---------------|------------|-------------|-------|------|
| PRT 4 חוטים (ברירת המחדל שנשלחת בהתקנה) | `1` (VDC) | `2` (FRTD) | `CONF:FRES`, `FRES:RANG:AUTO ON` | Celsius | Ω → °C לפי מקדמי ה-ITS-90 של ה-PRT שהמפעיל שייך באפליקציה (ראה למטה) |
| PRT 2 חוטים | `1` (VDC) | `1` (RTD) | `CONF:RES`, `RES:RANG:AUTO ON` | Celsius | Ω → °C |
| **מתח DC** | `8` (VoltageDC) | `-1` (None) | `CONF:VOLT:DC`, `VOLT:DC:RANG:AUTO ON` | Volt | אין - הערך נשלח כפי שנמדד, ב-V |
| צמד תרמי (עדיין לא נתמך) | `8` או `1` | `0` (TCouple) | `CONF:VOLT:DC`, `VOLT:DC:RANG:AUTO ON` | **Volt** | אין. המרת mV → °C היא MBA-1123 |

- **`SensType` RTD/FRTD גובר על `MeasureType`** בבניית הפקודות, ביחידה ובהחלטה אם להמיר. `VoltageDC` עם `SensType` FRTD עדיין מודד התנגדות וממיר ל-°C. למתח DC חובה `SensType: -1`.
- **צמד תרמי (`SensType: 0`) נמדד כמתח DC ונשלח ללא המרה**, ולכן היחידה שלו ב-34401A היא Volt ולא Celsius (רק במשפחת `Agilent`; לוגרים ממירים צמד תרמי בעצמם). עד MBA-1127 הוא סומן Celsius, כלומר וולטים הוצגו כמעלות.
- **אל תשתמשו ב-`MeasureType: 1` (VDC) למתח.** עם `SensType: -1` הוא אמנם שולח `CONF:VOLT:DC` ושולח את הערך ללא המרה, אבל יחידת ברירת המחדל שלו היא Celsius (שם היסטורי ל"התנגדות שהומרה לטמפרטורה"). המצב הזה נשאר כפי שהוא כי קבצי הגדרות קיימים תלויים ב-VDC.
- היחידה מהטבלה היא רק ברירת המחדל, כשהאפליקציה לא שלחה שיוך חיישן. שיוך מהאפליקציה תמיד גובר.
- אחרי שינוי הקובץ: הפעלה מחדש של שירות ה-ComServer, כדי שהקובץ ייקרא מחדש וה-init ירוץ שוב.
- דוגמה למצב מתח DC:
  ```json
  "Sensor": { "MeasureType": 8, "SensType": -1, "ThermocoupleType": 0 }
  ```
  שאר השדות של `Agilent` (`Channels`, `Masters`, `MaxNumOfChannels`) נשארים כפי שהם.

## איזה PRT ממיר את הקריאה (MBA-1127)

- **ה-PRT הוא החיישן שהמפעיל שייך למודד באפליקציה** (`SensorsAssociation`, ערוץ 1), כמו ב-Hydra 2625A וב-DAQ-9600 (Nofar, Jira 39477). המשפחה `Agilent` נמצאת ב-`HardwareBL_Settings.ChannelMasterFamilies`, וה-BL משתמש ב-`ChannelCertificates` כמו ה-DAQ-9600.
- `Masters` בקובץ ההגדרות הוא רק גיבוי לאפליקציה שלא שייכה חיישן. **בהתקנה הוא ריק**: ברירת המחדל הקודמת, `21-114`, היא מודד 34401A ולא רגש, אין לה מקדמי ITS-90, וכל קריאה נזרקה (Jira 39421).
- כשאין PRT, או שאין לו מקדמים, או שהמקדמים לא ממירים את הערך (רגש פתוח/מקוצר), הקריאה לא נשלחת, נרשמת שורה אחת ב-server.log ונשלחת התראה `CorrectionUnavailable` אחת למפעיל ("Channel 1 not sent - ...").
- במתח DC ובצמד תרמי אין המרה, והשיוך לא משנה את הערך.

**סטטוס - bench 2026-12-31 עם 21-479 (RS-232, COM4, ConsoleHost מהענף, DB מקומי):**
- `*IDN?` → `HEWLETT-PACKARD,34401A,0,11-5-2` (firmware 11-5-2; ב-2026-07-16 נראתה 10-5-2). SN בעמדה: `34401A`, נתפס ע"י `Agilent34401aBLCore`.
- **מתח DC ✅:** init שלח `*RST`, `SYSt:REM`, `CONF:VOLT:DC`, `VOLT:DC:RANG:AUTO ON`; כ-5 קריאות בשנייה ב-`Units:"Volt"`, ערוץ 1, ‎+0.847…0.850 mV - תואם לתצוגת המכשיר. לא חובר מקור ידוע.
- **הערה ידועה - מתח DC מול מקור ידוע: ממתין.** המעבדה לא משתמשת ב-34401A למדידת מתח DC בתחום הטמפרטורה והלחות, ולכן הבדיקה מול מקור ידוע לא נעשתה ב-MBA-1127. המסלול (פקודות, יחידה, שליחה) אומת; הדיוק מול ייחוס - לא.
- **PRT בלי שיוך ✅:** `CONF:FRES`, הקריאה לא נשלחה, התראת `CorrectionUnavailable` אחת: "Channel 1 not sent - has no sensor associated".
- **PRT עם שיוך ✅ (חלקי):** `SensorsAssociation` של 21-214 לפני ה-Start נשמר, הוחל בזיהוי ("compensation 1=21-214") והמקדמים נטענו. בכניסה לא היה PT100 (‏1.63 mΩ), ולכן ההמרה נכשלה כצפוי עם התראה אחת.
- **PRT עם PT100 אמיתי ✅:** רגש 21-669 בכניסה, 108.88 Ω. בשיוך 21-669 הקריאה לא נשלחה: אין לו מקדמי ITS-90 (הוא גם לא קיים ב-`MeasurementDevices` בעותק המקומי), והתראה אחת "sensor 21-669 has no ITS-90 coefficients on file". בשיוך 21-214 (יש לו מקדמים) ‏108.892 Ω הומרו ל-**22.81 °C** ונשלחו ב-`Celsius` עם ה-Resolution של השיוך (3). הערך נכון לטמפרטורת החדר, אבל חושב עם מקדמים של רגש אחר - רק להוכחת המסלול.
