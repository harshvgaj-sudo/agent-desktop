#Requires -Version 5.1
<#
.SYNOPSIS
    Zero-flash Windows interactive desktop station bridge for agent-desktop.
    Routes CLI commands to WinSta0\default with CREATE_NO_WINDOW + SW_HIDE so
    background invocations from sandboxed subshells never steal foreground focus.
#>

$rawArgs = @($args)

function Normalize-Arg([string]$arg) {
    if ([string]::IsNullOrEmpty($arg)) { return $arg }
    $trimmed = $arg.Trim(@([char]39, [char]34, [char]96))
    if ($trimmed -match '^@[a-zA-Z0-9_-]+:[a-zA-Z0-9_-]+$') {
        return $trimmed
    }
    return $arg
}

$processedArgs = @()
foreach ($arg in $rawArgs) {
    $processedArgs += (Normalize-Arg $arg)
}

function Resolve-AgentDesktopBinary {
    if ($env:AGENT_DESKTOP_EXE -and (Test-Path -LiteralPath $env:AGENT_DESKTOP_EXE)) {
        return (Resolve-Path -LiteralPath $env:AGENT_DESKTOP_EXE).Path
    }

    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') {
        'arm64'
    } else {
        'x64'
    }
    $npmBinName = "agent-desktop-win32-$arch.exe"
    $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

    $candidates = @(
        (Join-Path $repoRoot "target\release\agent-desktop.exe"),
        (Join-Path $repoRoot "target\debug\agent-desktop.exe"),
        (Join-Path $PSScriptRoot "..\node_modules\agent-desktop\bin\$npmBinName"),
        (Join-Path $PSScriptRoot "node_modules\agent-desktop\bin\$npmBinName"),
        (Join-Path $env:APPDATA "npm\node_modules\agent-desktop\bin\$npmBinName"),
        (Join-Path $env:APPDATA "npm\node_modules\agent-desktop\bin\agent-desktop-win32-x64.exe")
    )

    foreach ($cand in $candidates) {
        if ($cand -and (Test-Path -LiteralPath $cand)) {
            return (Resolve-Path -LiteralPath $cand).Path
        }
    }

    foreach ($cmdName in @("agent-desktop.exe", $npmBinName, "agent-desktop-win32-x64.exe")) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
            return $cmd.Source
        }
    }

    return (Join-Path $env:APPDATA "npm\node_modules\agent-desktop\bin\$npmBinName")
}

$exePath = Resolve-AgentDesktopBinary
if (-not (Test-Path -LiteralPath $exePath)) {
    Write-Error "agent-desktop binary not found at: $exePath"
    $global:LASTEXITCODE = 1
    exit 1
}

$timeoutMs = 60000
if ($env:AGENT_DESKTOP_BRIDGE_TIMEOUT_MS) {
    $parsedTimeout = 0
    if ([int]::TryParse($env:AGENT_DESKTOP_BRIDGE_TIMEOUT_MS, [ref]$parsedTimeout) -and $parsedTimeout -gt 0) {
        $timeoutMs = $parsedTimeout
    }
}

$TypeDefinition = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class AgentDeskNativeBridge {
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private const int STARTF_USESHOWWINDOW = 0x00000001;
    private const int STARTF_USESTDHANDLES = 0x00000100;
    private const short SW_HIDE = 0;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct STARTUPINFO {
        public Int32 cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public Int32 dwX;
        public Int32 dwY;
        public Int32 dwXSize;
        public Int32 dwYSize;
        public Int32 dwXCountChars;
        public Int32 dwYCountChars;
        public Int32 dwFillAttribute;
        public Int32 dwFlags;
        public Int16 wShowWindow;
        public Int16 cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_INFORMATION {
        public IntPtr hProcess;
        public IntPtr hThread;
        public Int32 dwProcessId;
        public Int32 dwThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct SECURITY_ATTRIBUTES {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        public bool bInheritHandle;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool CreateProcess(
        string lpApplicationName,
        string lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CreatePipe(out IntPtr hReadPipe, out IntPtr hWritePipe, ref SECURITY_ATTRIBUTES lpPipeAttributes, uint nSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetHandleInformation(IntPtr hObject, uint dwMask, uint dwFlags);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern UInt32 WaitForSingleObject(IntPtr hHandle, UInt32 dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool TerminateProcess(IntPtr hProcess, uint uExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool ReadFile(IntPtr hFile, [Out] byte[] lpBuffer, uint nNumberOfBytesToRead, out uint lpNumberOfBytesRead, IntPtr lpOverlapped);

    public static string EscapeArgument(string arg) {
        if (string.IsNullOrEmpty(arg)) {
            return "\"\"";
        }
        bool needsQuotes = false;
        for (int i = 0; i < arg.Length; i++) {
            char c = arg[i];
            if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '"') {
                needsQuotes = true;
                break;
            }
        }
        if (!needsQuotes) {
            return arg;
        }

        StringBuilder sb = new StringBuilder();
        sb.Append('"');
        int backslashes = 0;
        for (int i = 0; i < arg.Length; i++) {
            char c = arg[i];
            if (c == '\\') {
                backslashes++;
            } else if (c == '"') {
                sb.Append(new string('\\', backslashes * 2 + 1));
                sb.Append('"');
                backslashes = 0;
            } else {
                if (backslashes > 0) {
                    sb.Append(new string('\\', backslashes));
                    backslashes = 0;
                }
                sb.Append(c);
            }
        }
        if (backslashes > 0) {
            sb.Append(new string('\\', backslashes * 2));
        }
        sb.Append('"');
        return sb.ToString();
    }

    public static string BuildCommandLine(string exePath, string[] args) {
        StringBuilder sb = new StringBuilder();
        sb.Append(EscapeArgument(exePath));
        if (args != null) {
            for (int i = 0; i < args.Length; i++) {
                sb.Append(' ');
                sb.Append(EscapeArgument(args[i]));
            }
        }
        return sb.ToString();
    }

    public static int Execute(string exePath, string[] args, int timeoutMs, out string output) {
        output = "";
        string fullCmd = BuildCommandLine(exePath, args);

        SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
        sa.nLength = Marshal.SizeOf(sa);
        sa.bInheritHandle = true;
        sa.lpSecurityDescriptor = IntPtr.Zero;

        IntPtr hRead, hWrite;
        if (!CreatePipe(out hRead, out hWrite, ref sa, 0)) {
            int err = Marshal.GetLastWin32Error();
            output = "{\"ok\":false,\"error\":{\"code\":\"INTERNAL\",\"message\":\"CreatePipe failed: " + err + "\"}}";
            return 1;
        }

        SetHandleInformation(hRead, 1 /* HANDLE_FLAG_INHERIT */, 0);

        STARTUPINFO si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(si);
        si.lpDesktop = @"WinSta0\default";
        si.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
        si.wShowWindow = SW_HIDE;
        si.hStdOutput = hWrite;
        si.hStdError = hWrite;
        si.hStdInput = IntPtr.Zero;

        PROCESS_INFORMATION pi = new PROCESS_INFORMATION();
        bool success = CreateProcess(null, fullCmd, IntPtr.Zero, IntPtr.Zero, true, CREATE_NO_WINDOW, IntPtr.Zero, null, ref si, out pi);

        CloseHandle(hWrite);

        if (!success) {
            int err = Marshal.GetLastWin32Error();
            CloseHandle(hRead);
            output = "{\"ok\":false,\"error\":{\"code\":\"INTERNAL\",\"message\":\"CreateProcess failed: " + err + "\"}}";
            return 1;
        }

        byte[] outputBytes = null;
        Exception readEx = null;

        Thread readerThread = new Thread(() => {
            try {
                byte[] buf = new byte[65536];
                uint bytesRead;
                using (MemoryStream ms = new MemoryStream()) {
                    while (ReadFile(hRead, buf, (uint)buf.Length, out bytesRead, IntPtr.Zero) && bytesRead > 0) {
                        ms.Write(buf, 0, (int)bytesRead);
                    }
                    outputBytes = ms.ToArray();
                }
            } catch (Exception ex) {
                readEx = ex;
            } finally {
                CloseHandle(hRead);
            }
        });
        readerThread.IsBackground = true;
        readerThread.Start();

        uint waitRes = WaitForSingleObject(pi.hProcess, (uint)timeoutMs);
        if (waitRes == 0x00000102 /* WAIT_TIMEOUT */) {
            TerminateProcess(pi.hProcess, 1);
            CloseHandle(pi.hProcess);
            CloseHandle(pi.hThread);
            readerThread.Join(2000);
            output = "{\"ok\":false,\"error\":{\"code\":\"INTERNAL\",\"message\":\"Execution timed out after " + (timeoutMs / 1000) + "s\"}}";
            return 1;
        }

        readerThread.Join(5000);

        uint exitCode = 0;
        GetExitCodeProcess(pi.hProcess, out exitCode);
        CloseHandle(pi.hProcess);
        CloseHandle(pi.hThread);

        if (outputBytes != null && outputBytes.Length > 0) {
            output = Encoding.UTF8.GetString(outputBytes);
        } else if (readEx != null) {
            output = "{\"ok\":false,\"error\":{\"code\":\"INTERNAL\",\"message\":\"Pipe read error: " + readEx.Message + "\"}}";
        }

        return (int)exitCode;
    }
}
'@

if (-not ([System.Management.Automation.PSTypeName]'AgentDeskNativeBridge').Type) {
    Add-Type -TypeDefinition $TypeDefinition -ErrorAction Stop
}

$cliOutput = ""
$exitCode = [AgentDeskNativeBridge]::Execute($exePath, $processedArgs, $timeoutMs, [ref]$cliOutput)
if ($cliOutput) {
    Write-Output $cliOutput
}
$global:LASTEXITCODE = $exitCode
exit $exitCode
