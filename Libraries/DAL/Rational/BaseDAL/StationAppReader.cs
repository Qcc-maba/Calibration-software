using System;
using System.Collections;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.Common;
using System.Globalization;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

namespace Maba.DAL.BaseDAL
{
    /// <summary>
    /// MBA-1079: a calibration station out of the office cannot reach the database (it accepts whitelisted addresses
    /// only), so a station in relay mode has no SQL connection string at all. VCT's reference reads - certificates,
    /// this station's network loggers, a logger's saved setup - then go to the station's own web app
    /// (<c>POST {StationAppUrl}/api/station/read</c>), which passes them to the Vercel deployment with the signed-in
    /// calibrator's session. The app answers a table, <c>{columns:[{name,type}], rows:[[...]]}</c>, which comes back here
    /// as a <see cref="DbDataReader"/> (a <see cref="DataTable"/>'s), so the code that read SQL reads it unchanged.
    /// <para>
    /// Relay mode is the absence of a connection string (<c>KyulanSyncDB</c> and <c>REMOTE_DATABASE_URL</c>): taking the
    /// database password off a station is what switches it on. A station that has one keeps reading SQL directly.
    /// </para>
    /// </summary>
    public static class StationAppReader
    {
        public const string UrlSetting = "StationAppUrl";
        public const string DefaultUrl = "http://localhost:3000";
        public const string ReadPath = "/api/station/read";
        public static readonly string[] ConnectionNames = { "KyulanSyncDB", "REMOTE_DATABASE_URL" };

        /// <summary>A read waits at most this long unless the caller says otherwise (the app allows Vercel 70 s).</summary>
        public static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(75);

        private static readonly HttpClient Http = new HttpClient { Timeout = Timeout.InfiniteTimeSpan };

        /// <summary>Whether this process reads through the station app: it has no SQL connection string.</summary>
        public static bool IsActive => IsActiveFor(ConfigurationManager.ConnectionStrings);

        /// <summary>Whether a process with these connection strings reads through the station app.</summary>
        public static bool IsActiveFor(ConnectionStringSettingsCollection settings)
        {
            foreach (var name in ConnectionNames)
            {
                if (!string.IsNullOrWhiteSpace(settings?[name]?.ConnectionString)) return false;
            }
            return true;
        }

        /// <summary>The station app's address: the <c>StationAppUrl</c> app setting, else http://localhost:3000.</summary>
        public static string BaseUrl
        {
            get
            {
                var configured = ConfigurationManager.AppSettings[UrlSetting];
                return (string.IsNullOrWhiteSpace(configured) ? DefaultUrl : configured.Trim()).TrimEnd('/');
            }
        }

        /// <summary>One read, waited for. Throws <see cref="StationAppReadException"/> when it is not answered.</summary>
        public static DbDataReader Read(string name, IDictionary<string, object> parameters, TimeSpan? timeout = null)
        {
            return ReadAsync(name, parameters, timeout).ConfigureAwait(false).GetAwaiter().GetResult();
        }

        /// <summary>
        /// One read: <paramref name="name"/> is one of the app's station reads (certificate, sensorCoefficients,
        /// stationNetworkLoggers, loggerByMabaId, sensorsConfiguredByCalibrator), with its parameters.
        /// </summary>
        /// <exception cref="StationAppReadException">
        /// The app could not be reached, or answered an error: 503 when nobody has signed in on the station since it
        /// started, or the server cannot be reached; 401 when the session was refused. Callers treat it as a failed
        /// read (never as "no rows"), exactly as they treat a SQL error.
        /// </exception>
        public static async Task<DbDataReader> ReadAsync(
            string name, IDictionary<string, object> parameters, TimeSpan? timeout = null, string baseUrl = null)
        {
            baseUrl = (baseUrl ?? BaseUrl).TrimEnd('/');
            var body = new Dictionary<string, object>();
            if (parameters != null)
            {
                foreach (var pair in parameters) body[pair.Key] = pair.Value;
            }
            body["name"] = name;

            string text;
            int status;
            try
            {
                using (var cancel = new CancellationTokenSource(timeout ?? DefaultTimeout))
                using (var content = new StringContent(NewSerializer().Serialize(body), Encoding.UTF8, "application/json"))
                using (var response = await Http.PostAsync(baseUrl + ReadPath, content, cancel.Token).ConfigureAwait(false))
                {
                    status = (int)response.StatusCode;
                    text = await response.Content.ReadAsStringAsync().ConfigureAwait(false);
                }
            }
            catch (Exception ex) when (ex is HttpRequestException || ex is OperationCanceledException)
            {
                throw new StationAppReadException(0, name, "the station app at " + baseUrl + " did not answer: " + Innermost(ex).Message);
            }

            if (status != 200)
            {
                throw new StationAppReadException(status, name, ErrorOf(text) ?? ("HTTP " + status));
            }

            return ParseTable(text).CreateDataReader();
        }

        /// <summary>
        /// The app's table as a <see cref="DataTable"/>: column types as the readers expect them (GetInt32 needs an
        /// int column), an empty result keeping its columns.
        /// </summary>
        public static DataTable ParseTable(string json)
        {
            var root = NewSerializer().DeserializeObject(json) as Dictionary<string, object>;
            if (root == null || !(root.TryGetValue("columns", out var columnsValue) && columnsValue is IEnumerable columns))
            {
                throw new FormatException("not a station read table");
            }

            var table = new DataTable("StationRead") { Locale = CultureInfo.InvariantCulture };
            var types = new List<string>();
            foreach (var item in columns)
            {
                var column = item as Dictionary<string, object>;
                var columnName = column != null && column.TryGetValue("name", out var n) ? n as string : null;
                if (string.IsNullOrEmpty(columnName)) throw new FormatException("a column without a name");
                var type = column.TryGetValue("type", out var t) ? (t as string ?? "string") : "string";
                table.Columns.Add(columnName, ClrTypeOf(type));
                types.Add(type);
            }

            if (root.TryGetValue("rows", out var rowsValue) && rowsValue is IEnumerable rows)
            {
                foreach (var rowValue in rows)
                {
                    var cells = new List<object>();
                    foreach (var cell in (IEnumerable)rowValue) cells.Add(cell);
                    if (cells.Count != types.Count) throw new FormatException("a row with " + cells.Count + " cells for " + types.Count + " columns");

                    var row = table.NewRow();
                    for (var i = 0; i < types.Count; i++)
                    {
                        row[i] = ToClr(cells[i], types[i]);
                    }
                    table.Rows.Add(row);
                }
            }

            return table;
        }

        private static Type ClrTypeOf(string type)
        {
            switch (type)
            {
                case "int": return typeof(int);
                case "float": return typeof(double);
                case "bool": return typeof(bool);
                case "datetime": return typeof(DateTime);
                default: return typeof(string);
            }
        }

        private static object ToClr(object cell, string type)
        {
            if (cell == null) return DBNull.Value;
            var invariant = CultureInfo.InvariantCulture;
            switch (type)
            {
                case "int": return Convert.ToInt32(cell, invariant);
                case "float": return Convert.ToDouble(cell, invariant);
                case "bool": return Convert.ToBoolean(cell, invariant);
                case "datetime": return DateTime.Parse(Convert.ToString(cell, invariant), invariant, DateTimeStyles.RoundtripKind);
                default: return Convert.ToString(cell, invariant);
            }
        }

        private static string ErrorOf(string text)
        {
            try
            {
                return (NewSerializer().DeserializeObject(text) as Dictionary<string, object>)?["error"] as string;
            }
            catch
            {
                return null;
            }
        }

        private static Exception Innermost(Exception ex)
        {
            while (ex.InnerException != null) ex = ex.InnerException;
            return ex;
        }

        private static JavaScriptSerializer NewSerializer()
        {
            return new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
        }
    }

    /// <summary>MBA-1079: a station read the app did not answer. <see cref="Status"/> 0 = no answer at all.</summary>
    public class StationAppReadException : Exception
    {
        public int Status { get; }
        public string ReadName { get; }

        public StationAppReadException(int status, string readName, string message)
            : base("station read '" + readName + "': " + message)
        {
            Status = status;
            ReadName = readName;
        }
    }
}
