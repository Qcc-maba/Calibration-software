using System;
using System.Configuration;
using System.Data.SqlClient;
using System.Reflection;

namespace Maba.VCT.Core.Journal
{
    /// <summary>
    /// MBA-1012 6c-2 (Jira 38973): which database this station works against, and the STAGE/PROD switch.
    /// <para>
    /// A station installer is built for one database: <c>REMOTE_DATABASE_URL</c> in the .exe.config (PROD). A test
    /// build (<c>Build-Station-Installer.ps1 -IncludeStage</c>) also ships <c>REMOTE_DATABASE_URL_STAGE</c>; with
    /// <c>MABA_DB_TARGET=STAGE</c> in the environment, <see cref="Apply()"/> points <c>REMOTE_DATABASE_URL</c> at it
    /// for this run, before anything reads it - the web app's launcher (start-webapp.ps1) reads the same variable,
    /// so both halves of the station use the same database. Production stations have no STAGE entry and stay on PROD.
    /// </para>
    /// </summary>
    public static class StationDatabase
    {
        public const string TargetVariable = "MABA_DB_TARGET";
        public const string MainName = "REMOTE_DATABASE_URL";
        public const string StageName = "REMOTE_DATABASE_URL_STAGE";
        public const string Prod = "PROD";
        public const string Stage = "STAGE";

        /// <summary>
        /// MABA_DB_TARGET (upper case), or null. Review of #135: a Windows service inherits the environment the Service
        /// Control Manager had at boot, so a later <c>setx /M</c> would reach it only after a reboot - as a service the
        /// machine value (read from the registry, current) decides, also when it was removed. A console run takes its
        /// own process value first, as a developer sets it.
        /// </summary>
        public static string RequestedTarget(Func<string, string> environment = null)
        {
            string value;
            if (environment != null) value = environment(TargetVariable);
            else if (!Environment.UserInteractive) value = Environment.GetEnvironmentVariable(TargetVariable, EnvironmentVariableTarget.Machine);
            else
            {
                value = Environment.GetEnvironmentVariable(TargetVariable)
                        ?? Environment.GetEnvironmentVariable(TargetVariable, EnvironmentVariableTarget.Machine);
            }
            return string.IsNullOrWhiteSpace(value) ? null : value.Trim().ToUpperInvariant();
        }

        /// <summary>Applies the switch to the process's own connection strings. Returns the line to log.</summary>
        public static string Apply()
        {
            return Apply(ConfigurationManager.ConnectionStrings, null);
        }

        /// <summary>
        /// With MABA_DB_TARGET=STAGE and a <see cref="StageName"/> entry, <see cref="MainName"/> takes its connection
        /// string. STAGE asked for without the entry (a production build) stays on what the build set - and says so.
        /// Returns the line to log; it never contains a connection string.
        /// </summary>
        public static string Apply(ConnectionStringSettingsCollection settings, Func<string, string> environment)
        {
            var requested = RequestedTarget(environment);
            var main = settings[MainName];
            if (Maba.DAL.BaseDAL.StationAppReader.IsActiveFor(settings) && string.IsNullOrWhiteSpace(settings[StageName]?.ConnectionString))
            {
                // MBA-1079: relay mode - no connection string at all; the station app reaches the database MABA_DB_TARGET names
                return "[STARTUP] Database: " + TargetWithoutConnection(environment) +
                       " through the station app (no connection string - relay mode)";
            }
            if (!string.Equals(requested, Stage, StringComparison.Ordinal))
            {
                return "[STARTUP] Database: " + (TargetOf(main?.ConnectionString) ?? "unknown") + " (as built)";
            }
            var stage = settings[StageName];
            if (stage == null || string.IsNullOrWhiteSpace(stage.ConnectionString))
            {
                return "[STARTUP] ERROR: " + TargetVariable + "=STAGE, but this build has no " + StageName +
                       " (only a test build has it); staying on " + (TargetOf(main?.ConnectionString) ?? "the built database");
            }
            if (main == null)
            {
                settings.Add(new ConnectionStringSettings(MainName, stage.ConnectionString, stage.ProviderName));
            }
            else
            {
                // ConfigurationManager hands out read-only elements; this run's copy is re-pointed, the file is not touched
                typeof(ConfigurationElement).GetField("_bReadOnly", BindingFlags.Instance | BindingFlags.NonPublic)?.SetValue(main, false);
                main.ConnectionString = stage.ConnectionString;
            }
            return "[STARTUP] Database: STAGE (" + TargetVariable + "=STAGE, " + StageName + ")";
        }

        /// <summary>
        /// MBA-1079: the database of a station in relay mode, which has no connection string to read it from. Its launcher
        /// chose it in MABA_DB_TARGET, as it chose the web app's relay (MABA_RELAY_URL_STAGE / _PROD): STAGE when that says
        /// STAGE, PROD otherwise - the same default as an installer built for PROD.
        /// </summary>
        public static string TargetWithoutConnection(Func<string, string> environment = null)
        {
            return string.Equals(RequestedTarget(environment), Stage, StringComparison.Ordinal) ? Stage : Prod;
        }

        /// <summary>PROD when the connection's database name says Prod (CalibratorProd), STAGE for any other name, null when there is none.</summary>
        public static string TargetOf(string connectionString)
        {
            if (string.IsNullOrWhiteSpace(connectionString)) return null;
            string database;
            try
            {
                database = new SqlConnectionStringBuilder(connectionString).InitialCatalog;
            }
            catch (ArgumentException)
            {
                return null;
            }
            if (string.IsNullOrWhiteSpace(database)) return null;
            return database.IndexOf("prod", StringComparison.OrdinalIgnoreCase) >= 0 ? Prod : Stage;
        }
    }
}
