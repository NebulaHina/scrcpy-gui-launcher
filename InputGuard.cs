// Dsh.InputGuard：只做一件事——按住 Alt 在鏡像視窗上按左鍵拖曳時，
// 把「按下 / 移動 / 放開」這串事件吞掉，不要傳給 scrcpy（否則會在手機上點到東西）。
// 視窗的實際移動由 scrcpy-gui.ps1 的計時器輪詢負責，這裡完全不碰視窗。
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace Dsh
{
    public static class InputGuard
    {
        const int WH_MOUSE_LL = 14;
        const int WM_MOUSEMOVE = 0x0200;
        const int WM_LBUTTONDOWN = 0x0201;
        const int WM_LBUTTONUP = 0x0202;
        const int VK_MENU = 0x12;

        delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential)]
        struct MSLLHOOKSTRUCT
        {
            public int x;
            public int y;
            public uint mouseData;
            public uint flags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [DllImport("user32.dll", SetLastError = true)]
        static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);

        [DllImport("user32.dll")]
        static extern bool UnhookWindowsHookEx(IntPtr hhk);

        [DllImport("user32.dll")]
        static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        static extern IntPtr GetModuleHandle(string name);

        [DllImport("user32.dll")]
        static extern short GetAsyncKeyState(int vk);

        [DllImport("user32.dll")]
        static extern IntPtr WindowFromPoint(POINT p);

        [DllImport("user32.dll")]
        static extern IntPtr GetAncestor(IntPtr h, uint gaFlags);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int GetClassName(IntPtr h, StringBuilder s, int n);

        [StructLayout(LayoutKind.Sequential)]
        public struct POINT { public int X; public int Y; }

        static HookProc proc;          // 必須保持參照，否則會被 GC 回收
        static IntPtr hook = IntPtr.Zero;
        static bool swallowing = false;
        public static int Swallowed = 0;

        // 被吞掉的那次「按下」由這裡記錄下來，輪詢端改讀這個旗標就知道按著沒放。
        // （勾子吞掉 LBUTTONDOWN 之後 GetAsyncKeyState(0x01) 會是「沒按」，實測確認過。）
        public static volatile bool PressActive = false;
        public static int PressX = 0;
        public static int PressY = 0;

        public static bool AltDown() { return (GetAsyncKeyState(VK_MENU) & 0x8000) != 0; }

        static bool IsMirror(IntPtr h)
        {
            if (h == IntPtr.Zero) return false;
            IntPtr root = GetAncestor(h, 2); // GA_ROOT
            var sb = new StringBuilder(64);
            GetClassName(root, sb, sb.Capacity);
            return sb.ToString() == "SDL_app";
        }

        static IntPtr OnHook(int code, IntPtr wParam, IntPtr lParam)
        {
            try
            {
                if (code >= 0)
                {
                    int msg = wParam.ToInt32();
                    var info = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));
                    var p = new POINT();
                    p.X = info.x;
                    p.Y = info.y;

                    if (msg == WM_LBUTTONDOWN)
                    {
                        if (AltDown() && IsMirror(WindowFromPoint(p)))
                        {
                            swallowing = true;
                            PressActive = true;
                            PressX = p.X;
                            PressY = p.Y;
                            Swallowed++;
                            return (IntPtr)1;
                        }
                    }
                    else if (msg == WM_MOUSEMOVE)
                    {
                        // 刻意「不吞」移動事件：吞掉移動會讓游標位置整個凍結（實測確認），
                        // 那樣輪詢就量不到位移、視窗根本不會動。移動事件傳進 scrcpy 只是 hover，不會變成點擊。
                        if (swallowing && !AltDown())
                        {
                            swallowing = false;
                            PressActive = false;
                        }
                    }
                    else if (msg == WM_LBUTTONUP)
                    {
                        if (swallowing)
                        {
                            swallowing = false;
                            PressActive = false;
                            return (IntPtr)1;
                        }
                    }
                }
            }
            catch { }
            return CallNextHookEx(hook, code, wParam, lParam);
        }

        public static bool Start()
        {
            if (hook != IntPtr.Zero) return true;
            proc = OnHook;
            IntPtr mod = GetModuleHandle(null);
            hook = SetWindowsHookEx(WH_MOUSE_LL, proc, mod, 0);
            if (hook == IntPtr.Zero)
            {
                // 有些環境用 exe 模組控制代碼會失敗，改用 user32 的
                hook = SetWindowsHookEx(WH_MOUSE_LL, proc, GetModuleHandle("user32.dll"), 0);
            }
            return hook != IntPtr.Zero;
        }

        public static void Stop()
        {
            if (hook != IntPtr.Zero) { UnhookWindowsHookEx(hook); hook = IntPtr.Zero; }
        }
    }
}
