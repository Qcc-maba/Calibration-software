# Agilent / HP 34401A

**סטטוס:** התקשורת אומתה מול יחידה פיזית ב-2026-07-16 (RS-232, firmware `10-5-2`; מספר ה-MABA של היחידה לא נרשם). מצב מתח DC (`VoltageDC`, MBA-1127) נבדק ביחידה בלבד, **טרם נבדק מול המכשיר**. ראה [protocol.md](protocol.md).

## זיהוי
- **דגם מלא:** Agilent (HP) 34401A Digital Multimeter (6½ digit DMM). במלאי (`MeasurementDevices`) רשומות שש יחידות כ-`AGILENT 34401A`: 18-172, 21-114, 21-479, 21-622, 21-639, 21-640.
- **זיהוי (`*IDN?`):** `HardwareDeviceHost.IsHp34401a` דורש יצרן (`HEWLETT` או `AGILENT`) **וגם** דגם `34401A` → SN **`34401A`**, טוקן ה-BLCore **`34401A`** (MBA-1127). עד MBA-1127 הטוקן היה `HEWLETT` ותפס כל מכשיר HP. מכשיר HP אחר מקבל היום SN `HEWLETT-PACKARD` ואף BL לא תופס אותו.
- **BLCore:** `Systems/Hydra-Group/ComServer/ComServerBL/BLCore/Temperature/Agilent34401aBLCore.cs`
- **BL:** `Systems/Hydra-Group/ComServer/ComServerBL/Device/Temperature/Agilent34401aBL.cs`, פענוח הקריאות ב-`Agilent34401aReadings.cs` באותה תיקייה.
- **מודול:** רשום ב-`Installer/assets/Settings/ComServerSettings.json` (MBA-1127). עמדה שמותקנת מהמתקין טוענת אותו.
- **יחידה אחת לעמדה:** כל ה-34401A מקבלים אותו SN, לכן שתי יחידות על אותה עמדה יחלקו BL אחד. המעבדה לא צריכה שתיים כרגע (MBA-1127).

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
| PRT 4 חוטים (ברירת המחדל) | `MeasureType: 1`, `SensType: 2` | Celsius | Ω → °C לפי מקדמי ITS-90 של `Masters[0]` |
| מתח DC | `MeasureType: 8`, `SensType: -1` | Volt | אין |
| צמד תרמי | `SensType: 0` | Volt | אין עדיין — mV → °C הוא MBA-1123 |

## מאסטרים / ערכי ייחוס
- **ב-PRT, `Masters[0]` הוא ה-PRT שמקדמי ה-ITS-90 שלו ממירים את ההתנגדות לטמפרטורה** (`HydraCalculations.CalcResistanceToTemperatureITS90` ← `dbo.GetSensorCoefficients`). כלומר המאסטר הוא **הרגש**, לא המודד. ה-34401A לא מתקן את הקריאה עם תעודה משלו, ומשתמש תמיד ב-`Masters[0]` מקובץ ההגדרות, לא ברגש שהאפליקציה שייכה (רק Hydra2 עושה את זה, MBA-1007).
- **⚠️ ברירת המחדל `21-114` היא מודד 34401A, לא רגש.** אין לו מקדמי ITS-90 (נבדק 2026-12-29 על העתק STAGE: 27 מכשירים עם מקדמים, כולם רגשי PRT/SPRT, למשל 21-290, 21-99, 21-695). בלי מקדמים כל קריאה נזרקת (`WrongValue`, MBA-831) ולא נשלח דבר. עמדה במצב PRT צריכה את מספר הרגש המחובר ב-`Masters`. ההחלטה מה ברירת המחדל פתוחה ב-MBA-1127.
- במצב מתח DC ובצמד תרמי `Masters` לא משמש להמרה.

## מסמכים (להוסיף לתיקייה זו)
- `datasheet.pdf`, `calibration-procedure.md`, `masters.md`
