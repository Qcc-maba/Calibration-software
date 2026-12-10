# DBA — סביבת בדיקות לוקלית (Docker · SQL Server 2022)

מקבילה לוקלית ובטוחה ל-"CalibratorTest" מ-[MIGRATION-AND-FIX-PLAN.md](../MIGRATION-AND-FIX-PLAN.md) §3.1.
מריצה SQL Server 2022 בקונטיינר, **מנותקת מהייצור** (אין ג'ובים, אין מייל, אין linked server לייצור,
אין סיכון לכתיבה חזרה ל-`amaba`).

## דרישות
- Docker Desktop (Linux containers) — קיים אצלך (v29.4.1).
- **גיבוי** `CalibratorProd*.bak` (אופציונלי אך מומלץ) — בלעדיו נוצר shell ריק בלבד.

## הרצה
```powershell
# מהתיקייה DBA/docker
# (אופציונלי) שים גיבוי כדי לשחזר אוטומטית:
#   copy \path\CalibratorProd.bak .\backup\
docker compose --env-file ..\.env up -d      # סיסמת SA מ-DBA/.env (MSSQL_SA_PASSWORD)
docker compose logs -f init                   # לעקוב אחרי האתחול (restore/bootstrap/safety)
```
- אם אין `.env`: משתמש בסיסמת ברירת מחדל **לפיתוח בלבד** (`Dev_Calib_2026!`).
- חיבור: `localhost,14330` · DB `CalibratorTest` · login `calib_test` (לא sa, לא db_owner).

```powershell
docker compose down       # עצירה (שומר נתונים)
docker compose down -v    # עצירה + מחיקת ה-DB
```

## מה קורה באתחול (`init/entrypoint.sh`)
1. ממתין ש-SQL Server מוכן.
2. אם יש `backup/*.bak` → **RESTORE** כ-`CalibratorTest` (עם MOVE דינמי לפי שמות הקבצים בגיבוי).
   אחרת → **shell ריק** (DB + סכימות `dbo`/`stg`/`etl`).
3. **פעולות בטיחות** (`10_safety.sql`): יוצר login מוגבל `calib_test` (ואחרי restore מחבר מחדש את
   ה-user היתום שהגיע עם הגיבוי), מערבל **כל** עמודת אימייל בכל הסכימות - `dbo.Users`,
   `dbo.CustomerContacts`, טבלאות ה-`stg` והלוגים - ומנתק כל linked server.
   - כל כתובת מקורית הופכת לכתובת אחת קבועה, זהה בכל הטבלאות: `m<hash>@example.test`. מה שמשותף
     בייצור נשאר משותף (איש קשר של כמה לקוחות עדיין רואה את כולם בפורטל, ושורות ה-`stg` עדיין
     תואמות ל-`dbo.CustomerContacts`, כך שסנכרון לא דורס כלום).
   - עמודה צרה מ-30 תווים מקבלת `n@example.test`. עמודה שאי אפשר לערבל (צרה מדי, או טבלה
     system-versioned) לא עוצרת את השאר: היא מדווחת כשגיאה בסוף, וה-init מסתיים בכישלון.
   - כדי להיכנס לפורטל כאיש קשר, שולפים את הכתובת שלו:
     `SELECT CustomerContactEmail FROM dbo.CustomerContacts WHERE CustomerContactId = <id>`
   - **פעולות הבטיחות רצות בכל `docker compose up`**, לא רק בפעם הראשונה (הן אידמפוטנטיות). כך גם
     volume שהוקם בגרסה ישנה, או אתחול שנכשל באמצע, מערבלים את מה שנשאר בהפעלה הבאה.
4. מחיל את תשתית הלוגים `DBA/sql/03_etl_logging_framework.sql` בכל הפעלה שבה הטבלה
   `etl.SyncRunLog` עדיין לא קיימת (כך אתחול ראשון שנכשל מקבל אותה בהפעלה הבאה - אין להריץ ידנית).
   כשפעולות הבטיחות מסתיימות בשגיאה (עמודה שלא עורבלה), שלב זה מחכה עד שהעמודות שדווחו מתוקנות.

## קריאת מיילים מקומית — Mailpit
ה-compose מריץ גם **Mailpit**: שרת SMTP שתופס כל מייל ולא מעביר אותו הלאה.
- SMTP: `localhost:1025` (ללא TLS וללא סיסמה, מאזין רק ל-loopback) · ממשק: http://localhost:8025
- רק Mailpit, בלי ה-DB: `docker compose up -d mailpit`
- ה-API של הפורטל (`Systems/CustomerPortalApi`) ב-Development: ב-`appsettings.Development.json`
  להגדיר `Smtp` עם `"Host": "localhost"`, `"Port": 1025`, `"LocalCatcher": true` ו-`From` כלשהו
  (`User`/`Password` ריקים). קוד הכניסה מופיע ב-Mailpit, ולא נשלח לאף אחד.
  השירות מסרב לעלות עם `LocalCatcher` מחוץ ל-Development או מול host שאינו loopback.

## אחרי ההרצה — הצעדים מהתוכנית
- `sql/01_fix_MergeOrdersData.sql` ו-`sql/02_usp_SyncHealthCheck.sql` דורשים את טבלאות הבסיס
  (כלומר restore מגיבוי). הרץ אותם מול `CalibratorTest` ואמת מול §2 בתוכנית.
- **מדד ההכרעה (§2.3):** להשוות ספירת שורות של ה-view עם חלון 90 יום מול הקיים.

> `backup/*.bak` ו-volume הנתונים אינם נכנסים ל-git.
