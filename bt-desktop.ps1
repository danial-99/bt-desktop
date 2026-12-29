<#
  bt-desktop.ps1 - mirror and control one Windows laptop from another over Bluetooth.

  1 = HOST    the laptop whose screen is shared (VPN / MobaXterm)
  2 = VIEWER  the laptop you work on (internet)

  - Needs no internet and installs nothing. Uses Windows PowerShell 5.1.
  - Mouse, keyboard and copied text work. Files can be sent from the viewer to the host:
    drop them on the viewer window or press Shift+F11. It is not a network bridge: the viewer gets
    no access to the VPN and the host gets no internet.
  - Needs Bluetooth pairing (encrypted link) and a 6-digit code shown on the host.
  - The host shows a window with a Stop button the whole time.
#>
param(
    [ValidateSet('', 'Host', 'Viewer')][string]$Mode = '',
    [ValidateRange(1, 30)][int]$Channel = 24
)
$ErrorActionPreference = 'Stop'

Add-Type -IgnoreWarnings -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;

public class BtEndPoint : EndPoint {
    public ulong Address; public uint Channel;
    public BtEndPoint(ulong address, uint channel) { Address = address; Channel = channel; }
    public override AddressFamily AddressFamily { get { return (AddressFamily)32; } }
    // SOCKADDR_BTH, packed, 30 bytes: family(2) address(8) serviceClassId(16) port(4)
    public override SocketAddress Serialize() {
        SocketAddress sa = new SocketAddress((AddressFamily)32, 30);
        for (int i = 0; i < 8; i++) sa[2 + i] = (byte)((Address >> (8 * i)) & 0xFF);
        for (int i = 10; i < 26; i++) sa[i] = 0;
        for (int i = 0; i < 4; i++) sa[26 + i] = (byte)((Channel >> (8 * i)) & 0xFF);
        return sa;
    }
    public override EndPoint Create(SocketAddress sa) {
        ulong a = 0; uint c = 0;
        for (int i = 0; i < 8; i++) a |= ((ulong)sa[2 + i]) << (8 * i);
        for (int i = 0; i < 4; i++) c |= ((uint)sa[26 + i]) << (8 * i);
        return new BtEndPoint(a, c);
    }
    static Socket NewSocket() {
        Socket s = new Socket((AddressFamily)32, SocketType.Stream, (ProtocolType)3);
        s.SetSocketOption((SocketOptionLevel)3, (SocketOptionName)unchecked((int)0x80000001), 1); // authenticate
        s.SetSocketOption((SocketOptionLevel)3, (SocketOptionName)2, 1);                          // encrypt
        return s;
    }
    public static Socket Listen(int channel) {
        Socket s = NewSocket(); s.Bind(new BtEndPoint(0, (uint)channel)); s.Listen(1); return s;
    }
    public static Socket Dial(ulong address, int channel) {
        Socket s = NewSocket();
        try { s.Connect(new BtEndPoint(address, (uint)channel)); return s; } catch { s.Close(); throw; }
    }
}

// Message: type(1) length(4, little endian) body
public static class Wire {
    public const int Max = 16 * 1024 * 1024;
    public static byte[] Pack(char type, byte[] body) {
        byte[] m = new byte[5 + body.Length]; m[0] = (byte)type;
        for (int i = 0; i < 4; i++) m[1 + i] = (byte)((body.Length >> (8 * i)) & 0xFF);
        Buffer.BlockCopy(body, 0, m, 5, body.Length); return m;
    }
    public static byte[] Pack(char type, string text) { return Pack(type, Encoding.UTF8.GetBytes(text)); }
    public static void Send(Socket s, byte[] m) { int n = 0; while (n < m.Length) n += s.Send(m, n, m.Length - n, SocketFlags.None); }
    static byte[] Exact(Socket s, int n) {
        byte[] b = new byte[n]; int got = 0;
        while (got < n) { int r = s.Receive(b, got, n - got, SocketFlags.None); if (r == 0) return null; got += r; }
        return b;
    }
    public static byte[] Receive(Socket s, out char type) { // null when the other side has closed
        type = '\0'; byte[] h = Exact(s, 5); if (h == null) return null;
        int n = h[1] | (h[2] << 8) | (h[3] << 16) | (h[4] << 24);
        if (n < 0 || n > Max) throw new IOException("Bad message size.");
        type = (char)h[0]; return n == 0 ? new byte[0] : Exact(s, n);
    }
}

// Sends queued messages on its own thread, so the windows never wait for the link
public class Link {
    public readonly Socket Sock; readonly BlockingCollection<byte[]> q = new BlockingCollection<byte[]>(); public volatile bool Alive = true;
    public Link(Socket s) {
        Sock = s;
        Thread t = new Thread(delegate() { try { foreach (byte[] m in q.GetConsumingEnumerable()) Wire.Send(Sock, m); } catch { } Close(); });
        t.IsBackground = true; t.Start();
    }
    public void Post(byte[] m) { if (Alive) q.Add(m); }
    public void Close() { Alive = false; try { Sock.Close(); } catch { } }
}

public static class Native {
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr c);
    [DllImport("user32.dll")] public static extern bool AddClipboardFormatListener(IntPtr h);
    [DllImport("user32.dll")] public static extern bool GetCursorPos(out Point p);
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);
    [StructLayout(LayoutKind.Sequential)] public struct MOUSE { public int dx, dy; public int data; public uint flags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] public struct KEY { public ushort vk, scan; public uint flags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Explicit)] public struct UNION { [FieldOffset(0)] public MOUSE m; [FieldOffset(0)] public KEY k; }
    [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public UNION u; }
    [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, INPUT[] i, int size);
    public static void Dpi() {
        try { if (SetProcessDpiAwarenessContext((IntPtr)(-4))) return; } catch { }
        try { SetProcessDPIAware(); } catch { }
    }
    static void Send(INPUT i) { SendInput(1, new INPUT[] { i }, Marshal.SizeOf(typeof(INPUT))); }
    public static void Mouse(int x, int y, uint flags, int data) {
        int w = Math.Max(2, GetSystemMetrics(0)), h = Math.Max(2, GetSystemMetrics(1));
        INPUT i = new INPUT(); i.type = 0;
        i.u.m.dx = (int)((x * 65535L + (w - 1) / 2) / (w - 1)); i.u.m.dy = (int)((y * 65535L + (h - 1) / 2) / (h - 1));
        i.u.m.flags = flags | 0x8001; i.u.m.data = data; Send(i); // absolute + move
    }
    public static void Key(ushort vk, ushort scan, bool ext, bool up) {
        INPUT i = new INPUT(); i.type = 1; i.u.k.vk = vk; i.u.k.scan = scan;
        i.u.k.flags = (ext ? 1u : 0u) | (up ? 2u : 0u); Send(i);
    }
}

// Screen changes are sent as 64x64 tiles. Tiles with few colors (text, terminals) are sent
// without loss as palette + indexes, the others together as one JPEG.
public static class Codec {
    public const int T = 64;
    public static int[] Pixels(Bitmap b) {
        BitmapData d = b.LockBits(new Rectangle(0, 0, b.Width, b.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
        try {
            int[] p = new int[b.Width * b.Height];
            if (d.Stride == b.Width * 4) Marshal.Copy(d.Scan0, p, 0, p.Length);
            else for (int y = 0; y < b.Height; y++) Marshal.Copy(IntPtr.Add(d.Scan0, y * d.Stride), p, y * b.Width, b.Width);
            return p;
        } finally { b.UnlockBits(d); }
    }
    public static List<int> Changed(int[] now, int[] old, int w, int h) {
        List<int> l = new List<int>(); int cols = (w + T - 1) / T, rows = (h + T - 1) / T;
        for (int ty = 0; ty < rows; ty++) for (int tx = 0; tx < cols; tx++) {
            int x0 = tx * T, x1 = Math.Min(w, x0 + T), y1 = Math.Min(h, ty * T + T); bool diff = old == null;
            for (int y = ty * T; y < y1 && !diff; y++) { int o = y * w; for (int x = x0; x < x1; x++) if (now[o + x] != old[o + x]) { diff = true; break; } }
            if (diff) l.Add(ty * cols + tx);
        }
        return l;
    }
    public static Rectangle Area(int tile, int w, int h) {
        int cols = (w + T - 1) / T, x = tile % cols * T, y = tile / cols * T;
        return new Rectangle(x, y, Math.Min(T, w - x), Math.Min(T, h - y));
    }
    public static void Copy(int[] from, int[] to, int w, Rectangle r) {
        for (int y = r.Top; y < r.Bottom; y++) Array.Copy(from, y * w + r.Left, to, y * w + r.Left, r.Width);
    }
    static bool Palette(int[] p, int w, Rectangle r, int mask, List<int> pal, byte[] idx) {
        pal.Clear(); Dictionary<int, int> map = new Dictionary<int, int>(); int last = -1, lastI = 0, n = 0;
        for (int y = r.Top; y < r.Bottom; y++) for (int x = r.Left; x < r.Right; x++) {
            int c = p[y * w + x] & mask; if (mask != 0xFFFFFF) c |= (c >> 5) & 0x070707; // white stays white
            if (c != last) {
                if (!map.TryGetValue(c, out lastI)) { if (pal.Count == 256) return false; lastI = pal.Count; map[c] = lastI; pal.Add(c); }
                last = c;
            }
            idx[n++] = (byte)lastI;
        }
        return true;
    }
    static ImageCodecInfo jpeg;
    public static byte[] Encode(int[] p, int w, int h, List<int> tiles) {
        MemoryStream ms = new MemoryStream(); BinaryWriter o = new BinaryWriter(ms); List<int> photo = new List<int>();
        MemoryStream raw = new MemoryStream(); BinaryWriter bw = new BinaryWriter(raw); List<int> pal = new List<int>(); byte[] idx = new byte[T * T]; int count = 0;
        foreach (int t in tiles) {
            Rectangle r = Area(t, w, h);
            if (!Palette(p, w, r, 0xFFFFFF, pal, idx) && !Palette(p, w, r, 0xF8F8F8, pal, idx)) { photo.Add(t); continue; }
            count++; bw.Write((ushort)t); bw.Write((byte)(pal.Count & 0xFF));
            foreach (int c in pal) { bw.Write((byte)(c >> 16)); bw.Write((byte)(c >> 8)); bw.Write((byte)c); }
            if (pal.Count > 1) bw.Write(idx, 0, r.Width * r.Height);
        }
        MemoryStream z = new MemoryStream();
        using (DeflateStream d = new DeflateStream(z, CompressionMode.Compress, true)) d.Write(raw.GetBuffer(), 0, (int)raw.Length);
        o.Write((ushort)w); o.Write((ushort)h); o.Write((ushort)count); o.Write((int)z.Length); o.Write(z.GetBuffer(), 0, (int)z.Length);
        o.Write((ushort)photo.Count);
        if (photo.Count > 0) {
            foreach (int t in photo) o.Write((ushort)t);
            int ac = Math.Min(10, photo.Count), ar = (photo.Count + ac - 1) / ac;
            using (Bitmap a = new Bitmap(ac * T, ar * T, PixelFormat.Format32bppRgb)) {
                int[] ap = new int[a.Width * a.Height];
                for (int i = 0; i < photo.Count; i++) {
                    Rectangle r = Area(photo[i], w, h); int ax = i % ac * T, ay = i / ac * T;
                    for (int y = 0; y < r.Height; y++) Array.Copy(p, (r.Top + y) * w + r.Left, ap, (ay + y) * a.Width + ax, r.Width);
                }
                BitmapData d = a.LockBits(new Rectangle(0, 0, a.Width, a.Height), ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
                Marshal.Copy(ap, 0, d.Scan0, ap.Length); a.UnlockBits(d);
                if (jpeg == null) foreach (ImageCodecInfo c in ImageCodecInfo.GetImageEncoders()) if (c.MimeType == "image/jpeg") jpeg = c;
                EncoderParameters ep = new EncoderParameters(1); ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 50L);
                MemoryStream js = new MemoryStream(); a.Save(js, jpeg, ep); o.Write(js.GetBuffer(), 0, (int)js.Length);
            }
        }
        o.Flush(); return ms.ToArray();
    }
    // Writes the tiles into dst (w*h pixels) and returns the changed areas
    public static List<Rectangle> Decode(byte[] m, int[] dst, int w, int h) {
        List<Rectangle> done = new List<Rectangle>(); BinaryReader r = new BinaryReader(new MemoryStream(m));
        if (r.ReadUInt16() != w || r.ReadUInt16() != h) return done;
        int count = r.ReadUInt16(), zlen = r.ReadInt32(); byte[] z = r.ReadBytes(zlen);
        MemoryStream raw = new MemoryStream(); using (DeflateStream d = new DeflateStream(new MemoryStream(z), CompressionMode.Decompress)) d.CopyTo(raw);
        raw.Position = 0; BinaryReader b = new BinaryReader(raw); int tiles = ((w + T - 1) / T) * ((h + T - 1) / T);
        for (int i = 0; i < count; i++) {
            int t = b.ReadUInt16(); if (t >= tiles) throw new IOException("Bad tile."); Rectangle a = Area(t, w, h);
            int n = b.ReadByte(); if (n == 0) n = 256; int[] pal = new int[256];
            for (int k = 0; k < n; k++) { int cr = b.ReadByte(), cg = b.ReadByte(), cb = b.ReadByte(); pal[k] = (cr << 16) | (cg << 8) | cb; }
            byte[] idx = n > 1 ? b.ReadBytes(a.Width * a.Height) : new byte[a.Width * a.Height]; int q = 0;
            for (int y = a.Top; y < a.Bottom; y++) for (int x = a.Left; x < a.Right; x++) dst[y * w + x] = pal[idx[q++]];
            done.Add(a);
        }
        int photos = r.ReadUInt16();
        if (photos > 0) {
            int[] id = new int[photos]; for (int i = 0; i < photos; i++) { id[i] = r.ReadUInt16(); if (id[i] >= tiles) throw new IOException("Bad tile."); }
            int ac = Math.Min(10, photos);
            using (Bitmap a = new Bitmap(new MemoryStream(r.ReadBytes(m.Length)))) {
                int[] ap = Pixels(a);
                for (int i = 0; i < photos; i++) {
                    Rectangle ar = Area(id[i], w, h); int ax = i % ac * T, ay = i / ac * T;
                    for (int y = 0; y < ar.Height; y++) for (int x = 0; x < ar.Width; x++) dst[(ar.Top + y) * w + ar.Left + x] = ap[(ay + y) * a.Width + ax + x] & 0xFFFFFF;
                    done.Add(ar);
                }
            }
        }
        return done;
    }
}

// Shared clipboard handling (text only)
public class ClipForm : Form {
    string last; protected virtual void ClipboardText(string s) { }
    protected string Changed() { // clipboard text if it is new, otherwise null
        for (int i = 0; i < 5; i++) {
            try {
                if (!Clipboard.ContainsText()) return null;
                string s = Clipboard.GetText(); if (s.Length == 0 || s.Length > 1000000 || s == last) return null;
                last = s; return s;
            } catch { Thread.Sleep(30); }
        }
        return null;
    }
    protected void Put(string s) {
        last = s;
        for (int i = 0; i < 10; i++) { try { Clipboard.SetText(s); last = Clipboard.GetText(); return; } catch { Thread.Sleep(50); } }
    }
    protected override void OnHandleCreated(EventArgs e) { base.OnHandleCreated(e); try { Native.AddClipboardFormatListener(Handle); } catch { } }
    protected override void WndProc(ref Message m) { base.WndProc(ref m); if (m.Msg == 0x031D) ClipboardText(null); }
}

// Host side of a file transfer. Files are saved under Downloads\BT-Files, never overwritten and never opened.
public class FileSink {
    FileStream f; SHA256 sha; string part, name; long size, got;
    public static string Folder() { return Path.Combine(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads"), "BT-Files"); }
    public static string Clean(string n) {
        n = n.Substring(Math.Max(n.LastIndexOf('/'), n.LastIndexOf('\\')) + 1); StringBuilder b = new StringBuilder();
        foreach (char c in n) b.Append(c < 32 || "<>:\"|?*".IndexOf(c) >= 0 ? '_' : c);
        n = b.ToString().Trim().TrimEnd('.'); if (n.Length > 150) n = n.Substring(n.Length - 150); return n.Length == 0 ? "file" : n;
    }
    public void Begin(string spec) {
        Abort(); int i = spec.IndexOf('|'); size = long.Parse(spec.Substring(0, i)); name = Clean(spec.Substring(i + 1)); got = 0;
        Directory.CreateDirectory(Folder()); part = Path.Combine(Folder(), Guid.NewGuid().ToString("N") + ".part");
        f = new FileStream(part, FileMode.CreateNew, FileAccess.Write); sha = SHA256.Create();
    }
    public bool Active { get { return f != null; } }
    public void Add(byte[] b) { got += b.Length; if (got > size) throw new IOException("More data than announced."); f.Write(b, 0, b.Length); sha.TransformBlock(b, 0, b.Length, null, 0); }
    public string End(string hash) { // returns the full path
        sha.TransformFinalBlock(new byte[0], 0, 0); string h = BitConverter.ToString(sha.Hash).Replace("-", ""); f.Close(); f = null;
        if (got != size || h != hash) { File.Delete(part); throw new IOException("The file arrived damaged. Send it again."); }
        string to = Path.Combine(Folder(), name), b = Path.GetFileNameWithoutExtension(name), x = Path.GetExtension(name);
        for (int i = 2; File.Exists(to) || Directory.Exists(to); i++) to = Path.Combine(Folder(), b + " (" + i + ")" + x);
        File.Move(part, to); return to;
    }
    public void Abort() { if (f == null) return; try { f.Close(); } catch { } f = null; try { File.Delete(part); } catch { } }
}

public class HostForm : ClipForm {
    readonly Socket listener; readonly string code; readonly Label state = new Label(); readonly CheckBox control = new CheckBox();
    volatile Link link; volatile bool canControl = true; int badCodes; public static bool Quiet;
    readonly Dictionary<int, bool> keysDown = new Dictionary<int, bool>(); readonly Dictionary<uint, bool> buttonsDown = new Dictionary<uint, bool>(); SemaphoreSlim credit; readonly FileSink sink = new FileSink();

    public HostForm(Socket l, string pairCode) {
        listener = l; code = pairCode; Text = "BT Desktop - HOST"; FormBorderStyle = FormBorderStyle.FixedSingle; MaximizeBox = false;
        Font = new Font("Segoe UI", 10); AutoScaleMode = AutoScaleMode.None;  StartPosition = FormStartPosition.Manual; Rectangle wa = Screen.PrimaryScreen.WorkingArea; 
        Label c = new Label(); c.Text = "Code: " + code; c.Font = new Font("Segoe UI", 20, FontStyle.Bold); c.SetBounds(12, 8, 310, 42);
        state.SetBounds(14, 54, 305, 44);
        control.Text = "Allow mouse and keyboard control"; control.Checked = true; control.SetBounds(16, 98, 300, 26);
        control.CheckedChanged += delegate { canControl = control.Checked; if (!canControl) ReleaseAll(); };
        Button stop = new Button(); stop.Text = "Stop sharing"; stop.SetBounds(14, 128, 302, 32); stop.Click += delegate { Close(); };
        Controls.AddRange(new Control[] { c, state, control, stop }); Status(false);
        float z; using (Graphics g = Graphics.FromHwnd(IntPtr.Zero)) z = g.DpiX / 96f; // follow the display scaling
        foreach (Control x in Controls) x.SetBounds((int)(x.Left * z), (int)(x.Top * z), (int)(x.Width * z), (int)(x.Height * z));
        ClientSize = new Size((int)(330 * z), (int)(170 * z)); Location = new Point(wa.Right - Width - 20, wa.Bottom - Height - 20);
        Thread t = new Thread(Serve); t.IsBackground = true; t.Start();
        FormClosed += delegate { Link k = link; if (k != null) { ReleaseAll(); k.Close(); } try { listener.Close(); } catch { } };
    }
    void Status(bool on) {
        state.Text = on ? "CONNECTED. The other laptop can see this screen." : "Waiting for the other laptop..."; state.ForeColor = on ? Color.Firebrick : Color.DimGray;
    }
    void Ui(MethodInvoker f) { try { if (IsHandleCreated && !IsDisposed) Invoke(f); } catch { } }
    protected override void ClipboardText(string s) { Link k = link; if (k == null) return; s = Changed(); if (s != null) k.Post(Wire.Pack('T', s)); }

    void Serve() {
        while (!IsHandleCreated) Thread.Sleep(50);
        while (badCodes < 5) {
            Socket s; try { s = listener.Accept(); } catch { return; }
            try {
                s.ReceiveTimeout = 15000; char t; byte[] b = Wire.Receive(s, out t);
                if (b == null || t != 'H') { s.Close(); continue; }
                if (Encoding.UTF8.GetString(b) != code) { badCodes++; Wire.Send(s, Wire.Pack('E', "Wrong code.")); s.Close(); continue; }
                s.ReceiveTimeout = 0;
            } catch { try { s.Close(); } catch { } continue; }
            Link k = new Link(s); credit = new SemaphoreSlim(2); link = k; Ui(delegate { Changed(); Status(true); });
            Thread cap = new Thread(delegate() { try { Grab(k); } catch (Exception e) { if (!Quiet) Console.WriteLine("Capture stopped: " + e.Message); } k.Close(); });
            cap.IsBackground = true; cap.Start();
            try { while (true) { char t; byte[] b = Wire.Receive(s, out t); if (b == null) break; Handle1(t, b); } } catch { }
            link = null; k.Close(); sink.Abort(); ReleaseAll(); Ui(delegate { Status(false); });
        }
        Ui(delegate { state.Text = "Stopped: too many wrong codes. Start again."; });
    }
    void Grab(Link k) {
        int w = 0, h = 0; int[] old = null; Bitmap bmp = null; Point lastCur = new Point(-1, -1);
        Native.SetThreadExecutionState(0x80000003); // keep the screen on while connected
        try {
            while (k.Alive) {
                int nw = Native.GetSystemMetrics(0), nh = Native.GetSystemMetrics(1);
                if (nw != w || nh != h || bmp == null) {
                    w = nw; h = nh; old = null; if (bmp != null) bmp.Dispose(); bmp = new Bitmap(w, h, PixelFormat.Format32bppRgb);
                    k.Post(Wire.Pack('Z', w + "|" + h));
                }
                Point cur; if (Native.GetCursorPos(out cur) && cur != lastCur) { lastCur = cur; k.Post(Wire.Pack('P', cur.X + "|" + cur.Y)); }
                try { using (Graphics g = Graphics.FromImage(bmp)) g.CopyFromScreen(0, 0, 0, 0, new Size(w, h), CopyPixelOperation.SourceCopy); }
                catch (System.ComponentModel.Win32Exception) { Thread.Sleep(500); continue; } // lock screen or UAC prompt
                int[] now = Codec.Pixels(bmp); List<int> ch = Codec.Changed(now, old, w, h);
                if (ch.Count == 0) { Thread.Sleep(40); continue; }
                if (old == null) { old = new int[w * h]; for (int i = 0; i < old.Length; i++) old[i] = -1; }
                if (ch.Count > 80) { // nearest to the mouse first; the rest follows in the next rounds
                    int cols = (w + Codec.T - 1) / Codec.T, cx = cur.X / Codec.T, cy = cur.Y / Codec.T;
                    ch.Sort(delegate(int a, int b) {
                        int da = Sq(a % cols - cx) + Sq(a / cols - cy), db = Sq(b % cols - cx) + Sq(b / cols - cy);
                        return da != db ? da.CompareTo(db) : a.CompareTo(b);
                    });
                    ch.RemoveRange(80, ch.Count - 80);
                }
                byte[] f = Codec.Encode(now, w, h, ch); foreach (int t in ch) Codec.Copy(now, old, w, Codec.Area(t, w, h));
                k.Post(Wire.Pack('F', f));
                while (k.Alive && !credit.Wait(500)) { } // at most two unconfirmed pictures, so the view never lags far behind
            }
        } finally { Native.SetThreadExecutionState(0x80000000); if (bmp != null) bmp.Dispose(); }
    }
    static int Sq(int v) { return v * v; }
    static uint UpOf(uint f) { return f << 1; }
    void Handle1(char t, byte[] b) {
        if (t == 'A') { credit.Release(); return; }
        if (t == 'T') { string s = Encoding.UTF8.GetString(b); if (canControl) Ui(delegate { Put(s); }); return; }
        if (t == 'f' || t == 'd' || t == 'e' || t == 'x') { FilePart(t, b); return; }
        if (!canControl) return;
        if (t == 'M' && b.Length == 12) {
            int x = BitConverter.ToUInt16(b, 0), y = BitConverter.ToUInt16(b, 2); uint f = BitConverter.ToUInt32(b, 4); int d = BitConverter.ToInt32(b, 8);
            lock (buttonsDown) {
                if (f == 2 || f == 8 || f == 0x20) buttonsDown[f] = true; else if (f == 4 || f == 0x10 || f == 0x40) buttonsDown.Remove(f >> 1);
                else if (f != 0 && f != 0x800 && f != 0x1000) return;
            }
            Native.Mouse(x, y, f, d);
        } else if (t == 'K' && b.Length == 6) {
            ushort vk = BitConverter.ToUInt16(b, 0), sc = BitConverter.ToUInt16(b, 2); bool ext = b[4] != 0, up = b[5] != 0; int id = vk | (sc << 8) | (ext ? 1 << 24 : 0);
            lock (keysDown) { if (up) keysDown.Remove(id); else keysDown[id] = true; }
            Native.Key(vk, sc, ext, up);
        }
    }
    void FilePart(char t, byte[] b) {
        Link k = link; if (k == null) return;
        try {
            if (t == 'f') { if (!canControl) throw new IOException("Control is switched off on the other laptop."); sink.Begin(Encoding.UTF8.GetString(b)); k.Post(Wire.Pack('r', "GO")); }
            else if (t == 'x') sink.Abort();
            else if (!sink.Active) return;
            else if (t == 'd') { sink.Add(b); k.Post(Wire.Pack('c', new byte[0])); }
            else {
                string[] h = Encoding.UTF8.GetString(b).Split('|'); string to = sink.End(h[0]); k.Post(Wire.Pack('r', "OK|" + Path.GetFileName(to)));
                Ui(delegate { state.Text = "CONNECTED. File saved: Downloads\\BT-Files\\" + Path.GetFileName(to); });
                if (h.Length > 1 && h[1] == "last") try { System.Diagnostics.Process.Start("explorer.exe", "/select,\"" + to + "\""); } catch { } // show it in its folder
            }
        } catch (Exception e) { sink.Abort(); k.Post(Wire.Pack('r', "ERR|" + e.Message)); }
    }
    void ReleaseAll() { // no key or button may stay pressed when the link ends
        lock (keysDown) { foreach (int id in keysDown.Keys) Native.Key((ushort)(id & 0xFF), (ushort)((id >> 8) & 0xFFFF), (id >> 24) != 0, true); keysDown.Clear(); }
        lock (buttonsDown) { Point p; Native.GetCursorPos(out p); foreach (uint f in buttonsDown.Keys) Native.Mouse(p.X, p.Y, UpOf(f), 0); buttonsDown.Clear(); }
    }
}

public class ViewerForm : ClipForm, IMessageFilter {
    public delegate Socket Dialer();
    readonly Dialer dial; readonly string code; volatile Link link; Bitmap view; int[] px; int w, h; string note = "Connecting..."; bool lost, busy, full;
    readonly System.Windows.Forms.Timer tick = new System.Windows.Forms.Timer(); Point pend, hostCur = new Point(-1, -1); bool hasPend; readonly Dictionary<int, byte[]> down = new Dictionary<int, byte[]>();
    public string Fatal; public static long Bytes, Frames;
    const int Chunk = 16384; volatile bool sending; volatile string banner; volatile string reply; readonly AutoResetEvent replied = new AutoResetEvent(false); SemaphoreSlim room = new SemaphoreSlim(0);
    readonly System.Windows.Forms.Timer hide = new System.Windows.Forms.Timer();

    public ViewerForm(Socket first, Dialer d, string pairCode) {
        dial = d; code = pairCode; Text = "BT Desktop - VIEWER"; BackColor = Color.Black; DoubleBuffered = true; KeyPreview = true;
        Rectangle wa = Screen.PrimaryScreen.WorkingArea; StartPosition = FormStartPosition.Manual; Bounds = new Rectangle(wa.X + wa.Width / 20, wa.Y + wa.Height / 20, wa.Width * 9 / 10, wa.Height * 9 / 10);
        tick.Interval = 25; tick.Tick += delegate { if (hasPend) { hasPend = false; SendMouse(pend, 0, 0); } }; tick.Start(); hide.Interval = 8000; hide.Tick += delegate { hide.Stop(); if (!sending) Banner(null); };
        AllowDrop = true; DragEnter += delegate(object o, DragEventArgs e) { e.Effect = e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None; };
        DragDrop += delegate(object o, DragEventArgs e) { string[] l = e.Data.GetData(DataFormats.FileDrop) as string[]; if (l != null) BeginInvoke((MethodInvoker)delegate { SendFiles(l, true); }); };
        Application.AddMessageFilter(this);
        Load += delegate { Run(first); }; Activated += delegate { SendClip(); }; Deactivate += delegate { KeysUp(); };
        Resize += delegate { Invalidate(); }; FormClosed += delegate { KeysUp(); Link k = link; if (k != null) { Thread.Sleep(100); k.Close(); } };
    }
    void Ui(MethodInvoker f) { try { if (!IsDisposed) BeginInvoke(f); } catch { } }
    void SendClip() { Link k = link; if (k == null) return; string s = Changed(); if (s != null) k.Post(Wire.Pack('T', s)); }
    protected override void ClipboardText(string s) { if (ContainsFocus) SendClip(); }

    void Run(Socket s) {
        Link k = new Link(s); k.Post(Wire.Pack('H', code));
        Thread t = new Thread(delegate() {
            try {
                while (true) {
                    char c; byte[] b = Wire.Receive(s, out c); if (b == null) break;
                    if (c == 'E') { Fatal = Encoding.UTF8.GetString(b); Ui(Close); return; }
                    if (c == 'Z') { string[] p = Encoding.UTF8.GetString(b).Split('|'); int nw = int.Parse(p[0]), nh = int.Parse(p[1]); Invoke((MethodInvoker)delegate { Size1(nw, nh); link = k; if (ContainsFocus) SendClip(); }); }
                    else if (c == 'F') {
                        List<Rectangle> r = Codec.Decode(b, px, w, h); Interlocked.Add(ref Bytes, b.Length); Interlocked.Increment(ref Frames);
                        Invoke((MethodInvoker)delegate { Apply(r); }); k.Post(Wire.Pack('A', new byte[0]));
                    }
                    else if (c == 'P') { string[] p = Encoding.UTF8.GetString(b).Split('|'); Point n = new Point(int.Parse(p[0]), int.Parse(p[1])); Ui(delegate { Mark(); hostCur = n; Mark(); }); }
                    else if (c == 'T') { string x = Encoding.UTF8.GetString(b); Ui(delegate { Put(x); }); }
                    else if (c == 'c') room.Release();
                    else if (c == 'r') { reply = Encoding.UTF8.GetString(b); replied.Set(); room.Release(); }
                }
            } catch { }
            link = null; k.Close(); Ui(delegate { lost = true; busy = false; note = "Link lost. Click here to reconnect."; Text = "BT Desktop - VIEWER - DISCONNECTED"; Invalidate(); });
        });
        t.IsBackground = true; t.Start();
    }
    void Banner(string s) { banner = s; Ui(delegate { Invalidate(new Rectangle(0, ClientSize.Height - 60, ClientSize.Width, 60)); if (s != null && !sending) { hide.Stop(); hide.Start(); } }); }
    static string Mb(long n) { return n < 1048576 ? (n / 1024 + 1) + " KB" : (n / 1048576.0).ToString("0.0") + " MB"; }
    public void SendFiles(string[] paths, bool ask) {
        Link k = link; if (k == null) return; if (sending) { MessageBox.Show(this, "Another file is still being sent.", Text); return; }
        long total = 0; foreach (string p in paths) {
            if (Directory.Exists(p)) { MessageBox.Show(this, "Folders cannot be sent. Make a zip file and send that.\n\n" + p, Text); return; }
            try { total += new FileInfo(p).Length; } catch (Exception e) { MessageBox.Show(this, "This file cannot be read.\n\n" + e.Message, Text); return; }
        }
        if (ask && total > 20L * 1048576) { // Bluetooth carries very roughly 150 KB per second
            long min = total / (150 * 1024) / 60 + 1;
            if (MessageBox.Show(this, Mb(total) + " will take roughly " + min + " minutes over Bluetooth. A USB drive is faster.\n\nSend anyway?", Text, MessageBoxButtons.YesNo) != DialogResult.Yes) return;
        }
        sending = true; Thread t = new Thread(delegate() {
            string end = null;
            try { for (int i = 0; i < paths.Length; i++) end = SendFile(k, paths[i], i == paths.Length - 1); if (paths.Length > 1) end = "Sent " + paths.Length + " files. Saved on the other laptop in Downloads\\BT-Files"; }
            catch (Exception e) { end = "NOT sent: " + e.Message; if (k.Alive) k.Post(Wire.Pack('x', new byte[0])); }
            sending = false; Banner(end);
        });
        t.IsBackground = true; t.Start();
    }
    string Answer(Link k, int seconds) {
        for (int i = 0; i < seconds * 2; i++) { if (replied.WaitOne(500)) { string a = reply; if (a.StartsWith("ERR|")) throw new IOException(a.Substring(4)); return a; } if (!k.Alive) break; }
        throw new IOException("the link was lost.");
    }
    string SendFile(Link k, string path, bool last) {
        string name = Path.GetFileName(path); replied.Reset(); room = new SemaphoreSlim(0);
        using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read)) using (SHA256 sha = SHA256.Create()) {
            long size = f.Length, sent = 0; Banner("Sending " + name + "..."); k.Post(Wire.Pack('f', size + "|" + name)); Answer(k, 30);
            room = new SemaphoreSlim(3); byte[] buf = new byte[Chunk]; int n; System.Diagnostics.Stopwatch w = System.Diagnostics.Stopwatch.StartNew(); long shown = -1000;
            while ((n = f.Read(buf, 0, buf.Length)) > 0) {
                while (!room.Wait(500)) if (!k.Alive) throw new IOException("the link was lost."); // small steps keep mouse and keyboard responsive
                if (replied.WaitOne(0)) { string a = reply; throw new IOException(a.StartsWith("ERR|") ? a.Substring(4) : a); }
                byte[] c = new byte[n]; Buffer.BlockCopy(buf, 0, c, 0, n); sha.TransformBlock(c, 0, n, null, 0); k.Post(Wire.Pack('d', c)); sent += n;
                if (w.ElapsedMilliseconds - shown > 500) {
                    shown = w.ElapsedMilliseconds; double v = sent / Math.Max(0.5, w.Elapsed.TotalSeconds); long left = (long)((size - sent) / v);
                    Banner("Sending " + name + "   " + (sent * 100 / Math.Max(1, size)) + "%   " + Mb(sent) + " of " + Mb(size) + "   about " + (left / 60) + ":" + (left % 60).ToString("00") + " left");
                }
            }
            sha.TransformFinalBlock(new byte[0], 0, 0); k.Post(Wire.Pack('e', BitConverter.ToString(sha.Hash).Replace("-", "") + (last ? "|last" : "|more")));
            string r = Answer(k, 120); return "Sent. Saved on the other laptop: Downloads\\BT-Files\\" + r.Substring(3);
        }
    }
    void PickFile() { using (OpenFileDialog d = new OpenFileDialog()) { d.Multiselect = true; d.Title = "Send files to the other laptop"; if (d.ShowDialog(this) == DialogResult.OK) SendFiles(d.FileNames, true); } }
    void Size1(int nw, int nh) {
        w = nw; h = nh; px = new int[w * h]; if (view != null) view.Dispose(); view = new Bitmap(w, h, PixelFormat.Format32bppRgb);
        lost = false; note = null; Text = "BT Desktop - VIEWER - F11 = full screen - to send a file, drop it here or press Shift+F11"; Invalidate();
    }
    void Apply(List<Rectangle> rs) {
        BitmapData d = view.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadWrite, PixelFormat.Format32bppRgb);
        foreach (Rectangle r in rs) for (int y = r.Top; y < r.Bottom; y++) Marshal.Copy(px, y * w + r.Left, IntPtr.Add(d.Scan0, y * d.Stride + r.Left * 4), r.Width);
        view.UnlockBits(d); RectangleF a = Area(); float z = a.Width / w;
        foreach (Rectangle r in rs) Invalidate(Rectangle.Ceiling(new RectangleF(a.X + r.X * z - 2, a.Y + r.Y * z - 2, r.Width * z + 4, r.Height * z + 4)));
    }
    RectangleF Area() { // where the host screen is drawn: centered, never enlarged
        Size c = ClientSize; if (w == 0) return RectangleF.Empty; float z = Math.Min(1f, Math.Min((float)c.Width / w, (float)c.Height / h));
        return new RectangleF((int)((c.Width - w * z) / 2), (int)((c.Height - h * z) / 2), w * z, h * z);
    }
    void Mark() { if (w == 0) return; RectangleF a = Area(); float z = a.Width / w; Invalidate(new Rectangle((int)(a.X + hostCur.X * z) - 3, (int)(a.Y + hostCur.Y * z) - 3, 24, 28)); }
    protected override void OnPaint(PaintEventArgs e) {
        if (view != null) {
            RectangleF a = Area(); bool same = Math.Abs(a.Width - w) < 0.5;
            e.Graphics.InterpolationMode = same ? InterpolationMode.NearestNeighbor : InterpolationMode.HighQualityBilinear; e.Graphics.PixelOffsetMode = PixelOffsetMode.Half;
            e.Graphics.DrawImage(view, a, new RectangleF(0, 0, w, h), GraphicsUnit.Pixel);
            if (!ContainsFocus && hostCur.X >= 0 && !lost) {
                float z = a.Width / w, x = a.X + hostCur.X * z, y = a.Y + hostCur.Y * z; PointF[] p = { new PointF(x, y), new PointF(x, y + 16), new PointF(x + 4, y + 12), new PointF(x + 11, y + 11) };
                e.Graphics.FillPolygon(Brushes.White, p); e.Graphics.DrawPolygon(Pens.Black, p);
            }
        }
        string bn = banner; if (bn != null) using (Font f = new Font("Segoe UI", 11)) using (Brush b = new SolidBrush(Color.FromArgb(230, 20, 60, 120))) {
            SizeF s = e.Graphics.MeasureString(bn, f); float x = (ClientSize.Width - s.Width) / 2, y = ClientSize.Height - s.Height - 16;
            e.Graphics.FillRectangle(b, x - 14, y - 6, s.Width + 28, s.Height + 12); e.Graphics.DrawString(bn, f, Brushes.White, x, y);
        }
        if (note != null) using (Font f = new Font("Segoe UI", 16)) {
            SizeF s = e.Graphics.MeasureString(note, f); float x = (ClientSize.Width - s.Width) / 2, y = (ClientSize.Height - s.Height) / 2;
            using (Brush b = new SolidBrush(Color.FromArgb(220, 20, 20, 20))) e.Graphics.FillRectangle(b, x - 20, y - 14, s.Width + 40, s.Height + 28);
            e.Graphics.DrawString(note, f, Brushes.White, x, y);
        }
    }
    bool Map(Point p, out Point o) {
        RectangleF a = Area(); o = Point.Empty; if (w == 0 || a.Width < 1) return false; float z = a.Width / w; int x = (int)((p.X - a.X) / z), y = (int)((p.Y - a.Y) / z);
        o = new Point(Math.Max(0, Math.Min(w - 1, x)), Math.Max(0, Math.Min(h - 1, y))); return x >= 0 && y >= 0 && x < w && y < h;
    }
    void SendMouse(Point p, uint flag, int data) {
        Link k = link; if (k == null) return; byte[] m = new byte[12];
        BitConverter.GetBytes((ushort)p.X).CopyTo(m, 0); BitConverter.GetBytes((ushort)p.Y).CopyTo(m, 2); BitConverter.GetBytes(flag).CopyTo(m, 4); BitConverter.GetBytes(data).CopyTo(m, 8); k.Post(Wire.Pack('M', m));
    }
    static uint Flag(MouseButtons b) { return b == MouseButtons.Left ? 2u : b == MouseButtons.Right ? 8u : b == MouseButtons.Middle ? 0x20u : 0u; }
    protected override void OnMouseMove(MouseEventArgs e) { Point p; if (Map(e.Location, out p) || e.Button != MouseButtons.None) { pend = p; hasPend = true; } }
    protected override void OnMouseDown(MouseEventArgs e) {
        if (lost) { Reconnect(); return; }
        Point p; if (Map(e.Location, out p) && Flag(e.Button) != 0) { hasPend = false; SendMouse(p, Flag(e.Button), 0); }
    }
    protected override void OnMouseUp(MouseEventArgs e) { Point p; Map(e.Location, out p); if (Flag(e.Button) != 0) { hasPend = false; SendMouse(p, Flag(e.Button) << 1, 0); } }
    protected override void OnMouseWheel(MouseEventArgs e) { Point p; if (Map(e.Location, out p)) SendMouse(p, 0x800, e.Delta); }
    void Reconnect() {
        if (busy) return; busy = true; note = "Connecting..."; Invalidate();
        Thread t = new Thread(delegate() {
            try { Socket s = dial(); Ui(delegate { Run(s); }); }
            catch (Exception ex) { string m = ex.Message; Ui(delegate { busy = false; note = "Could not connect. Click to try again. (" + m + ")"; Invalidate(); }); }
        });
        t.IsBackground = true; t.Start();
    }
    public bool PreFilterMessage(ref Message m) { // all keys go to the host, except F11
        if (m.Msg < 0x100 || m.Msg > 0x109 || !ContainsFocus) return false;
        if (m.Msg != 0x100 && m.Msg != 0x101 && m.Msg != 0x104 && m.Msg != 0x105) return true;
        int vk = (int)((long)m.WParam & 0xFF); long l = (long)m.LParam; int sc = (int)((l >> 16) & 0xFF); bool ext = ((l >> 24) & 1) != 0, up = m.Msg == 0x101 || m.Msg == 0x105;
        if (vk == 0x7A) { if (!up && ((l >> 30) & 1) == 0) { if ((ModifierKeys & Keys.Shift) != 0) BeginInvoke((MethodInvoker)PickFile); else FullScreen(); } return true; }
        byte[] b = new byte[6]; b[0] = (byte)vk; b[2] = (byte)sc; b[4] = (byte)(ext ? 1 : 0); b[5] = (byte)(up ? 1 : 0); int id = vk | (ext ? 256 : 0);
        if (up) down.Remove(id); else down[id] = b;
        Link k = link; if (k != null) k.Post(Wire.Pack('K', b)); return true;
    }
    void KeysUp() { Link k = link; foreach (byte[] b in down.Values) { byte[] u = (byte[])b.Clone(); u[5] = 1; if (k != null) k.Post(Wire.Pack('K', u)); } down.Clear(); }
    void FullScreen() {
        full = !full; if (full) { FormBorderStyle = FormBorderStyle.None; WindowState = FormWindowState.Normal; Bounds = Screen.FromControl(this).Bounds; TopMost = true; }
        else { TopMost = false; FormBorderStyle = FormBorderStyle.Sizable; Rectangle a = Screen.FromControl(this).WorkingArea; Bounds = new Rectangle(a.X + a.Width / 20, a.Y + a.Height / 20, a.Width * 9 / 10, a.Height * 9 / 10); }
    }
}

public static class BtDesktop {
    public static void RunHost(Socket listener, string code) { Native.Dpi(); Application.EnableVisualStyles(); Application.Run(new HostForm(listener, code)); }
    public static string RunViewer(ViewerForm.Dialer dial, string code) {
        Socket s = dial(); Native.Dpi(); Application.EnableVisualStyles(); ViewerForm f = new ViewerForm(s, dial, code); Application.Run(f); return f.Fatal ?? "Closed.";
    }
    public static string RunViewerBt(ulong address, int channel, string code) { return RunViewer(delegate() { return BtEndPoint.Dial(address, channel); }, code); }
}
'@

function Get-PairedDevice {
    Get-PnpDevice -Class Bluetooth -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.InstanceId -match '^BTHENUM\\DEV_([0-9A-Fa-f]{12})') {
            [pscustomobject]@{ Name = $_.FriendlyName; Address = [Convert]::ToUInt64($Matches[1], 16) }
        }
    } | Sort-Object Name, Address -Unique
}

function New-PairCode {
    $rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
    $b = New-Object byte[] 4
    $rng.GetBytes($b)
    ([BitConverter]::ToUInt32($b, 0) % 1000000).ToString('D6')
}

try {
    if ($Mode -eq '') {
        Write-Host ''
        Write-Host '  1 = HOST    laptop with VPN / MobaXterm (start this one first)'
        Write-Host '  2 = VIEWER  laptop with internet'
        Write-Host ''
        $answer = Read-Host 'Choose 1 or 2'
        if ($answer -eq '1') { $Mode = 'Host' } elseif ($answer -eq '2') { $Mode = 'Viewer' } else { throw 'Please choose 1 or 2.' }
    }
    if ($Mode -eq 'Host') {
        $code = New-PairCode
        $listener = [BtEndPoint]::Listen($Channel)
        Write-Host "CODE: $code   Type this code on the other laptop. Keep this window open (you can minimize it)." -ForegroundColor Green
        [BtDesktop]::RunHost($listener, $code)
    } else {
        $devices = @(Get-PairedDevice)
        if ($devices.Count -eq 0) { throw 'No paired Bluetooth device was found. Pair the two laptops first.' }
        for ($i = 0; $i -lt $devices.Count; $i++) { Write-Host ("  {0}. {1}" -f ($i + 1), $devices[$i].Name) }
        $n = 0
        if (-not [int]::TryParse((Read-Host 'Number of the VPN laptop'), [ref]$n) -or $n -lt 1 -or $n -gt $devices.Count) { throw 'That number is not in the list.' }
        $code = (Read-Host 'Code shown on the VPN laptop').Trim()
        Write-Host 'Connecting...'
        Write-Host ([BtDesktop]::RunViewerBt($devices[$n - 1].Address, $Channel, $code)) -ForegroundColor Yellow
    }
} catch {
    $e = $_.Exception
    while ($e.InnerException) { $e = $e.InnerException }
    Write-Host "ERROR: $($e.Message)" -ForegroundColor Red
    Write-Host 'Check: Bluetooth is on, both laptops are paired, and option 1 is running on the VPN laptop.'
}
