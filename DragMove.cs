using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace Dsh
{
    // Alt + left-drag moves a caption-less (borderless) window, e.g. scrcpy's SDL window.
    // Windows has no built-in Alt+drag window move, so we do it with a low level mouse hook.
    public static class DragMove
    {
        const int WH_MOUSE_LL = 14;
        const int WM_MOUSEMOVE = 0x0200;
        const int WM_LBUTTONDOWN = 0x0201;
        const int WM_LBUTTONUP = 0x0202;
        const uint SWP_NOSIZE = 0x0001;
        const uint SWP_NOZORDER = 0x0004;
        const uint SWP_NOACTIVATE = 0x0010;

        delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential)]
        struct POINT { public int x, y; }

        [StructLayout(LayoutKind.Sequential)]
        struct RECT { public int Left, Top, Right, Bottom; }

        [StructLayout(LayoutKind.Sequential)]
        struct MSLLHOOKSTRUCT
        {
            public POINT pt;
            public int mouseData;
            public int flags;
            public int time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct MSG
        {
            public IntPtr hwnd;
            public uint message;
            public IntPtr wParam;
            public IntPtr lParam;
            public uint time;
            public POINT pt;
        }

        [DllImport("user32.dll", SetLastError = true)]
        static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);
        [DllImport("user32.dll")]
        static extern bool UnhookWindowsHookEx(IntPtr hhk);
        [DllImport("user32.dll")]
        static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")]
        static extern short GetAsyncKeyState(int vKey);
        [DllImport("user32.dll")]
        static extern bool SetWindowPos(IntPtr hWnd, IntPtr hAfter, int x, int y, int cx, int cy, uint flags);
        [DllImport("user32.dll")]
        static extern IntPtr WindowFromPoint(POINT p);
        [DllImport("user32.dll")]
        static extern IntPtr GetAncestor(IntPtr hWnd, uint flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int GetClassName(IntPtr hWnd, StringBuilder s, int n);
        [DllImport("user32.dll")]
        static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
        [DllImport("user32.dll")]
        static extern int GetMessage(out MSG msg, IntPtr hWnd, uint min, uint max);
        [DllImport("user32.dll")]
        static extern bool TranslateMessage(ref MSG msg);
        [DllImport("user32.dll")]
        static extern IntPtr DispatchMessage(ref MSG msg);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern IntPtr GetModuleHandle(string name);

        static HookProc proc;
        static IntPtr hook = IntPtr.Zero;
        static IntPtr target = IntPtr.Zero;
        static POINT origin;
        static RECT originRect;
        static int lastX, lastY;
        static bool dragging;
        static volatile bool ready;

        public static bool IsReady { get { return ready; } }
        public static int Moved { get; private set; }
        public static int Total { get; private set; }
        public static int Downs { get; private set; }
        public static int AltHits { get; private set; }
        public static string LastInfo { get; private set; }
        public static int DragStarts { get; private set; }
        public static int Moves { get; private set; }
        public static int LeftUpFails { get; private set; }
        public static string LastReport { get; private set; }
        public static int Serial { get; private set; }
        public static int Reasserts { get; private set; }

        // 放手後持續補位：scrcpy 在虛擬螢幕剛建立好時會把視窗重新 fit 回原位，
        // 所以放手後盯 2 秒，只要位置被搬走就再壓回目標點，直到連續兩次都對上為止。
        static void Reassert(IntPtr w, int x, int y, int delay)
        {
            if (w == IntPtr.Zero) return;
            var t = new Thread(delegate()
            {
                Thread.Sleep(delay);
                int ok = 0;
                for (int i = 0; i < 14 && ok < 2; i++)
                {
                    RECT r;
                    if (GetWindowRect(w, out r) && (r.Left != x || r.Top != y))
                    {
                        SetWindowPos(w, IntPtr.Zero, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
                        Reasserts++;
                        ok = 0;
                    }
                    else ok++;
                    Thread.Sleep(140);
                }
            });
            t.IsBackground = true;
            t.Start();
        }

        public static bool Start()
        {
            if (proc != null) return true;
            proc = new HookProc(Handler);
            var t = new Thread(Loop);
            t.IsBackground = true;
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            for (int i = 0; i < 40 && !ready; i++) Thread.Sleep(50);
            return ready;
        }

        static void Loop()
        {
            hook = SetWindowsHookEx(WH_MOUSE_LL, proc, GetModuleHandle(null), 0);
            ready = hook != IntPtr.Zero;
            MSG msg;
            while (GetMessage(out msg, IntPtr.Zero, 0, 0) != 0)
            {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }
            if (hook != IntPtr.Zero) UnhookWindowsHookEx(hook);
            hook = IntPtr.Zero;
        }

        static bool AltDown { get { return (GetAsyncKeyState(0x12) & 0x8000) != 0; } }
        static bool LeftDown { get { return (GetAsyncKeyState(0x01) & 0x8000) != 0; } }

        // 拖完後回報實際位置：1.2 秒後再看一次，若被搬走就標「被彈回」，讓 GUI 記錄框顯示出來。
        static void Report(string why)
        {
            IntPtr w = target;
            if (w == IntPtr.Zero) return;
            RECT now; GetWindowRect(w, out now);
            string line = string.Format("{0}於 ({1},{2})，移動 {3} 次，尺寸 {4}x{5}",
                                        why, now.Left, now.Top, Moved,
                                        now.Right - now.Left, now.Bottom - now.Top);
            LastReport = line;
            Serial++;
            int serial = Serial;
            var t = new Thread(delegate()
            {
                Thread.Sleep(1200);
                RECT later; GetWindowRect(w, out later);
                if (later.Left != now.Left || later.Top != now.Top)
                {
                    LastReport = string.Format("拖曳被彈回：放手在 ({0},{1})，1.2 秒後變成 ({2},{3})",
                                               now.Left, now.Top, later.Left, later.Top);
                    Serial++;
                }
            });
            t.IsBackground = true;
            t.Start();
        }

        static IntPtr FindSdl(IntPtr h)
        {
            IntPtr p = h;
            for (int i = 0; i < 6 && p != IntPtr.Zero; i++)
            {
                var sb = new StringBuilder(256);
                GetClassName(p, sb, 256);
                if (sb.ToString() == "SDL_app") return p;
                p = GetAncestor(p, 1); // GA_PARENT
            }
            return IntPtr.Zero;
        }

        static IntPtr Handler(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0)
            {
                int msg = (int)wParam;
                var info = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));
                Total++;
                if (msg == WM_LBUTTONDOWN) Downs++;
                if (AltDown) AltHits++;
                if (LastInfo == null || msg == WM_LBUTTONDOWN || msg == WM_LBUTTONUP)
                {
                    IntPtr wp = WindowFromPoint(info.pt);
                    var cls = new StringBuilder(256); GetClassName(wp, cls, 256);
                    LastInfo = "msg=0x" + msg.ToString("X") + " alt=" + AltDown + " pt=" + info.pt.x + "," + info.pt.y +
                               " win=" + wp + " cls=" + cls + " sdl=" + FindSdl(wp);
                }

                if (msg == WM_LBUTTONDOWN && AltDown && !dragging)
                {
                    IntPtr w = FindSdl(WindowFromPoint(info.pt));
                    if (w != IntPtr.Zero)
                    {
                        dragging = true;
                        DragStarts++;
                        target = w;
                        origin = info.pt;
                        GetWindowRect(w, out originRect);
                        lastX = originRect.Left;
                        lastY = originRect.Top;
                        return (IntPtr)1;   // swallow: don't let scrcpy turn it into a touch
                    }
                }
                else if (dragging && (msg == WM_MOUSEMOVE || msg == WM_LBUTTONDOWN))
                {
                    Moves++;
                    if (!AltDown) { dragging = false; target = IntPtr.Zero; LeftUpFails++; return CallNextHookEx(hook, nCode, wParam, lParam); }
                    int dx = info.pt.x - origin.x;
                    int dy = info.pt.y - origin.y;
                    if (target != IntPtr.Zero)
                    {
                        SetWindowPos(target, IntPtr.Zero, originRect.Left + dx, originRect.Top + dy, 0, 0,
                                     SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
                        lastX = originRect.Left + dx;
                        lastY = originRect.Top + dy;
                        Moved++;
                    }
                    return (IntPtr)1;
                }
                else if (dragging && msg == WM_LBUTTONUP)
                {
                    // scrcpy/SDL 有時候會在放手後又把視窗搬回原位，所以放手後盯一段時間補位。
                    Reassert(target, lastX, lastY, 120);
                    Report("放手");
                    dragging = false;
                    target = IntPtr.Zero;
                    return (IntPtr)1;
                }
            }
            return CallNextHookEx(hook, nCode, wParam, lParam);
        }
    }
}
