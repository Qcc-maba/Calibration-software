/**
 * Calendar days without the machine's time zone (MBA-1020).
 *
 * Priority stores Israel local time, and this dashboard runs on a server and in browsers whose zone we
 * do not want to depend on. A "day" here is always 'yyyy-mm-dd' text; a Date is built from it only at
 * the boundary that needs one.
 */

const ISRAEL_TIME_ZONE = 'Asia/Jerusalem';

/** today's date in Israel, 'yyyy-mm-dd' (en-CA formats as ISO), whatever zone the code runs in */
export function israelToday(now: Date = new Date()): string {
  return new Intl.DateTimeFormat('en-CA', { timeZone: ISRAEL_TIME_ZONE, year: 'numeric', month: '2-digit', day: '2-digit' }).format(now);
}

/** the current year in Israel */
export function israelYear(now: Date = new Date()): number {
  return Number(israelToday(now).slice(0, 4));
}

/**
 * A day as the Date the mssql driver should send for Priority's local wall clock. The driver sends a
 * Date's UTC fields (useUTC, its default), so the Date is built from UTC parts: '2026-12-29' becomes
 * 2026-12-29 00:00:00 on Priority's side, on any machine. (A local-midnight Date reached Priority as
 * 22:00 or 21:00 of the day before on a server in Israel.)
 */
export function dayToSqlDate(iso: string, endOfDay = false): Date {
  const [y, m, d] = iso.split('-').map(Number);
  return endOfDay ? new Date(Date.UTC(y, m - 1, d, 23, 59, 59, 997)) : new Date(Date.UTC(y, m - 1, d));
}

/** the local calendar day of a Date the code built from local parts (e.g. parsed 'dd/mm/yyyy'), 'yyyy-mm-dd' */
export function localDay(date: Date): string {
  const p = (n: number) => String(n).padStart(2, '0');
  return `${date.getFullYear()}-${p(date.getMonth() + 1)}-${p(date.getDate())}`;
}
