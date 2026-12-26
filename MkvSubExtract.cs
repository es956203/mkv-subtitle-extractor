// MKV subtitle extractor core. Pure .NET Framework, no external tools needed.
// Supports: SRT (S_TEXT/UTF8), ASS/SSA, WebVTT, PGS (.sup), VobSub (.idx/.sub)
using System;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Collections.Generic;

namespace MkvSub
{
    public static class Dpi
    {
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        public static extern bool SetProcessDPIAware();
    }

    public class TrackInfo
    {
        public long Number;
        public int Type;
        public string Codec = "";
        public string Language = "eng";   // Matroska default
        public string LanguageIetf = "";
        public string Name = "";
        public bool IsDefault = true;
        public bool IsForced = false;
        public byte[] CodecPrivate;
        public long DefaultDuration;       // ns
        public int CompAlgo = -1;          // -1 none, 0 zlib, 1 bzlib, 2 lzo, 3 header stripping
        public byte[] CompSettings;
        public long CompScope = 1;
        public bool Encrypted;

        public bool IsSubtitle { get { return Type == 0x11; } }

        public string Lang { get { return LanguageIetf.Length > 0 ? LanguageIetf : Language; } }

        // srt / ass / ssa / vtt / sup / vobsub, or "" if unsupported codec
        public string Kind
        {
            get
            {
                switch (Codec)
                {
                    case "S_TEXT/UTF8": case "S_TEXT/ASCII": return "srt";
                    case "S_TEXT/ASS": case "S_ASS": return "ass";
                    case "S_TEXT/SSA": case "S_SSA": return "ssa";
                    case "S_TEXT/WEBVTT": return "vtt";
                    case "S_HDMV/PGS": return "sup";
                    case "S_VOBSUB": return "vobsub";
                }
                return "";
            }
        }

        // null if extractable, otherwise a reason code
        public string Problem
        {
            get
            {
                if (Kind == "") return "codec";
                if (Encrypted) return "encrypted";
                if (CompAlgo == 1 || CompAlgo == 2) return "compression";
                return null;
            }
        }

        internal byte[] DecodeFrame(byte[] d)
        {
            if ((CompScope & 1) == 0) return d;
            return Decode(d);
        }

        internal byte[] Decode(byte[] d)
        {
            if (CompAlgo == 3 && CompSettings != null && CompSettings.Length > 0)
            {
                byte[] r = new byte[CompSettings.Length + d.Length];
                Buffer.BlockCopy(CompSettings, 0, r, 0, CompSettings.Length);
                Buffer.BlockCopy(d, 0, r, CompSettings.Length, d.Length);
                return r;
            }
            if (CompAlgo == 0 && d.Length > 2)
            {
                using (var ms = new MemoryStream(d, 2, d.Length - 2))
                using (var ds = new DeflateStream(ms, CompressionMode.Decompress))
                using (var o = new MemoryStream())
                {
                    ds.CopyTo(o);
                    return o.ToArray();
                }
            }
            return d;
        }

        internal string PrivateText()
        {
            if (CodecPrivate == null) return "";
            byte[] p = CodecPrivate;
            if ((CompScope & 2) != 0) p = Decode(p);
            return Ebml.Str(p);
        }
    }

    internal static class Ebml
    {
        public static long ReadId(Stream s)
        {
            int b = s.ReadByte();
            if (b < 0) return -1;
            int len = 1, mask = 0x80;
            while (len <= 4 && (b & mask) == 0) { len++; mask >>= 1; }
            if (len > 4) return -2;
            long v = b;
            for (int i = 1; i < len; i++)
            {
                int c = s.ReadByte();
                if (c < 0) return -1;
                v = (v << 8) | (uint)c;
            }
            return v;
        }

        // returns -1 for "unknown size", -2 for error/EOF
        public static long ReadSize(Stream s)
        {
            int b = s.ReadByte();
            if (b < 0) return -2;
            int len = 1, mask = 0x80;
            while (len <= 8 && (b & mask) == 0) { len++; mask >>= 1; }
            if (len > 8) return -2;
            long v = b & (mask - 1);
            bool allOnes = v == mask - 1;
            for (int i = 1; i < len; i++)
            {
                int c = s.ReadByte();
                if (c < 0) return -2;
                if (c != 0xFF) allOnes = false;
                v = (v << 8) | (uint)c;
            }
            return allOnes ? -1 : v;
        }

        public static byte[] ReadBytes(Stream s, long n)
        {
            if (n < 0 || n > int.MaxValue) throw new InvalidDataException("bad element size");
            byte[] b = new byte[n];
            int o = 0;
            while (o < n)
            {
                int r = s.Read(b, o, (int)(n - o));
                if (r <= 0) throw new EndOfStreamException();
                o += r;
            }
            return b;
        }

        public static long UInt(byte[] b)
        {
            long v = 0;
            foreach (byte x in b) v = (v << 8) | x;
            return v;
        }

        public static string Str(byte[] b)
        {
            int n = Array.IndexOf(b, (byte)0);
            if (n < 0) n = b.Length;
            return Encoding.UTF8.GetString(b, 0, n);
        }
    }

    public class MkvFile
    {
        public string Path;
        public long TimestampScale = 1000000;
        public List<TrackInfo> Tracks = new List<TrackInfo>();
        public long SegmentStart, SegmentEnd;

        public List<TrackInfo> SubtitleTracks
        {
            get { return Tracks.FindAll(t => t.IsSubtitle); }
        }

        public static MkvFile Open(string path)
        {
            var m = new MkvFile();
            m.Path = path;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 16))
            {
                long id = Ebml.ReadId(fs);
                if (id != 0x1A45DFA3) throw new InvalidDataException("NOT_MKV");
                long sz = Ebml.ReadSize(fs);
                fs.Seek(sz, SeekOrigin.Current);
                id = Ebml.ReadId(fs);
                sz = Ebml.ReadSize(fs);
                if (id != 0x18538067) throw new InvalidDataException("NOT_MKV");
                m.SegmentStart = fs.Position;
                m.SegmentEnd = sz < 0 ? fs.Length : Math.Min(fs.Length, fs.Position + sz);
                bool gotTracks = false;
                while (fs.Position < m.SegmentEnd)
                {
                    id = Ebml.ReadId(fs);
                    sz = Ebml.ReadSize(fs);
                    if (id < 0 || sz < -1) break;
                    if (id == 0x1F43B675 && gotTracks) break;
                    if (sz < 0) break;
                    long next = fs.Position + sz;
                    if (id == 0x1549A966) m.ParseInfo(fs, next);
                    else if (id == 0x1654AE6B) { m.ParseTracks(fs, next); gotTracks = true; }
                    fs.Position = next;
                }
                if (!gotTracks) throw new InvalidDataException("NO_TRACKS");
            }
            return m;
        }

        void ParseInfo(Stream s, long end)
        {
            while (s.Position < end)
            {
                long id = Ebml.ReadId(s), sz = Ebml.ReadSize(s);
                if (id < 0 || sz < 0) break;
                long next = s.Position + sz;
                if (id == 0x2AD7B1) TimestampScale = Ebml.UInt(Ebml.ReadBytes(s, sz));
                s.Position = next;
            }
        }

        void ParseTracks(Stream s, long end)
        {
            while (s.Position < end)
            {
                long id = Ebml.ReadId(s), sz = Ebml.ReadSize(s);
                if (id < 0 || sz < 0) break;
                long next = s.Position + sz;
                if (id == 0xAE) ParseEntry(s, next);
                s.Position = next;
            }
        }

        void ParseEntry(Stream s, long end)
        {
            var t = new TrackInfo();
            while (s.Position < end)
            {
                long id = Ebml.ReadId(s), sz = Ebml.ReadSize(s);
                if (id < 0 || sz < 0) break;
                long next = s.Position + sz;
                switch (id)
                {
                    case 0xD7: t.Number = Ebml.UInt(Ebml.ReadBytes(s, sz)); break;
                    case 0x83: t.Type = (int)Ebml.UInt(Ebml.ReadBytes(s, sz)); break;
                    case 0x86: t.Codec = Ebml.Str(Ebml.ReadBytes(s, sz)); break;
                    case 0x22B59C: t.Language = Ebml.Str(Ebml.ReadBytes(s, sz)); break;
                    case 0x22B59D: t.LanguageIetf = Ebml.Str(Ebml.ReadBytes(s, sz)); break;
                    case 0x536E: t.Name = Ebml.Str(Ebml.ReadBytes(s, sz)); break;
                    case 0x88: t.IsDefault = Ebml.UInt(Ebml.ReadBytes(s, sz)) != 0; break;
                    case 0x55AA: t.IsForced = Ebml.UInt(Ebml.ReadBytes(s, sz)) != 0; break;
                    case 0x63A2: t.CodecPrivate = Ebml.ReadBytes(s, sz); break;
                    case 0x23E383: t.DefaultDuration = Ebml.UInt(Ebml.ReadBytes(s, sz)); break;
                    case 0x6D80: ParseEncodings(s, next, t); break;
                }
                s.Position = next;
            }
            Tracks.Add(t);
        }

        void ParseEncodings(Stream s, long end, TrackInfo t)
        {
            while (s.Position < end)
            {
                long id = Ebml.ReadId(s), sz = Ebml.ReadSize(s);
                if (id < 0 || sz < 0) break;
                long next = s.Position + sz;
                if (id == 0x6240)
                {
                    while (s.Position < next)
                    {
                        long eid = Ebml.ReadId(s), esz = Ebml.ReadSize(s);
                        if (eid < 0 || esz < 0) break;
                        long enext = s.Position + esz;
                        if (eid == 0x5032) t.CompScope = Ebml.UInt(Ebml.ReadBytes(s, esz));
                        else if (eid == 0x5035) t.Encrypted = true;
                        else if (eid == 0x5034)
                        {
                            t.CompAlgo = 0;
                            while (s.Position < enext)
                            {
                                long cid = Ebml.ReadId(s), csz = Ebml.ReadSize(s);
                                if (cid < 0 || csz < 0) break;
                                long cnext = s.Position + csz;
                                if (cid == 0x4254) t.CompAlgo = (int)Ebml.UInt(Ebml.ReadBytes(s, csz));
                                else if (cid == 0x4255) t.CompSettings = Ebml.ReadBytes(s, csz);
                                s.Position = cnext;
                            }
                        }
                        s.Position = enext;
                    }
                }
                s.Position = next;
            }
        }
    }

    // ---------------------------------------------------------------- writers

    public abstract class SubWriter
    {
        public TrackInfo Track;
        public string OutBase;
        public int Count;
        public List<string> Files = new List<string>();

        public abstract void Frame(long startNs, long durNs, byte[] data);
        public abstract void Finish();
        public virtual void Abort()
        {
            foreach (var f in Files) { try { if (File.Exists(f)) File.Delete(f); } catch { } }
        }

        public static SubWriter Create(TrackInfo t, string outBase)
        {
            SubWriter w;
            switch (t.Kind)
            {
                case "srt": w = new SrtWriter(); break;
                case "ass": case "ssa": w = new AssWriter(); break;
                case "vtt": w = new VttWriter(); break;
                case "sup": w = new PgsWriter(); break;
                case "vobsub": w = new VobSubWriter(); break;
                default: throw new NotSupportedException(t.Codec);
            }
            w.Track = t;
            w.OutBase = outBase;
            w.Init();
            return w;
        }

        protected virtual void Init() { }

        protected static string Ts(long ns, string sep, int fracDigits)
        {
            if (ns < 0) ns = 0;
            long ms = ns / 1000000;
            string frac = fracDigits == 3 ? (ms % 1000).ToString("000") : (ms % 1000 / 10).ToString("00");
            return string.Format("{0:00}:{1:00}:{2:00}{3}{4}", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, sep, frac);
        }

        protected static string Nl(string s)
        {
            return s.Replace("\r\n", "\n").Replace("\r", "\n").Replace("\n", "\r\n");
        }
    }

    abstract class TextWriterBase : SubWriter
    {
        protected class Ev { public long Start, Dur; public string Text; public int Index; }
        protected List<Ev> Events = new List<Ev>();

        public override void Frame(long startNs, long durNs, byte[] data)
        {
            Events.Add(new Ev { Start = startNs, Dur = durNs, Text = Ebml.Str(data), Index = Events.Count });
            Count++;
        }

        protected void SortAndFillDurations()
        {
            Events.Sort((a, b) => a.Start != b.Start ? a.Start.CompareTo(b.Start) : a.Index.CompareTo(b.Index));
            for (int i = 0; i < Events.Count; i++)
            {
                var e = Events[i];
                if (e.Dur >= 0) continue;
                if (Track.DefaultDuration > 0) { e.Dur = Track.DefaultDuration; continue; }
                long d = -1;
                for (int j = i + 1; j < Events.Count; j++)
                    if (Events[j].Start > e.Start) { d = Events[j].Start - e.Start; break; }
                if (d <= 0) d = 3000000000L;
                if (d > 10000000000L) d = 5000000000L;
                e.Dur = d;
            }
        }
    }

    class SrtWriter : TextWriterBase
    {
        public override void Finish()
        {
            SortAndFillDurations();
            var sb = new StringBuilder();
            int n = 0;
            foreach (var e in Events)
            {
                string txt = Nl(e.Text).TrimEnd();
                if (txt.Length == 0) continue;
                n++;
                sb.Append(n).Append("\r\n")
                  .Append(Ts(e.Start, ",", 3)).Append(" --> ").Append(Ts(e.Start + e.Dur, ",", 3)).Append("\r\n")
                  .Append(txt).Append("\r\n\r\n");
            }
            string f = OutBase + ".srt";
            File.WriteAllText(f, sb.ToString(), new UTF8Encoding(true));
            Files.Add(f);
        }
    }

    class VttWriter : TextWriterBase
    {
        public override void Finish()
        {
            SortAndFillDurations();
            var sb = new StringBuilder();
            string head = Nl(Track.PrivateText()).TrimEnd();
            sb.Append(head.StartsWith("WEBVTT") ? head : "WEBVTT").Append("\r\n\r\n");
            foreach (var e in Events)
            {
                string txt = Nl(e.Text).TrimEnd();
                if (txt.Length == 0) continue;
                sb.Append(Ts(e.Start, ".", 3)).Append(" --> ").Append(Ts(e.Start + e.Dur, ".", 3)).Append("\r\n")
                  .Append(txt).Append("\r\n\r\n");
            }
            string f = OutBase + ".vtt";
            File.WriteAllText(f, sb.ToString(), new UTF8Encoding(true));
            Files.Add(f);
        }
    }

    class AssWriter : TextWriterBase
    {
        public override void Finish()
        {
            SortAndFillDurations();
            bool ssa = Track.Kind == "ssa";
            var lines = new List<KeyValuePair<long, string>>();
            foreach (var e in Events)
            {
                // block payload: ReadOrder, Layer(or Marked), Style, Name, MarginL, MarginR, MarginV, Effect, Text
                string[] p = e.Text.Split(new[] { ',' }, 3);
                if (p.Length < 3) continue;
                long order;
                if (!long.TryParse(p[0].Trim(), out order)) order = e.Index;
                string first = p[1];
                if (ssa && !first.StartsWith("Marked")) first = "Marked=" + first;
                string text = p[2].Replace("\r\n", "\\N").Replace("\n", "\\N").Replace("\r", "");
                string line = "Dialogue: " + first + "," + Ts(e.Start, ".", 2).Substring(1) + "," +
                              Ts(e.Start + e.Dur, ".", 2).Substring(1) + "," + text;
                lines.Add(new KeyValuePair<long, string>(order, line));
            }
            // stable sort by ReadOrder
            var idx = new List<int>();
            for (int i = 0; i < lines.Count; i++) idx.Add(i);
            idx.Sort((a, b) => lines[a].Key != lines[b].Key ? lines[a].Key.CompareTo(lines[b].Key) : a.CompareTo(b));

            var sb = new StringBuilder();
            string head = Nl(Track.PrivateText()).TrimEnd();
            sb.Append(head).Append("\r\n");
            if (head.IndexOf("[Events]", StringComparison.OrdinalIgnoreCase) < 0)
            {
                sb.Append("\r\n[Events]\r\n");
                sb.Append(ssa
                    ? "Format: Marked, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\r\n"
                    : "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\r\n");
            }
            foreach (int i in idx) sb.Append(lines[i].Value).Append("\r\n");
            string f = OutBase + (ssa ? ".ssa" : ".ass");
            File.WriteAllText(f, sb.ToString(), new UTF8Encoding(true));
            Files.Add(f);
        }
    }

    class PgsWriter : SubWriter
    {
        FileStream fs;

        protected override void Init()
        {
            string f = OutBase + ".sup";
            Files.Add(f);
            fs = new FileStream(f, FileMode.Create, FileAccess.Write, FileShare.Read, 1 << 16);
        }

        public override void Frame(long startNs, long durNs, byte[] data)
        {
            long pts = Math.Max(0, startNs) * 9 / 100000;   // 90 kHz
            byte[] hdr = new byte[10];
            hdr[0] = (byte)'P'; hdr[1] = (byte)'G';
            hdr[2] = (byte)(pts >> 24); hdr[3] = (byte)(pts >> 16); hdr[4] = (byte)(pts >> 8); hdr[5] = (byte)pts;
            int p = 0;
            while (p + 3 <= data.Length)
            {
                int size = (data[p + 1] << 8) | data[p + 2];
                int len = Math.Min(3 + size, data.Length - p);
                fs.Write(hdr, 0, 10);
                fs.Write(data, p, len);
                p += 3 + size;
            }
            Count++;
        }

        public override void Finish() { fs.Dispose(); }
        public override void Abort() { try { fs.Dispose(); } catch { } base.Abort(); }
    }

    class VobSubWriter : SubWriter
    {
        FileStream sub;
        StringBuilder idx = new StringBuilder();
        static readonly byte[] PackHeader = { 0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x00, 0x04, 0x01, 0x01, 0x89, 0xC3, 0xF8 };

        protected override void Init()
        {
            Files.Add(OutBase + ".idx");
            Files.Add(OutBase + ".sub");
            sub = new FileStream(OutBase + ".sub", FileMode.Create, FileAccess.Write, FileShare.Read, 1 << 16);
            string priv = Nl(Track.PrivateText()).TrimEnd();
            if (!priv.StartsWith("# VobSub")) idx.Append("# VobSub index file, v7 (do not modify this line!)\r\n");
            idx.Append(priv).Append("\r\n\r\nlangidx: 0\r\n\r\nid: ").Append(TwoLetter(Track.Lang)).Append(", index: 0\r\n");
        }

        static string TwoLetter(string l)
        {
            string s = l.ToLowerInvariant();
            int dash = s.IndexOf('-');
            if (dash > 0) s = s.Substring(0, dash);
            if (s.Length == 2) return s;
            var map = new Dictionary<string, string> {
                {"eng","en"},{"jpn","ja"},{"chi","zh"},{"zho","zh"},{"kor","ko"},{"fre","fr"},{"fra","fr"},
                {"ger","de"},{"deu","de"},{"spa","es"},{"ita","it"},{"por","pt"},{"rus","ru"},{"dut","nl"},
                {"nld","nl"},{"swe","sv"},{"nor","no"},{"dan","da"},{"fin","fi"},{"pol","pl"},{"tha","th"},
                {"vie","vi"},{"ara","ar"},{"heb","he"},{"tur","tr"},{"gre","el"},{"ell","el"},{"hun","hu"},
                {"cze","cs"},{"ces","cs"},{"ind","id"},{"may","ms"},{"msa","ms"},{"hin","hi"},{"ukr","uk"}};
            string r;
            return map.TryGetValue(s, out r) ? r : "--";
        }

        public override void Frame(long startNs, long durNs, byte[] data)
        {
            if (data.Length == 0) return;
            long ms = Math.Max(0, startNs) / 1000000;
            idx.AppendFormat("timestamp: {0:00}:{1:00}:{2:00}:{3:000}, filepos: {4}\r\n",
                ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000, sub.Position.ToString("x9"));

            long pts = Math.Max(0, startNs) * 9 / 100000;
            int off = 0;
            bool first = true;
            while (off < data.Length)
            {
                int hdr = first ? 5 : 0;
                int maxPay = 2048 - 14 - 6 - 3 - hdr - 1;
                int take = Math.Min(data.Length - off, maxPay);
                int left = 2048 - (14 + 6 + 3 + hdr + 1 + take);
                int stuffing = 0;
                if (left > 0 && left < 6) { stuffing = left; left = 0; }
                int pesLen = 3 + hdr + stuffing + 1 + take;

                sub.Write(PackHeader, 0, PackHeader.Length);
                sub.WriteByte(0); sub.WriteByte(0); sub.WriteByte(1); sub.WriteByte(0xBD);
                sub.WriteByte((byte)(pesLen >> 8)); sub.WriteByte((byte)pesLen);
                sub.WriteByte(0x81); sub.WriteByte((byte)(first ? 0x80 : 0x00)); sub.WriteByte((byte)(hdr + stuffing));
                if (first)
                {
                    sub.WriteByte((byte)(0x21 | ((pts >> 29) & 0x0E)));
                    sub.WriteByte((byte)(pts >> 22));
                    sub.WriteByte((byte)(((pts >> 14) & 0xFE) | 1));
                    sub.WriteByte((byte)(pts >> 7));
                    sub.WriteByte((byte)(((pts << 1) & 0xFE) | 1));
                }
                for (int i = 0; i < stuffing; i++) sub.WriteByte(0xFF);
                sub.WriteByte(0x20);
                sub.Write(data, off, take);
                if (left >= 6)
                {
                    int pad = left - 6;
                    sub.WriteByte(0); sub.WriteByte(0); sub.WriteByte(1); sub.WriteByte(0xBE);
                    sub.WriteByte((byte)(pad >> 8)); sub.WriteByte((byte)pad);
                    for (int i = 0; i < pad; i++) sub.WriteByte(0xFF);
                }
                off += take;
                first = false;
            }
            Count++;
        }

        public override void Finish()
        {
            sub.Dispose();
            File.WriteAllText(OutBase + ".idx", idx.ToString(), new UTF8Encoding(false));
        }

        public override void Abort() { try { sub.Dispose(); } catch { } base.Abort(); }
    }

    // ---------------------------------------------------------------- extraction

    public static class Extractor
    {
        public static volatile bool Cancel;

        // Returns warnings (empty string if none).
        public static string Run(MkvFile mkv, SubWriter[] writers, Action<double> progress)
        {
            var map = new Dictionary<long, SubWriter>();
            foreach (var w in writers) map[w.Track.Number] = w;
            int laced = 0;
            bool truncated = false;
            try
            {
                using (var fs = new FileStream(mkv.Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 20))
                {
                    long total = fs.Length, end = mkv.SegmentEnd, scale = mkv.TimestampScale, cluster = 0, nextReport = 0;
                    fs.Position = mkv.SegmentStart;
                    while (fs.Position < end)
                    {
                        if (Cancel) throw new OperationCanceledException();
                        if (progress != null && fs.Position >= nextReport)
                        {
                            progress((double)fs.Position / total);
                            nextReport = fs.Position + total / 400 + 1;
                        }
                        long id = Ebml.ReadId(fs);
                        long sz = Ebml.ReadSize(fs);
                        if (id < 0 || sz < -1) { truncated = fs.Position < end - 16; break; }
                        if (id == 0x1F43B675) continue;            // Cluster: descend into children
                        if (sz < 0) { truncated = true; break; }
                        long next = fs.Position + sz;
                        if (next > total) { truncated = true; break; }
                        if (id == 0xE7) cluster = Ebml.UInt(Ebml.ReadBytes(fs, sz));
                        else if (id == 0xA3) HandleBlock(fs, next, cluster, -1, scale, map, ref laced);
                        else if (id == 0xA0)
                        {
                            // BlockGroup: find Block + BlockDuration
                            long blockPos = -1, blockEnd = 0, dur = -1;
                            SubWriter gw = null;
                            while (fs.Position < next)
                            {
                                long cid = Ebml.ReadId(fs), csz = Ebml.ReadSize(fs);
                                if (cid < 0 || csz < 0) break;
                                long cnext = fs.Position + csz;
                                if (cid == 0xA1)
                                {
                                    long tn = Ebml.ReadSize(fs);
                                    if (!map.TryGetValue(tn, out gw)) break;   // not a selected track
                                    blockPos = fs.Position; blockEnd = cnext;
                                }
                                else if (cid == 0x9B) dur = Ebml.UInt(Ebml.ReadBytes(fs, csz));
                                fs.Position = cnext;
                            }
                            if (gw != null && blockPos >= 0)
                            {
                                fs.Position = blockPos;
                                Body(fs, blockEnd, cluster, dur, scale, gw, ref laced);
                            }
                        }
                        fs.Position = next;
                    }
                    if (progress != null) progress(1.0);
                }
                foreach (var w in writers) w.Finish();
            }
            catch
            {
                foreach (var w in writers) w.Abort();
                throw;
            }
            var warn = new StringBuilder();
            if (laced > 0) warn.Append("LACED:" + laced + ";");
            if (truncated) warn.Append("TRUNCATED;");
            return warn.ToString();
        }

        // SimpleBlock: positioned right after element header
        static void HandleBlock(Stream fs, long end, long cluster, long dur, long scale,
                                Dictionary<long, SubWriter> map, ref int laced)
        {
            long tn = Ebml.ReadSize(fs);
            SubWriter w;
            if (!map.TryGetValue(tn, out w)) return;
            Body(fs, end, cluster, dur, scale, w, ref laced);
        }

        static void Body(Stream fs, long end, long cluster, long dur, long scale, SubWriter w, ref int laced)
        {
            byte[] h = Ebml.ReadBytes(fs, 3);
            short rel = (short)((h[0] << 8) | h[1]);
            int flags = h[2];
            byte[] data = Ebml.ReadBytes(fs, end - fs.Position);
            if ((flags & 0x06) != 0) { laced++; return; }
            data = w.Track.DecodeFrame(data);
            long startNs = (cluster + rel) * scale;
            long durNs = dur >= 0 ? dur * scale : -1;
            w.Frame(startNs, durNs, data);
        }
    }
}
