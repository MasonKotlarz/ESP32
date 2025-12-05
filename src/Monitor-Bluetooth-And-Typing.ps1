#Requires -RunAsAdministrator
<#
    Monitor-Bluetooth-And-Typing.ps1 - Enhanced Detection + Robust Logging/Restart

    - Alerts when a new Bluetooth device connects
    - Monitors for suspicious process/window activity
    - Detects sustained fast typing (200+ WPM)
    - Logs exceptions and restarts failed monitors
#>

Add-Type -AssemblyName System.Windows.Forms

# --- Logging setup ---------------------------------------------------------
$LogDir = Join-Path $env:TEMP "MonitorBluetoothLogs"
if (-not (Test-Path $LogDir)) { New-Item -Path $LogDir -ItemType Directory | Out-Null }
$LogFile = Join-Path $LogDir ("MonitorLog_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))

function Write-Log {
    param([string]$Message)
    $line = ("[{0}] {1}" -f (Get-Date).ToString("o"), $Message)
    $line | Out-File -FilePath $LogFile -Append -Encoding UTF8
    Write-Host $Message
}

Write-Log "Starting monitors. Log file: $LogFile"

# --- ScriptBlocks for jobs (store so we can restart easily) ---------------
# NOTE: Using scriptblock variables lets the supervisor re-Start-Job reliably.

$btScript = {
    Add-Type -AssemblyName System.Windows.Forms

    function Write-LogJob {
        param([string]$m)
        $ld = Join-Path $env:TEMP "MonitorBluetoothLogs"
        if (-not (Test-Path $ld)) { New-Item -Path $ld -ItemType Directory | Out-Null }
        $f = Join-Path $ld "BluetoothJob.log"
        ("[{0}] {1}" -f (Get-Date).ToString("o"), $m) | Out-File -FilePath $f -Append -Encoding UTF8
    }

    function Get-ConnectedBluetoothDevices {
        try {
            Get-PnpDevice -Class Bluetooth -Status OK |
                Where-Object { $_.FriendlyName } |
                Select-Object InstanceId, FriendlyName
        } catch {
            Write-LogJob "Get-ConnectedBluetoothDevices failed: $($_.Exception.Message)"
            return @()
        }
    }

    $previouslyConnected = @{}

    while ($true) {
        try {
            $current = Get-ConnectedBluetoothDevices
            $currentlyConnected = @{}
            foreach ($dev in $current) {
                $currentlyConnected[$dev.InstanceId] = $dev.FriendlyName
                if (-not $previouslyConnected.ContainsKey($dev.InstanceId)) {
                    [System.Windows.Forms.MessageBox]::Show(
                        "New Bluetooth device connected:`n`nName: $($dev.FriendlyName)`nID: $($dev.InstanceId)`n`n" +
                        "If you did not expect this, investigate immediately.",
                        "Bluetooth Connection Alert",
                        [System.Windows.Forms.MessageBoxButtons]::OK,
                        [System.Windows.Forms.MessageBoxIcon]::Warning
                    ) | Out-Null

                    Write-LogJob ("[ALERT] New BT device: $($dev.FriendlyName) ($($dev.InstanceId))")
                }
            }

            $previouslyConnected = $currentlyConnected
        } catch {
            Write-LogJob ("Exception in Bluetooth monitor loop: $($_.Exception.Message)`n$($_.Exception.StackTrace)")
            Start-Sleep -Seconds 2
        }
        Start-Sleep -Seconds 3
    }
}

$processScript = {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type @"
        using System;
        using System.Runtime.InteropServices;
        using System.Text;
        public class WindowAPI {
            [DllImport("user32.dll")]
            public static extern IntPtr GetForegroundWindow();

            [DllImport("user32.dll")]
            public static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);

            [DllImport("user32.dll")]
            public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
        }
"@

    function Write-LogJob {
        param([string]$m)
        $ld = Join-Path $env:TEMP "MonitorBluetoothLogs"
        if (-not (Test-Path $ld)) { New-Item -Path $ld -ItemType Directory | Out-Null }
        $f = Join-Path $ld "ProcessJob.log"
        ("[{0}] {1}" -f (Get-Date).ToString("o"), $m) | Out-File -FilePath $f -Append -Encoding UTF8
    }

    $lastAlertTime = [DateTime]::MinValue
    $alertCooldown = [TimeSpan]::FromSeconds(10)

    $previousWindow = ""
    $powershellOpenCount = 0
    $chromeOpenCount = 0
    $startTime = Get-Date

    while ($true) {
        try {
            $hwnd = [WindowAPI]::GetForegroundWindow()
            $sb = New-Object System.Text.StringBuilder 256
            [WindowAPI]::GetWindowText($hwnd, $sb, 256) | Out-Null
            $windowTitle = $sb.ToString()

            $processId = 0
            [WindowAPI]::GetWindowThreadProcessId($hwnd, [ref]$processId) | Out-Null
            $process = Get-Process -Id $processId -ErrorAction SilentlyContinue

            if ($process) {
                $processName = $process.ProcessName

                if ($processName -match "powershell" -and $windowTitle -ne $previousWindow) {
                    $powershellOpenCount++
                    if ((Get-Date) - $lastAlertTime -gt $alertCooldown) {
                        $runtime = ((Get-Date) - $startTime).TotalSeconds
                        if ($runtime -lt 30 -or $powershellOpenCount -ge 2) {
                            $lastAlertTime = Get-Date
                            [System.Windows.Forms.MessageBox]::Show(
                                "PowerShell window detected!`n`n" +
                                "Window: $windowTitle`n" +
                                "Count: $powershellOpenCount`n`n" +
                                "This could indicate:`n" +
                                "- Rubber Ducky attack`n" +
                                "- Automated HID script`n" +
                                "- Malicious automation`n`n" +
                                "If you did not open PowerShell, investigate immediately!",
                                "Suspicious Activity Alert",
                                [System.Windows.Forms.MessageBoxButtons]::OK,
                                [System.Windows.Forms.MessageBoxIcon]::Warning
                            ) | Out-Null

                            Write-LogJob ("[ALERT] PowerShell opened: $windowTitle (count=$powershellOpenCount)")
                        }
                    }
                }

                if ($processName -match "chrome|msedge|firefox" -and $windowTitle -ne $previousWindow) {
                    $chromeOpenCount++
                    if ((Get-Date) - $lastAlertTime -gt $alertCooldown) {
                        $runtime = ((Get-Date) - $startTime).TotalSeconds
                        if ($runtime -lt 30) {
                            $lastAlertTime = Get-Date
                            [System.Windows.Forms.MessageBox]::Show(
                                "Browser opened automatically!`n`n" +
                                "Window: $windowTitle`n`n" +
                                "This could indicate a Rubber Ducky attack.`n" +
                                "If you did not open your browser, investigate!",
                                "Suspicious Activity Alert",
                                [System.Windows.Forms.MessageBoxButtons]::OK,
                                [System.Windows.Forms.MessageBoxIcon]::Warning
                            ) | Out-Null

                            Write-LogJob ("[ALERT] Browser opened: $windowTitle")
                        }
                    }
                }

                $previousWindow = $windowTitle
            }
        } catch {
            Write-LogJob ("Exception in Process monitor loop: $($_.Exception.Message)`n$($_.Exception.StackTrace)")
        }

        Start-Sleep -Milliseconds 500
    }
}

$typingScript = {
    Add-Type -AssemblyName System.Windows.Forms

    <#
        WARNING:
        WH_KEYBOARD_LL low-level hook will capture many keyboard events,
        but it can miss some hardware-level input in certain contexts.
        For full HID visibility (Bluetooth / USB keyboards) you should consider
        Raw Input (WM_INPUT) or a driver-level solution.
    #>

    Add-Type -TypeDefinition @"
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
"@ -ReferencedAssemblies System.Windows.Forms

    # Run the guard; important: exceptions within .NET are written to Windows Event Log to capture them
    try {
        [TypingGuard.Program]::Main()
    } catch {
        $ld = Join-Path $env:TEMP "MonitorBluetoothLogs"
        if (-not (Test-Path $ld)) { New-Item -Path $ld -ItemType Directory | Out-Null }
        $f = Join-Path $ld "TypingJob.log"
        ("[{0}] TypingJob crashed: {1}`n{2}" -f (Get-Date).ToString("o"), $_.Exception.Message, $_.Exception.StackTrace) | Out-File -FilePath $f -Append -Encoding UTF8
    }
}

# --- Start jobs initially --------------------------------------------------
Write-Log "Starting Bluetooth monitor job..."
$btJob = Start-Job -Name "BluetoothMonitor" -ScriptBlock $btScript
Write-Log "Starting Process monitor job..."
$processJob = Start-Job -Name "ProcessMonitor" -ScriptBlock $processScript
Write-Log "Starting Typing monitor job..."
$typingJob = Start-Job -Name "TypingMonitor" -ScriptBlock $typingScript

# --- Cleanup routine ------------------------------------------------------
$cleanupScript = {
    Write-Host "`nStopping monitors..." -ForegroundColor Yellow
    Stop-Job -Name "BluetoothMonitor" -ErrorAction SilentlyContinue
    Stop-Job -Name "ProcessMonitor" -ErrorAction SilentlyContinue
    Stop-Job -Name "TypingMonitor" -ErrorAction SilentlyContinue
    Remove-Job -Name "BluetoothMonitor" -ErrorAction SilentlyContinue
    Remove-Job -Name "ProcessMonitor" -ErrorAction SilentlyContinue
    Remove-Job -Name "TypingMonitor" -ErrorAction SilentlyContinue
    Write-Host "Monitors stopped." -ForegroundColor Green
}

Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action $cleanupScript | Out-Null

# --- Supervisor / Watchdog ------------------------------------------------
try {
    while ($true) {
        Start-Sleep -Seconds 10

        # Bluetooth monitor
        $job = Get-Job -Name "BluetoothMonitor" -ErrorAction SilentlyContinue
        if (-not $job -or $job.State -ne 'Running') {
            Write-Log "[WARNING] Bluetooth monitor stopped or missing. Restarting..."
            Try { Remove-Job -Name "BluetoothMonitor" -Force -ErrorAction SilentlyContinue } Catch {}
            Start-Sleep -Seconds 1
            $btJob = Start-Job -Name "BluetoothMonitor" -ScriptBlock $btScript
            Write-Log "Bluetooth monitor restarted (job id $($btJob.Id))"
        }

        # Process monitor
        $job = Get-Job -Name "ProcessMonitor" -ErrorAction SilentlyContinue
        if (-not $job -or $job.State -ne 'Running') {
            Write-Log "[WARNING] Process monitor stopped or missing. Restarting..."
            Try { Remove-Job -Name "ProcessMonitor" -Force -ErrorAction SilentlyContinue } Catch {}
            Start-Sleep -Seconds 1
            $processJob = Start-Job -Name "ProcessMonitor" -ScriptBlock $processScript
            Write-Log "Process monitor restarted (job id $($processJob.Id))"
        }

        # Typing monitor
        $job = Get-Job -Name "TypingMonitor" -ErrorAction SilentlyContinue
        if (-not $job -or $job.State -ne 'Running') {
            Write-Log "[WARNING] Typing monitor stopped or missing. Restarting..."
            Try { Remove-Job -Name "TypingMonitor" -Force -ErrorAction SilentlyContinue } Catch {}
            Start-Sleep -Seconds 1
            $typingJob = Start-Job -Name "TypingMonitor" -ScriptBlock $typingScript
            Write-Log "Typing monitor restarted (job id $($typingJob.Id))"
        }
    }
} catch {
    Write-Host "`nMonitor interrupted." -ForegroundColor Yellow
    Write-Log ("Supervisor interrupted: $($_.Exception.Message)")
} finally {
    & $cleanupScript
}
