<#
.SYNOPSIS
    agent-macro.ps1 - High-Level Compound Automation Engine for AI Agents.
    Reduces multi-step desktop tasks into single compound calls.
#>

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$BridgePath = Join-Path $ScriptDir "agent-desk.ps1"
if (-not (Test-Path $BridgePath)) {
    $cmd = Get-Command "agent-desk.ps1" -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path $cmd.Source)) {
        $BridgePath = $cmd.Source
    } else {
        $BridgePath = Join-Path $env:APPDATA "npm\agent-desk.ps1"
    }
}

function Invoke-AgentDesk {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromRemainingArguments=$true)]
        [object[]]$CommandArgs
    )
    $flattened = @()
    foreach ($item in $CommandArgs) {
        if ($null -eq $item) { continue }
        if ($item -is [System.Collections.IEnumerable] -and -not ($item -is [string])) {
            foreach ($sub in $item) {
                if ($null -ne $sub) { $flattened += [string]$sub }
            }
        } else {
            $flattened += [string]$item
        }
    }
    $res = & $BridgePath @flattened
    $joined = ($res -join "`n").Trim()
    if (-not $joined) { return $null }
    try {
        return ($joined | ConvertFrom-Json)
    } catch {
        return $res
    }
}

function Snapshot-App {
    param(
        [Parameter(Mandatory=$true)][string]$App,
        [switch]$Skeleton
    )
    $cmd = @("snapshot", "--app", $App, "-i", "--compact")
    if ($Skeleton) { $cmd += "--skeleton" }
    return (Invoke-AgentDesk @cmd)
}

function Find-And-Click {
    param(
        [Parameter(Mandatory=$true)][string]$App,
        [Parameter(Mandatory=$true)][string]$Name,
        [string]$Role = "button"
    )
    # Step 1: Find target ref
    $findRes = Invoke-AgentDesk @("find", "--app", $App, "--role", $Role, "--name", $Name, "--first")
    
    $targetRef = $null
    if ($findRes.data.match) {
        $targetRef = $findRes.data.match.ref_id
    } elseif ($findRes.data.matches -and $findRes.data.matches.Count -gt 0) {
        $targetRef = $findRes.data.matches[0].ref_id
    }

    if (-not $findRes.ok -or -not $targetRef) {
        return @{ ok = $false; error = "Element '$Name' with role '$Role' not found in $App" }
    }

    # Step 2: Click the target
    $clickRes = Invoke-AgentDesk @("click", $targetRef)
    return $clickRes
}

function Set-AppField {
    param(
        [Parameter(Mandatory=$true)][string]$App,
        [Parameter(Mandatory=$true)][string]$FieldName,
        [Parameter(Mandatory=$true)][string]$Value
    )
    # Step 1: Find field ref
    $findRes = Invoke-AgentDesk @("find", "--app", $App, "--role", "textfield", "--name", $FieldName, "--first")
    
    $fieldRef = $null
    if ($findRes.data.match) {
        $fieldRef = $findRes.data.match.ref_id
    } elseif ($findRes.data.matches -and $findRes.data.matches.Count -gt 0) {
        $fieldRef = $findRes.data.matches[0].ref_id
    }

    if (-not $fieldRef) {
        # Fallback to search without exact role
        $findRes = Invoke-AgentDesk @("find", "--app", $App, "--name", $FieldName, "--first")
        if ($findRes.data.match) {
            $fieldRef = $findRes.data.match.ref_id
        } elseif ($findRes.data.matches -and $findRes.data.matches.Count -gt 0) {
            $fieldRef = $findRes.data.matches[0].ref_id
        }
    }

    if (-not $findRes.ok -or -not $fieldRef) {
        return @{ ok = $false; error = "Field '$FieldName' not found in $App" }
    }

    # Step 2: Set Value
    $setRes = Invoke-AgentDesk @("set-value", $fieldRef, $Value)
    return $setRes
}

function Wait-AppWindow {
    param(
        [Parameter(Mandatory=$true)][string]$Title,
        [int]$TimeoutMs = 15000
    )
    return (Invoke-AgentDesk @("wait", "--window", $Title, "--timeout", "$TimeoutMs"))
}

function Get-WindowMinimizedState {
    # Tri-state read: $true minimized, $false not minimized, $null unknown.
    # Unknown must never be coerced into "not minimized".
    param($Window)
    if ($null -eq $Window) { return $null }
    $value = $Window.minimized
    if ($null -eq $value) { return $null }
    if ($value -is [bool]) { return $value }
    if ($value -is [string]) {
        if ($value -ieq 'true') { return $true }
        if ($value -ieq 'false') { return $false }
    }
    return $null
}

function Get-AppWindows {
    param([Parameter(Mandatory=$true)][AllowEmptyString()][string]$App)
    if ([string]::IsNullOrWhiteSpace($App)) { return @() }

    # Exact app_name match first (this is how names like "charmap" resolve).
    $res = Invoke-AgentDesk @("list-windows", "--app", $App)
    $windows = @()
    if ($null -ne $res -and $res.ok) {
        foreach ($w in @($res.data)) {
            if ($null -ne $w) { $windows += $w }
        }
    }
    if (@($windows).Count -gt 0) { return $windows }

    # Fallback: match app_name or window title case-insensitively, so spaced
    # names like "WorkBuddy AI" still find their window.
    $all = Invoke-AgentDesk @("list-windows")
    $matched = @()
    if ($null -ne $all -and $all.ok) {
        foreach ($w in @($all.data)) {
            if ($null -eq $w) { continue }
            $appName = [string]$w.app_name
            $title = [string]$w.title
            $nameNoExt = $appName -replace '\.exe$', ''
            $hit = ($appName -ieq $App) -or ($nameNoExt -ieq $App) -or
                   ($title.IndexOf($App, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
            if ($hit) { $matched += $w }
        }
    }
    return $matched
}

function Resolve-AppName {
    # Use the real app_name of a matched window for follow-up CLI calls.
    param($Windows, [string]$Fallback)
    foreach ($w in @($Windows)) {
        if ($null -ne $w -and $w.app_name) { return [string]$w.app_name }
    }
    return $Fallback
}

function Test-AnyMinimized {
    param([object[]]$Windows)
    foreach ($w in @($Windows)) {
        if ((Get-WindowMinimizedState $w) -eq $true) { return $true }
    }
    return $false
}

function Test-AnyUnverified {
    param([object[]]$Windows)
    foreach ($w in @($Windows)) {
        if ($null -eq $w) { continue }
        if ($null -eq (Get-WindowMinimizedState $w)) { return $true }
    }
    return $false
}

function Confirm-AppRestored {
    # A single list-windows read is not proof: some apps un-minimize for a second
    # or two and then re-minimize. Require the un-minimized state to hold before believing it.
    param(
        [Parameter(Mandatory=$true)][AllowEmptyString()][string]$App,
        [int]$FirstObserveMs = 1500,
        [int]$HoldMs = 3000,
        [int]$IntervalMs = 250
    )
    $windows = Get-AppWindows -App $App

    # Phase 1: wait for the first un-minimized observation
    $deadline = [DateTime]::UtcNow.AddMilliseconds($FirstObserveMs)
    while ((@($windows).Count -gt 0) -and (Test-AnyMinimized $windows) -and (-not (Test-AnyUnverified $windows)) -and ([DateTime]::UtcNow -lt $deadline)) {
        Start-Sleep -Milliseconds $IntervalMs
        $windows = Get-AppWindows -App $App
    }
    if ((@($windows).Count -eq 0) -or (Test-AnyMinimized $windows) -or (Test-AnyUnverified $windows)) {
        return @{ confirmed = $false; windows = $windows; unverified = (Test-AnyUnverified $windows) }
    }

    # Phase 2: require it to stay un-minimized for the whole hold window
    $holdDeadline = [DateTime]::UtcNow.AddMilliseconds($HoldMs)
    while ([DateTime]::UtcNow -lt $holdDeadline) {
        Start-Sleep -Milliseconds $IntervalMs
        $windows = Get-AppWindows -App $App
        if ((@($windows).Count -eq 0) -or (Test-AnyMinimized $windows) -or (Test-AnyUnverified $windows)) {
            return @{ confirmed = $false; windows = $windows; unverified = (Test-AnyUnverified $windows) }
        }
    }
    return @{ confirmed = $true; windows = $windows; unverified = $false }
}

function New-StepRecord {
    param([string]$Step, $Result)
    $ok = $false
    $delivery = $null
    if ($null -ne $Result) {
        $ok = [bool]$Result.ok
        if ($null -ne $Result.data -and $null -ne $Result.data.disposition) {
            $delivery = $Result.data.disposition.delivery
        }
    }
    return [ordered]@{ step = $Step; ok = $ok; delivery = $delivery }
}

function New-RestoreEnvelope {
    param(
        [bool]$Ok,
        [string]$Command,
        [object]$Data,
        [string]$ErrorCode,
        [string]$ErrorMessage
    )
    $envelope = [ordered]@{
        version = "2.5"
        ok      = $Ok
        command = $Command
        data    = $Data
    }
    if ($ErrorCode) {
        $envelope.error = [ordered]@{ code = $ErrorCode; message = $ErrorMessage }
    }
    return ($envelope | ConvertTo-Json -Depth 8 -Compress)
}

function Restore-Verified {
    <#
        Restore an app window cleanly WITHOUT stealing user foreground or blasting maximize unless requested.
    #>
    param(
        [Parameter(Mandatory=$true)][AllowEmptyString()][string]$App,
        [int]$HoldMs = 1500,
        [switch]$AllowMaximize
    )
    $actions = @()
    $attempts = 0

    if ([string]::IsNullOrWhiteSpace($App)) {
        $data = [ordered]@{
            app              = $App
            attempts         = 0
            minimized        = $null
            window_count     = 0
            verified_hold_ms = $HoldMs
            windows          = @()
            actions          = @()
        }
        return (New-RestoreEnvelope -Ok $false -Command "restore-verified" -Data $data `
            -ErrorCode "INVALID_ARGS" -ErrorMessage "An application name is required")
    }

    # Capture current foreground so background automation never permanently steals user's active window
    if (-not ([System.Management.Automation.PSTypeName]'AgentBgWinHelper').Type) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class AgentBgWinHelper {
    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const int SW_SHOWNOACTIVATE = 4;
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
}
'@
    }
    $prevFg = [AgentBgWinHelper]::GetForegroundWindow()

    # Fast path: if any window is already un-minimized in background, do NOT restore or touch Z-order!
    $initial = Get-AppWindows -App $App
    if ((@($initial).Count -gt 0) -and (-not (Test-AnyMinimized $initial)) -and (-not (Test-AnyUnverified $initial))) {
        $winSummaries = @($initial | ForEach-Object { [ordered]@{ id = $_.id; title = $_.title; minimized = $false } })
        $data = [ordered]@{
            app              = $App
            attempts         = 0
            minimized        = $false
            window_count     = @($initial).Count
            verified_hold_ms = 0
            windows          = $winSummaries
            actions          = @([ordered]@{ step = "already_drivable_in_bg"; ok = $true; delivery = "no_focus_change" })
        }
        return (New-RestoreEnvelope -Ok $true -Command "restore-verified" -Data $data)
    }

    # Attempt 1: gentle background un-minimize via SW_SHOWNOACTIVATE (4), fallback to CLI restore
    foreach ($w in @($initial)) {
        if ($w.id -match '^w-(\d+)$') {
            $hwnd = [IntPtr]([int64]$Matches[1])
            if ([AgentBgWinHelper]::IsIconic($hwnd)) {
                [void][AgentBgWinHelper]::ShowWindowAsync($hwnd, [AgentBgWinHelper]::SW_SHOWNOACTIVATE)
                if ($prevFg -ne [IntPtr]::Zero -and $prevFg -ne $hwnd) {
                    [void][AgentBgWinHelper]::SetWindowPos($hwnd, $prevFg, 0, 0, 0, 0,
                        [AgentBgWinHelper]::SWP_NOMOVE -bor [AgentBgWinHelper]::SWP_NOSIZE -bor [AgentBgWinHelper]::SWP_NOACTIVATE)
                }
            }
        }
    }
    Start-Sleep -Milliseconds 180
    $check = Confirm-AppRestored -App $App -HoldMs $HoldMs
    if (-not $check.confirmed) {
        $restoreRes = Invoke-AgentDesk @("restore", "--app", $App)
        $attempts++
        $actions += (New-StepRecord -Step "restore" -Result $restoreRes)
        $check = Confirm-AppRestored -App $App -HoldMs $HoldMs
    } else {
        $attempts++
        $actions += [ordered]@{ step = "restore_noactivate"; ok = $true; delivery = "background_restored" }
    }

    # Keep user's active window in front after any un-minimize
    $windows = $check.windows
    if ($prevFg -ne [IntPtr]::Zero) {
        foreach ($w in @($windows)) {
            if ($w.id -match '^w-(\d+)$') {
                $hwnd = [IntPtr]([int64]$Matches[1])
                if ($hwnd -ne $prevFg) {
                    [void][AgentBgWinHelper]::SetWindowPos($hwnd, $prevFg, 0, 0, 0, 0,
                        [AgentBgWinHelper]::SWP_NOMOVE -bor [AgentBgWinHelper]::SWP_NOSIZE -bor [AgentBgWinHelper]::SWP_NOACTIVATE)
                }
            }
        }
        if ([AgentBgWinHelper]::GetForegroundWindow() -ne $prevFg) {
            [void][AgentBgWinHelper]::SetForegroundWindow($prevFg)
        }
    }

    $confirmed = [bool]$check.confirmed
    $unverified = [bool]$check.unverified

    # Optional maximize ONLY when caller explicitly passes -AllowMaximize
    if ($AllowMaximize -and (-not $confirmed) -and (-not $unverified) -and (@($windows).Count -gt 0)) {
        $targetApp = Resolve-AppName -Windows $windows -Fallback $App
        $maxRes = Invoke-AgentDesk @("maximize", "--app", $targetApp)
        $attempts++
        $actions += (New-StepRecord -Step "maximize" -Result $maxRes)
        $check = Confirm-AppRestored -App $targetApp -HoldMs $HoldMs
        $windows = $check.windows
        $confirmed = [bool]$check.confirmed
        $unverified = [bool]$check.unverified
    }

    $winSummaries = @()
    foreach ($w in @($windows)) {
        if ($null -eq $w) { continue }
        $winSummaries += [ordered]@{
            id        = $w.id
            title     = $w.title
            minimized = (Get-WindowMinimizedState $w)
        }
    }

    $windowCount = @($windows).Count
    $stillMinimized = Test-AnyMinimized $windows
    $unverified = $unverified -or (Test-AnyUnverified $windows)

    $data = [ordered]@{
        app              = $App
        attempts         = $attempts
        minimized        = $(if ($windowCount -eq 0 -or $unverified) { $null } else { [bool]$stillMinimized })
        window_count     = $windowCount
        verified_hold_ms = $HoldMs
        windows          = $winSummaries
        actions          = $actions
    }

    if ($windowCount -eq 0) {
        return (New-RestoreEnvelope -Ok $false -Command "restore-verified" -Data $data `
            -ErrorCode "NO_WINDOW" -ErrorMessage "No window found for app '$App'")
    }

    if ($unverified) {
        return (New-RestoreEnvelope -Ok $false -Command "restore-verified" -Data $data `
            -ErrorCode "UNVERIFIED_STATE" -ErrorMessage "Window state for '$App' could not be read as a boolean, so the result cannot be verified")
    }

    if (-not $confirmed) {
        return (New-RestoreEnvelope -Ok $false -Command "restore-verified" -Data $data `
            -ErrorCode "STILL_MINIMIZED" -ErrorMessage "Window for '$App' still minimized after $attempts attempt(s)")
    }

    return (New-RestoreEnvelope -Ok $true -Command "restore-verified" -Data $data)
}

# CLI dispatcher if executed directly from terminal
if ($args.Count -gt 0) {
    $verb = $args[0].ToLower()
    switch ($verb) {
        "snapshot" {
            $rest = if ($args.Count -gt 1) { @($args[1..($args.Count - 1)]) } else { @() }
            $useSkeleton = ($rest -contains "-Skeleton") -or ($rest -contains "--skeleton")
            $appTarget = ($rest | Where-Object { $_ -notmatch '^-{1,2}skeleton$' } | Select-Object -First 1)
            if (-not $appTarget) {
                Write-Host "Usage: agent-macro.ps1 snapshot <app> [-Skeleton]"
                exit 1
            }
            Snapshot-App -App $appTarget -Skeleton:$useSkeleton
        }
        "find-click" {
            if ($args.Count -lt 3) {
                Write-Host "Usage: agent-macro.ps1 find-click <app> <name> [role]"
                exit 1
            }
            Find-And-Click -App $args[1] -Name $args[2] -Role $(if ($args.Count -gt 3) { $args[3] } else { "button" })
        }
        "set-field" {
            if ($args.Count -lt 4) {
                Write-Host "Usage: agent-macro.ps1 set-field <app> <fieldName> <value>"
                exit 1
            }
            Set-AppField -App $args[1] -FieldName $args[2] -Value $args[3]
        }
        "wait-window" {
            if ($args.Count -lt 2) {
                Write-Host "Usage: agent-macro.ps1 wait-window <title> [timeoutMs]"
                exit 1
            }
            Wait-AppWindow -Title $args[1] -TimeoutMs $(if ($args.Count -gt 2) { [int]$args[2] } else { 15000 })
        }
        "ensure-bg" {
            $appArg = if ($args.Count -gt 1) { ($args[1..($args.Count - 1)] -join ' ') } else { "" }
            $out = Restore-Verified -App $appArg -HoldMs 800
            Write-Output $out
            $failed = $true
            try { $failed = -not (($out | ConvertFrom-Json).ok) } catch { $failed = $true }
            if ($failed) { exit 1 }
        }
        "restore-verified" {
            # Join remaining tokens so an unquoted spaced name ("WorkBuddy AI") is not truncated.
            $appArg = if ($args.Count -gt 1) { ($args[1..($args.Count - 1)] -join ' ') } else { "" }
            $out = Restore-Verified -App $appArg
            Write-Output $out
            $failed = $true
            try {
                $parsed = $out | ConvertFrom-Json
                $failed = -not $parsed.ok
            } catch {
                $failed = $true
            }
            if ($failed) { exit 1 }
        }
        default {
            Write-Host "Usage: agent-macro.ps1 <snapshot|find-click|set-field|wait-window|restore-verified> [args...]"
            exit 1
        }
    }
}
