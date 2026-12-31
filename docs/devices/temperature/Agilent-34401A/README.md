# Agilent / HP 34401A

**סטטוס:** התקשורת אומתה מול יחידה פיזית ב-2026-07-16 (RS-232, firmware `10-5-2`; מספר ה-MABA של היחידה לא נרשם). ב-2026-12-31 נבדק 21-479 (firmware `11-5-2`) מול העמדה: מתח DC נשלח ב-Volt, ו-PRT לוקח את הרגש שהאפליקציה שייכה וממיר PT100 אמיתי (21-669 בכניסה) ל-°C. ראה [protocol.md](protocol.md).

**הערה ידועה:** מתח DC מול מקור ידוע ממתין - המכשיר לא משמש למדידת מתח DC בתחום הטמפרטורה והלחות, ולכן נבדק רק המסלול ולא הדיוק.

## זיהוי
- **דגם מלא:** Agilent (HP) 34401A Digital Multimeter (6½ digit DMM). במלאי (`MeasurementDevices`) רשומות שש יחידות כ-`AGILENT 34401A`: 18-172, 21-114, 21-479, 21-622, 21-639, 21-640.
- **זיהוי (`*IDN?`):** `HardwareDeviceHost.IsHp34401a` דורש יצרן (`HEWLETT` או `AGILENT`) **וגם** דגם `34401A`, טוקן ה-BLCore **`34401A`** (MBA-1127). עד MBA-1127 הטוקן היה `HEWLETT` ותפס כל מכשיר HP. מכשיר HP אחר מקבל היום SN `HEWLETT-PACKARD` ואף BL לא תופס אותו.
- **זיהוי היחידה (MBA-1149):** ה-`*IDN?` תמיד מחזיר מספר סידורי `0`, ולכן MABA כותבת את **המספר הסידורי של היצרן** (כמו ב-`MeasurementDevices.SerialNumber`, למשל `MY41052233` ל-21-479) להודעת הכיול (`CAL:STR`), פעם אחת לכל יחידה. העמדה שואלת `CAL:STR?` אחרי ה-`*IDN?`: אם ההודעה היא מספר סידורי, ה-SN הוא **`34401A_MY41052233`** והאפליקציה בוחרת את מספר ה-MABA לבד, כמו ב-Hydra 2625A. כל הודעה אחרת (ריקה, הערה של מעבדה עם רווחים, או בלי תשובה לשתי שאילתות, 3 שניות כל אחת) משאירה SN **`34401A`**, כמו קודם. הכתיבה: [Write-UnitSerial.ps1](Write-UnitSerial.ps1). הרשימה של מה נכתב, והכלל המלא: [unit-identification.md](../../unit-identification.md#agilenthp-34401a).
- **אחרי כיול במעבדה חיצונית:** לבדוק ש-`CAL:STR?` עדיין מחזיר את המספר הסידורי (הרצת הסקריפט בלי `-Write`), ולכתוב שוב אם המעבדה דרסה אותו.
- **BLCore:** `Systems/Hydra-Group/ComServer/ComServerBL/BLCore/Temperature/Agilent34401aBLCore.cs`
- **BL:** `Systems/Hydra-Group/ComServer/ComServerBL/Device/Temperature/Agilent34401aBL.cs`, פענוח הקריאות ב-`Agilent34401aReadings.cs` באותה תיקייה.
- **מודול:** רשום ב-`Installer/assets/Settings/ComServerSettings.json` (MBA-1127). עמדה שמותקנת מהמתקין טוענת אותו.
- **יחידה אחת לעמדה:** יחידות שנכתב בהן מספר סידורי מקבלות SN שונה (MBA-1149), אבל לכל ה-34401A יש עדיין בלוק הגדרות אחד במשפחת `Agilent`. שתי יחידות על אותה עמדה, כל אחת עם הגדרות משלה, הן MBA-1152. המעבדה לא צריכה שתיים כרגע (MBA-1127).

## חיבור פיזי (מאומת 2026-07-16)
- **תעבורה:** RS-232 דרך USB-to-Serial (Prolific PL2303). ב-bench של 2026-07-16 זה היה COM3; העמדה מגלה את הפורט לבד.
- **הגדרות:** **9600** 8-N-1, DTR/DSR (DtrEnable+RtsEnable), terminator `\r\n`.
- **מס' ערוצים:** ערוץ יחיד (DMM). ל-34401A יש RS-232 ו-GPIB בלבד; GPIB לא נבדק.

## פרוטוקול תקשורת
- **דיאלקט:** SCPI. `*IDN?` → `HEWLETT-PACKARD,34401A,0,10-5-2`.
- **הפרוטוקול המלא:** [protocol.md](protocol.md) — רצף `*RST/*CLS/SYST:REM/CONF/READ?`, ו**איך מעבירים עמדה בין PRT למתח DC**.

## מצבי עבודה
| מצב | `Sensor` ב-`Settings\HydraBL_Settings.json` | יחידה | המרה |
|---|---|---|---|
| PRT 4 חוטים (ברירת המחדל) | `MeasureType: 1`, `SensType: 2` | Celsius | Ω → °C לפי מקדמי ITS-90 של ה-PRT שהאפליקציה שייכה |
| מתח DC | `MeasureType: 8`, `SensType: -1` | Volt | אין |
| צמד תרמי | `SensType: 0` | Volt | אין עדיין — mV → °C הוא MBA-1123 |

## מאסטרים / ערכי ייחוס
- **ב-PRT, ההתנגדות מומרת לטמפרטורה עם מקדמי ה-ITS-90 של הרגש** (`HydraCalculations.CalcResistanceToTemperatureITS90` ← `dbo.GetSensorCoefficients`). ה-34401A לא מתקן את הקריאה עם תעודה משלו.
- **הרגש הוא זה שהמפעיל שייך באפליקציה** (MBA-1127, Nofar ב-Jira 39477), כמו ב-Hydra 2625A (MBA-1007) וב-DAQ-9600. `Masters` בקובץ ההגדרות הוא רק גיבוי לאפליקציה שלא שייכה רגש, ובהתקנה הוא **ריק**.
- עד MBA-1127 ה-34401A השתמש תמיד ב-`Masters[0]`, וברירת המחדל הייתה `21-114`: מודד 34401A, לא רגש, בלי מקדמי ITS-90 (נבדק 2026-12-29 על העתק STAGE: 27 מכשירים עם מקדמים, כולם רגשי PRT/SPRT, למשל 21-290, 21-99, 21-695). כל קריאה נזרקה ולא נשלח דבר (Jira 39421).
- בלי רגש, או בלי מקדמים, הקריאה לא נשלחת והמפעיל מקבל התראת `CorrectionUnavailable` אחת. פרטים ב-[protocol.md](protocol.md).
- במצב מתח DC ובצמד תרמי אין המרה, והשיוך לא משנה את הערך.

## מסמכים (להוסיף לתיקייה זו)
- `datasheet.pdf`, `calibration-procedure.md`, `masters.md`
