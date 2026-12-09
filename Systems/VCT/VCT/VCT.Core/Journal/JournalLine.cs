using System;
using System.Text;

namespace Maba.VCT.Core.Journal
{
    /// <summary>
    /// MBA-1012: how one journal line carries its own checksum.
    ///
    /// A sample line is a JSON array whose last element is the CRC32 (8 lower-case hex digits) of
    /// everything before it:  <c>[1,0,3,"2026-12-08T09:14:03",null,1,[21.5,null],{"2":"D"},"0a1b2c3d"]</c>.
    /// An event line is a JSON object whose last member is that checksum:
    /// <c>{"seq":2,"pc":"...","type":"ScanConfig","data":{...},"crc":"0a1b2c3d"}</c>.
    ///
    /// The checksum covers the exact text written (the prefix before <c>,"</c>), so verifying never
    /// re-serialises anything and is not affected by how a number happens to be formatted. A line
    /// cut by a power loss fails it, and is dropped when the journal is opened again.
    /// </summary>
    internal static class JournalLine
    {
        private const string ArraySuffixStart = ",\"";
        private const string ObjectSuffixStart = ",\"crc\":\"";
        private const int CrcHexLength = 8;

        /// <summary><paramref name="arrayPrefix"/> is the array text without its closing bracket.</summary>
        public static string SealArray(string arrayPrefix)
        {
            return arrayPrefix + ArraySuffixStart + Hex(arrayPrefix) + "\"]";
        }

        /// <summary><paramref name="objectPrefix"/> is the object text without its closing brace.</summary>
        public static string SealObject(string objectPrefix)
        {
            return objectPrefix + ObjectSuffixStart + Hex(objectPrefix) + "\"}";
        }

        /// <summary>
        /// Returns the line without its checksum, ready to parse, or null when the line is not
        /// complete or its checksum does not match.
        /// </summary>
        public static string Verify(string line)
        {
            if (string.IsNullOrEmpty(line))
            {
                return null;
            }

            if (line[0] == '[')
            {
                // ...,"xxxxxxxx"]
                int tail = ArraySuffixStart.Length + CrcHexLength + 2;
                if (line.Length < tail + 1 || !line.EndsWith("\"]", StringComparison.Ordinal))
                {
                    return null;
                }
                string prefix = line.Substring(0, line.Length - tail);
                if (string.CompareOrdinal(line, prefix.Length, ArraySuffixStart, 0, ArraySuffixStart.Length) != 0)
                {
                    return null;
                }
                string crc = line.Substring(prefix.Length + ArraySuffixStart.Length, CrcHexLength);
                return crc == Hex(prefix) ? prefix + "]" : null;
            }

            if (line[0] == '{')
            {
                // ...,"crc":"xxxxxxxx"}
                int tail = ObjectSuffixStart.Length + CrcHexLength + 2;
                if (line.Length < tail + 1 || !line.EndsWith("\"}", StringComparison.Ordinal))
                {
                    return null;
                }
                string prefix = line.Substring(0, line.Length - tail);
                if (string.CompareOrdinal(line, prefix.Length, ObjectSuffixStart, 0, ObjectSuffixStart.Length) != 0)
                {
                    return null;
                }
                string crc = line.Substring(prefix.Length + ObjectSuffixStart.Length, CrcHexLength);
                return crc == Hex(prefix) ? prefix + "}" : null;
            }

            return null;
        }

        private static string Hex(string text)
        {
            return Crc32.Compute(Encoding.UTF8.GetBytes(text)).ToString("x8");
        }
    }

    /// <summary>CRC-32 (IEEE 802.3, the zip/PNG polynomial). .NET Framework 4.8 has none built in.</summary>
    internal static class Crc32
    {
        private static readonly uint[] Table = BuildTable();

        private static uint[] BuildTable()
        {
            var table = new uint[256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int k = 0; k < 8; k++)
                {
                    c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1;
                }
                table[i] = c;
            }
            return table;
        }

        public static uint Compute(byte[] data)
        {
            uint crc = 0xFFFFFFFFu;
            foreach (var b in data)
            {
                crc = Table[(crc ^ b) & 0xFF] ^ (crc >> 8);
            }
            return crc ^ 0xFFFFFFFFu;
        }
    }
}
