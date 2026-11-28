# Set-SineMixerOutputs.ps1
#
# Automates the SINE Player mixer (inside REAPER's FX window) via Windows
# UI Automation. It auto-scrolls the mixer, discovers every articulation group
# (dynamically, via the "Merge" separator columns) and assigns each group's
# mic strips to sequential stereo output pairs:
#
#   articulation 1 -> 1/2 out, articulation 2 -> 3/4 out, ...
#   articulation 16 -> 31/32 out
#
# Only the SINE Player mixer's out-channel selectors are touched; strips that
# are already correct are left alone.
#
# Usage:
#   .\Set-SineMixerOutputs.ps1            # dry run: survey + plan, no changes
#   .\Set-SineMixerOutputs.ps1 -Apply     # survey, apply, verify
#
# Optional:
#   -GroupSize 3    force N mics per articulation (ignore Merge separators)
#   -StartPair 2   first articulation starts on pair 2 (3/4 out) instead of 1
#   -ScrollNotches 4   horizontal scroll step (wheel notches) during the walk
#
# Requirements: REAPER open with the SINE Player FX window showing its Mixer
# view. The script moves the mouse pointer (only to deliver wheel-scrolls over
# the mixer; no clicks are sent except UIA menu-item invocations).

param(
    [switch]$Apply,
    [int]$GroupSize = 0,        # 0 = auto-detect groups via Merge separator columns
    [int]$StartPair = 1,        # 1 => first articulation gets "1/2 out"
    [int]$ScrollNotches = 4,    # wheel notches per scroll step
    [int]$MaxGroups = 16        # never more than 16 articulations (31/32 out limit)
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -Namespace SineAuto -Name Input -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
[DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, int dwData, UIntPtr dwExtraInfo);
'@

# ============================================================
# UI Automation helpers
# ============================================================

function Get-ReaperPid { return (Get-Process reaper -ErrorAction Stop).Id }

function Get-MixerScan {
    # One fresh scan of the SINE mixer area.
    # Returns strips (mic columns with out-channel combos) and merge
    # separator X positions, plus the Y used for wheel-scroll hovering.
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $procCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, (Get-ReaperPid))
    $win = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $procCond)
    if (-not $win) { throw "REAPER main window not found." }

    $all = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                        [System.Windows.Automation.Condition]::TrueCondition)

    $strips = @()
    $merges = @()
    $hoverY = 0
    $hoverH = 0

    foreach ($el in $all) {
        try { $type = $el.Current.ControlType.ProgrammaticName } catch { continue }
        try { $r = $el.Current.BoundingRectangle } catch { continue }
        if ($r.Width -eq 0 -and $r.Height -eq 0) { continue }

        if ($type -eq 'ControlType.ComboBox') {
            $v = ''
            try { $v = ($el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value } catch {}
            if ($v -match '^\d+/\d+ out$') {
                # mic column label (Text element just above the combo), for reporting
                $label = ''
                try {
                    $txtCond = New-Object System.Windows.Automation.AndCondition(
                        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Text)),
                        (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::BoundingRectangleProperty, $r)))
                } catch {}
                $strips += [pscustomobject]@{
                    X = [int]$r.X; V = $v; El = $el; Label = ''
                }
            }
        }
        elseif ($type -eq 'ControlType.Button' -and $el.Current.Name -eq 'Merge') {
            $merges += [int]$r.X
        }
        elseif (($type -eq 'ControlType.Button') -and ($el.Current.Name -eq 'ON' -or $el.Current.Name -eq 'OFF') -and $r.X -gt 600 -and $hoverY -eq 0) {
            # wheel over this row scrolls the mixer horizontally (verified live)
            $hoverY = [int]$r.Y
            $hoverH = [int]$r.Height
        }
    }

    if ($strips.Count -eq 0) {
        throw "No mic strips found. Is the SINE Player mixer visible in a REAPER FX window?"
    }
    $strips = $strips | Sort-Object X
    return @{
        Strips = $strips
        Merges = ($merges | Sort-Object -Unique)
        HoverY = $hoverY + $hoverH - 1   # bottom edge of the ON/OFF row
    }
}

function Get-PositionSig($scan) {
    # positions only - values are ignored so movement detection stays valid
    # while we are changing combo values
    return (($scan.Strips | ForEach-Object { $_.X }) -join ',')
}

function Invoke-MixerScroll {
    # Sends wheel events over the ON/OFF row to scroll the mixer horizontally.
    #   $notches > 0  -> scroll RIGHT (content moves left)
    #   $notches < 0  -> scroll LEFT
    param($scan, [int]$notches)

    $x = [int](($scan.Strips[0].X + $scan.Strips[-1].X) / 2)
    [SineAuto.Input]::SetCursorPos($x, $scan.HoverY) | Out-Null
    Start-Sleep -Milliseconds 150
    # plain vertical wheel: down (negative) = right, up (positive) = left
    [SineAuto.Input]::mouse_event(0x0800, 0, 0, -120 * $notches, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 550
}

function Measure-ScrollDelta {
    # Scrolls one notch right and measures how far content moved (px).
    # Returns 0 if nothing moved (whole mixer already visible).
    $a = Get-MixerScan
    Invoke-MixerScroll $a 1
    $b = Get-MixerScan
    $sigA = Get-PositionSig $a
    $sigB = Get-PositionSig $b
    if ($sigA -eq $sigB) { return 0 }

    # align from the right: the old rightmost strips are still present, moved left
    $A = $a.Strips; $B = $b.Strips
    for ($j = $B.Count - 1; $j -ge 1; $j--) {
        for ($i = $A.Count - 1; $i -ge 1; $i--) {
            if ($A[$i].V -eq $B[$j].V -and $A[$i-1].V -eq $B[$j-1].V) {
                $d1 = $A[$i].X - $B[$j].X
                $d2 = $A[$i-1].X - $B[$j-1].X
                if ($d1 -eq $d2 -and $d1 -gt 0 -and $d1 -lt 200) { return $d1 }
            }
        }
    }
    throw "Could not measure the scroll step size."
}

# ============================================================
# Combo setting
# ============================================================

function Set-OutCombo {
    # Sets a strip's out-channel combo to $desired (e.g. "3/4 out").
    # Expands the combo; the JUCE popup appears as a new top-level window;
    # invokes the matching menu item; verifies the resulting value.
    param($strip, [string]$desired)

    $current = ''
    try { $current = ($strip.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value } catch {}
    if ($current -eq $desired) { return @{ Ok = $true; Detail = 'already set' } }

    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $proc = Get-ReaperPid
    $procCond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $proc)
    $before = @($root.FindAll([System.Windows.Automation.TreeScope]::Children, $procCond)) |
              ForEach-Object { $_.Current.NativeWindowHandle }

    $ec = $strip.El.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $ec.Expand()
    Start-Sleep -Milliseconds 450

    # find the desired menu item in the newly-appeared popup window(s)
    $item = $null
    $seen = @()
    $wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $procCond)
    foreach ($w in $wins) {
        if ($before -contains $w.Current.NativeWindowHandle) { continue }
        $items = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            (New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                [System.Windows.Automation.ControlType]::MenuItem)))
        foreach ($it in $items) {
            $seen += $it.Current.Name
            if ($it.Current.Name -eq $desired) { $item = $it; break }
        }
        if ($item) { break }
    }
    if (-not $item) {
        # fallback: match "N/N out" pattern regardless of exact wording
        foreach ($name in $seen) {
            if ($name -match 'out' -and $name.Trim() -like "$desired*") {
                # re-find the element for this name
                $wins2 = $root.FindAll([System.Windows.Automation.TreeScope]::Children, $procCond)
                foreach ($w in $wins2) {
                    if ($before -contains $w.Current.NativeWindowHandle) { continue }
                    $items2 = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                        (New-Object System.Windows.Automation.PropertyCondition(
                            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                            [System.Windows.Automation.ControlType]::MenuItem)))
                    foreach ($it in $items2) { if ($it.Current.Name -eq $name) { $item = $it; break } }
                    if ($item) { break }
                }
                if ($item) { break }
            }
        }
    }

    if (-not $item) {
        try { $ec.Collapse() } catch {}
        return @{ Ok = $false; Detail = "popup item '$desired' not found (items: $($seen -join '; '))" }
    }

    ($item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)).Invoke()
    Start-Sleep -Milliseconds 350

    $now = ''
    try { $now = ($strip.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value } catch {}
    if ($now -eq $desired) { return @{ Ok = $true; Detail = "$current -> $now" } }
    try { $ec.Collapse() } catch {}
    return @{ Ok = $false; Detail = "selection failed (still '$now', wanted '$desired')" }
}

# ============================================================
# Survey / apply / verify passes
# ============================================================

$script:GlobalStrips = @()   # accumulated strips: Abs (absolute content X), V
$script:GlobalMerges = @()   # accumulated merge separators: Abs
$script:Offset = 0           # current scroll offset (content px scrolled right)

function Sync-Offset($scan) {
    # Re-syncs the scroll offset against already-known global strips, killing
    # cumulative drift. For each visible unclipped strip, every known global
    # strip proposes a candidate offset (Abs - X); the true offset is the one
    # the most strips agree on. Requires at least 2 agreeing strips, else the
    # current offset is kept.
    if ($script:GlobalStrips.Count -eq 0) { return }
    $votes = @{}
    foreach ($s in $scan.Strips) {
        if ($s.X -lt $script:ClipGuard) { continue }
        foreach ($g in $script:GlobalStrips) {
            $cand = $g.Abs - $s.X
            if ([math]::Abs($cand - $script:Offset) -gt 300) { continue }
            if (-not $votes.ContainsKey($cand)) { $votes[$cand] = 0 }
            $votes[$cand]++
        }
    }
    $best = $null; $bestCount = 0
    foreach ($k in $votes.Keys) {
        if ($votes[$k] -gt $bestCount) { $bestCount = $votes[$k]; $best = $k }
    }
    if ($bestCount -ge 2) { $script:Offset = $best }
}

function Register-Scan($scan) {
    # add any not-yet-seen strips/merges, identified by absolute position.
    # strips clipped at the left viewport edge (frozen X) are skipped - they
    # were necessarily recorded earlier, while fully visible.
    Sync-Offset $scan
    $clipGuard = $script:ClipGuard
    foreach ($s in $scan.Strips) {
        if ($s.X -lt $clipGuard) { continue }
        $abs = $s.X + $script:Offset
        $known = $false
        foreach ($g in $script:GlobalStrips) { if ([math]::Abs($g.Abs - $abs) -le 12) { $known = $true; break } }
        if (-not $known) {
            $script:GlobalStrips += [pscustomobject]@{ Abs = $abs; V = $s.V }
        }
    }
    foreach ($m in $scan.Merges) {
        if ($m -lt $clipGuard) { continue }
        $abs = $m + $script:Offset
        $known = $false
        foreach ($g in $script:GlobalMerges) { if ([math]::Abs($g - $abs) -le 12) { $known = $true; break } }
        if (-not $known) { $script:GlobalMerges += $abs }
    }
}

function Walk-Mixer {
    # Walks the mixer in one direction, calling $body for each view.
    #   $right = $true  : far-left  -> far-right
    #   $right = $false : far-right -> far-left
    # Returns after the far end is reached (no movement twice).
    param([scriptblock]$body, [bool]$right, [int]$stepNotches, $delta)

    $idle = 0
    $guard = 0
    while ($idle -lt 2 -and $guard -lt 120) {
        $guard++
        $scan = Get-MixerScan
        & $body $scan
        $sigBefore = Get-PositionSig $scan
        $notches = $stepNotches
        if (-not $right) { $notches = -$stepNotches }
        Invoke-MixerScroll $scan $notches
        $after = Get-MixerScan
        if ((Get-PositionSig $after) -eq $sigBefore) {
            $idle++
        }
        else {
            $idle = 0
            $dir = 1
            if (-not $right) { $dir = -1 }
            $script:Offset += $dir * $delta * $stepNotches
        }
    }
}

# ---------- 1. scroll to far left ----------

"Locating SINE mixer..."
$scan = Get-MixerScan
$script:ClipGuard = $scan.Strips[0].X - 10   # left edge of unclipped content
"Found $($scan.Strips.Count) visible mic strips. Scrolling mixer to far left..."
$idle = 0; $guard = 0
while ($idle -lt 2 -and $guard -lt 40) {
    $guard++
    $sigBefore = Get-PositionSig $scan
    Invoke-MixerScroll $scan (-1 * $ScrollNotches)
    $after = Get-MixerScan
    if ((Get-PositionSig $after) -eq $sigBefore) { $idle++ } else { $idle = 0; $scan = $after }
}
$script:ClipGuard = $scan.Strips[0].X - 10   # recalibrate: true far-left position
"Mixer at far left."

# ---------- 2. measure the scroll step ----------

$delta = Measure-ScrollDelta
if ($delta -eq 0) {
    "Mixer fits in one view - no scrolling needed."
    $script:Offset = 0
} else {
    "Scroll step: ~$delta px per wheel notch."
    # return to the far-left position so nothing is left clipped below the guard
    $back = Get-MixerScan
    Invoke-MixerScroll $back -1
    $script:Offset = 0
    $check = Get-MixerScan
    if ((Get-PositionSig $check) -eq (Get-PositionSig $back)) {
        throw "Could not scroll back to the mixer's left edge after measuring."
    }
}

# ---------- 3. survey pass (record everything) ----------

"Surveying mixer contents..."
Register-Scan (Get-MixerScan)
if ($delta -gt 0) {
    Walk-Mixer -right $true -stepNotches $ScrollNotches -delta $delta -body {
        param($s)
        Register-Scan $s
    }
}
$script:GlobalStrips = $script:GlobalStrips | Sort-Object Abs
$script:GlobalMerges = $script:GlobalMerges | Sort-Object -Unique
"Survey complete: $($script:GlobalStrips.Count) mic strips, $($script:GlobalMerges.Count) merge separators."

# ---------- 4. build groups and the assignment plan ----------

$groupSizes = @()
$groups = @()
$current = @()
foreach ($s in $script:GlobalStrips) {
    if ($GroupSize -gt 0) {
        if ($current.Count -eq $GroupSize) { $groups += ,@($current); $current = @() }
    }
    else {
        if ($current.Count) {
            $sep = $script:GlobalMerges | Where-Object { $_ -gt $current[-1].Abs -and $_ -lt $s.Abs }
            if ($sep) { $groups += ,@($current); $current = @() }
        }
    }
    $current += $s
}
if ($current.Count) { $groups += ,@($current) }

if ($groups.Count -gt $MaxGroups) {
    throw "Found $($groups.Count) articulation groups - more than the $MaxGroups supported (output pairs would exceed 31/32 out). Aborting before any changes."
}

$plan = @()   # one row per strip: Abs, Current, Desired
$g = 0
foreach ($grp in $groups) {
    $g++
    $pair = $StartPair + $g - 1
    $desired = "{0}/{1} out" -f (2 * $pair - 1), (2 * $pair)
    foreach ($s in $grp) {
        $plan += [pscustomobject]@{ Abs = $s.Abs; Current = $s.V; Desired = $desired; Group = $g }
    }
}

# ---------- 5. report ----------

$mode = if ($Apply) { 'APPLYING' } else { 'DRY RUN (no changes - pass -Apply to change)' }
""
"=== SINE mixer output assignment ($mode) ==="
$sizeStr = ($groups | ForEach-Object { $_.Count }) -join ', '
"Articulation groups: $($groups.Count)   (mics per group: $sizeStr)"
""
foreach ($grpIdx in 1..$groups.Count) {
    $pair = $StartPair + $grpIdx - 1
    $desired = "{0}/{1} out" -f (2 * $pair - 1), (2 * $pair)
    "Group $grpIdx  ->  $desired"
    foreach ($p in ($plan | Where-Object Group -eq $grpIdx)) {
        $mark = if ($p.Current -ne $p.Desired) { '  *' } else { '   ' }
        "$mark  mic @x$($p.Abs): '$($p.Current)' -> '$($p.Desired)'"
    }
}
""
$needCount = ($plan | Where-Object { $_.Current -ne $_.Desired }).Count
"$needCount of $($plan.Count) strips need changing."

# ---------- 6. apply ----------

if ($Apply) {
    ""
    "Applying..."
    $script:DesiredByAbs = @{}
    foreach ($p in $plan) { $script:DesiredByAbs[[int]$p.Abs] = $p.Desired }

    $setFailures = @()
    $applyBody = {
        param($s)
        Sync-Offset $s
        foreach ($strip in $s.Strips) {
            if ($strip.X -lt $script:ClipGuard) { continue }   # clipped remnant, already handled
            $abs = $strip.X + $script:Offset
            $match = $null
            foreach ($key in $script:DesiredByAbs.Keys) {
                if ([math]::Abs($key - $abs) -le 12) { $match = $script:DesiredByAbs[$key]; break }
            }
            if (-not $match) { continue }
            $cur = ''
            try { $cur = ($strip.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value } catch {}
            if ($cur -ne $match) {
                $res = Set-OutCombo $strip $match
                if (-not $res.Ok) { $setFailures += "mic @abs$abs : $($res.Detail)" }
            }
        }
    }

    # we are currently at the far right (end of survey); walk back left
    Walk-Mixer -right $false -stepNotches $ScrollNotches -delta $delta -body $applyBody

    # ---------- 7. verify ----------
    "Verifying..."
    $script:BadVerifies = @()
    $verifyBody = {
        param($s)
        Sync-Offset $s
        foreach ($strip in $s.Strips) {
            if ($strip.X -lt $script:ClipGuard) { continue }
            $abs = $strip.X + $script:Offset
            $match = $null
            foreach ($key in $script:DesiredByAbs.Keys) {
                if ([math]::Abs($key - $abs) -le 12) { $match = $script:DesiredByAbs[$key]; break }
            }
            if (-not $match) { continue }
            $cur = ''
            try { $cur = ($strip.El.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)).Current.Value } catch {}
            if ($cur -ne $match) { $script:BadVerifies += "mic @abs$abs : is '$cur', wanted '$match'" }
        }
    }
    if ($delta -gt 0) {
        Walk-Mixer -right $true -stepNotches $ScrollNotches -delta $delta -body $verifyBody
        # restore the view to the far left, where it started
        $idle = 0; $guard = 0
        while ($idle -lt 2 -and $guard -lt 40) {
            $guard++
            $sc = Get-MixerScan
            $sigB = Get-PositionSig $sc
            Invoke-MixerScroll $sc (-1 * $ScrollNotches)
            $aft = Get-MixerScan
            if ((Get-PositionSig $aft) -eq $sigB) { $idle++ } else { $idle = 0 }
        }
    } else {
        & $verifyBody (Get-MixerScan)
    }

    ""
    if ($setFailures.Count -eq 0 -and $script:BadVerifies.Count -eq 0) {
        "SUCCESS: all $($plan.Count) mic strips are on their intended outputs."
    } else {
        if ($setFailures.Count) { "Set failures:"; $setFailures | ForEach-Object { "  $_" } }
        if ($script:BadVerifies.Count) { "Verification failures:"; $script:BadVerifies | ForEach-Object { "  $_" } }
    }
} else {
    "Re-run with -Apply to make the changes."
}
