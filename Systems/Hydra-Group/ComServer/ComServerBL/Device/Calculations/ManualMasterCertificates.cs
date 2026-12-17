using System.Collections.Generic;
using System.Linq;
using ComServerBL.Hydra2.DAL.Calibration;
using Newtonsoft.Json.Linq;

namespace Maba.VCT.CommServer.BL.HydraDevices.Device.Calculations
{
    /// <summary>
    /// MBA-634: a Master Instrument's certificate for manual chamber readings, which have no logger and so no BL
    /// to load it. The host hands <see cref="Load"/> to VCT.Core (<c>ServerCore.ManualCertificateSource</c>), which
    /// journals the rows and corrects each typed reading with them, as it does for a logger's sensor.
    /// </summary>
    public static class ManualMasterCertificates
    {
        /// <summary>Hands <see cref="Load"/> to VCT.Core. Called once by the host, at start-up.</summary>
        public static void Register()
        {
            Maba.VCT.Core.ServerCore.ManualCertificateSource = Load;
        }

        /// <summary>
        /// The certificate rows of <paramref name="mabaId"/> as the journal keeps them -
        /// <c>[[temperature, deviation, humidity], ...]</c>, the same shape the loggers journal (Hydra2DeviceBL).
        /// Empty when the database answers that it has none on file; null when it could not be read.
        /// </summary>
        public static JArray Load(string mabaId)
        {
            var repository = new CalibrationRepository();
            repository.InitMasters(new List<string> { mabaId }).GetAwaiter().GetResult();
            var rows = repository.GetCorrectionValues(mabaId);
            if (rows == null || rows.Count == 0)
            {
                return repository.IsKnownToHaveNoCorrections(mabaId) ? new JArray() : null;
            }
            return new JArray(rows.Select(r => new JArray(r.TemperatureValue, r.Deviation, r.HumidityValue)));
        }
    }
}
