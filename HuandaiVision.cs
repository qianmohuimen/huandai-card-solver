using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class NativeOverlayHelper {
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    [DllImport("user32.dll")]
    private static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern bool GetClientRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern bool ClientToScreen(IntPtr hWnd, ref POINT lpPoint);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint crKey, byte bAlpha, uint dwFlags);

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT { public int X, Y; }

    private const uint WDA_NONE = 0x00000000;
    private const uint WDA_EXCLUDEFROMCAPTURE = 0x00000011;
    private const int GWL_EXSTYLE = -20;
    private const int WS_EX_LAYERED = 0x00080000;
    private const uint LWA_ALPHA = 0x00000002;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWCP_ROUND = 2;

    public static void EnableDpiAwareness() {
        try { SetProcessDPIAware(); } catch {}
    }

    // Native Windows 11 hardware rounded corners (silently ignored on Windows 10)
    public static void EnableNativeRoundedCorners(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) return;
        try {
            int pref = DWMWCP_ROUND;
            DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ref pref, sizeof(int));
        } catch {}
    }

    // Hardware DWM uniform opacity on native WindowChrome windows (fast resize & drag!)
    public static bool SetWindowAlpha(IntPtr hwnd, double opacity) {
        if (hwnd == IntPtr.Zero) return false;
        try {
            int ex = GetWindowLong(hwnd, GWL_EXSTYLE);
            if ((ex & WS_EX_LAYERED) == 0) {
                SetWindowLong(hwnd, GWL_EXSTYLE, ex | WS_EX_LAYERED);
            }
            int a = (int)Math.Round(Math.Max(0.25, Math.Min(1.0, opacity)) * 255.0);
            return SetLayeredWindowAttributes(hwnd, 0, (byte)a, LWA_ALPHA);
        } catch { return false; }
    }

    // Lock WM_SIZING rectangle to exact aspectRatio across all 8 resize edges/corners (zero letterbox!)
    public static void AdjustSizingRect(IntPtr lParam, int edge, double aspectRatio, int minPxW, int maxPxW) {
        if (lParam == IntPtr.Zero || aspectRatio <= 0.1) return;
        RECT rc = (RECT)Marshal.PtrToStructure(lParam, typeof(RECT));
        int w = rc.Right - rc.Left;
        int h = rc.Bottom - rc.Top;
        int newW = (edge == 3 || edge == 6) ? (int)Math.Round(h * aspectRatio) : w;
        if (newW < minPxW) newW = minPxW;
        if (newW > maxPxW) newW = maxPxW;
        int newH = Math.Max(26, (int)Math.Round(newW / aspectRatio));

        if (edge == 1 || edge == 4 || edge == 7) rc.Left = rc.Right - newW;
        else rc.Right = rc.Left + newW;

        if (edge == 3 || edge == 4 || edge == 5) rc.Top = rc.Bottom - newH;
        else rc.Bottom = rc.Top + newH;

        Marshal.StructureToPtr(rc, lParam, false);
    }

    public static bool SetAntiCapture(IntPtr hwnd, bool enabled) {
        if (hwnd == IntPtr.Zero) return false;
        try { return SetWindowDisplayAffinity(hwnd, enabled ? WDA_EXCLUDEFROMCAPTURE : WDA_NONE); } catch { return false; }
    }

    public static bool ExcludeWindowFromCapture(IntPtr hwnd) {
        return SetAntiCapture(hwnd, true);
    }

    public static Rectangle GetWindowScreenRect(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) return Rectangle.Empty;
        try {
            RECT rc;
            if (GetWindowRect(hwnd, out rc)) {
                int w = rc.Right - rc.Left;
                int h = rc.Bottom - rc.Top;
                if (w > 0 && h > 0) return new Rectangle(rc.Left, rc.Top, w, h);
            }
        } catch {}
        return Rectangle.Empty;
    }

    // Automatically locate Endfield game window client area (excludes title bar & taskbar!)
    public static Rectangle FindGameClientRect(out bool isMinimized, out string matchedTitle) {
        Rectangle found = Rectangle.Empty;
        bool minimized = false;
        string title = "";
        int bestArea = 0;

        try {
            EnumWindows((hWnd, lParam) => {
                if (!IsWindowVisible(hWnd)) return true;
                var sb = new StringBuilder(256);
                int len = GetWindowText(hWnd, sb, 256);
                if (len <= 0) return true;
                string s = sb.ToString();
                if (s.IndexOf("Endfield", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    s.Contains("终末地")) {
                    // Ignore our own overlay window if its title contains 终末地
                    if (s.Contains("DouZero") || s.Contains("求解器") || s.Contains("记牌器")) return true;
                    if (IsIconic(hWnd)) {
                        minimized = true;
                        title = s;
                        return true;
                    }
                    RECT rc;
                    if (GetClientRect(hWnd, out rc)) {
                        int cw = rc.Right - rc.Left;
                        int ch = rc.Bottom - rc.Top;
                        if (cw >= 640 && ch >= 360 && cw * ch > bestArea) {
                            POINT pt = new POINT { X = 0, Y = 0 };
                            if (ClientToScreen(hWnd, ref pt)) {
                                bestArea = cw * ch;
                                found = new Rectangle(pt.X, pt.Y, cw, ch);
                                minimized = false;
                                title = s;
                            }
                        }
                    }
                }
                return true;
            }, IntPtr.Zero);
        } catch {}

        isMinimized = minimized && found.IsEmpty;
        matchedTitle = title;
        return found;
    }
}

public class HuandaiVisionEngine {
    public const int TW = 20;
    public const int TH = 28;

    public class GlyphComp {
        public int X0, Y0, X1, Y1, Area, Color; // 1=Red(Pink-Magenta), 2=Black(Charcoal)
        public int W { get { return X1 - X0 + 1; } }
        public int H { get { return Y1 - Y0 + 1; } }
        public double Fill { get { return (double)Area / (W * H); } }
        public byte[] Bits;
    }

    public class CardMatch {
        public string Rank; // "BIG", "SML", "2","A","K","Q","J","10","9","8","7","6","5","4","3"
        public double Score;
        public int X, Y, W, H, Color;
    }

    public class TableScanResult {
        public List<CardMatch> Bottom3 = new List<CardMatch>();
        public List<CardMatch> LeftPlayed = new List<CardMatch>();
        public List<CardMatch> RightPlayed = new List<CardMatch>();
        public List<CardMatch> MyPlayed = new List<CardMatch>();
        public List<CardMatch> MyHand = new List<CardMatch>();
        // Detected Landlord seat: -1=Unknown, 0=Me, 1=Right, 2=Left
        public int DetectedLandlordSeat = -1;
        // Real-time remaining card counts read directly from HUD under player names (-1=Not detected)
        public int DetectedLeftCount = -1;
        public int DetectedRightCount = -1;
        public int DetectedMyCount = -1;
        // Turn timer ring indicator: -1=None/Transition/GameOver, 0=Me, 1=Right, 2=Left
        public int ActiveTurnSeat = -1;
        // "无牌可出" dark banner with bright yellow bottom accent line
        public bool HasNoPlayBanner = false;
        // True if at least one solid role badge (green/yellow) is visible (false on bidding / settlement screens)
        public bool HasAnyRoleBadge = false;
        public bool IsBiddingButtonVisible = false;
        // Bidding Phase detections (when Bottom3==0 & !HasAnyRoleBadge)
        public int StartBidderSeat = -1; // Yellow flag ▼⚑/◀⚑/▶⚑: -1=None, 0=Me, 1=Right, 2=Left
        public int LeftBidAction = 0;    // 0=None, 1=Bid("抢夺上位"), 2=Pass("放弃")
        public int RightBidAction = 0;   // 0=None, 1=Bid("抢夺上位"), 2=Pass("放弃")
        // In-game pass speech bubble detections
        public bool LeftPassBubble = false;
        public bool RightPassBubble = false;
        public bool SkippedUnchangedFrame = false;
        public long ElapsedMs;
    }

    private readonly Dictionary<string, byte[]> Templates = new Dictionary<string, byte[]>();
    private readonly List<Tuple<string, byte[]>> HudDigitTemplates = new List<Tuple<string, byte[]>>();
    private byte[] _lastFrameSample = null;
    private Rectangle _lastCaptureRect = Rectangle.Empty;
    private Bitmap _captureBuf = null;

    public HuandaiVisionEngine() {
        LoadBuiltInTemplates();
    }

    public void ResetFrameCache() {
        _lastFrameSample = null;
        _lastCaptureRect = Rectangle.Empty;
    }

    private static byte[] UnpackTemplate(string b64) {
        byte[] packed = Convert.FromBase64String(b64);
        byte[] bits = new byte[TW * TH];
        for (int i = 0; i < TW * TH; i++) {
            bits[i] = (byte)(((packed[i >> 3] >> (i & 7)) & 1) != 0 ? 1 : 0);
        }
        return bits;
    }

    private void AddPackedTemplate(string rank, string b64) {
        byte[] bits = UnpackTemplate(b64);
        Templates[rank] = bits;
        if (rank.Length == 1 && rank[0] >= '0' && rank[0] <= '9') {
            HudDigitTemplates.Add(Tuple.Create(rank, bits));
        }
    }

    private void LoadBuiltInTemplates() {
        AddPackedTemplate("2", "wD8A/w/4/8MPPz7A9wH4D4APAPAAAA8A8ACADwB4AMAHAD4A8AGADwB8AOADAA8AfADgAwAfAPgAwAcAPwDw/////////w==");
        AddPackedTemplate("A", "AAcA8AAADwD4AIAfAPgBwB8A3APAOQCeA+B4AA4H4HAABw9w4AAHDnjggf8f+P/B/z/8/8MBOByA5wB4DgDnAHAHAH8A4A==");
        AddPackedTemplate("Q", "wD8A/gfw/4EPPjzA4wF4HgDnAPAPAP4A4A8A/gDgDwD+AOAPAP4A4A4A7wBwHoDHAXg4wIP/H/D/AP4HAP8AAB4AwAcA+A==");
        AddPackedTemplate("J", "AIAPAPgAgA8A+ACADwD4AIAPAPgAgA8A+ACADwD4AIAPAPgAgA8A+ACADwD4AIAPAPgAgA8A+B7A/wH8f/Dn/z/8/wH+Aw==");
        AddPackedTemplate("1", "APAPgP8A/g/8//D/z/////ePH/8g8A8A/wDwDwD/APAPAP8A8A8A/wDwDwD/APAPAP8A8A8A/wDwDwD/APAPAP8A8A8A/w==");
        AddPackedTemplate("0", "AP8A/j/w/4f///iAzwfgPgDuA8AeAOwBwB8A+AGAHwD4AQAfAPABAB8A8AEAHwDgAUAeAOQDwD4Axgdw+IEH/3/g/wf8Hw==");
        AddPackedTemplate("9", "wH8A/w/4/8Mffz7A9wH4HwD/APAPAP8A8A8A/wHwHwDvAfg+wM//f/j/B/49AOABAB8A+ACABwA8AOADAB4A8ACABwA8AA==");
        AddPackedTemplate("7", "/////////////wAADwB4AMAHADwA4AMAHgDwAQAPAHgAgAcAPADAAwAeAOABAA8A8ACABwA4AMADAD4A4AEAHwDwAIAHAA==");
        AddPackedTemplate("6", "ADwA4AMAHgDwAIAHAHwAwAMAHgDwAAAPAHh+wP8f/P/jD34+gP8D+D8A/wHwHwD/AfAfAP8D8D6A7wd4fOCH/z/w/wH8Bw==");
        AddPackedTemplate("5", "+P+D/z/4/8P/PzwAwAEAHADAAQAeAODBAY5/4P8f/v/jBz8ewIcA+AAADwDwAAAPAPAAAP8A8A+A7wF4fuDD/z/4/wD8Aw==");
        AddPackedTemplate("4", "APwBwB8A/gHwHwDvAXgegOMBPB7g4QEOHvDgAQceeODBAx4c4OEBHg/g8QAe/////////w8AHgDgAQAeAOABAB4A4AEADg==");
        AddPackedTemplate("3", "wH8A/x/4/8Offz7A7wHwDgCPAPAAAA8A8AAABwA4AP8B8A8A/wMAfgCADwDwAAAPAPAAAP8A8B8A7wH4fsDH/z/4/wH+Bw==");
        AddPackedTemplate("K", "B4B3ADwH4HMAHwfwcIAHBzxw4AMHH3DwAIcHcDwA5wNwfwD/D/D3AD8f8OEDDzzwwAcH+HAADwfwcQAeB8BzAHwHgH8A8A==");
        AddPackedTemplate("8", "wD8A/w/4/8EHPj6A5wF4HgDnAXAeAOcBeDyAgwce8P8A/Af4/8EfPz6A9wHwDwD/APAPAP8A8A8A/wHwPsDH/z/4/wH+Bw==");

        // Dedicated rounded HUD '0' extracted from live Endfield HUD font
        HudDigitTemplates.Add(Tuple.Create("0", UnpackTemplate("AB8A8AHgfwD/H/j5wwc8PoDnAXgOAP8A8A8A/wDwDwD/APAPAP8A8A8A/wDwDwD/APAeAO8BeD6Axwc8+P8D/x/gfwD4AQ==")));
    }

    private static bool IsWhiteCard(byte r, byte g, byte b) {
        return r >= 195 && g >= 195 && b >= 195 && Math.Abs(r - g) < 34 && Math.Abs(r - b) < 34;
    }

    private static int ClassifyInk(byte r, byte g, byte b, bool relaxedTableInk) {
        if (relaxedTableInk) {
            // Table cards: recover anti-aliased thin strokes AND shadowed pink/magenta ink (e.g. right stroke of '10' under neighbor card shadow!)
            if ((r >= 140 && g <= 148 && (r - g) >= 45 && b >= 35) ||
                (r >= 92 && g <= 95 && (r - g) >= 45 && (b - g) >= 12)) return 1;
            if (r <= 128 && g <= 128 && b <= 128 && (Math.Max(r, Math.Max(g, b)) - Math.Min(r, Math.Min(g, b))) <= 40) return 2;
            return 0;
        }
        // Pink-magenta suit/rank (including shadowed right edge of overlapped '10')
        if ((r >= 142 && g <= 130 && (r - g) >= 60 && b >= 38) ||
            (r >= 92 && g <= 95 && (r - g) >= 48 && (b - g) >= 12)) return 1;
        // Charcoal-black suit/rank
        if (r <= 118 && g <= 118 && b <= 118 && (Math.Max(r, Math.Max(g, b)) - Math.Min(r, Math.Min(g, b))) <= 40) return 2;
        return 0;
    }

    private static byte[] RasterizeComp(int[,] ink, int x0, int y0, int x1, int y1, int col) {
        byte[] bits = new byte[TW * TH];
        int bw = x1 - x0 + 1, bh = y1 - y0 + 1;
        for (int ty = 0; ty < TH; ty++) {
            int sy0 = y0 + (ty * bh) / TH;
            int sy1 = y0 + ((ty + 1) * bh) / TH;
            if (sy1 <= sy0) sy1 = sy0 + 1;
            if (sy1 > y1 + 1) sy1 = y1 + 1;
            for (int tx = 0; tx < TW; tx++) {
                int sx0 = x0 + (tx * bw) / TW;
                int sx1 = x0 + ((tx + 1) * bw) / TW;
                if (sx1 <= sx0) sx1 = sx0 + 1;
                if (sx1 > x1 + 1) sx1 = x1 + 1;
                int hit = 0, tot = 0;
                for (int sy = sy0; sy < sy1; sy++)
                    for (int sx = sx0; sx < sx1; sx++) { tot++; if (ink[sy, sx] == col) hit++; }
                bits[ty * TW + tx] = (hit * 2 >= tot) ? (byte)1 : (byte)0;
            }
        }
        return bits;
    }

    private static byte[] RasterizeMask(bool[,] fg, int x0, int y0, int x1, int y1) {
        byte[] bits = new byte[TW * TH];
        int bw = x1 - x0 + 1, bh = y1 - y0 + 1;
        for (int ty = 0; ty < TH; ty++) {
            int sy0 = y0 + (ty * bh) / TH;
            int sy1 = y0 + ((ty + 1) * bh) / TH;
            if (sy1 <= sy0) sy1 = sy0 + 1;
            if (sy1 > y1 + 1) sy1 = y1 + 1;
            for (int tx = 0; tx < TW; tx++) {
                int sx0 = x0 + (tx * bw) / TW;
                int sx1 = x0 + ((tx + 1) * bw) / TW;
                if (sx1 <= sx0) sx1 = sx0 + 1;
                if (sx1 > x1 + 1) sx1 = x1 + 1;
                int hit = 0, tot = 0;
                for (int sy = sy0; sy < sy1; sy++)
                    for (int sx = sx0; sx < sx1; sx++) { tot++; if (fg[sy, sx]) hit++; }
                bits[ty * TW + tx] = (hit * 2 >= tot) ? (byte)1 : (byte)0;
            }
        }
        return bits;
    }

    private static double CompareBits(byte[] a, byte[] b) {
        int inter = 0, sumA = 0, sumB = 0, match = 0;
        for (int i = 0; i < a.Length; i++) {
            int av = a[i], bv = b[i];
            if (av == 1 && bv == 1) inter++;
            sumA += av; sumB += bv;
            if (av == bv) match++;
        }
        if (sumA + sumB == 0) return 0;
        return 0.72 * ((2.0 * inter) / (sumA + sumB)) + 0.28 * ((double)match / a.Length);
    }

    // Perspective deskew + thin-stroke dilation matcher for angled small table cards
    private static byte[] DilateHorizontal1(byte[] src) {
        byte[] dst = new byte[TW * TH];
        for (int y = 0; y < TH; y++) {
            int row = y * TW;
            for (int x = 0; x < TW; x++) {
                byte v = src[row + x];
                if (v == 0 && x > 0 && src[row + x - 1] == 1) v = 1;
                if (v == 0 && x + 1 < TW && src[row + x + 1] == 1) v = 1;
                dst[row + x] = v;
            }
        }
        return dst;
    }

    private static double CompareBitsDeskew(byte[] a, byte[] b, double fill) {
        double best = CompareBits(a, b);
        if (best >= 0.86) return best;
        double[] shears = { -3.4, -1.8, 1.8, 3.4 };
        for (int si = 0; si < shears.Length; si++) {
            double sh = shears[si];
            int inter = 0, sumA = 0, sumB = 0, match = 0;
            for (int y = 0; y < TH; y++) {
                int shift = (int)Math.Round(sh * (0.5 - (double)y / (TH - 1)));
                int row = y * TW;
                for (int x = 0; x < TW; x++) {
                    int sx = x + shift;
                    int av = (sx >= 0 && sx < TW) ? a[row + sx] : 0;
                    int bv = b[row + x];
                    if (av == 1 && bv == 1) inter++;
                    sumA += av; sumB += bv;
                    if (av == bv) match++;
                }
            }
            if (sumA + sumB > 0) {
                double sc = 0.72 * ((2.0 * inter) / (sumA + sumB)) + 0.28 * ((double)match / a.Length);
                if (sc > best) best = sc;
            }
        }
        if (fill < 0.30 && best < 0.82) {
            byte[] thick = DilateHorizontal1(a);
            double sc = CompareBits(thick, b);
            if (sc > best) best = sc;
        }
        return best;
    }

    // Ultra-fast coarse frame signature (~1ms) over table, hand, bottom3, and HUD strips to skip static frames
    private static byte[] SampleFrameSignature(Bitmap bmp) {
        const int GX = 24, GY = 16;
        byte[] sig = new byte[GX * GY];
        int w = bmp.Width, h = bmp.Height;
        var data = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        int stride = data.Stride;
        IntPtr scan0 = data.Scan0;
        byte[] rowBuf = new byte[stride];
        int idx = 0;
        for (int gy = 0; gy < GY; gy++) {
            int sy = (int)((0.04 + 0.88 * gy / (GY - 1)) * (h - 1));
            Marshal.Copy(IntPtr.Add(scan0, sy * stride), rowBuf, 0, stride);
            for (int gx = 0; gx < GX; gx++) {
                int sx = (int)((0.06 + 0.88 * gx / (GX - 1)) * (w - 1));
                int p = sx * 4;
                sig[idx++] = (byte)((rowBuf[p] + rowBuf[p + 1] * 2 + rowBuf[p + 2]) >> 2);
            }
        }
        bmp.UnlockBits(data);
        return sig;
    }

    private static bool IsFrameStatic(byte[] prev, byte[] cur) {
        if (prev == null || cur == null || prev.Length != cur.Length) return false;
        int diffPts = 0;
        for (int i = 0; i < cur.Length; i++) {
            if (Math.Abs(prev[i] - cur[i]) >= 12) {
                diffPts++;
                if (diffPts >= 4) return false;
            }
        }
        return true;
    }

    private static List<GlyphComp> ExtractComponents(Bitmap bmp, Rectangle roi, int minCompH, int maxCompH, bool requireCardBody) {
        var list = new List<GlyphComp>();
        int xStart = Math.Max(0, roi.X);
        int yStart = Math.Max(0, roi.Y);
        int w = Math.Min(bmp.Width - xStart, roi.Width);
        int h = Math.Min(bmp.Height - yStart, roi.Height);
        if (w <= 10 || h <= 10) return list;

        var data = bmp.LockBits(new Rectangle(xStart, yStart, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] buf = new byte[data.Stride * h];
        Marshal.Copy(data.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(data);
        int stride = data.Stride;

        bool[,] white = new bool[h, w];
        int[,] ink = new int[h, w];
        for (int y = 0; y < h; y++) {
            int row = y * stride;
            for (int x = 0; x < w; x++) {
                byte b = buf[row + x * 4];
                byte g = buf[row + x * 4 + 1];
                byte r = buf[row + x * 4 + 2];
                white[y, x] = IsWhiteCard(r, g, b);
                ink[y, x] = ClassifyInk(r, g, b, requireCardBody);
            }
        }

        bool[,] vis = new bool[h, w];
        int[] dx = {1,-1,0,0,1,1,-1,-1};
        int[] dy = {0,0,1,-1,1,-1,1,-1};
        var q = new Queue<int>();

        for (int y = 1; y < h - 1; y++) {
            for (int x = 1; x < w - 1; x++) {
                if (vis[y, x] || ink[y, x] == 0) continue;
                int col = ink[y, x];
                int x0 = x, x1 = x, y0 = y, y1 = y, area = 0;
                vis[y, x] = true;
                q.Enqueue(y * w + x);
                while (q.Count > 0) {
                    int cur = q.Dequeue();
                    int cy = cur / w, cx = cur % w;
                    area++;
                    if (cx < x0) x0 = cx; if (cx > x1) x1 = cx;
                    if (cy < y0) y0 = cy; if (cy > y1) y1 = cy;
                    for (int k = 0; k < 8; k++) {
                        int nx = cx + dx[k], ny = cy + dy[k];
                        if (nx >= 0 && nx < w && ny >= 0 && ny < h && !vis[ny, nx] && ink[ny, nx] == col) {
                            vis[ny, nx] = true;
                            q.Enqueue(ny * w + nx);
                        }
                    }
                }
                int bw = x1 - x0 + 1, bh = y1 - y0 + 1;
                if (bh < minCompH || bh > maxCompH || bw < 3 || bw > maxCompH * 1.55 || area < 12) continue;

                int wCnt = 0, tCnt = 0;
                int pad = Math.Max(2, bh / 14);
                for (int bx = Math.Max(0, x0 - pad); bx <= Math.Min(w - 1, x1 + pad); bx += 2) {
                    if (y0 - pad >= 0) { tCnt++; if (white[y0 - pad, bx]) wCnt++; }
                    if (y1 + pad < h)  { tCnt++; if (white[y1 + pad, bx]) wCnt++; }
                }
                for (int by = Math.Max(0, y0); by <= Math.Min(h - 1, y1); by += 2) {
                    if (x0 - pad >= 0) { tCnt++; if (white[by, x0 - pad]) wCnt++; }
                    if (x1 + pad < w)  { tCnt++; if (white[by, x1 + pad]) wCnt++; }
                }
                // Slightly relaxed white border ratio (0.30) so outermost tilted card next to card border never drops
                if (tCnt == 0 || (double)wCnt / tCnt < 0.35) continue;

                if (requireCardBody) {
                    int bodyY0 = y1 + 2;
                    int bodyY1 = Math.Min(h - 1, y1 + (int)(bh * 1.15));
                    if (bodyY1 - bodyY0 < Math.Max(4, bh / 2)) continue;
                    int cardPx = 0, bodyTot = 0;
                    for (int by = bodyY0; by <= bodyY1; by += 2) {
                        for (int bx = x0; bx <= x1; bx += 2) {
                            bodyTot++;
                            if (white[by, bx] || ink[by, bx] != 0) cardPx++;
                        }
                    }
                    if (bodyTot == 0 || (double)cardPx / bodyTot < 0.60) continue;
                }

                list.Add(new GlyphComp {
                    X0 = x0, Y0 = y0, X1 = x1, Y1 = y1, Area = area, Color = col,
                    Bits = RasterizeComp(ink, x0, y0, x1, y1, col)
                });
            }
        }
        return list;
    }

    private static double MeasureGreenRatio(Bitmap bmp, Rectangle roi) {
        int x0 = Math.Max(0, roi.X), y0 = Math.Max(0, roi.Y);
        int w = Math.Min(bmp.Width - x0, roi.Width), h = Math.Min(bmp.Height - y0, roi.Height);
        if (w <= 4 || h <= 4) return 0;
        var data = bmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] buf = new byte[data.Stride * h];
        Marshal.Copy(data.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(data);
        int stride = data.Stride;
        int green = 0, tot = 0;
        for (int y = 0; y < h; y += 2) {
            int row = y * stride;
            for (int x = 0; x < w; x += 2) {
                tot++;
                byte b = buf[row + x * 4];
                byte g = buf[row + x * 4 + 1];
                byte r = buf[row + x * 4 + 2];
                if (g >= 155 && (g - r) >= 12 && (g - b) >= 55 && r <= 232) green++;
            }
        }
        return tot > 0 ? (double)green / tot : 0;
    }

    // Hollow white OR orange-red urgent (<=3s) clock ring detector with fast pre-check
    private static bool DetectTimerRing(Bitmap bmp, Rectangle roi, int gameH) {
        int x0 = Math.Max(0, roi.X), y0 = Math.Max(0, roi.Y);
        int w = Math.Min(bmp.Width - x0, roi.Width), h = Math.Min(bmp.Height - y0, roi.Height);
        if (w <= 12 || h <= 12) return false;
        var data = bmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] buf = new byte[data.Stride * h];
        Marshal.Copy(data.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(data);

        // Fast 2x2 pre-screen: skip BFS completely if ROI has negligible ring-colored pixels
        int brightPx = 0;
        for (int y = 0; y < h; y += 2) {
            int row = y * data.Stride;
            for (int x = 0; x < w; x += 2) {
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                bool isW = (r >= 200 && g >= 200 && b >= 200 && Math.Abs(r - g) < 28 && Math.Abs(r - b) < 28);
                bool isO = (r >= 195 && g >= 80 && g <= 185 && b <= 115 && (r - b) >= 85);
                if (isW || isO) brightPx++;
            }
        }
        if (brightPx < 30) return false;

        bool[,] fg = new bool[h, w];
        for (int y = 0; y < h; y++) {
            int row = y * data.Stride;
            for (int x = 0; x < w; x++) {
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                if ((r >= 200 && g >= 200 && b >= 200 && Math.Abs(r - g) < 28 && Math.Abs(r - b) < 28) ||
                    (r >= 195 && g >= 80 && g <= 185 && b <= 115 && (r - b) >= 85)) {
                    fg[y, x] = true;
                }
            }
        }

        bool[,] vis = new bool[h, w];
        int[] dx = {1,-1,0,0,1,1,-1,-1}, dy = {0,0,1,-1,1,-1,1,-1};
        var q = new Queue<int>();
        int minD = Math.Max(26, (int)(gameH * 0.036));
        int maxD = (int)(gameH * 0.120);

        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                if (vis[y, x] || !fg[y, x]) continue;
                int ax0 = x, ax1 = x, ay0 = y, ay1 = y, area = 0;
                vis[y, x] = true; q.Enqueue(y * w + x);
                while (q.Count > 0) {
                    int c = q.Dequeue(); int cy = c / w, cx = c % w; area++;
                    if (cx < ax0) ax0 = cx; if (cx > ax1) ax1 = cx;
                    if (cy < ay0) ay0 = cy; if (cy > ay1) ay1 = cy;
                    for (int k = 0; k < 8; k++) {
                        int nx = cx + dx[k], ny = cy + dy[k];
                        if (nx >= 0 && nx < w && ny >= 0 && ny < h && !vis[ny, nx] && fg[ny, nx]) {
                            vis[ny, nx] = true; q.Enqueue(ny * w + nx);
                        }
                    }
                }
                int cw = ax1 - ax0 + 1, ch = ay1 - ay0 + 1;
                double ar = (double)cw / ch;
                double fill = (double)area / (cw * ch);
                if (cw >= minD && cw <= maxD && ch >= minD && ch <= (int)(maxD * 1.38) &&
                    ar >= 0.62 && ar <= 1.25 && fill >= 0.14 && fill <= 0.56) {
                    int cx0 = ax0 + cw / 4, cx1 = ax1 - cw / 4;
                    int cy0 = ay0 + ch / 3, cy1 = ay1 - ch / 4;
                    int darkCnt = 0, totIn = 0;
                    for (int iy = cy0; iy <= cy1; iy += 2) {
                        int row = iy * data.Stride;
                        for (int ix = cx0; ix <= cx1; ix += 2) {
                            totIn++;
                            byte b = buf[row + ix * 4], g = buf[row + ix * 4 + 1], r = buf[row + ix * 4 + 2];
                            if (r <= 145 && g <= 145 && b <= 145) darkCnt++;
                        }
                    }
                    if (totIn > 0 && (double)darkCnt / totIn >= 0.25) return true;
                }
            }
        }
        return false;
    }

    // Detect dark-box yellow start-bidder flag (▼⚑ / ◀⚑ / ▶⚑) during bidding phase
    private static bool DetectStartBidFlag(Bitmap bmp, Rectangle roi, int gameH) {
        int x0 = Math.Max(0, roi.X), y0 = Math.Max(0, roi.Y);
        int w = Math.Min(bmp.Width - x0, roi.Width), h = Math.Min(bmp.Height - y0, roi.Height);
        if (w <= 8 || h <= 8) return false;
        var data = bmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] buf = new byte[data.Stride * h];
        Marshal.Copy(data.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(data);

        bool[,] yel = new bool[h, w];
        int yelTot = 0;
        for (int y = 0; y < h; y++) {
            int row = y * data.Stride;
            for (int x = 0; x < w; x++) {
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                if (r >= 210 && g >= 185 && b <= 75 && (r - b) >= 145 && (g - b) >= 120) {
                    yel[y, x] = true; yelTot++;
                }
            }
        }
        if (yelTot < 60) return false;

        bool[,] vis = new bool[h, w];
        int[] dx = {1,-1,0,0}, dy = {0,0,1,-1};
        var q = new Queue<int>();
        int minH = Math.Max(14, (int)(gameH * 0.016)), maxH = (int)(gameH * 0.055);
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                if (vis[y, x] || !yel[y, x]) continue;
                int ax0 = x, ax1 = x, ay0 = y, ay1 = y, area = 0;
                vis[y, x] = true; q.Enqueue(y * w + x);
                while (q.Count > 0) {
                    int c = q.Dequeue(); int cy = c / w, cx = c % w; area++;
                    if (cx < ax0) ax0 = cx; if (cx > ax1) ax1 = cx;
                    if (cy < ay0) ay0 = cy; if (cy > ay1) ay1 = cy;
                    for (int k = 0; k < 4; k++) {
                        int nx = cx + dx[k], ny = cy + dy[k];
                        if (nx >= 0 && nx < w && ny >= 0 && ny < h && !vis[ny, nx] && yel[ny, nx]) {
                            vis[ny, nx] = true; q.Enqueue(ny * w + nx);
                        }
                    }
                }
                int cw = ax1 - ax0 + 1, ch = ay1 - ay0 + 1;
                double ar = (double)cw / ch;
                if (ch >= minH && ch <= maxH && cw >= minH / 2 && cw <= maxH && ar >= 0.40 && ar <= 1.35 && area >= 60) {
                    int bx0 = Math.Max(0, ax0 - cw), bx1 = Math.Min(w - 1, ax1 + cw / 2);
                    int by0 = Math.Max(0, ay0 - ch / 3), by1 = Math.Min(h - 1, ay1 + ch / 3);
                    int dk = 0, tot = 0;
                    for (int iy = by0; iy <= by1; iy += 2) {
                        int row = iy * data.Stride;
                        for (int ix = bx0; ix <= bx1; ix += 2) {
                            tot++;
                            byte b = buf[row + ix * 4], g = buf[row + ix * 4 + 1], r = buf[row + ix * 4 + 2];
                            if (r <= 75 && g <= 75 && b <= 75) dk++;
                        }
                    }
                    if (tot > 0 && (double)dk / tot >= 0.35) return true;
                }
            }
        }
        return false;
    }

    // Detect left/right speech bubble: 0=None, 1=Bid("抢夺上位" bright yellow pill), 2=Pass("放弃" dark pill w/ crisp white chars)
    private static int DetectSpeechBubble(Bitmap bmp, Rectangle roi, int gameH, bool allowBidYellow) {
        int x0 = Math.Max(0, roi.X), y0 = Math.Max(0, roi.Y);
        int w = Math.Min(bmp.Width - x0, roi.Width), h = Math.Min(bmp.Height - y0, roi.Height);
        if (w <= 20 || h <= 20) return 0;
        var data = bmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] buf = new byte[data.Stride * h];
        Marshal.Copy(data.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(data);

        int yc = 0, tot = 0;
        if (allowBidYellow) {
            for (int y = 0; y < h; y += 2) {
                int row = y * data.Stride;
                for (int x = 0; x < w; x += 2) {
                    tot++;
                    byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                    if (r >= 215 && g >= 195 && b <= 95 && (r - b) >= 130) yc++;
                }
            }
            if (tot > 0 && (double)yc / tot >= 0.14) return 1;
        }

        // Check for "放弃" dark pill with centered crisp white text (no large white card blocks)
        int cX0 = w / 5, cX1 = w * 4 / 5, cY0 = h / 6, cY1 = h * 5 / 6;
        int wIn = 0, dIn = 0, tIn = 0;
        for (int y = cY0; y < cY1; y += 2) {
            int row = y * data.Stride;
            for (int x = cX0; x < cX1; x += 2) {
                tIn++;
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                if (r >= 190 && g >= 190 && b >= 190 && Math.Abs(r - g) < 24 && Math.Abs(r - b) < 24) wIn++;
                else if (r <= 95 && g <= 95 && b <= 95) dIn++;
            }
        }
        double wr = tIn > 0 ? (double)wIn / tIn : 0;
        double dr = tIn > 0 ? (double)dIn / tIn : 0;
        if (wr < 0.014 || wr > 0.13 || dr < 0.72) return 0;

        bool[,] wh = new bool[h, w];
        for (int y = cY0; y < cY1; y++) {
            int row = y * data.Stride;
            for (int x = cX0; x < cX1; x++) {
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                if (r >= 190 && g >= 190 && b >= 190 && Math.Abs(r - g) < 24 && Math.Abs(r - b) < 24) wh[y, x] = true;
            }
        }
        bool[,] vis = new bool[h, w];
        int[] dx = {1,-1,0,0,1,1,-1,-1}, dy = {0,0,1,-1,1,-1,1,-1};
        var q = new Queue<int>();
        int glyphComps = 0;
        int minGh = Math.Max(10, (int)(gameH * 0.010));
        int maxGh = (int)(gameH * 0.044);
        for (int y = cY0; y < cY1; y++) {
            for (int x = cX0; x < cX1; x++) {
                if (vis[y, x] || !wh[y, x]) continue;
                int ax0 = x, ax1 = x, ay0 = y, ay1 = y, area = 0;
                vis[y, x] = true; q.Enqueue(y * w + x);
                while (q.Count > 0) {
                    int c = q.Dequeue(); int cy = c / w, cx = c % w; area++;
                    if (cx < ax0) ax0 = cx; if (cx > ax1) ax1 = cx;
                    if (cy < ay0) ay0 = cy; if (cy > ay1) ay1 = cy;
                    for (int k = 0; k < 8; k++) {
                        int nx = cx + dx[k], ny = cy + dy[k];
                        if (nx >= cX0 && nx < cX1 && ny >= cY0 && ny < cY1 && !vis[ny, nx] && wh[ny, nx]) {
                            vis[ny, nx] = true; q.Enqueue(ny * w + nx);
                        }
                    }
                }
                int cw = ax1 - ax0 + 1, ch = ay1 - ay0 + 1;
                if (ch >= minGh && ch <= maxGh && cw >= 5 && cw <= (int)(gameH * 0.050) && area >= 22) glyphComps++;
            }
        }
        return (glyphComps >= 2 && glyphComps <= 12) ? 2 : 0;
    }

    // Detect "无牌可出" horizontal dark banner with bright yellow bottom underline above my role badge
    private static bool DetectNoPlayBanner(Bitmap bmp, int gx, int gy, int gw, int gh) {
        var roi = new Rectangle(gx + (int)(gw * 0.41), gy + (int)(gh * 0.67), (int)(gw * 0.18), (int)(gh * 0.13));
        int x0 = Math.Max(0, roi.X), y0 = Math.Max(0, roi.Y);
        int w = Math.Min(bmp.Width - x0, roi.Width), h = Math.Min(bmp.Height - y0, roi.Height);
        if (w <= 20 || h <= 20) return false;

        var data = bmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] buf = new byte[data.Stride * h];
        Marshal.Copy(data.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(data);

        int maxYellowRow = 0, yellowRowY = -1;
        for (int y = 0; y < h; y++) {
            int row = y * data.Stride;
            int yCnt = 0;
            for (int x = 0; x < w; x++) {
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                if (r >= 195 && g >= 175 && b <= 90 && (r - b) >= 120) yCnt++;
            }
            if (yCnt > maxYellowRow) { maxYellowRow = yCnt; yellowRowY = y; }
        }
        if ((double)maxYellowRow / w < 0.65 || yellowRowY < 10) return false;

        int darkAbove = 0, darkTot = 0;
        for (int y = Math.Max(0, yellowRowY - Math.Max(14, (int)(gh * 0.022))); y < yellowRowY - 2; y += 2) {
            int row = y * data.Stride;
            for (int x = w / 6; x < w * 5 / 6; x += 2) {
                darkTot++;
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                if (r <= 95 && g <= 95 && b <= 95) darkAbove++;
            }
        }
        return darkTot > 0 && (double)darkAbove / darkTot >= 0.55;
    }

    // Locate square green (Landlord) or yellow (Farmer) role badge inside roi
    private static Rectangle FindRoleBadge(Bitmap bmp, Rectangle roi, int gameH, bool pickRightmost, out bool isGreen) {
        isGreen = false;
        int x0 = Math.Max(0, roi.X), y0 = Math.Max(0, roi.Y);
        int w = Math.Min(bmp.Width - x0, roi.Width), h = Math.Min(bmp.Height - y0, roi.Height);
        if (w <= 8 || h <= 8) return Rectangle.Empty;

        var data = bmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] buf = new byte[data.Stride * h];
        Marshal.Copy(data.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(data);

        byte[,] tag = new byte[h, w]; // 1=green landlord (G > R), 2=yellow farmer (R > G)
        for (int y = 0; y < h; y++) {
            int row = y * data.Stride;
            for (int x = 0; x < w; x++) {
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                if (g >= 155 && (g - r) >= 10 && (g - b) >= 55 && r <= 232) tag[y, x] = 1;
                else if (r >= 200 && g >= 170 && b <= 95 && (r - g) >= 12 && (r - b) >= 120) tag[y, x] = 2;
            }
        }

        bool[,] vis = new bool[h, w];
        int[] dx = {1, -1, 0, 0}, dy = {0, 0, 1, -1};
        var q = new Queue<int>();
        Rectangle best = Rectangle.Empty;
        bool bestGreen = false;
        double bestKey = pickRightmost ? -1e9 : 1e9;

        int minSide = Math.Max(18, (int)(gameH * 0.028));
        int maxSide = (int)(gameH * 0.095);

        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                if (vis[y, x] || tag[y, x] == 0) continue;
                byte t = tag[y, x];
                int ax0 = x, ax1 = x, ay0 = y, ay1 = y, area = 0;
                vis[y, x] = true;
                q.Enqueue(y * w + x);
                while (q.Count > 0) {
                    int c = q.Dequeue();
                    int cy = c / w, cx = c % w;
                    area++;
                    if (cx < ax0) ax0 = cx; if (cx > ax1) ax1 = cx;
                    if (cy < ay0) ay0 = cy; if (cy > ay1) ay1 = cy;
                    for (int k = 0; k < 4; k++) {
                        int nx = cx + dx[k], ny = cy + dy[k];
                        if (nx >= 0 && nx < w && ny >= 0 && ny < h && !vis[ny, nx] && tag[ny, nx] == t) {
                            vis[ny, nx] = true;
                            q.Enqueue(ny * w + nx);
                        }
                    }
                }
                int bw = ax1 - ax0 + 1, bh = ay1 - ay0 + 1;
                double ar = (double)bw / bh;
                double fill = (double)area / (bw * bh);
                if (bw >= minSide && bw <= maxSide && bh >= minSide && bh <= maxSide &&
                    ar >= 0.65 && ar <= 1.65 && fill >= 0.45) {
                    double key = (ax0 + ax1) * 0.5;
                    if ((pickRightmost && key > bestKey) || (!pickRightmost && key < bestKey)) {
                        bestKey = key;
                        best = new Rectangle(x0 + ax0, y0 + ay0, bw, bh);
                        bestGreen = (t == 1);
                    }
                }
            }
        }
        isGreen = bestGreen;
        return best;
    }

    // Read 1-2 white digits directly beside the white card-deck icon under player name
    private int ReadHudCardCount(Bitmap bmp, Rectangle roi, bool digitsLeftOfIcon) {
        int x0 = Math.Max(0, roi.X), y0 = Math.Max(0, roi.Y);
        int w = Math.Min(bmp.Width - x0, roi.Width), h = Math.Min(bmp.Height - y0, roi.Height);
        if (w <= 12 || h <= 12) return -1;

        var data = bmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        byte[] buf = new byte[data.Stride * h];
        Marshal.Copy(data.Scan0, buf, 0, buf.Length);
        bmp.UnlockBits(data);

        bool[,] fg = new bool[h, w];
        for (int y = 0; y < h; y++) {
            int row = y * data.Stride;
            for (int x = 0; x < w; x++) {
                byte b = buf[row + x * 4], g = buf[row + x * 4 + 1], r = buf[row + x * 4 + 2];
                if (r >= 155 && g >= 155 && b >= 155 && Math.Abs(r - g) < 30 && Math.Abs(r - b) < 30) {
                    fg[y, x] = true;
                }
            }
        }

        bool[,] vis = new bool[h, w];
        int[] dx = {1,-1,0,0,1,1,-1,-1}, dy = {0,0,1,-1,1,-1,1,-1};
        var q = new Queue<int>();
        var comps = new List<Tuple<int, int, int, int, int>>();

        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                if (vis[y, x] || !fg[y, x]) continue;
                int ax0 = x, ax1 = x, ay0 = y, ay1 = y, area = 0;
                vis[y, x] = true;
                q.Enqueue(y * w + x);
                while (q.Count > 0) {
                    int c = q.Dequeue();
                    int cy = c / w, cx = c % w;
                    area++;
                    if (cx < ax0) ax0 = cx; if (cx > ax1) ax1 = cx;
                    if (cy < ay0) ay0 = cy; if (cy > ay1) ay1 = cy;
                    for (int k = 0; k < 8; k++) {
                        int nx = cx + dx[k], ny = cy + dy[k];
                        if (nx >= 0 && nx < w && ny >= 0 && ny < h && !vis[ny, nx] && fg[ny, nx]) {
                            vis[ny, nx] = true;
                            q.Enqueue(ny * w + nx);
                        }
                    }
                }
                int bw = ax1 - ax0 + 1, bh = ay1 - ay0 + 1;
                if (bh >= 8 && bh <= h && bw >= 3 && bw <= h * 1.4 && area >= 16) {
                    comps.Add(Tuple.Create(ax0, ay0, ax1, ay1, area));
                }
            }
        }
        if (comps.Count < 2) return -1;

        int minIconArea = Math.Max(90, (int)(h * h * 0.045));
        var iconCands = new List<Tuple<int, int, int, int, int>>();
        foreach (var c in comps) {
            int bw = c.Item3 - c.Item1 + 1, bh = c.Item4 - c.Item2 + 1;
            double ar = (double)bw / bh, fill = (double)c.Item5 / (bw * bh);
            if (ar >= 0.68 && ar <= 1.60 && fill >= 0.35 && bh >= h * 0.25 && c.Item5 >= minIconArea) {
                iconCands.Add(c);
            }
        }
        if (iconCands.Count == 0) return -1;

        iconCands.Sort((a, b) => b.Item5.CompareTo(a.Item5));

        foreach (var icon in iconCands) {
            int iconW = icon.Item3 - icon.Item1 + 1;
            int iconH = icon.Item4 - icon.Item2 + 1;
            int iconCy = (icon.Item2 + icon.Item4) / 2;

            var digs = new List<Tuple<int, int, string, double>>();
            foreach (var c in comps) {
                if (c == icon) continue;
                int bw = c.Item3 - c.Item1 + 1, bh = c.Item4 - c.Item2 + 1;
                int cy = (c.Item2 + c.Item4) / 2;
                if (Math.Abs(cy - iconCy) > iconH * 0.55) continue;
                if (bh < iconH * 0.45 || bh > iconH * 1.20) continue;

                int dist = digitsLeftOfIcon ? (icon.Item1 - c.Item3) : (c.Item1 - icon.Item3);
                if (dist < 1 || dist > iconW * 2.9) continue;

                byte[] bits = RasterizeMask(fg, c.Item1, c.Item2, c.Item3, c.Item4);
                double ar = (double)bw / bh;
                string bestK = null;
                double bestS = 0;
                foreach (var kv in HudDigitTemplates) {
                    if (kv.Item1 == "1" && ar > 0.58) continue;
                    if (kv.Item1 != "1" && ar < 0.42) continue;
                    double s = CompareBits(bits, kv.Item2);
                    if (s > bestS) { bestS = s; bestK = kv.Item1; }
                }
                if (bestK != null && bestS >= 0.72) {
                    digs.Add(Tuple.Create(c.Item1, c.Item3, bestK, bestS));
                }
            }

            if (digs.Count == 0 || digs.Count > 2) continue;
            digs.Sort((a, b) => a.Item1.CompareTo(b.Item1));

            if (digs.Count == 2) {
                int gap = digs[1].Item1 - digs[0].Item2;
                if (gap < -2 || gap > iconW * 0.9) continue;
            }

            string txt = digs.Count == 1 ? digs[0].Item3 : (digs[0].Item3 + digs[1].Item3);
            int val;
            if (int.TryParse(txt, out val) && val >= 0 && val <= 20) {
                return val;
            }
        }
        return -1;
    }

    public List<CardMatch> RecognizeZone(Bitmap bmp, Rectangle roi, int minJokerLetterH, int minRankH, int maxRankH, bool requireCardBody, bool allowMultiRow) {
        var comps = ExtractComponents(bmp, roi, minJokerLetterH, maxRankH, requireCardBody);
        var results = new List<CardMatch>();
        if (comps.Count == 0) return results;

        var used = new HashSet<int>();

        // 1. Vertical JOKER stacks
        for (int i = 0; i < comps.Count; i++) {
            if (used.Contains(i)) continue;
            var ci = comps[i];
            if (ci.Fill > 0.58 || ci.H > (int)(maxRankH * 0.72)) continue;
            var stack = new List<int> { i };
            for (int j = 0; j < comps.Count; j++) {
                if (i == j || used.Contains(j)) continue;
                var cj = comps[j];
                if (cj.Color != ci.Color || cj.H > (int)(maxRankH * 0.72)) continue;
                if (Math.Abs(cj.H - ci.H) > Math.Max(4, ci.H * 0.28)) continue;
                int cxI = (ci.X0 + ci.X1) / 2, cxJ = (cj.X0 + cj.X1) / 2;
                if (Math.Abs(cxI - cxJ) <= Math.Max(5, ci.H * 0.35)) stack.Add(j);
            }
            if (stack.Count >= 4) {
                stack.Sort((a, b) => comps[a].Y0.CompareTo(comps[b].Y0));
                int chain = 1;
                for (int k = 1; k < stack.Count; k++) {
                    int gap = comps[stack[k]].Y0 - comps[stack[k - 1]].Y1;
                    if (gap >= 0 && gap <= ci.H * 0.70) chain++;
                }
                if (chain >= 4) {
                    int x0 = 99999, y0 = 99999, x1 = 0, y1 = 0;
                    foreach (int idx in stack) {
                        used.Add(idx);
                        var c = comps[idx];
                        if (c.X0 < x0) x0 = c.X0; if (c.Y0 < y0) y0 = c.Y0;
                        if (c.X1 > x1) x1 = c.X1; if (c.Y1 > y1) y1 = c.Y1;
                    }
                    results.Add(new CardMatch {
                        Rank = (ci.Color == 1) ? "BIG" : "SML",
                        Score = 0.99,
                        X = roi.X + x0, Y = roi.Y + y0, W = x1 - x0 + 1, H = y1 - y0 + 1, Color = ci.Color
                    });
                }
            }
        }

        // 2. Standard rank glyphs (with 3D perspective deskew matching on table cards!)
        double minScore = requireCardBody ? 0.75 : 0.76;
        var candidates = new List<Tuple<int, string, double>>();
        for (int i = 0; i < comps.Count; i++) {
            if (used.Contains(i)) continue;
            var c = comps[i];
            if (c.H < minRankH || c.H > maxRankH) continue;
            double ar = (double)c.W / c.H;
            // Thin vertical '1' in '10' naturally has higher solid fill (0.57-0.76) at small table-card sizes!
            if (c.Fill > ((ar <= 0.40) ? 0.78 : 0.56)) continue;

            string bestR = null;
            double bestS = 0;
            foreach (var kv in Templates) {
                if (kv.Key == "1" && ar > 0.58) continue;
                if (kv.Key == "J" && (ar < 0.34 || c.W < 7)) continue;
                if (kv.Key == "0" && ar < 0.34) continue;
                if (kv.Key != "1" && kv.Key != "J" && kv.Key != "0" && ar < 0.42) continue;
                double s = requireCardBody ? CompareBitsDeskew(c.Bits, kv.Value, c.Fill) : CompareBits(c.Bits, kv.Value);
                if (s > bestS) { bestS = s; bestR = kv.Key; }
            }
            if (bestR != null && bestS >= minScore) {
                candidates.Add(Tuple.Create(i, bestR, bestS));
            }
        }

        candidates.Sort((a, b) => comps[a.Item1].Y0.CompareTo(comps[b.Item1].Y0));
        var kept = new List<Tuple<int, string, double>>();
        foreach (var cand in candidates) {
            var c = comps[cand.Item1];
            bool suppress = false;
            foreach (var prev in kept) {
                var pc = comps[prev.Item1];
                int cx = (c.X0 + c.X1) / 2, pcx = (pc.X0 + pc.X1) / 2;
                int dy = c.Y0 - pc.Y1;
                if (Math.Abs(cx - pcx) < pc.H * 0.7 && dy >= -4 && dy < pc.H * 1.15) {
                    if (cand.Item3 < 0.86) suppress = true;
                }
            }
            if (!suppress) kept.Add(cand);
        }

        kept.Sort((a, b) => {
            var ca = comps[a.Item1]; var cb = comps[b.Item1];
            if (Math.Abs(ca.Y0 - cb.Y0) > Math.Max(ca.H, cb.H) * 0.65)
                return ca.Y0.CompareTo(cb.Y0);
            return ca.X0.CompareTo(cb.X0);
        });

        for (int i = 0; i < kept.Count; i++) {
            var cur = kept[i];
            var cc = comps[cur.Item1];
            if (cur.Item2 == "1" && i + 1 < kept.Count) {
                var nxt = kept[i + 1];
                var nc = comps[nxt.Item1];
                int gap = nc.X0 - cc.X1;
                if (nxt.Item2 == "0" && nc.Color == cc.Color &&
                    Math.Abs(nc.Y0 - cc.Y0) <= Math.Max(6, cc.H * 0.28) &&
                    gap >= -2 && gap <= cc.H * 0.48) {
                    results.Add(new CardMatch {
                        Rank = "10",
                        Score = Math.Min(cur.Item3, nxt.Item3),
                        X = roi.X + cc.X0, Y = roi.Y + cc.Y0, W = nc.X1 - cc.X0 + 1, H = cc.H, Color = cc.Color
                    });
                    i++;
                    continue;
                }
            }
            if (cur.Item2 == "1" || cur.Item2 == "0") continue;

            results.Add(new CardMatch {
                Rank = cur.Item2,
                Score = cur.Item3,
                X = roi.X + cc.X0, Y = roi.Y + cc.Y0, W = cc.W, H = cc.H, Color = cc.Color
            });
        }

        // Single-row Y-band alignment filter (keeps BOTH lifted pre-selected cards AND unselected base-row cards even when >50% are selected!)
        if (!allowMultiRow && results.Count >= 3) {
            var ys = new List<int>();
            var hs = new List<int>();
            foreach (var r in results) {
                if (r.Rank != "BIG" && r.Rank != "SML") { ys.Add(r.Y); hs.Add(r.H); }
            }
            if (ys.Count >= 2) {
                ys.Sort(); hs.Sort();
                int medY = ys[ys.Count / 2];
                int medH = hs[hs.Count / 2];
                // Pre-selected card lift is ~0.54*medH; allowing 0.90*medH below and 1.15*medH above keeps 100% of both rows while dropping lower suit-art noise!
                results.RemoveAll(r => r.Rank != "BIG" && r.Rank != "SML" &&
                    (r.Y - medY > Math.Max(26, (int)(medH * 0.90)) || medY - r.Y > Math.Max(26, (int)(medH * 1.15))));
            }
        }

        results.Sort((a, b) => {
            if (allowMultiRow && Math.Abs(a.Y - b.Y) > Math.Max(a.H, b.H) * 0.7)
                return a.Y.CompareTo(b.Y);
            return a.X.CompareTo(b.X);
        });
        return results;
    }

    public TableScanResult ScanBitmap(Bitmap bmp, Rectangle gameRect) {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        var res = new TableScanResult();
        int gx = gameRect.X, gy = gameRect.Y, gw = gameRect.Width, gh = gameRect.Height;
        if (gw < 200 || gh < 150) return res;

        // 1. Bottom 3 Landlord Cards
        var rBottom = new Rectangle(gx + (int)(gw * 0.42), gy + (int)(gh * 0.01), (int)(gw * 0.21), (int)(gh * 0.20));
        res.Bottom3 = RecognizeZone(bmp, rBottom, Math.Max(8, (int)(gh * 0.010)), Math.Max(12, (int)(gh * 0.018)), (int)(gh * 0.050), true, false);

        // 2. Single-pass circular table scan + spatial clustering (0.017*gh captures 3D-foreshortened A/K while filtering 22-23px UI tips!)
        var rTable = new Rectangle(gx + (int)(gw * 0.25), gy + (int)(gh * 0.24), (int)(gw * 0.51), (int)(gh * 0.39));
        var tableCards = RecognizeZone(bmp, rTable, Math.Max(8, (int)(gh * 0.009)), Math.Max(12, (int)(gh * 0.017)), (int)(gh * 0.040), true, true);

        int n = tableCards.Count;
        bool[] vis = new bool[n];
        for (int i = 0; i < n; i++) {
            if (vis[i]) continue;
            var cluster = new List<CardMatch>();
            var q = new Queue<int>();
            vis[i] = true; q.Enqueue(i);
            while (q.Count > 0) {
                int u = q.Dequeue();
                var cu = tableCards[u];
                cluster.Add(cu);
                for (int v = 0; v < n; v++) {
                    if (vis[v]) continue;
                    var cv = tableCards[v];
                    int refH = Math.Max(cu.H, cv.H);
                    if (cu.Rank == "BIG" || cu.Rank == "SML") refH = Math.Max(20, cu.H / 2);
                    if (cv.Rank == "BIG" || cv.Rank == "SML") refH = Math.Max(refH, cv.H / 2);
                    if (Math.Abs(cu.X - cv.X) <= refH * 2.5 && Math.Abs(cu.Y - cv.Y) <= refH * 2.5) {
                        vis[v] = true; q.Enqueue(v);
                    }
                }
            }
            double sumX = 0, sumY = 0;
            foreach (var c in cluster) { sumX += (c.X + c.W * 0.5); sumY += (c.Y + c.H * 0.5); }
            double ncx = (sumX / cluster.Count - gx) / gw;
            double ncy = (sumY / cluster.Count - gy) / gh;

            if (ncy >= 0.46) res.MyPlayed.AddRange(cluster);
            else if (ncx < 0.50) res.LeftPlayed.AddRange(cluster);
            else res.RightPlayed.AddRange(cluster);
        }

        // 3. My Hand
        var rHand = new Rectangle(gx + (int)(gw * 0.17), gy + (int)(gh * 0.60), (int)(gw * 0.66), (int)(gh * 0.23));
        res.MyHand = RecognizeZone(bmp, rHand, Math.Max(10, (int)(gh * 0.014)), Math.Max(14, (int)(gh * 0.020)), (int)(gh * 0.058), false, false);

        // 4. Precise Square Role Badge Detection + Real-Time HUD Remaining Card Counts
        bool gLeft = false, gRight = false, gMe = false;
        var bLeft  = FindRoleBadge(bmp, new Rectangle(gx + (int)(gw * 0.11), gy + (int)(gh * 0.45), (int)(gw * 0.14), (int)(gh * 0.25)), gh, true, out gLeft);
        var bRight = FindRoleBadge(bmp, new Rectangle(gx + (int)(gw * 0.74), gy + (int)(gh * 0.45), (int)(gw * 0.14), (int)(gh * 0.25)), gh, false, out gRight);
        var bMe    = FindRoleBadge(bmp, new Rectangle(gx + (int)(gw * 0.41), gy + (int)(gh * 0.72), (int)(gw * 0.12), (int)(gh * 0.20)), gh, false, out gMe);
        res.HasAnyRoleBadge = (!bLeft.IsEmpty || !bRight.IsEmpty || !bMe.IsEmpty);

        if (!bMe.IsEmpty && gMe) res.DetectedLandlordSeat = 0;
        else if (!bRight.IsEmpty && gRight) res.DetectedLandlordSeat = 1;
        else if (!bLeft.IsEmpty && gLeft) res.DetectedLandlordSeat = 2;

        if (!bLeft.IsEmpty) {
            int bw = bLeft.Width;
            int bh = Math.Max(bLeft.Height, (int)(bw * 0.90));
            var roiL = new Rectangle(bLeft.X - (int)(bw * 4.7), bLeft.Y + (int)(bh * 0.34), (int)(bw * 3.68), (int)(bh * 0.85));
            res.DetectedLeftCount = ReadHudCardCount(bmp, roiL, true);
        }
        if (!bRight.IsEmpty) {
            int bw = bRight.Width;
            int bh = Math.Max(bRight.Height, (int)(bw * 0.90));
            var roiR = new Rectangle(bRight.Right + (int)(bw * 1.02), bRight.Y + (int)(bh * 0.34), (int)(bw * 3.68), (int)(bh * 0.85));
            res.DetectedRightCount = ReadHudCardCount(bmp, roiR, false);
        }
        if (!bMe.IsEmpty) {
            int bw = bMe.Width;
            int bh = Math.Max(bMe.Height, (int)(bw * 0.90));
            var roiM = new Rectangle(bMe.Right + (int)(bw * 0.02), bMe.Y - (int)(bh * 0.05), (int)(bw * 2.40), (int)(bh * 1.15));
            res.DetectedMyCount = ReadHudCardCount(bmp, roiM, false);
        }

        // 5. Turn-Timer Clock Ring Detection (exact arrow-pointing turn indicator!)
        bool tMe = DetectTimerRing(bmp, new Rectangle(gx + (int)(gw * 0.44), gy + (int)(gh * 0.46), (int)(gw * 0.12), (int)(gh * 0.19)), gh);
        if (tMe) {
            res.ActiveTurnSeat = 0;
        } else {
            bool tLeft = DetectTimerRing(bmp, new Rectangle(gx + (int)(gw * 0.28), gy + (int)(gh * 0.30), (int)(gw * 0.12), (int)(gh * 0.22)), gh);
            if (tLeft) res.ActiveTurnSeat = 2;
            else {
                bool tRight = DetectTimerRing(bmp, new Rectangle(gx + (int)(gw * 0.60), gy + (int)(gh * 0.30), (int)(gw * 0.12), (int)(gh * 0.22)), gh);
                if (tRight) res.ActiveTurnSeat = 1;
            }
        }

        // 6. "无牌可出" Banner Detection
        res.HasNoPlayBanner = DetectNoPlayBanner(bmp, gx, gy, gw, gh);

        // 7. Bidding "夺权" bright green button check at bottom-right
        double gBid = MeasureGreenRatio(bmp, new Rectangle(gx + (int)(gw * 0.76), gy + (int)(gh * 0.87), (int)(gw * 0.22), (int)(gh * 0.10)));
        res.IsBiddingButtonVisible = (gBid >= 0.22);

        // 8. Bidding Phase: Start-Bidder Yellow Flag (▼⚑ / ◀⚑ / ▶⚑) & Left/Right Bid or Pass Speech Bubbles
        // Require dealt hand (MyHand >= 10) or visible bidding button so lobby/settlement screens never false-trigger!
        bool isBiddingPhaseCandidate = (res.Bottom3.Count == 0 && !res.HasAnyRoleBadge && (res.MyHand.Count >= 10 || res.IsBiddingButtonVisible));
        if (isBiddingPhaseCandidate) {
            if (DetectStartBidFlag(bmp, new Rectangle(gx + (int)(gw * 0.41), gy + (int)(gh * 0.72), (int)(gw * 0.10), (int)(gh * 0.20)), gh)) {
                res.StartBidderSeat = 0;
            } else if (DetectStartBidFlag(bmp, new Rectangle(gx + (int)(gw * 0.11), gy + (int)(gh * 0.45), (int)(gw * 0.14), (int)(gh * 0.25)), gh)) {
                res.StartBidderSeat = 2;
            } else if (DetectStartBidFlag(bmp, new Rectangle(gx + (int)(gw * 0.74), gy + (int)(gh * 0.45), (int)(gw * 0.14), (int)(gh * 0.25)), gh)) {
                res.StartBidderSeat = 1;
            }
            res.LeftBidAction = DetectSpeechBubble(bmp, new Rectangle(gx + (int)(gw * 0.24), gy + (int)(gh * 0.25), (int)(gw * 0.21), (int)(gh * 0.16)), gh, true);
            res.RightBidAction = DetectSpeechBubble(bmp, new Rectangle(gx + (int)(gw * 0.55), gy + (int)(gh * 0.25), (int)(gw * 0.23), (int)(gh * 0.16)), gh, true);
            res.LeftPassBubble = (res.LeftBidAction == 2);
            res.RightPassBubble = (res.RightBidAction == 2);
        } else if (res.HasAnyRoleBadge || res.Bottom3.Count > 0) {
            // In-game pass bubble detection (only when opponent has no played cards in that zone!)
            if (res.LeftPlayed.Count == 0) {
                res.LeftPassBubble = (DetectSpeechBubble(bmp, new Rectangle(gx + (int)(gw * 0.24), gy + (int)(gh * 0.25), (int)(gw * 0.21), (int)(gh * 0.16)), gh, false) == 2);
            }
            if (res.RightPlayed.Count == 0) {
                res.RightPassBubble = (DetectSpeechBubble(bmp, new Rectangle(gx + (int)(gw * 0.55), gy + (int)(gh * 0.25), (int)(gw * 0.23), (int)(gh * 0.16)), gh, false) == 2);
            }
        }

        sw.Stop();
        res.ElapsedMs = sw.ElapsedMilliseconds;
        return res;
    }

    public TableScanResult CaptureAndScan(Rectangle screenRegion, bool allowStaticSkip, Rectangle overlayMaskScreenRect) {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        // Reuse persistent capture Bitmap to avoid ~15MB GDI allocations every tick!
        if (_captureBuf == null || _captureBuf.Width != screenRegion.Width || _captureBuf.Height != screenRegion.Height) {
            if (_captureBuf != null) _captureBuf.Dispose();
            _captureBuf = new Bitmap(screenRegion.Width, screenRegion.Height, PixelFormat.Format32bppArgb);
            _lastFrameSample = null;
        }
        using (var g = Graphics.FromImage(_captureBuf)) {
            g.CopyFromScreen(screenRegion.X, screenRegion.Y, 0, 0, screenRegion.Size, CopyPixelOperation.SourceCopy);
            // When AntiCapture is OFF, mask out our own overlay rect on the private capture buffer so OCR
            // never misreads our own card-strip numbers and UI updates never break static-frame skipping!
            if (!overlayMaskScreenRect.IsEmpty) {
                Rectangle inter = Rectangle.Intersect(screenRegion, overlayMaskScreenRect);
                if (!inter.IsEmpty) {
                    using (var br = new SolidBrush(Color.FromArgb(12, 16, 24))) {
                        g.FillRectangle(br, inter.X - screenRegion.X, inter.Y - screenRegion.Y, inter.Width, inter.Height);
                    }
                }
            }
        }
        if (allowStaticSkip && screenRegion == _lastCaptureRect) {
            byte[] sig = SampleFrameSignature(_captureBuf);
            if (IsFrameStatic(_lastFrameSample, sig)) {
                sw.Stop();
                return new TableScanResult { SkippedUnchangedFrame = true, ElapsedMs = sw.ElapsedMilliseconds };
            }
            _lastFrameSample = sig;
        } else {
            _lastCaptureRect = screenRegion;
            _lastFrameSample = SampleFrameSignature(_captureBuf);
        }
        return ScanBitmap(_captureBuf, new Rectangle(0, 0, _captureBuf.Width, _captureBuf.Height));
    }

    public TableScanResult CaptureAndScan(Rectangle screenRegion, bool allowStaticSkip) {
        return CaptureAndScan(screenRegion, allowStaticSkip, Rectangle.Empty);
    }

    // Backwards-compatible overload
    public TableScanResult CaptureAndScan(Rectangle screenRegion) {
        return CaptureAndScan(screenRegion, false, Rectangle.Empty);
    }
}

// ============================================================
// Dedicated Background Vision Worker (Decouples 80-120ms screen scan
// from the WPF UI thread so dragging & resizing run at native 60-144 FPS!)
// ============================================================
public class AsyncVisionWorker : IDisposable {
    private readonly HuandaiVisionEngine _engine;
    private readonly object _cfgLock = new object();
    private readonly object _resLock = new object();
    private Rectangle _captureRect = Rectangle.Empty;
    private Rectangle _maskRect = Rectangle.Empty;
    private bool _allowStaticSkip = true;
    private bool _paused = true;
    private int _intervalMs = 85;
    private volatile bool _running = false;
    private volatile bool _resetRequested = false;
    private HuandaiVisionEngine.TableScanResult _latestResult = null;
    private string _lastError = null;
    private Thread _thread = null;

    public AsyncVisionWorker(HuandaiVisionEngine engine) {
        _engine = engine;
    }

    public void Configure(Rectangle captureRect, Rectangle maskRect, bool allowStaticSkip, bool paused, int intervalMs) {
        lock (_cfgLock) {
            _captureRect = captureRect;
            _maskRect = maskRect;
            _allowStaticSkip = allowStaticSkip;
            _paused = paused;
            _intervalMs = Math.Max(30, intervalMs);
        }
    }

    public void RequestCacheReset() {
        _resetRequested = true;
    }

    public void Start() {
        if (_running) return;
        _running = true;
        _thread = new Thread(Loop) {
            IsBackground = true,
            Name = "HuandaiVisionWorker",
            Priority = ThreadPriority.BelowNormal
        };
        _thread.Start();
    }

    public void Stop() {
        _running = false;
        if (_thread != null && _thread.IsAlive) {
            try { _thread.Join(350); } catch {}
        }
    }

    public HuandaiVisionEngine.TableScanResult TryTakeResult(out string errorMsg) {
        lock (_resLock) {
            errorMsg = _lastError;
            _lastError = null;
            var r = _latestResult;
            _latestResult = null;
            return r;
        }
    }

    private void Loop() {
        while (_running) {
            Rectangle cr, mr;
            bool skip, paused;
            int interval;
            lock (_cfgLock) {
                cr = _captureRect;
                mr = _maskRect;
                skip = _allowStaticSkip;
                paused = _paused;
                interval = _intervalMs;
            }
            if (paused || cr.Width < 200 || cr.Height < 150) {
                Thread.Sleep(35);
                continue;
            }
            var sw = System.Diagnostics.Stopwatch.StartNew();
            try {
                if (_resetRequested) {
                    _resetRequested = false;
                    _engine.ResetFrameCache();
                }
                var res = _engine.CaptureAndScan(cr, skip, mr);
                if (!res.SkippedUnchangedFrame) {
                    lock (_resLock) { _latestResult = res; }
                }
            } catch (Exception ex) {
                lock (_resLock) { _lastError = ex.Message; }
                Thread.Sleep(220);
                continue;
            }
            int remain = interval - (int)sw.ElapsedMilliseconds;
            Thread.Sleep(remain > 8 ? remain : 8);
        }
    }

    public void Dispose() {
        Stop();
    }
}

// ============================================================
// Native 144Hz Win32 WM_SIZING / SizeMove / Hardware-Alpha Hook (Pure C#!)
// ============================================================
public class OverlayResizeHook {
    private const int WM_STYLECHANGING = 0x007C;
    private const int WM_SIZING        = 0x0214;
    private const int WM_ENTERSIZEMOVE = 0x0231;
    private const int WM_EXITSIZEMOVE  = 0x0232;
    private const int GWL_EXSTYLE      = -20;
    private const int WS_EX_LAYERED    = 0x00080000;

    [StructLayout(LayoutKind.Sequential)]
    private struct STYLESTRUCT { public int styleOld, styleNew; }

    public double AspectRatio = 610.0 / 286.0;
    public int MinPxWidth = 380;
    public int MaxPxWidth = 1400;
    public bool PreserveLayeredAlpha = true;
    public volatile bool IsSizingOrMoving = false;
    public event Action EnterSizeMove;
    public event Action ExitSizeMove;

    public void Attach(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) return;
        var src = System.Windows.Interop.HwndSource.FromHwnd(hwnd);
        if (src != null) src.AddHook(WndProc);
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled) {
        if (msg == WM_STYLECHANGING && PreserveLayeredAlpha && wParam.ToInt32() == GWL_EXSTYLE && lParam != IntPtr.Zero) {
            // Preserve WS_EX_LAYERED for hardware DWM LWA_ALPHA translucency on WindowChrome windows
            STYLESTRUCT st = (STYLESTRUCT)Marshal.PtrToStructure(lParam, typeof(STYLESTRUCT));
            st.styleNew |= WS_EX_LAYERED;
            Marshal.StructureToPtr(st, lParam, false);
            handled = true;
            return IntPtr.Zero;
        }
        if (msg == WM_ENTERSIZEMOVE) {
            IsSizingOrMoving = true;
            var cb = EnterSizeMove;
            if (cb != null) cb();
        } else if (msg == WM_EXITSIZEMOVE) {
            IsSizingOrMoving = false;
            var cb = ExitSizeMove;
            if (cb != null) cb();
        } else if (msg == WM_SIZING) {
            NativeOverlayHelper.AdjustSizingRect(lParam, wParam.ToInt32(), AspectRatio, MinPxWidth, MaxPxWidth);
            handled = true;
            return new IntPtr(1);
        }
        return IntPtr.Zero;
    }
}
