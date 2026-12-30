using System;
using System.Collections.Generic;
using System.Data.Common;
using System.Linq;
using System.Text;
using System.Threading.Tasks;

namespace Maba.DAL.BaseDAL
{
    public class BaseConnector : IDisposable
    {
        #region public properties

        public BaseDALConnector Connector { get; private set; }
        public bool ThrowExceptions
        {
            get
            {
                if (this.Connector != null)
                {
                    return this.Connector.ThrowExceptions;
                }

                return false;
            }
            set
            {
                if (this.Connector != null) 
                {
                    this.Connector.ThrowExceptions = value;
                }
            }
        }

        #endregion

        #region ctor (s)

        private BaseConnector()
        {
            ThrowExceptions = true;
        }

        //public BaseConnector(Connection connection)
        //    : this()
        //{
        //    Connector = BaseDALConnector.Create(connection.ProviderName, connection.ConnectionString);
        //}

        //public BaseConnector(string providerName, string stringConnection)
        //    : this()
        //{
        //    Connector = BaseDALConnector.Create(providerName, stringConnection);
        //}

        /// <summary>
        /// MBA-1079: a process with no such connection string gets no <see cref="Connector"/> (null) instead of a
        /// NullReferenceException: a calibration station in relay mode has no connection string at all and reads through
        /// <see cref="StationAppReader"/>.
        /// </summary>
        public BaseConnector(string stringConnectionSectionName)
            : this()
        {
            var settings = System.Configuration.ConfigurationManager.ConnectionStrings[stringConnectionSectionName];
            Connector = string.IsNullOrWhiteSpace(settings?.ConnectionString)
                ? null
                : BaseDALConnector.Create(stringConnectionSectionName);
        }

        #endregion

        #region IDisposable

        public virtual void Dispose()
        {
            if (Connector != null && !Connector.IsDisposed)
            {
                Connector.Dispose();
            }
        }

        #endregion
    }
}
