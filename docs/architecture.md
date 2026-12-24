# ארכיטקטורה — שרת ה-VCT

מסמך זה מסביר איך מדידה עוברת ממכשיר פיזי אל ה-web app. זהו מסמך הקליטה המרכזי:
אם אתה מוסיף מכשיר, מדבג מכשיר ש"שותק", או משנה את זרימת הנתונים — התחל כאן.

> קוד השרת כולו תחת `Systems/`. הממשק (`app/`) הוא repo נפרד.

---

## 1. הצינור מקצה לקצה

```
מכשיר פיזי
    │  RS-232 / TCP / Modbus / GPIB / USB (USBTMC)
    ▼
IComLayer            SerialCom · SocketCom · ModbusCom · GpibCom · VisaCom · WebSocketCom
    │                (Systems/VCT/VCT/VCT.ComLayer/Com Layer/)
    │  DataReceived (בתים גולמיים)
    ▼
HardwareDeviceHost   מארח אחד לכל מכשיר פיזי
    │                (VCT.Core/Device/HardwareDeviceHost.cs)
    │  ├─ HydraProtocolParser  → חותך בתים לחבילות (HardwarePacket)
    │  ├─ זיהוי SN             → handlePacket, לפי תשובת *IDN?
    │  └─ Sessions[]           → מנתב חבילה ל-session שממתין לה
    ▼
BaseSession          תור בקשות + "בקשה אחת בכל רגע"
    │                (VCT.Core/Device/Sessions/)
    │  CallBackResponse
    ▼
IDeviceBL / BaseBLDevice   מכונת מצבים לוגית לכל מכשיר
    │                      (VCT.ComServer.BL.Common + Hydra-Group/.../Device/)
    │  BroadcastAllMeasurements(channels, values)
    ▼
"E,SN,ch,val,..."  →  IncomingEvents  →  EventsBus
    │
    ▼
ServerCore.BroadcastToWebSockets  →  הודעת LoggerData  →  לקוחות WebSocket (app)
```

---

## 2. השחקנים

### `ServerCore` — התזמורת
`Systems/VCT/VCT/VCT.Core/ServerCore.cs`

אחראי על:
- **פתיחת ה-tunnels** מתוך `VCTSettings.Tunnels` — כל tunnel הוא TCP (כתובת+פורטים) או סריאלי
  (`SerialPortName`; הערך `"AUTO"` מפעיל זיהוי אוטומטי של מתאם USB-serial).
- **מכשירים ממתינים (pending)** — טיימר של 2 שניות שולח חבילת זיהוי (`*IDN?` / TTI / Modbus)
  לכל חיבור חדש, עד שמתקבל SN.
- **קידום ל-identified** — כשיש SN, המכשיר עובר לרשימת המכשירים, `InitSessions()` רץ,
  ואירוע חיבור נשלח כדי שאחד ה-`IBLCore` "יתבע" אותו.
- **מאזין ה-WebSocket** — `HttpListener` על `WebSocketListenPrefix` (ברירת מחדל `http://localhost:5001/ws/`).

### `HardwareDeviceHost` — מכשיר אחד
`VCT.Core/Device/HardwareDeviceHost.cs`

עוטף `IComLayer` אחד ומחזיק: `SN`, פרסר, מערך `Sessions`, ו-`BL`.
בתים נכנסים → פרסר → `handlePacket` → מנותב ל-sessions.

**זיהוי ה-SN** ב-`handlePacket` הוא שרשרת התאמות מחרוזת על תשובת ה-`*IDN?`
(`FLUKE`, `HEWLETT`, `TAU`, `TTI`, `Instek`, `DATRON`/`WAVETEK`, `EDU-X 1002A`, ו-Modbus→`Optidew`).
זו הנקודה הראשונה שצריך לגעת בה כשמוסיפים דגם חדש.

⚠אל תשווה למספר הדגם שבדף הנתונים בלי לבדוק מה המכשיר באמת מחזיר: ה-EDUX1002A
מאיית את עצמו `EDU-X 1002A` (מקף ורווח). ראה `IsKeysight1000XSeries`.

### `BaseSession` — טרנזקציה מול המכשיר
`VCT.Core/Device/Sessions/` — `InitSystemSession`, `GetSetTimeSession`, `RateSession`,
`InitChannelsSession`, `LogsSession`.

החוזה פשוט אך קריטי:
- לכל session יש `ConcurrentQueue<BaseRequest>`.
- בכל טיק, אם `Avilable4Transport` (כלומר `LastRequest == null`) — מוציא בקשה אחת ושולח אותה.
- כשמגיעה התשובה, ה-session קורא ל-callback ו**מנקה את `LastRequest`** — וזה מה שמאפשר
  לבקשה הבאה לצאת.
- אם התשובה לא מגיעה, **`SessionRequestTimeout_TimeSpan`** משחרר את ה-session
  (`LastRequestTimedOut()` מחזיר תשובה עם `Result=false`).

> ⚠️ זהו המקום שבו מכשיר "נתקע": אם `LastRequest` לא מתנקה, התור לא מתנקז והמכשיר מפסיק
> למדוד בשקט. ה-timeout הוא רשת הביטחון.

### `BaseBLDevice` + `SingleState` — הלוגיקה
`Systems/VCT/ComServer/BL/VCT.ComServer.BL.Common/`

הלוגיקה של כל מכשיר היא **מכונת מצבים**: מערך `SingleState` מסודר, שכל אחד מהם מריץ
`Action_DoWork` שמחזיר `StepWorkResponses` (`Skip2NextStep` / `StateFinished`).
`DeviceSteps` (`Start` / `Routine` / `Close`) הוא מחזור החיים הגס.

דוגמה (34401A): `InitSystem` שולח `*RST → *CLS → SYST:REM → CONF → AUTO RANGE`,
ואז מצב `Logs` מנפיק `READ?` בלולאה מונעת-callback.

### `IBLCore` — משפחת מכשירים
`Hydra-Group/ComServer/ComServerBL/BLCore/` — אחד לכל משפחה (Hydra2/3, Agilent, Additel, TTI, Instek, Optidew).

`OnDeviceConnetion` בודק אם ה-SN שייך למשפחה שלו; אם כן הוא יוצר BL ומצמיד אותו למכשיר.
**כל core מחזיק `ConcurrentDictionary<SN, BL>`** — כלומר כמה מכשירים מאותה משפחה יכולים
לרוץ במקביל, ו-`OnEvent` מנתב לפי `e.Device.SN`.

---

## 3. הגדרות (3 קבצים)

| קובץ | מחלקה | מה בפנים |
|------|-------|----------|
| `VCT.json` | `VCTSettings` | `Tunnels[]` (TCP מאזין, סריאלי, ומכשיר רשת שהשרת מתחבר אליו — `TcpClientAddress`), `DeviceSettings[]` (סוג זיהוי, timeouts), `WebSocketListenPrefix` |
| `ComServerSettings.json` | `ComServerSettings` | `Modules[]` — אילו `IBLCore` להעלות (reflection), ו-`IP2Scan` (IP→מזהה מאסטר) |
| `HydraBL_Settings.json` | `HardwareBL_Settings` | הגדרות פר-סוג-מכשיר: ערוצים, קצב, חיישן, ו-`Masters[]` |

**מאסטרים:** מזהי תקן ייחוס שנטענים מ-SQL דרך `CalibrationRepository.InitMasters` ומחילים
עקומת תיקון על הקריאה. ראה `docs/PLAN-masters-and-reorg.md`.

---

## 4. הוספת מכשיר חדש — המתכון

הרשימה המלאה, עם המלכודת שבכל קובץ והסיבה לה, היא ה-skill
`.claude/skills/bringing-up-an-instrument/SKILL.md` ("The touch-list, in order"). כאן — הסדר והקבצים.
הדוגמה המעובדת: GW Instek DAQ-9600 — PR #76 (זיהוי, BL, הגדרות, מתקין, USB) ו-PR #87 (רשת).
**יחידה נוספת מדגם שכבר נתמך לא דורשת קוד** — רק שלבים 6 ו-9.

1. **זיהוי** — `VCT.Core/Device/HardwareDeviceHost.cs`: פונקציית `IsXxx` (יצרן **וגם** דגם, בלי תלות
   ברישיות, בלי רווחים/מקפים/קווים תחתונים) וענף ב-`handlePacket` **מעל** הענפים הכלליים לפי יצרן
   (`FLUKE`, `HEWLETT`, `TAU`, `TTI`, `Instek`). לעולם לא אחרי ענף ה-Datron האחרון, שתובע כל תשובה
   שמכילה `9100`. כשיש במעבדה כמה יחידות — המספר הסידורי בתוך ה-SN (`Daq9600Sn`), אחרת שתי יחידות
   חולקות BL אחד.
2. **פקטות** — `HydraProtocolHelper`, רק אם צריך. ⚠️ `LogsResponse` בוחר מפענח לפי מחרוזת שהפקודה
   **מכילה** (`MEAS`, `DATA`, `READ`...) — בחר איות פקודה בהתאם.
3. **משפחת הגדרות** — `VCT.Common/Settings/HardwareBL_Settings.cs`: המאפיין, הבנאי,
   `CreateDefaultSettings()`, `ResolveFamilyBySN` (מעל טוקנים רחבים יותר), `Families()`. ⚠️ תחנה
   משודרגת שומרת את `HydraBL_Settings.json` שלה, ולכן המשפחה החדשה מגיעה אליה **ריקה** — ה-BL ממלא
   את החסר מברירות המחדל (`Daq9600BL.FillMissingFromDefaults`).
4. **BL core ו-BL** — `ComServerBL/BLCore/.../XxxBLCore.cs` (`DeviceIdToken`, `CreateDeviceBL` /
   `CreateDeviceBL(sn)`), `Device/.../XxxBL.cs` (`SettingsFamily`, `RegisterActiveFamily`), פענוח טהור
   ב-`XxxReadings.cs`, ושלוש שורות `<Compile Include>` ב-`ComServer.BL.csproj`. Sessions חדשים —
   רק אם הפרוטוקול לא מתאים לקיימים.
5. **מתקין** — המודול ב-`Installer/assets/Settings/ComServerSettings.json` **וגם**
   ב-`ComServerSettings.ModulesAddedOnUpgrade` (Setup מעתיק את הקובץ `onlyifdoesntexist`, כך שתחנה
   משודרגת לא רואה אותו); המשפחה ב-`Installer/assets/Settings/HydraBL_Settings.json`.
6. **תעבורה** — סריאלי, GPIB ו-USB (VISA) מתגלים לבד. **רשת לא מתגלה**: התחנה מתחברת לכתובת
   (`IP:port`) שב-`MeasurementDevices.IP`, ללוגרים שההגדרה שלהם נשמרה אחרונה באפליקציה על המחשב הזה (`dbo.LoggerLastStation`, MBA-1071), דרך
   `TcpInstrumentCom`; tunnel ידני ב-`VCT.json` עם `TcpClientAddress` + `TcpClientPort` עדיין עובד.
   הפורט הוא זה שמתפריט המכשיר (DAQ-9600: 3490, לא 5025). לעולם לא פורט ה-Telnet.
7. **לוגרים** — `ChannelCertificates` / `ChannelDisconnects` לתעודה ולניתוק פר ערוץ, והמשפחה
   ב-`ChannelMasterFamilies`.
8. **בדיקות ותיעוד** — בדיקות על תשובות שנלכדו מהמכשיר ב-`VCT.Core.Tests`; ו-`protocol.md` תחת
   `docs/devices/electronics/<שם>/` או `docs/devices/temperature/<שם>/` (תבנית: `docs/devices/_template/`)
   עם לכידה חיה וכותרת סטטוס שאומרת מה אומת ומה **לא**.
9. **רשומות** — לפי הרשימה של MBA-1071: שורה ב-`MeasurementDevices` ב-STAGE וב-PROD עם הכתובת,
   כתובת קבועה מהרשימה של IT, ושורה בכרטיס.

> התיקיות הן **ארגוניות בלבד**: ה-namespaces נשארו `...HydraDevices.BLCore` ו-`...HydraDevices.Device`
> בלי רמה נוספת, ולכן ה-`TypeName` שרשום ב-`ComServerSettings.Modules` לא משתנה כשמעבירים קובץ
> בין התיקיות. הפרויקט מונה קבצים אחד-אחד (`<Compile Include>`), אז **כל העברה חייבת לעדכן
> את `ComServer.BL.csproj`** — אחרת הקובץ פשוט לא ייכלל בבנייה.

דוגמאות מלאות ומאומתות מקצה לקצה: `docs/devices/temperature/GW-Instek-DAQ-9600/protocol.md` (לוגר,
USB ורשת) ו-`docs/devices/temperature/Agilent-34401A/protocol.md`.

---

## 5. דיבוג — מאיפה להתחיל

| תסמין | לבדוק |
|-------|-------|
| המכשיר לא מזוהה | הגיעה תשובת `*IDN?`? האם השרשרת ב-`handlePacket` מכסה אותה? `IdentificationType` נכון? |
| זוהה אך אין מדידות | האם `IBLCore` תבע אותו (התאמת SN)? האם המודול רשום ב-`ComServerSettings.Modules`? |
| מדד ואז נעצר | ה-session תקוע — `LastRequest` לא התנקה. בדוק את ה-timeout ואת לוג ה-session. |
| סריאלי לא מגיב | baud/handshake. מכשירי SCPI (34401A) דורשים DTR/DSR, **לא** XON/XOFF. |
| אין נתונים ב-app | `BroadcastToWebSockets` רץ? ה-`NEXT_PUBLIC_WEBSOCKET_URL` תואם ל-`WebSocketListenPrefix`? |

הרצה מקומית: `.\scripts\Start-Calibration-Stack.ps1 -BuildServer`, או ה-GUI
(`ComServer.Hosts.GUIMonitor`) שמאפשר גם מצב סריאלי בלי לפתוח פורטי TCP.
