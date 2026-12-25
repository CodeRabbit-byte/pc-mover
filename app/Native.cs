// Compiled at start-up by Windows PowerShell 5.1, so this file is limited to C# 5.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace PCMover
{
    public class Row : INotifyPropertyChanged
    {
        public event PropertyChangedEventHandler PropertyChanged;
        void Raise(string n) { var h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(n)); }
        bool on; string state = "", action = "";
        public bool On { get { return on; } set { if (on != value) { on = value; Raise("On"); } } }
        public string State { get { return state; } set { state = value; Raise("State"); } }
        public string Action { get { return action; } set { action = value; Raise("Action"); } }
        public string Id { get; set; }
        public string Name { get; set; }
        public string Detail { get; set; }
        public string Note { get; set; }
        public string Section { get; set; }
        public string SizeText { get; set; }
        public long Bytes { get; set; }
        public object Data { get; set; }
    }

    public class WalkResult
    {
        public long Bytes; public int Files; public long Largest;
        public List<string> Matches = new List<string>();
        public List<string> Machines = new List<string>();   // folders that hold a virtual machine
        public long MatchBytes;
        public List<string> Denied = new List<string>();
    }

    public static class Disk
    {
        // FILETIME is only 4-byte aligned in WIN32_FIND_DATA, hence Pack = 4.
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Pack = 4)]
        struct FindData
        {
            public uint Attr; public long Created, Accessed, Written;
            public uint SizeHigh, SizeLow, Tag, Reserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string Alt;
        }
        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr FindFirstFileExW(string name, int level, out FindData data, int op, IntPtr filter, int flags);
        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool FindNextFileW(IntPtr h, out FindData data);
        [DllImport("kernel32")] static extern bool FindClose(IntPtr h);
        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint mode, uint flags, IntPtr tmpl);
        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool CreateDirectoryW(string name, IntPtr sec);
        [DllImport("kernel32", CharSet = CharSet.Unicode)]
        static extern uint GetFileAttributesW(string name);
        [DllImport("user32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool SystemParametersInfoW(int action, int p, string v, int flags);

        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetLongPathNameW(string name, StringBuilder buf, uint size);

        public static volatile bool Cancel;

        // Turns C:\Users\RUNNER~1 into its real name, so that paths can be compared as text.
        public static string RealName(string p)
        {
            if (string.IsNullOrEmpty(p) || p.IndexOf('~') < 0) return p;
            var b = new StringBuilder(32768);
            uint n = GetLongPathNameW(p, b, (uint)b.Capacity);
            return n > 0 && n < b.Capacity ? b.ToString() : p;
        }

        public static string Long(string p)
        {
            if (p.StartsWith(@"\\?\")) return p;
            if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2);
            return @"\\?\" + p;
        }

        // Same rules as robocopy's /XF: * and ?, case ignored.
        public static bool Like(string s, string pat)
        {
            int si = 0, pi = 0, star = -1, mark = 0;
            while (si < s.Length)
            {
                if (pi < pat.Length && pat[pi] == '*') { star = pi++; mark = si; }
                else if (pi < pat.Length && (pat[pi] == '?' || char.ToUpperInvariant(pat[pi]) == char.ToUpperInvariant(s[si]))) { si++; pi++; }
                else if (star >= 0) { pi = star + 1; si = ++mark; }
                else return false;
            }
            while (pi < pat.Length && pat[pi] == '*') pi++;
            return pi == pat.Length;
        }

        static bool Any(string s, string[] pats)
        {
            if (pats != null) foreach (var p in pats) if (Like(s, p)) return true;
            return false;
        }

        // skipDirs holds bare names (skipped at any depth) and full paths (skipped once).
        // Files that match "match" are listed and counted apart from Bytes and Files.
        public static WalkResult Walk(string root, string[] skipDirs, string[] skipFiles, string[] match, bool topOnly)
        {
            var r = new WalkResult();
            var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (skipDirs != null) foreach (var d in skipDirs) { if (d.IndexOf('\\') >= 0) paths.Add(d.TrimEnd('\\')); else names.Add(d); }
            var stack = new Stack<string>();
            stack.Push(root.TrimEnd('\\'));
            while (stack.Count > 0)
            {
                if (Cancel) throw new OperationCanceledException();
                string dir = stack.Pop();
                FindData fd;
                IntPtr h = FindFirstFileExW(Long(dir) + @"\*", 1, out fd, 0, IntPtr.Zero, 2);
                if (h == new IntPtr(-1)) { r.Denied.Add(dir); continue; }
                try
                {
                    do
                    {
                        if (fd.Name == "." || fd.Name == "..") continue;
                        string full = dir + "\\" + fd.Name;
                        bool link = (fd.Attr & 0x400) != 0 && (fd.Tag == 0xA0000003 || fd.Tag == 0xA000000C);
                        if (link) continue;
                        if ((fd.Attr & 0x10) != 0)
                        {
                            if (!topOnly && !names.Contains(fd.Name) && !paths.Contains(full)) stack.Push(full);
                            continue;
                        }
                        if (Any(fd.Name, skipFiles)) continue;
                        long size = ((long)fd.SizeHigh << 32) | fd.SizeLow;
                        if (Any(fd.Name, match)) { r.Matches.Add(full); r.MatchBytes += size; continue; }
                        if (fd.Name.EndsWith(".vmx", StringComparison.OrdinalIgnoreCase) || fd.Name.EndsWith(".vbox", StringComparison.OrdinalIgnoreCase))
                            if (r.Machines.Count == 0 || r.Machines[r.Machines.Count - 1] != dir) r.Machines.Add(dir);
                        r.Files++; r.Bytes += size; if (size > r.Largest) r.Largest = size;
                    } while (FindNextFileW(h, out fd));
                }
                finally { FindClose(h); }
            }
            return r;
        }

        public static bool Exists(string p) { return GetFileAttributesW(Long(p)) != 0xFFFFFFFF; }

        public static void MakeDir(string p)
        {
            p = p.TrimEnd('\\');
            if (p.Length <= 3 || Exists(p)) return;
            int i = p.LastIndexOf('\\');
            if (i > 0) MakeDir(p.Substring(0, i));
            if (!CreateDirectoryW(Long(p), IntPtr.Zero) && !Exists(p)) throw new Win32Exception(Marshal.GetLastWin32Error());
        }

        public static FileStream OpenRead(string p)
        {
            var h = CreateFileW(Long(p), 0x80000000, 7, IntPtr.Zero, 3, 0x08000000, IntPtr.Zero);
            if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            return new FileStream(h, FileAccess.Read, 65536);
        }

        public static FileStream OpenWrite(string p)
        {
            MakeDir(p.Substring(0, p.LastIndexOf('\\')));
            var h = CreateFileW(Long(p), 0x40000000, 0, IntPtr.Zero, 2, 0x80, IntPtr.Zero);
            if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            return new FileStream(h, FileAccess.Write, 65536);
        }

        [StructLayout(LayoutKind.Sequential)]
        struct IoCounters { public ulong ReadOps, WriteOps, OtherOps, Read, Written, Other; }
        [DllImport("kernel32")] static extern bool GetProcessIoCounters(IntPtr h, out IoCounters c);
        // Bytes a running robocopy has written. Works for network targets and inside one huge file.
        public static double Written(System.Diagnostics.Process p)
        { IoCounters c; try { return GetProcessIoCounters(p.Handle, out c) ? (double)c.Written : 0; } catch (Exception) { return 0; } }

        [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool GetDiskFreeSpaceExW(string dir, out ulong mine, out ulong total, out ulong free);
        public static long Free(string dir)
        { ulong a, b, c; if (!GetDiskFreeSpaceExW(dir.TrimEnd('\\') + "\\", out a, out b, out c)) throw new Win32Exception(Marshal.GetLastWin32Error()); return (long)a; }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        class NetResource { public int Scope, Type = 1, Display, Usage; public string Local, Remote, Comment, Provider; }
        [DllImport("mpr", CharSet = CharSet.Unicode)] static extern int WNetAddConnection2W(NetResource r, string pw, string user, int flags);
        [DllImport("mpr", CharSet = CharSet.Unicode)] static extern int WNetCancelConnection2W(string name, int flags, bool force);
        public static void Connect(string share, string user, string password)
        {
            WNetCancelConnection2W(share, 0, true);
            int e = WNetAddConnection2W(new NetResource { Remote = share }, password, user, 4);
            if (e != 0) throw new Win32Exception(e);
        }
        public static void Disconnect(string share) { WNetCancelConnection2W(share, 0, true); }

        [DllImport("kernel32")] static extern uint SetThreadExecutionState(uint flags);
        public static void KeepAwake(bool on) { SetThreadExecutionState(on ? 0x80000001 : 0x80000000); }

        public static bool SetWallpaper(string p) { return SystemParametersInfoW(20, 0, p, 3); }
    }

    // Counts what is written and feeds it to an HMAC. ZipArchive also needs Position from a stream it cannot seek.
    class TapStream : Stream
    {
        readonly Stream inner; readonly HMAC mac; long pos;
        public TapStream(Stream s, HMAC m) { inner = s; mac = m; }
        public override bool CanRead { get { return false; } }
        public override bool CanSeek { get { return false; } }
        public override bool CanWrite { get { return true; } }
        public override long Length { get { throw new NotSupportedException(); } }
        public override long Position { get { return pos; } set { throw new NotSupportedException(); } }
        public override void Flush() { inner.Flush(); }
        public override int Read(byte[] b, int o, int c) { throw new NotSupportedException(); }
        public override long Seek(long o, SeekOrigin s) { throw new NotSupportedException(); }
        public override void SetLength(long v) { throw new NotSupportedException(); }
        public override void Write(byte[] b, int o, int c)
        {
            if (mac != null) mac.TransformBlock(b, o, c, null, 0);
            inner.Write(b, o, c); pos += c;
        }
    }

    // vault.bin: "PCMV1" | iterations(4) | salt(16) | iv(16) | password check(32) | AES-256-CBC of a zip | HMAC-SHA256 of all before it(32)
    public static class Vault
    {
        const int Iterations = 600000, HeadLen = 73;
        static readonly byte[] Magic = Encoding.ASCII.GetBytes("PCMV1");

        static void Keys(string pw, byte[] salt, int iter, out byte[] enc, out byte[] mac)
        {
            using (var k = new Rfc2898DeriveBytes(Encoding.UTF8.GetBytes(pw), salt, iter, HashAlgorithmName.SHA256))
            { enc = k.GetBytes(32); mac = k.GetBytes(32); }
        }
        static byte[] Check(byte[] macKey, byte[] head)
        { using (var h = new HMACSHA256(macKey)) return h.ComputeHash(head, 0, 41); }
        static bool Same(byte[] a, byte[] b, int bo)
        { int d = 0; for (int i = 0; i < 32; i++) d |= a[i] ^ b[bo + i]; return d == 0; }

        public static int Create(string path, string password, string[] files, string[] names,
                                 IDictionary<string, string> texts, IList<string> failed)
        {
            byte[] head = new byte[HeadLen], salt = new byte[16], iv = new byte[16], ek, mk;
            using (var rng = RandomNumberGenerator.Create()) { rng.GetBytes(salt); rng.GetBytes(iv); }
            Keys(password, salt, Iterations, out ek, out mk);
            Magic.CopyTo(head, 0); BitConverter.GetBytes(Iterations).CopyTo(head, 5);
            salt.CopyTo(head, 9); iv.CopyTo(head, 25); Check(mk, head).CopyTo(head, 41);
            int done = 0;
            using (var fs = File.Create(path))
            using (var mac = new HMACSHA256(mk))
            using (var aes = new AesCryptoServiceProvider())
            {
                aes.KeySize = 256; aes.Key = ek; aes.IV = iv; aes.Mode = CipherMode.CBC; aes.Padding = PaddingMode.PKCS7;
                var tap = new TapStream(fs, mac);
                tap.Write(head, 0, head.Length);
                using (var t = aes.CreateEncryptor())
                using (var cs = new CryptoStream(tap, t, CryptoStreamMode.Write))
                {
                    using (var zip = new ZipArchive(new TapStream(cs, null), ZipArchiveMode.Create, true, Encoding.UTF8))
                    {
                        foreach (var kv in texts)
                            using (var w = new StreamWriter(zip.CreateEntry(kv.Key).Open(), new UTF8Encoding(false))) w.Write(kv.Value);
                        for (int i = 0; i < files.Length; i++)
                        {
                            if (Disk.Cancel) throw new OperationCanceledException();
                            FileStream src;
                            try { src = Disk.OpenRead(files[i]); }
                            catch (Exception ex) { failed.Add(files[i] + " (" + ex.Message + ")"); continue; }
                            using (src)
                            {
                                var e = zip.CreateEntry(names[i], CompressionLevel.Fastest);
                                try { e.LastWriteTime = File.GetLastWriteTime(files[i]); } catch (Exception) { }
                                using (var dst = e.Open())
                                {
                                    try { src.CopyTo(dst, 65536); done++; }
                                    catch (IOException ex) { failed.Add(files[i] + " (" + ex.Message + ")"); }
                                }
                            }
                        }
                    }
                    cs.FlushFinalBlock();
                    mac.TransformFinalBlock(new byte[0], 0, 0);
                    fs.Write(mac.Hash, 0, 32);
                }
            }
            return done;
        }

        static byte[] Head(Stream s)
        {
            var h = new byte[HeadLen]; int n = 0, r;
            while (n < HeadLen && (r = s.Read(h, n, HeadLen - n)) > 0) n += r;
            for (int i = 0; i < 5; i++) if (h[i] != Magic[i]) throw new InvalidDataException("Not a PC Mover vault.");
            int iter = BitConverter.ToInt32(h, 5);
            if (n < HeadLen || iter < 1000 || iter > 10000000) throw new InvalidDataException("The vault file is damaged.");
            return h;
        }
        static byte[] Part(byte[] b, int o, int n) { var r = new byte[n]; Buffer.BlockCopy(b, o, r, 0, n); return r; }

        public static bool TestPassword(string path, string password)
        {
            byte[] ek, mk, h;
            using (var fs = File.OpenRead(path)) h = Head(fs);
            Keys(password, Part(h, 9, 16), BitConverter.ToInt32(h, 5), out ek, out mk);
            return Same(Check(mk, h), h, 41);
        }

        // Checks the whole file before any of it is decrypted.
        public static void Decrypt(string path, string password, string outZip)
        {
            byte[] ek, mk, h, buf = new byte[81920];
            using (var fs = File.OpenRead(path))
            {
                h = Head(fs);
                Keys(password, Part(h, 9, 16), BitConverter.ToInt32(h, 5), out ek, out mk);
                if (!Same(Check(mk, h), h, 41)) throw new UnauthorizedAccessException("Wrong password.");
                long end = fs.Length - 32;
                using (var mac = new HMACSHA256(mk))
                {
                    fs.Position = 0; long left = end; int n;
                    while (left > 0 && (n = fs.Read(buf, 0, (int)Math.Min(buf.Length, left))) > 0) { mac.TransformBlock(buf, 0, n, null, 0); left -= n; }
                    mac.TransformFinalBlock(new byte[0], 0, 0);
                    var tail = new byte[32]; int t = 0;
                    while (t < 32 && (n = fs.Read(tail, t, 32 - t)) > 0) t += n;
                    if (t < 32 || !Same(mac.Hash, tail, 0)) throw new InvalidDataException("The vault file is damaged.");
                }
                fs.Position = HeadLen;
                using (var aes = new AesCryptoServiceProvider())
                {
                    aes.KeySize = 256; aes.Key = ek; aes.IV = Part(h, 25, 16);
                    using (var o = File.Create(outZip))
                    using (var cs = new CryptoStream(o, aes.CreateDecryptor(), CryptoStreamMode.Write))
                    {
                        long left = end - HeadLen; int n;
                        while (left > 0 && (n = fs.Read(buf, 0, (int)Math.Min(buf.Length, left))) > 0) { cs.Write(buf, 0, n); left -= n; }
                    }
                }
            }
        }

        public static void Extract(ZipArchiveEntry e, string target)
        {
            using (var s = e.Open()) using (var d = Disk.OpenWrite(target)) s.CopyTo(d, 65536);
            try { File.SetLastWriteTime(target, e.LastWriteTime.DateTime); } catch (Exception) { }
        }
    }
}
