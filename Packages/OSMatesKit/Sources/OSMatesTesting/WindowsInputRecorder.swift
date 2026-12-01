// A 100 ms timer writes what the hooks queue: Windows removes a hook that takes longer than LowLevelHooksTimeout.
public enum WindowsInputRecorder {
    public static let log = "C:\\Users\\Public\\osmates-input.txt"
    public static let path = "C:\\Users\\Public\\osmates-input.ps1"
    public static let title = "Input recorder"
    public static let script = """
        param([string]$Log)
        Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -IgnoreWarnings -TypeDefinition @'
        using System;
        using System.Collections.Generic;
        using System.IO;
        using System.Runtime.InteropServices;
        using System.Text;
        using System.Threading;
        using System.Windows.Forms;

        public class InputRecorder : Form
        {
            delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);

            [StructLayout(LayoutKind.Sequential)]
            struct KeyboardHook
            {
                public uint VirtualKey, ScanCode, Flags, Time;
                public IntPtr Extra;
            }

            [StructLayout(LayoutKind.Sequential)]
            struct MouseHook
            {
                public int X, Y;
                public uint Data, Flags, Time;
                public IntPtr Extra;
            }

            [StructLayout(LayoutKind.Sequential)]
            struct Message
            {
                public IntPtr Window;
                public uint Id;
                public IntPtr WParam, LParam;
                public uint Time;
                public int X, Y;
            }

            [DllImport("user32.dll")] static extern IntPtr SetWindowsHookEx(int id, HookProc proc, IntPtr module, uint thread);
            [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);
            [DllImport("user32.dll")] static extern int GetMessage(out Message message, IntPtr window, uint first, uint last);
            [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandle(string name);

            [StructLayout(LayoutKind.Sequential)]
            struct RawInputDevice
            {
                public ushort UsagePage, Usage;
                public uint Flags;
                public IntPtr Target;
            }

            [StructLayout(LayoutKind.Sequential)]
            struct CursorPoint
            {
                public int X, Y;
            }

            [DllImport("user32.dll")] static extern bool RegisterRawInputDevices(RawInputDevice[] devices, uint count, uint size);
            [DllImport("user32.dll")] static extern uint GetRawInputData(IntPtr input, uint command, IntPtr data, ref uint size, uint header);
            [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint GetRawInputDeviceInfo(IntPtr device, uint command, StringBuilder data, ref uint size);
            [DllImport("user32.dll")] static extern bool GetCursorPos(out CursorPoint point);

            static readonly List<string> lines = new List<string>();
            static HookProc keyboard, mouse;
            readonly string log;
            int written;

            public InputRecorder(string log)
            {
                this.log = log;
                File.WriteAllText(log, "");
                Text = "Input recorder";
                TopMost = true;
                WindowState = FormWindowState.Maximized;
                KeyPreview = true;
                var screen = Screen.PrimaryScreen.Bounds;
                KeyDown += (s, e) => Add("key " + e.KeyCode);
                MouseMove += (s, e) =>
                {
                    var point = PointToScreen(e.Location);
                    Add(string.Format("move {0} {1} of {2} {3}", point.X, point.Y, screen.Width, screen.Height));
                };
                var hooks = new Thread(() =>
                {
                    keyboard = Keyboard;
                    mouse = Mouse;
                    SetWindowsHookEx(13, keyboard, GetModuleHandle(null), 0);
                    SetWindowsHookEx(14, mouse, GetModuleHandle(null), 0);
                    Message message;
                    while (GetMessage(out message, IntPtr.Zero, 0, 0) > 0) { }
                });
                hooks.IsBackground = true;
                hooks.Start();
                var timer = new System.Windows.Forms.Timer { Interval = 100 };
                timer.Tick += (s, e) => Append();
                timer.Start();
            }

            void Append()
            {
                string[] fresh;
                lock (lines) fresh = lines.GetRange(written, lines.Count - written).ToArray();
                if (fresh.Length == 0) return;
                try
                {
                    File.AppendAllLines(log, fresh);
                    written += fresh.Length;
                }
                catch (IOException) { }
            }

            static void Add(string line)
            {
                lock (lines) lines.Add(line);
            }

            static IntPtr Keyboard(int code, IntPtr wParam, IntPtr lParam)
            {
                if (code >= 0)
                {
                    var key = (KeyboardHook)Marshal.PtrToStructure(lParam, typeof(KeyboardHook));
                    Add(string.Format(
                        "hook key {0:X2} {1} {2:X2}", key.VirtualKey, (key.Flags & 0x80) != 0 ? "up" : "down", key.Flags));
                }
                return CallNextHookEx(IntPtr.Zero, code, wParam, lParam);
            }

            static IntPtr Mouse(int code, IntPtr wParam, IntPtr lParam)
            {
                if (code >= 0)
                {
                    var point = (MouseHook)Marshal.PtrToStructure(lParam, typeof(MouseHook));
                    var message = wParam.ToInt32();
                    if (message == 0x20A || message == 0x20E)
                        Add(string.Format(
                            "hook wheel {0:X4} {1} {2:X}", message, (short)(point.Data >> 16), point.Flags));
                    else
                        Add(message == 0x200
                            ? string.Format("hook move {0} {1} {2:X}", point.X, point.Y, point.Flags)
                            : string.Format("hook button {0:X4} {1:X}", message, point.Flags));
                }
                return CallNextHookEx(IntPtr.Zero, code, wParam, lParam);
            }

            // The generic desktop mouse's Raw Input, also while another window has the focus (RIDEV_INPUTSINK).
            protected override void OnHandleCreated(EventArgs e)
            {
                base.OnHandleCreated(e);
                var mice = new[] { new RawInputDevice { UsagePage = 1, Usage = 2, Flags = 0x100, Target = Handle } };
                RegisterRawInputDevices(mice, 1, (uint)Marshal.SizeOf(typeof(RawInputDevice)));
            }

            protected override void WndProc(ref System.Windows.Forms.Message message)
            {
                if (message.Msg == 0xFF) Raw(message.LParam);
                base.WndProc(ref message);
            }

            // RAWINPUTHEADER, then RAWMOUSE: usFlags at 0, usButtonFlags at 4, lLastX at 12 and lLastY at 16; with where
            // GetCursorPos puts the pointer on the screen.
            static void Raw(IntPtr input)
            {
                uint header = (uint)(8 + 2 * IntPtr.Size);
                uint size = 0;
                GetRawInputData(input, 0x10000003, IntPtr.Zero, ref size, header);
                if (size == 0) return;
                var data = Marshal.AllocHGlobal((int)size);
                try
                {
                    if (GetRawInputData(input, 0x10000003, data, ref size, header) != size || Marshal.ReadInt32(data) != 0)
                        return;
                    var mouse = (int)header;
                    CursorPoint cursor;
                    GetCursorPos(out cursor);
                    var screen = Screen.PrimaryScreen.Bounds;
                    Add(string.Format(
                        "raw {0} {1:X} {2} {3} {4:X} cursor {5} {6} of {7} {8}", Device(Marshal.ReadIntPtr(data, 8)),
                        (ushort)Marshal.ReadInt16(data, mouse), Marshal.ReadInt32(data, mouse + 12),
                        Marshal.ReadInt32(data, mouse + 16), (ushort)Marshal.ReadInt16(data, mouse + 4), cursor.X, cursor.Y,
                        screen.Width, screen.Height));
                }
                finally
                {
                    Marshal.FreeHGlobal(data);
                }
            }

            static string Device(IntPtr device)
            {
                uint size = 0;
                GetRawInputDeviceInfo(device, 0x20000007, null, ref size);
                var text = new StringBuilder((int)size + 1);
                GetRawInputDeviceInfo(device, 0x20000007, text, ref size);
                return text.Length == 0 ? "none" : text.ToString().Replace(' ', '_');
            }
        }
        '@
        [System.Windows.Forms.Application]::Run((New-Object InputRecorder -ArgumentList $Log))
        """
}
