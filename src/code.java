using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using System.Collections.Generic;
using System.Linq;

namespace TypingGuard {
    public static class Program {
        private const int WH_KEYBOARD_LL = 13;
        private const int WM_KEYDOWN     = 0x0100;

        private static HookProc hookProc = HookCallback;
        private static IntPtr hookId     = IntPtr.Zero;

        private static Queue<DateTime> keystrokeBuffer = new Queue<DateTime>();

        // SUSTAINED SPEED THRESHOLDS
        private const int SUSTAINED_KEYCOUNT = 100;
        private const double SUSTAINED_THRESHOLD_WPM = 200.0;
        private const double SUSTAINED_MIN_DURATION = 5.0;

        // Burst detection
        private const int BURST_KEYCOUNT = 20;
        private const double BURST_THRESHOLD_SECONDS = 1.0;

        private static DateTime lastAlertTime = DateTime.MinValue;
        private const double ALERT_COOLDOWN_SECONDS = 10.0;

        [StructLayout(LayoutKind.Sequential)]
        public class KBDLLHOOKSTRUCT {
            public uint vkCode;
            public uint scanCode;
            public KBDLLHOOKSTRUCTFlags flags;
            public uint time;
            public UIntPtr dwExtraInfo;
        }

        [Flags]
        public enum KBDLLHOOKSTRUCTFlags : uint {
            LLKHF_EXTENDED = 0x01,
            LLKHF_INJECTED = 0x10,
            LLKHF_ALTDOWN  = 0x20,
            LLKHF_UP       = 0x80,
        }

        public static void Main() {
            try {
                hookId = SetHook(hookProc);
                Application.Run();
                UnhookWindowsHookEx(hookId);
            } catch (Exception ex) {
                // If an unexpected exception occurs, write to the event log so the outer PowerShell can see it in the job error stream
                EventLog.WriteEntry("Application", "TypingGuard exception: " + ex.ToString(), EventLogEntryType.Warning);
            }
        }

        private static IntPtr SetHook(HookProc proc) {
            using (Process curProcess = Process.GetCurrentProcess())
            using (ProcessModule curModule = curProcess.MainModule) {
                IntPtr moduleHandle = GetModuleHandle(curModule.ModuleName);
                return SetWindowsHookEx(WH_KEYBOARD_LL, proc, moduleHandle, 0);
            }
        }

        private delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);

        private static IntPtr HookCallback(int nCode, IntPtr wParam, IntPtr lParam) {
            try {
                if (nCode >= 0 && wParam == (IntPtr)WM_KEYDOWN) {
                    var data = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
                    if ((data.flags & KBDLLHOOKSTRUCTFlags.LLKHF_UP) == 0) {
                        DateTime now = DateTime.Now;
                        keystrokeBuffer.Enqueue(now);

                        while (keystrokeBuffer.Count > 0 &&
                               (now - keystrokeBuffer.Peek()).TotalSeconds > 30) {
                            keystrokeBuffer.Dequeue();
                        }

                        if ((now - lastAlertTime).TotalSeconds > ALERT_COOLDOWN_SECONDS) {
                            // BURST DETECTION
                            if (keystrokeBuffer.Count >= BURST_KEYCOUNT) {
                                var last20 = keystrokeBuffer.Skip(keystrokeBuffer.Count - BURST_KEYCOUNT).ToList();
                                double burstDuration = (last20.Last() - last20.First()).TotalSeconds;

                                if (burstDuration <= BURST_THRESHOLD_SECONDS && burstDuration > 0) {
                                    double burstWPM = (BURST_KEYCOUNT / 5.0) / (burstDuration / 60.0);
                                    keystrokeBuffer.Clear();
                                    lastAlertTime = now;

                                    MessageBox.Show(
                                        $"BURST TYPING DETECTED!\\n\\n" +
                                        $"20 characters typed in {burstDuration:F2} seconds\\n" +
                                        $"Speed: {burstWPM:F0} WPM\\n\\n" +
                                        $"This is too fast to be human input.\\n" +
                                        $"Possible automated attack detected!",
                                        "Typing Speed Alert - Automated Input",
                                        MessageBoxButtons.OK,
                                        MessageBoxIcon.Warning
                                    );
                                }
                            }

                            // SUSTAINED SPEED DETECTION
                            if (keystrokeBuffer.Count >= SUSTAINED_KEYCOUNT) {
                                var allKeys = keystrokeBuffer.ToList();
                                double totalDuration = (allKeys.Last() - allKeys.First()).TotalSeconds;

                                if (totalDuration >= SUSTAINED_MIN_DURATION) {
                                    double sustainedWPM = (SUSTAINED_KEYCOUNT / 5.0) / (totalDuration / 60.0);

                                    if (sustainedWPM > SUSTAINED_THRESHOLD_WPM) {
                                        keystrokeBuffer.Clear();
                                        lastAlertTime = now;

                                        MessageBox.Show(
                                            $"SUSTAINED FAST TYPING DETECTED!\\n\\n" +
                                            $"{SUSTAINED_KEYCOUNT} characters in {totalDuration:F1} seconds\\n" +
                                            $"Speed: {sustainedWPM:F0} WPM\\n" +
                                            $"Threshold: {SUSTAINED_THRESHOLD_WPM:F0} WPM\\n\\n" +
                                            $"Humans cannot sustain this speed.\\n" +
                                            $"Possible HID attack (Rubber Ducky, etc.)",
                                            "Typing Speed Alert - HID Attack",
                                            MessageBoxButtons.OK,
                                            MessageBoxIcon.Warning
                                        );
                                    }
                                }
                            }
                        }
                    }
                }
            } catch (Exception ex) {
                EventLog.WriteEntry("Application", "TypingGuard callback exception: " + ex.ToString(), EventLogEntryType.Warning);
            }

            return CallNextHookEx(hookId, nCode, wParam, lParam);
        }

        [DllImport("user32.dll")]
        private static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);

        [DllImport("user32.dll")]
        private static extern bool UnhookWindowsHookEx(IntPtr hhk);

        [DllImport("user32.dll")]
        private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetModuleHandle(string lpModuleName);
    }
}