# Set-SineMixerOutputs.ps1 (v2 - fast)
#
# Automates the SINE Player mixer (inside REAPER's FX window) via Windows
# UI Automation. It auto-scrolls the mixer left-to-right in a single pass,
# discovers articulation groups dynamically (via the "Merge" separator
# columns) and assigns each group's mic strips to sequential stereo outputs:
#
#   articulation 1 -> 1/2 out, articulation 2 -> 3/4 out, ...
#   articulation 16 -> 31/32 out
#
# v2 speed notes:
#   - scans are scoped to the FX plugin host pane with server-side property
#     conditions (no full REAPER tree enumeration)
#   - a single rightward walk does survey + apply + verify (group index is
#     tracked incrementally; every strip is verified the moment it is set)
#   - larger scroll steps and shorter, poll-based waits
#
# Usage:
#   .\Set-SineMixerOutputs.ps1            # dry run: walk + plan, no changes
#   .\Set-SineMixerOutputs.ps1 -Apply     # walk, set, verify
#
# Optional:
#   -GroupSize 3    force N mics per articulation (ignore Merge separators)
#   -StartPair 2   first articulation starts on pair 2 (3/4 out) instead of 1
#   -ScrollNotches 8   horizontal scroll step (wheel notches) during the walk
#
# Requirements: REAPER open with the SINE Player FX window showing its Mixer
# view. The script moves the mouse pointer (wheel-scrolls over the mixer;
# menu items are invoked through UI Automation).

param(
    [switch]$Apply,
    [int]$GroupSize = 0,        # 0 = auto-detect groups via Merge separator columns
    [int]$StartPair = 1,        # 1 => first articulation gets "1/2 out"
    [int]$ScrollNotches = 8,    # wheel notches per scroll step (~56 px each)
    [int]$MaxGroups = 16        # never more than 16 articulations (31/32 out limit)
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -Namespace SineAuto -Name Input -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
[DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, int dwData, UIntPtr dwExtraInfo);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
'@

$script:Root = [System.Windows.Automation.AutomationElement]::RootElement
$script:Win  = $null
$script:HostPane = $null

# ============================================================
# Scanning (scoped, fast)
# ============================================================

function Get-ReaperPid { return (Get-Process reaper -ErrorAction Stop).Id }

function Locate-Ui {
    $procCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, (Get-ReaperPid))
    $script:Win = $script:Root.FindFirst([System.Windows.Automation.TreeScope]::Children, $procCond)
    if (-not $script:Win) { throw "REAPER main window not found." }
    $hostCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ClassNameProperty, 'reaperPluginHostWrapProc')
    $script:HostPane = $script:Win.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $hostCond)
    if (-not $script:HostPane) { throw "SINE Player FX hosting pane not found. Open the SINE Player FX window (Mixer view)." }
}

function Ensure-ReaperForeground {
    # Wheel events go to whatever window is under the cursor, so REAPER must
    # be raised above anything covering it before we scroll. Restore if
    # minimized, request foreground (with the Alt-tap trick Windows requires
    # for permission), and as a last resort click REAPER's title bar.
    $h = (Get-Process reaper -ErrorAction Stop).MainWindowHandle
    if ($h -eq [IntPtr]::Zero) { throw "Could not find REAPER's main window handle." }

    if ([SineAuto.Input]::IsIconic($h)) {
        [SineAuto.Input]::ShowWindow($h, 9) | Out-Null   # SW_RESTORE
        Start-Sleep -Milliseconds 300
    }

    foreach ($attempt in 1..3) {
        [SineAuto.Input]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)    # Alt down
        [SineAuto.Input]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)    # Alt up
        [SineAuto.Input]::SetForegroundWindow($h) | Out-Null
        Start-Sleep -Milliseconds 250
        if ([SineAuto.Input]::GetForegroundWindow() -eq $h) { return }
    }

    # last resort: a real click on REAPER's title bar (raises the window)
    $rect = $script:Win.Current.BoundingRectangle
    $tx = [int]($rect.X + $rect.Width / 2)
    $ty = [int]$rect.Y + 12
    [SineAuto.Input]::SetCursorPos($tx, $ty) | Out-Null
    Start-Sleep -Milliseconds 150
    [SineAuto.Input]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)   # LEFTDOWN
    [SineAuto.Input]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)   # LEFTUP
    Start-Sleep -Milliseconds 250
    if ([SineAuto.Input]::GetForegroundWindow() -eq $h) { return }

    throw "Could not bring REAPER to the foreground - another window may be covering it. Move/raise REAPER manually and re-run."
}

function Get-MixerScan {
    # Scoped scan: only the plugin host pane, with server-side conditions.
    if (-not $script:HostPane) { Locate-Ui }

    $comboCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ComboBox)
    $strips = @()
    foreach ($el in $script:HostPane.FindAll([System.Windows.Automation.TreeScope]::Descendants, $comboCond)) {
        try {
            $v = ($el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value
            if ($v -match '^\d+/\d+ out$') {
                $strips += [pscustomobject]@{ X = [int]$el.Current.BoundingRectangle.X; V = $v; El = $el; Rid = (($el.GetRuntimeId()) -join '.') }
            }
        } catch {}
    }
    if ($strips.Count -eq 0) {
        # the FX window may have been reopened - relocate once and retry
        Locate-Ui
        foreach ($el in $script:HostPane.FindAll([System.Windows.Automation.TreeScope]::Descendants, $comboCond)) {
            try {
                $v = ($el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value
                if ($v -match '^\d+/\d+ out$') {
                    $strips += [pscustomobject]@{ X = [int]$el.Current.BoundingRectangle.X; V = $v; El = $el; Rid = (($el.GetRuntimeId()) -join '.') }
                }
            } catch {}
        }
        if ($strips.Count -eq 0) {
            throw "No mic strips found. Is the SINE Player mixer visible in a REAPER FX window?"
        }
    }
    $strips = $strips | Sort-Object X

    $merges = @()
    $mergeCond = New-Object System.Windows.Automation.AndCondition(
        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)),
        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, 'Merge')))
    foreach ($el in $script:HostPane.FindAll([System.Windows.Automation.TreeScope]::Descendants, $mergeCond)) {
        $merges += [int]$el.Current.BoundingRectangle.X
    }

    # hover Y for wheel scrolling: the ON/OFF row of a mic strip
    $hoverY = 0
    $onCond = New-Object System.Windows.Automation.OrCondition(
        (New-Object System.Windows.Automation.AndCondition(
            (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)),
            (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, 'ON')))),
        (New-Object System.Windows.Automation.AndCondition(
            (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)),
            (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, 'OFF')))))
    $onEl = $script:HostPane.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $onCond)
    if ($onEl) {
        $r = $onEl.Current.BoundingRectangle
        $hoverY = [int]$r.Y + [int]$r.Height - 1
    }

    return @{ Strips = $strips; Merges = ($merges | Sort-Object -Unique); HoverY = $hoverY }
}

function Get-PositionSig($scan) {
    # positions only - values ignored so movement detection stays valid
    # while combo values are being changed
    return (($scan.Strips | ForEach-Object { $_.X }) -join ',')
}

# ============================================================
# Scrolling
# ============================================================

function Invoke-MixerScroll {
    # Wheel over the ON/OFF row scrolls the mixer horizontally
    # (verified: no control there swallows wheel events).
    #   $notches > 0  -> scroll RIGHT (content moves left)
    #   $notches < 0  -> scroll LEFT
    param($scan, [int]$notches)

    $x = [int](($scan.Strips[0].X + $scan.Strips[-1].X) / 2)
    [SineAuto.Input]::SetCursorPos($x, $scan.HoverY) | Out-Null
    Start-Sleep -Milliseconds 100
    [SineAuto.Input]::mouse_event(0x0800, 0, 0, -120 * $notches, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 500   # SINE animates its scroll; callers re-scan until stable
}

function Get-StableScan {
    # Scans only after the viewport has stopped moving (scroll animation,
    # end-of-content rubber-band bounce). Two consecutive agreeing scans.
    $s1 = Get-MixerScan
    $s2 = Get-MixerScan
    $tries = 0
    while ((Get-PositionSig $s1) -ne (Get-PositionSig $s2) -and $tries -lt 4) {
        $tries++
        Start-Sleep -Milliseconds 250
        $s1 = $s2
        $s2 = Get-MixerScan
    }
    return $s2
}

function Measure-ContentShift {
    # Actual content movement between two scans (px, positive = scrolled right).
    # Primary: match strips by UIA element identity (RuntimeId), which is stable
    # across scrolling and immune to combo VALUES changing between the scans -
    # in Apply mode the walk assigns new values mid-pass, so identity pairs no
    # longer agree by value, and value matching can pair strips across
    # articulations, reporting a shift off by whole articulation widths
    # (e.g. 448 - 2*214.5 = 19 px) and desyncing the offset by ~429 px.
    # Fallback: value voting (read-only walks / ids unavailable). Returns $null
    # when too few strips agree (caller falls back to the step estimate).
    param($before, $after)

    $byId = @{}
    foreach ($a in $after.Strips) { if ($a.Rid) { $byId[$a.Rid] = $a } }
    $deltas = @{}
    foreach ($b in $before.Strips) {
        if (-not $b.Rid) { continue }
        $a = $byId[$b.Rid]
        if (-not $a) { continue }
        $d = [int]$b.X - [int]$a.X
        if ($d -lt 0) { continue }   # content never moves right in the rightward walk
        if (-not $deltas.ContainsKey($d)) { $deltas[$d] = 0 }
        $deltas[$d]++
    }
    $best = $null; $bestCount = 0
    foreach ($k in $deltas.Keys) {
        if ($deltas[$k] -gt $bestCount) { $bestCount = $deltas[$k]; $best = [int]$k }
    }
    if ($bestCount -ge 2) { return $best }

    # fallback: vote on same-value pair deltas (see header for its limits)
    $votes = @{}
    foreach ($b in $before.Strips) {
        foreach ($a in $after.Strips) {
            if ($a.V -ne $b.V) { continue }
            $d = [int]$b.X - [int]$a.X
            if ($d -lt 0) { continue }   # content never moves right in the rightward walk
            if (-not $votes.ContainsKey($d)) { $votes[$d] = 0 }
            $votes[$d]++
        }
    }
    $best = $null; $bestCount = 0
    foreach ($k in $votes.Keys) {
        if ($votes[$k] -gt $bestCount) { $bestCount = $votes[$k]; $best = [int]$k }
    }
    if ($bestCount -lt 2) { return $null }
    return $best
}

function Measure-ScrollDelta {
    # Scrolls right and measures the settled content movement (px). Returns 0
    # only if a 1-notch AND a 3-notch wheel both fail to move anything (the
    # whole mixer already fits in one view). Stable scans are used so the
    # measurement can't catch SINE's scroll animation mid-flight.
    $a = Get-StableScan
    Invoke-MixerScroll $a 1
    $b = Get-StableScan
    $notchesUsed = 1
    if ((Get-PositionSig $a) -eq (Get-PositionSig $b)) {
        # one notch can get lost occasionally - confirm with a bigger wheel
        Invoke-MixerScroll $b 3
        $c = Get-StableScan
        if ((Get-PositionSig $b) -eq (Get-PositionSig $c)) { return 0 }
        $b = $c
        $notchesUsed = 3
    }
    $A = $a.Strips; $B = $b.Strips
    for ($j = $B.Count - 1; $j -ge 1; $j--) {
        for ($i = $A.Count - 1; $i -ge 1; $i--) {
            if ($A[$i].V -eq $B[$j].V -and $A[$i-1].V -eq $B[$j-1].V) {
                $d1 = $A[$i].X - $B[$j].X
                $d2 = $A[$i-1].X - $B[$j-1].X
                if ($d1 -eq $d2 -and $d1 -gt 0 -and $d1 -lt 200 * $notchesUsed) { return [int]($d1 / $notchesUsed) }
            }
        }
    }
    throw "Could not measure the scroll step size."
}

# ============================================================
# Combo setting (poll-based waits)
# ============================================================

function Set-OutCombo {
    param($strip, [string]$desired)

    $current = ''
    try { $current = ($strip.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value } catch {}
    if ($current -eq $desired) { return @{ Ok = $true; Detail = 'already set' } }

    $procCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, (Get-ReaperPid))
    $before = @($script:Root.FindAll([System.Windows.Automation.TreeScope]::Children, $procCond)) |
              ForEach-Object { $_.Current.NativeWindowHandle }

    $ec = $strip.El.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $ec.Expand()

    # poll briefly for the JUCE popup window to appear (usually < 150 ms)
    $popup = $null
    foreach ($wait in @(150, 150, 150, 200, 200)) {
        Start-Sleep -Milliseconds $wait
        $wins = $script:Root.FindAll([System.Windows.Automation.TreeScope]::Children, $procCond)
        foreach ($w in $wins) {
            if ($before -contains $w.Current.NativeWindowHandle) { continue }
            if (-not $popup -or $w.Current.NativeWindowHandle -ne $popup.Current.NativeWindowHandle) { $popup = $w; break }
        }
        if ($popup) { break }
    }
    if (-not $popup) {
        try { $ec.Collapse() } catch {}
        return @{ Ok = $false; Detail = "popup did not appear for '$desired'" }
    }

    # find and invoke the desired menu item in the popup
    $itemCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::MenuItem)
    $item = $null
    $items = $popup.FindAll([System.Windows.Automation.TreeScope]::Descendants, $itemCond)
    foreach ($it in $items) { if ($it.Current.Name -eq $desired) { $item = $it; break } }
    if (-not $item) {
        # fallback: match "N/N out" regardless of exact wording
        foreach ($it in $items) {
            if ($it.Current.Name -match 'out' -and $it.Current.Name.Trim() -like "$desired*") { $item = $it; break }
        }
    }
    if (-not $item) {
        $names = ($items | ForEach-Object { $_.Current.Name }) -join '; '
        try { $ec.Collapse() } catch {}
        return @{ Ok = $false; Detail = "popup item '$desired' not found (items: $names)" }
    }

    ($item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)).Invoke()

    # poll briefly for the value to land
    foreach ($wait in @(100, 100, 200, 200)) {
        Start-Sleep -Milliseconds $wait
        $now = ''
        try { $now = ($strip.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value } catch {}
        if ($now -eq $desired) { return @{ Ok = $true; Detail = "$current -> $now" } }
    }
    try { $ec.Collapse() } catch {}
    return @{ Ok = $false; Detail = "selection failed (still '$now', wanted '$desired')" }
}

# ============================================================
# Single rightward pass: survey + apply + verify
# ============================================================

$script:GlobalStrips = @()   # known strips: Abs (absolute content X)
$script:GlobalMerges = @()   # known merge separators: Abs
$script:Handled     = @()    # abs positions already processed
$script:Offset      = 0
$script:GroupIdx    = 0
$script:MicsInGroup = 0
$script:LastStripAbs = $null
$script:PlanRows    = @()    # for the final report
$script:ClipGuard   = 0

function Sync-Offset($scan) {
    # Re-syncs the scroll offset against known strips.
    # The deterministic estimate (scroll step x notches) is accurate to a few
    # px, so the primary search is a tight window around it: the vote only
    # refines small drift. Free wide searching is NOT safe: SINE's uniform
    # column grid re-aligns exactly at group-span shifts, and those spurious
    # candidates can out-vote the true offset (seen live on 2-mic instruments
    # where a 2-group shift matched 11 of 13 strips exactly).
    # If the tight window finds nothing (real desync, e.g. end-of-content
    # bounce), widen progressively; wider rings break ties by weighted score
    # (value agreement counts 3x), then vote count, then closeness to the
    # estimate.
    if ($script:GlobalStrips.Count -eq 0) { return }

    foreach ($window in @(12, 60, 200, 600, 1500)) {
        $scores = @{}   # candidate -> weighted score (value matches count 3x)
        $counts = @{}   # candidate -> plain vote count
        foreach ($s in $scan.Strips) {
            if ($s.X -lt $script:ClipGuard) { continue }
            foreach ($g in $script:GlobalStrips) {
                $cand = $g.Abs - $s.X
                if ([math]::Abs($cand - $script:Offset) -gt $window) { continue }
                if (-not $scores.ContainsKey($cand)) { $scores[$cand] = 0; $counts[$cand] = 0 }
                if ($g.V -and $g.V -eq $s.V) { $scores[$cand] += 3 } else { $scores[$cand] += 1 }
                $counts[$cand]++
            }
        }
        $best = $null; $bestScore = 0; $bestCount = 0; $bestDist = [double]::MaxValue
        foreach ($k in $scores.Keys) {
            if ($counts[$k] -lt 2) { continue }
            $dist = [math]::Abs($k - $script:Offset)
            if (($scores[$k] -gt $bestScore) -or
                ($scores[$k] -eq $bestScore -and $counts[$k] -gt $bestCount) -or
                ($scores[$k] -eq $bestScore -and $counts[$k] -eq $bestCount -and $dist -lt $bestDist)) {
                $bestScore = $scores[$k]; $bestCount = $counts[$k]; $best = $k; $bestDist = $dist
            }
        }
        if ($best -ne $null) { $script:Offset = $best; return }
    }
}

$processView = {
    param($scan)
    Sync-Offset $scan

    # register newly visible merge separators (they define group boundaries)
    foreach ($m in $scan.Merges) {
        if ($m -lt $script:ClipGuard) { continue }
        $abs = $m + $script:Offset
        $known = $false
        foreach ($g in $script:GlobalMerges) { if ([math]::Abs($g - $abs) -le 24) { $known = $true; break } }
        if (-not $known) { $script:GlobalMerges += $abs }
    }

    # process strips left to right; new strips only ever appear at the right
    foreach ($s in $scan.Strips) {
        if ($s.X -lt $script:ClipGuard) { continue }   # clipped remnant, handled earlier
        $abs = $s.X + $script:Offset

        $done = $false
        foreach ($h in $script:Handled) { if ([math]::Abs($h - $abs) -le 24) { $done = $true; break } }
        if ($done) { continue }

        # sanity: positions must advance left-to-right across the walk
        if ($null -ne $script:LastStripAbs -and $abs -lt ($script:LastStripAbs - 30)) {
            continue   # offset glitch; Sync-Offset will re-converge on a later view
        }

        # ---- group bookkeeping ----
        $newGroup = $false
        if ($null -eq $script:LastStripAbs) {
            $script:GroupIdx = 1
        }
        elseif ($GroupSize -gt 0) {
            if ($script:MicsInGroup -ge $GroupSize) { $newGroup = $true }
        }
        else {
            foreach ($g in $script:GlobalMerges) {
                if ($g -gt $script:LastStripAbs -and $g -lt $abs) { $newGroup = $true; break }
            }
        }
        if ($newGroup -or $script:GroupIdx -eq 0) {
            $script:GroupIdx++
            $script:MicsInGroup = 0
        }
        $script:MicsInGroup++

        $pair = $StartPair + $script:GroupIdx - 1
        if ($pair -gt $MaxGroups) {
            throw "Articulation group $script:GroupIdx would need output pair $pair, beyond the $MaxGroups-group limit (31/32 out). Aborting."
        }
        $desired = "{0}/{1} out" -f (2 * $pair - 1), (2 * $pair)

        # ---- register + set ----
        # record the value the strip will READ after this view: in apply mode
        # it is set to $desired; in dry run it keeps its current value
        $readVal = $s.V
        if ($Apply) { $readVal = $desired }
        $script:GlobalStrips += [pscustomobject]@{ Abs = $abs; V = $readVal }
        if ($Apply) {
            $res = Set-OutCombo $s $desired
            if (-not $res.Ok) { throw "Failed at mic @abs$abs : $($res.Detail)" }
            $cur = $desired
        }
        else {
            $cur = $s.V
        }

        $script:PlanRows += [pscustomobject]@{
            Group = $script:GroupIdx; Abs = $abs; Current = $cur; Desired = $desired
        }
        $script:Handled += $abs
        $script:LastStripAbs = $abs
    }
}

# ============================================================
# Main
# ============================================================

$mode = if ($Apply) { 'APPLYING' } else { 'DRY RUN (no changes - pass -Apply to change)' }
$sw = [System.Diagnostics.Stopwatch]::StartNew()

"Locating SINE mixer..."
Locate-Ui
Ensure-ReaperForeground
"REAPER focused."
$scan = Get-MixerScan
"Found $($scan.Strips.Count) visible mic strips. Scrolling to far left..."
$idle = 0; $guard = 0
while ($idle -lt 2 -and $guard -lt 40) {
    $guard++
    $sigBefore = Get-PositionSig $scan
    Invoke-MixerScroll $scan (-1 * $ScrollNotches)
    $after = Get-StableScan
    if ((Get-PositionSig $after) -eq $sigBefore) { $idle++ } else { $idle = 0; $scan = $after }
}
$script:ClipGuard = $scan.Strips[0].X - 10   # left edge of unclipped content
"Mixer at far left."

$delta = Measure-ScrollDelta
$script:Offset = 0
if ($delta -gt 0) {
    "Scroll step: ~$delta px per wheel notch."
    # return to the far-left position (the measurement scrolled one notch)
    $back = Get-MixerScan
    Invoke-MixerScroll $back -1
    if ((Get-PositionSig (Get-MixerScan)) -eq (Get-PositionSig $back)) {
        throw "Could not scroll back to the mixer's left edge after measuring."
    }
} else {
    "Mixer fits in one view - no scrolling needed."
}

# ---- single rightward pass ----
try {
$viewCount = 0
if ($delta -eq 0) {
    & $processView (Get-MixerScan)
} else {
    $idle = 0; $guard = 0
    while ($idle -lt 2 -and $guard -lt 60) {
        $guard++
        $scan = Get-StableScan
        $viewCount++
        & $processView $scan
        $sigBefore = Get-PositionSig $scan
        Invoke-MixerScroll $scan $ScrollNotches
        $after = Get-StableScan
        if ((Get-PositionSig $after) -eq $sigBefore) { $idle++ }
        else {
            # Measure the real movement instead of assuming notches x step:
            # the final scroll toward the right end of the mixer content is
            # clamped by SINE (moves far less than requested), and a wrong
            # estimate here desyncs the offset by hundreds of px - Sync-Offset's
            # tight window then locks onto a spurious grid re-alignment.
            $shift = Measure-ContentShift $scan $after
            if ($null -eq $shift) { $shift = $delta * $ScrollNotches }
            $script:Offset += $shift
        }
    }
}
if ($delta -gt 0) {
    # restore the view to the far left, where it started
    $idle = 0; $guard = 0
    while ($idle -lt 2 -and $guard -lt 40) {
        $guard++
        $sc = Get-StableScan
        $sigB = Get-PositionSig $sc
        Invoke-MixerScroll $sc (-1 * $ScrollNotches)
        $aft = Get-StableScan
        if ((Get-PositionSig $aft) -eq $sigB) { $idle++ }
    }
}

}
finally {
# ---- report ----
""
"=== SINE mixer output assignment ($mode) ==="
"Walked $viewCount views, $($script:PlanRows.Count) mic strips total."
""
foreach ($g in (($script:PlanRows | Select-Object -ExpandProperty Group | Sort-Object -Unique))) {
    $pair = $StartPair + $g - 1
    $desired = "{0}/{1} out" -f (2 * $pair - 1), (2 * $pair)
    $rows = $script:PlanRows | Where-Object Group -eq $g
    "Group $g  ->  $desired  ($($rows.Count) mics)"
    foreach ($p in $rows) {
        $mark = if ($p.Current -ne $p.Desired) { '  *' } else { '   ' }
        "$mark  mic @x$($p.Abs): '$($p.Current)' -> '$($p.Desired)'"
    }
}
""
$wrong = ($script:PlanRows | Where-Object { $_.Current -ne $_.Desired }).Count
if ($Apply) {
    if ($wrong -eq 0) {
        "SUCCESS: all $($script:PlanRows.Count) mic strips verified on their intended outputs. ($([int]$sw.Elapsed.TotalSeconds)s)"
    } else {
        "INCOMPLETE: $wrong strips could not be verified correct. Review the * lines above. ($([int]$sw.Elapsed.TotalSeconds)s)"
    }
} else {
    "$wrong of $($script:PlanRows.Count) strips need changing. Re-run with -Apply. ($([int]$sw.Elapsed.TotalSeconds)s)"
}
}
