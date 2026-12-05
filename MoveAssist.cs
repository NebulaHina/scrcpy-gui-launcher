using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace Dsh
{
    // Hook-free helper: the GUI polls these from a timer, so nothing depends on
    // low level mouse hooks (which behave differently under some setups).
    public static class MoveAssist
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct RECT { public int Left, Top, Right, Bottom; }

        [StructLayout(LayoutKind.Sequential)]
        struct POINT { public int x, y; }

        delegate bool EnumProc(IntPtr h, IntPtr p);

        [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vKey);
        [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
        [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(POINT p);
        [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
        [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr p);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
        [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
        [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref POINT p);        [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(POINT p, uint flags);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfo(IntPtr hMon, ref MONITORINFO mi);

        [StructLayout(LayoutKind.Sequential)]
        struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }

        const uint SWP_NOSIZE = 0x0001;
        const uint SWP_NOZORDER = 0x0004;
        const uint SWP_NOACTIVATE = 0x0010;
        const uint SWP_FRAMECHANGED = 0x0020;
        const uint GA_PARENT = 1;

        public static bool AltDown() { return (GetAsyncKeyState(0x12) & 0x8000) != 0; }
        public static bool LeftDown() { return (GetAsyncKeyState(0x01) & 0x8000) != 0; }
        public static bool KeyDown(int vk) { return (GetAsyncKeyState(vk) & 0x8000) != 0; }

        // 找目前最大的可見鏡像視窗（不依賴游標位置）
        public static IntPtr FindMirrorWindow()
        {
            IntPtr found = IntPtr.Zero; int best = 0;
            EnumWindows((h, l) =>
            {
                if (!IsWindowVisible(h)) return true;
                if (ClassOf(h) != "SDL_app") return true;
                if (ProcNameOf(h).IndexOf("scrcpy", StringComparison.OrdinalIgnoreCase) < 0) return true;
                RECT r;
                if (!GetWindowRect(h, out r)) return true;
                int a = (r.Right - r.Left) * (r.Bottom - r.Top);
                if (a > best) { best = a; found = h; }
                return true;
            }, IntPtr.Zero);
            return found;
        }

        // 看起來像全螢幕（尺寸接近某顆螢幕的 90% 以上）
        public static bool LooksFullscreen(IntPtr h)
        {
            RECT r;
            if (!GetWindowRect(h, out r)) return false;
            int w = r.Right - r.Left, ht = r.Bottom - r.Top;
            IntPtr mon = MonitorFromWindow(h, 2);
            MONITORINFO mi = new MONITORINFO();
            mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
            if (mon == IntPtr.Zero || !GetMonitorInfo(mon, ref mi)) return false;
            RECT m = mi.rcMonitor;
            return w >= (int)((m.Right - m.Left) * 0.9) && ht >= (int)((m.Bottom - m.Top) * 0.9);
        }

        public static int CursorX() { POINT p; GetCursorPos(out p); return p.x; }
        public static int CursorY() { POINT p; GetCursorPos(out p); return p.y; }

        public static string ClassOf(IntPtr h)
        {
            var sb = new StringBuilder(256); GetClassName(h, sb, 256); return sb.ToString();
        }

        static string TitleOf(IntPtr h)
        {
            var sb = new StringBuilder(256); GetWindowTextW(h, sb, 256); return sb.ToString();
        }

        static string ProcNameOf(IntPtr h)
        {
            uint pid; GetWindowThreadProcessId(h, out pid);
            try { return Process.GetProcessById((int)pid).ProcessName; } catch { return "?"; }
        }

        static bool Contains(IntPtr h, POINT p)
        {
            RECT r;
            if (!GetWindowRect(h, out r)) return false;
            return p.x >= r.Left && p.x < r.Right && p.y >= r.Top && p.y < r.Bottom;
        }

        // 1) 先看游標正下方（可能是子視窗，往上找父視窗）
        // 2) 若游標其實落在「啟動器自己」上面（啟動器是置頂的，常常蓋住鏡像），
        //    而某個 scrcpy 的 SDL 視窗矩形包含這一點，就當作在拖那面鏡像。
        public static IntPtr SdlWindowUnderCursor()
        {
            POINT p; GetCursorPos(out p);

            IntPtr cur = WindowFromPoint(p);
            IntPtr top = cur;
            for (int i = 0; i < 8 && cur != IntPtr.Zero; i++)
            {
                if (ClassOf(cur) == "SDL_app" && ProcNameOf(cur).IndexOf("scrcpy", StringComparison.OrdinalIgnoreCase) >= 0) return cur;
                IntPtr parent = GetAncestor(cur, GA_PARENT);
                if (parent == cur) break;
                cur = parent;
            }

            if (!IsOwnWindow(top)) return IntPtr.Zero;

            IntPtr found = IntPtr.Zero;
            EnumWindows((h, l) =>
            {
                if (found != IntPtr.Zero) return false;
                if (!IsWindowVisible(h)) return true;
                if (ClassOf(h) != "SDL_app") return true;
                if (!Contains(h, p)) return true;
                if (ProcNameOf(h).IndexOf("scrcpy", StringComparison.OrdinalIgnoreCase) < 0) return true;
                found = h;
                return false;
            }, IntPtr.Zero);
            return found;
        }

        static bool IsOwnWindow(IntPtr h)
        {
            if (h == IntPtr.Zero) return false;
            uint pid; GetWindowThreadProcessId(h, out pid);
            return pid == (uint)Process.GetCurrentProcess().Id;
        }

        // 抓不到時用來寫記錄：游標下到底是什麼視窗
        public static string DescribeAtCursor()
        {
            POINT p; GetCursorPos(out p);
            IntPtr h = WindowFromPoint(p);
            if (h == IntPtr.Zero) return "桌面或空白處";
            IntPtr root = h;
            for (int i = 0; i < 8; i++)
            {
                IntPtr parent = GetAncestor(root, GA_PARENT);
                if (parent == root) break;
                root = parent;
            }
            string cls = ClassOf(root);
            string ttl = TitleOf(root);
            string pn = ProcNameOf(root);
            string extra = "";
            IntPtr sdl = IntPtr.Zero;
            EnumWindows((w, l) =>
            {
                if (!IsWindowVisible(w)) return true;
                if (ClassOf(w) != "SDL_app") return true;
                if (!Contains(w, p)) return true;
                sdl = w; return false;
            }, IntPtr.Zero);
            if (sdl != IntPtr.Zero) extra = "；此處有 SDL 視窗（程序 " + ProcNameOf(sdl) + "）";
            return cls + " / " + (ttl.Length == 0 ? "(無標題)" : ttl) + " / " + pn + extra;
        }

        public static string Rect(IntPtr h)
        {
            RECT r;
            if (!GetWindowRect(h, out r)) return "?";
            return r.Left + "," + r.Top + " " + (r.Right - r.Left) + "x" + (r.Bottom - r.Top);
        }

        public static int RectLeft(IntPtr h) { RECT r; GetWindowRect(h, out r); return r.Left; }
        public static int RectTop(IntPtr h) { RECT r; GetWindowRect(h, out r); return r.Top; }
        public static int RectRight(IntPtr h) { RECT r; GetWindowRect(h, out r); return r.Right; }
        public static int RectBottom(IntPtr h) { RECT r; GetWindowRect(h, out r); return r.Bottom; }
        public static bool Alive(IntPtr h) { return IsWindow(h); }

        // 客戶區左上角在螢幕上的位置：scrcpy 的 --window-x/--window-y 指的是客戶區，不是含標題列的外框。
        // 存位置時一定要用這個，不然每次啟動都會往左上漂（實測外框差 8,31）。
        public static int ClientX(IntPtr h) { POINT p = new POINT(); ClientToScreen(h, ref p); return p.x; }
        public static int ClientY(IntPtr h) { POINT p = new POINT(); ClientToScreen(h, ref p); return p.y; }

        public static void Move(IntPtr h, int x, int y)
        {
            SetWindowPos(h, IntPtr.Zero, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
        }

        public static void Resize(IntPtr h, int x, int y, int w, int hgt)
        {
            if (w < 120) w = 120;
            if (hgt < 120) hgt = 120;
            SetWindowPos(h, IntPtr.Zero, x, y, w, hgt, SWP_NOZORDER | SWP_NOACTIVATE);
        }

        // 游標落在視窗邊緣時回傳要調整哪幾邊：1=左 2=右 4=上 8=下，0=不在邊上
        public static int EdgeAt(IntPtr h, int x, int y, int pad)
        {
            RECT r;
            if (!GetWindowRect(h, out r)) return 0;
            if (x < r.Left - pad || x > r.Right + pad || y < r.Top - pad || y > r.Bottom + pad) return 0;
            int e = 0;
            if (Math.Abs(x - r.Left) <= pad) e |= 1;
            else if (Math.Abs(x - r.Right) <= pad) e |= 2;
            if (Math.Abs(y - r.Top) <= pad) e |= 4;
            else if (Math.Abs(y - r.Bottom) <= pad) e |= 8;
            return e;
        }

        // 視窗中心所在的那顆螢幕，把視窗貼齊該螢幕（Alt+F 之後對不齊時用）
        public static void SnapToMonitor(IntPtr h)
        {
            RECT r;
            if (!GetWindowRect(h, out r)) return;
            int cx = (r.Left + r.Right) / 2;
            int cy = (r.Top + r.Bottom) / 2;
            IntPtr mon = MonitorFromPoint(new POINT { x = cx, y = cy }, 2);
            if (mon == IntPtr.Zero) return;
            MONITORINFO mi = new MONITORINFO();
            mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
            if (!GetMonitorInfo(mon, ref mi)) return;
            RECT t = mi.rcMonitor;
            SetWindowPos(h, IntPtr.Zero, t.Left, t.Top, t.Right - t.Left, t.Bottom - t.Top,
                         SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        }

        // 視窗是否等於它所屬螢幕的範圍（±6px 容忍）＝看起來就是全螢幕
        public static bool FillsAMonitor(IntPtr h)
        {
            RECT r;
            if (!GetWindowRect(h, out r)) return false;
            IntPtr mon = MonitorFromWindow(h, 2);
            if (mon == IntPtr.Zero) return false;
            MONITORINFO mi = new MONITORINFO();
            mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
            if (!GetMonitorInfo(mon, ref mi)) return false;
            RECT m = mi.rcMonitor;
            return Math.Abs(m.Left - r.Left) <= 6 && Math.Abs(m.Top - r.Top) <= 6 &&
                   Math.Abs((m.Right - m.Left) - (r.Right - r.Left)) <= 6 &&
                   Math.Abs((m.Bottom - m.Top) - (r.Bottom - r.Top)) <= 6;
        }

    }
}
