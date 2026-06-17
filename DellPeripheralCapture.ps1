#requires -Version 5.1
<#
    Dell Peripheral Capture - v2
    Single-file, portable, no admin, no install. PowerShell 5.1 + WinForms.

    One tech, one laptop, walk hundreds of desks, record every monitor + dock
    Service Tag into a CSV.

    See SPEC.md for the full design contract. Key principles:
      - Presence-gate everything (only report what is electrically attached now)
      - Confidence per value (source + age -> score)
      - The tech is final authority (every value editable / addable)
#>

# ============================================================================
#  CONFIG
# ============================================================================
$AppTitle    = 'Dell Peripheral Capture'
$AppVersion  = '2.0'
$BaseDir     = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $BaseDir) { $BaseDir = Join-Path $env:USERPROFILE 'DellPeripheralCapture-v2' }
$CsvPath     = Join-Path $BaseDir 'inventory.csv'
$LogPath     = Join-Path $BaseDir ("session-log-{0:yyyyMMdd-HHmmss}.txt" -f (Get-Date))

$StableThresholdSec = 3      # device set must hold this long before "stable"
$ScanIntervalMs     = 4000   # background scan cadence (lower overhead; countdown shows next poll)
$UiTickMs           = 500    # UI refresh cadence (cheap; only reads shared state)
$LogTailLines       = 4000   # only read the tail of each Dell log (dock events are always recent)

# Dock ST log sources, in scan order. NOTE: DDPM 2.3+ HASHES the dock ServiceTag
# (stored as "(HASH)abc..."), which fails our [A-Z0-9]{plaintext} match and is
# auto-skipped. Dell TechHub's DTP.Instrumentation logs still record plaintext ST,
# so they are the authoritative dock source on current builds.
$DockLogPatterns = @(
    'C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log',
    'C:\ProgramData\Dell\DDPM.Subagent\*.log'
)

# Confidence bands
$CONF_DCM     = 95   # Dell Command | Monitor live WMI read
$CONF_FRESH   = 90   # DDPM connected event, model match, < 10 min
$CONF_WMIMON  = 95   # WmiMonitorID Dell monitor
$CONF_WAITING = 20   # dock present, no log match yet

# ============================================================================
#  SHARED STATE
# ============================================================================
$bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
$cs   = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue

$logLines = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))

$sync = [hashtable]::Synchronized(@{
    Devices         = @()       # latest detected devices (array of pscustomobject)
    DockPresent     = $false
    MonitorCount    = 0
    StableSeconds   = 0.0
    StableAt        = $null
    LastScan        = $null
    NextScanAt      = $null
    DDPMInstalled   = $false
    DcmAvailable    = $false
    LastError       = ''
    Stop            = $false
    RescanNow       = $true
    LogPath         = $LogPath
    LogLines        = $logLines
    DockLogPatterns = $DockLogPatterns
    Conf            = @{ DCM=$CONF_DCM; FRESH=$CONF_FRESH; WMIMON=$CONF_WMIMON; WAITING=$CONF_WAITING }
    StableThresh    = $StableThresholdSec
    ScanIntervalMs  = $ScanIntervalMs
    LogTailLines    = $LogTailLines
})

function Add-Log {
    param([string]$Level, [string]$Msg)
    $line = "{0} [{1,-5}] {2}" -f (Get-Date -Format 'HH:mm:ss'), $Level, $Msg
    try { [void]$sync.LogLines.Add($line) } catch {}
    if ($sync.LogLines.Count -gt 400) { try { $sync.LogLines.RemoveRange(0, 100) } catch {} }
    for ($i=0; $i -lt 3; $i++) {
        try { Add-Content -LiteralPath $sync.LogPath -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd'), $line) -ErrorAction Stop; break }
        catch { Start-Sleep -Milliseconds 15 }
    }
}

$header = @"
================================================================================
 $AppTitle v$AppVersion   $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
 Host: $env:COMPUTERNAME  ST: $(if($bios){$bios.SerialNumber}else{'?'})  Model: $(if($cs){"$($cs.Manufacturer) $($cs.Model)"}else{'?'})
 PowerShell: $($PSVersionTable.PSVersion)
================================================================================
"@
try { Add-Content -LiteralPath $LogPath -Value $header } catch {}

# ============================================================================
#  BACKGROUND SCAN WORKER (own runspace; never touches UI controls)
# ============================================================================
$worker = {
    param($sync)

    Import-Module CimCmdlets -ErrorAction SilentlyContinue
    Import-Module PnpDevice  -ErrorAction SilentlyContinue

    $script:logMtime  = [datetime]::MinValue
    $script:logEvents = @()
    $script:lastSig   = '__init__'
    $script:stableAt  = Get-Date
    $script:dcmChecked = $false

    function WLog($lvl, $m) {
        $line = "{0} [{1,-5}] {2}" -f (Get-Date -Format 'HH:mm:ss'), $lvl, $m
        try { [void]$sync.LogLines.Add($line) } catch {}
        if ($sync.LogLines.Count -gt 400) { try { $sync.LogLines.RemoveRange(0,100) } catch {} }
        for ($i=0; $i -lt 3; $i++) {
            try { Add-Content -LiteralPath $sync.LogPath -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd'), $line) -ErrorAction Stop; return }
            catch { Start-Sleep -Milliseconds 15 }
        }
    }

    function Test-StFormat($st) { return ($st -and ($st.ToUpper() -match '^[A-Z0-9]{7}$')) }

    function Get-LogEvents {
        $files = @()
        foreach ($p in $sync.DockLogPatterns) { $files += @(Get-ChildItem $p -ErrorAction SilentlyContinue) }
        if (-not $files) { $sync.DDPMInstalled = $false; return @() }
        $sync.DDPMInstalled = $true
        $latest = ($files | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
        if ($latest -le $script:logMtime -and $script:logEvents.Count) { return $script:logEvents }
        $events = @()
        foreach ($f in $files) {
            $lines = $null
            # Only read the tail - dock connect/disconnect events are always recent, and these
            # logs can grow to multiple MB. Reading the whole file each change was the overhead.
            try { $lines = Get-Content $f.FullName -Tail $sync.LogTailLines -ErrorAction Stop } catch { continue }
            $ts = [datetime]::MinValue
            foreach ($l in $lines) {
                if ($l -match '^(\d{4})\.(\d{2})\.(\d{2}) (\d{2}):(\d{2}):(\d{2})') {
                    try { $ts = Get-Date -Year $matches[1] -Month $matches[2] -Day $matches[3] -Hour $matches[4] -Minute $matches[5] -Second $matches[6] } catch {}
                }
                if ($l -match '"DeviceModelNumber"\s*:\s*"([^"]+)".*?"ServiceTag"\s*:\s*"([A-Z0-9]+)"') {
                    $events += [pscustomobject]@{
                        Time   = $ts
                        Model  = $matches[1]
                        ST     = $matches[2]
                        Status = $(if ($l -match '"ConnectionStatus"\s*:\s*"([^"]+)"') { $matches[1] } else { '' })
                        DType  = $(if ($l -match '"DeviceType"\s*:\s*"([^"]+)"') { $matches[1] } else { '' })
                        File   = $f.Name
                    }
                }
            }
        }
        $script:logMtime  = $latest
        $script:logEvents = $events
        WLog INFO "Log reparsed: $($events.Count) events across $($files.Count) file(s)"
        return $events
    }

    function Get-DcmDockTag {
        # Dell Command | Monitor live WMI. Rank-1 dock source when present.
        # Enumerate the (slow) class list ONCE and cache which classes look dock-related.
        if (-not $script:dcmChecked) {
            $script:dcmChecked = $true
            $script:dcmDockClasses = @()
            try {
                $allClasses = Get-CimClass -Namespace root\dcim\sysman -ErrorAction Stop
                $sync.DcmAvailable = $true
                $script:dcmDockClasses = @($allClasses | Where-Object { $_.CimClassName -match 'Dock' } | ForEach-Object { $_.CimClassName })
                WLog INFO "DCM available; dock classes: $($script:dcmDockClasses.Count)"
            } catch { $sync.DcmAvailable = $false }
        }
        if (-not $sync.DcmAvailable -or -not $script:dcmDockClasses.Count) { return $null }
        try {
            foreach ($cn in $script:dcmDockClasses) {
                $c = @{ CimClassName = $cn }
                $inst = Get-CimInstance -Namespace root\dcim\sysman -ClassName $c.CimClassName -ErrorAction SilentlyContinue
                foreach ($i in $inst) {
                    foreach ($prop in 'ServiceTag','Tag','SerialNumber') {
                        $v = $i.$prop
                        if (Test-StFormat $v) { return @{ ST=$v.ToUpper(); Class=$c.CimClassName } }
                    }
                }
            }
        } catch {}
        return $null
    }

    function Scan-Monitors {
        $out = @()
        try { $raw = @(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction Stop) }
        catch { WLog ERROR "WmiMonitorID failed: $_"; return @() }
        foreach ($m in $raw) {
            $mfg  = if ($m.ManufacturerName) { -join ($m.ManufacturerName | Where-Object {$_ -ne 0} | ForEach-Object {[char]$_}) } else { '' }
            $name = if ($m.UserFriendlyName) { -join ($m.UserFriendlyName | Where-Object {$_ -ne 0} | ForEach-Object {[char]$_}) } else { '' }
            $sn   = if ($m.SerialNumberID)   { -join ($m.SerialNumberID   | Where-Object {$_ -ne 0} | ForEach-Object {[char]$_}) } else { '' }
            if ($mfg -ne 'DEL') { continue }
            if (-not $sn -or $sn -eq '0' -or $sn.Trim() -eq '') { continue }
            # Newer Dell panels burn the 7-char Service Tag into EDID; older ones (e.g. P2217H)
            # store a 12-char factory serial instead. If it's not a 7-char ST, flag + lower confidence.
            if (Test-StFormat $sn) { $conf=$sync.Conf.WMIMON; $warn='' }
            else { $conf=45; $warn='Looks like a serial number, not a 7-char Service Tag - read the sticker and Edit' }
            $cands = @([pscustomobject]@{ Source='WmiMonitorID'; Value=$sn; Confidence=$conf; Age='live' })
            $out += [pscustomobject]@{
                Id='MON|'+$m.InstanceName; DeviceType='Monitor'; Model=$name; ServiceTag=$sn
                Confidence=$conf; Source='WmiMonitorID'; Warning=$warn; Candidates=$cands; Present=$true
            }
        }
        return $out
    }

    function Scan-Dock {
        try { $dell = @(Get-PnpDevice -PresentOnly -ErrorAction Stop | Where-Object { $_.InstanceId -match 'VID_413C' }) }
        catch { WLog ERROR "PnP failed: $_"; $sync.DockPresent=$false; return $null }

        $cands = @($dell | Where-Object { $_.FriendlyName -imatch 'dock' })
        $sync.DockPresent = [bool]$cands.Count
        if (-not $cands) { return $null }

        $first = $cands[0]
        $model = if ($first.FriendlyName -match '(WD\d+\w*|TB\d+\w*|UD\d+\w*|HD\d+\w*)') { $matches[1] } else { 'Unknown' }

        $candidates = @()

        # Rank 1: DCM live WMI
        $dcm = Get-DcmDockTag
        if ($dcm) { $candidates += [pscustomobject]@{ Source="DCM:$($dcm.Class)"; Value=$dcm.ST; Confidence=$sync.Conf.DCM; Age='live' } }

        # Rank 2+: DDPM log, model match
        $events = Get-LogEvents
        $match  = @($events | Where-Object { $_.Model -eq $model -and $_.DType -eq 'Dock' } | Sort-Object Time -Descending)
        if ($match) {
            $latest = $match[0]
            $age = (Get-Date) - $latest.Time
            if ($age.TotalMinutes -lt 10) { $conf = $sync.Conf.FRESH }
            elseif ($age.TotalHours -lt 1) { $conf = 85 - [int]($age.TotalMinutes/4) }   # 85 down toward 70
            elseif ($age.TotalHours -lt 24) { $conf = 65 - [int]($age.TotalHours) }       # 65 down toward 41
            else { $conf = 40 }
            if ($conf -lt 35) { $conf = 35 }
            $ageTxt = if ($age.TotalMinutes -lt 10) { 'fresh' }
                      elseif ($age.TotalHours -lt 1) { ('{0:N0}m' -f $age.TotalMinutes) }
                      elseif ($age.TotalHours -lt 24) { ('{0:N1}h' -f $age.TotalHours) }
                      else { ('{0:N0}d' -f $age.TotalDays) }
            $candidates += [pscustomobject]@{ Source="Log:$($latest.File)"; Value=$latest.ST; Confidence=$conf; Age=$ageTxt }
        }

        if (-not $candidates) {
            return [pscustomobject]@{
                Id='DOCK'; DeviceType='Dock'; Model=$model; ServiceTag='(waiting for log)'
                Confidence=$sync.Conf.WAITING; Source='PnP only'; Warning='no log entry yet'; Candidates=@(); Present=$true
            }
        }

        $win = $candidates | Sort-Object Confidence -Descending | Select-Object -First 1
        $warn = if (Test-StFormat $win.Value) { '' } else { 'ST not 7-char Dell format' }
        return [pscustomobject]@{
            Id='DOCK'; DeviceType='Dock'; Model=$model; ServiceTag=$win.Value
            Confidence=$win.Confidence; Source=$win.Source; Warning=$warn; Candidates=$candidates; Present=$true
        }
    }

    WLog INFO "Worker started"
    while (-not $sync.Stop) {
        try {
            $devices = @()
            $devices += Scan-Monitors
            $dock = Scan-Dock
            if ($dock) { $devices += $dock }

            # stability: signature of identities + STs + presence
            $sig = ($devices | Sort-Object Id | ForEach-Object { "$($_.Id)=$($_.ServiceTag)" }) -join '|'
            if ($sig -ne $script:lastSig) { $script:lastSig = $sig; $script:stableAt = Get-Date }
            $sync.StableAt = $script:stableAt
            $sync.StableSeconds = ((Get-Date) - $script:stableAt).TotalSeconds

            $sync.Devices      = $devices
            $sync.MonitorCount = @($devices | Where-Object DeviceType -eq 'Monitor').Count
            $sync.LastScan     = Get-Date
            $sync.LastError    = ''
        } catch {
            $sync.LastError = $_.ToString()
            WLog ERROR "scan loop: $_"
        }
        $sync.NextScanAt = (Get-Date).AddMilliseconds($sync.ScanIntervalMs)
        $waited = 0
        while (-not $sync.Stop -and -not $sync.RescanNow -and $waited -lt $sync.ScanIntervalMs) { Start-Sleep -Milliseconds 100; $waited += 100 }
        $sync.RescanNow = $false
    }
    WLog INFO "Worker stopped"
}

$runspace = [runspacefactory]::CreateRunspace()
$runspace.ApartmentState = 'MTA'
$runspace.ThreadOptions  = 'ReuseThread'
$runspace.Open()
$psBg = [powershell]::Create()
$psBg.Runspace = $runspace
[void]$psBg.AddScript($worker).AddArgument($sync)
$bgHandle = $psBg.BeginInvoke()
Add-Log INFO 'Worker runspace launched'

# ============================================================================
#  UI
# ============================================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$HostName  = $env:COMPUTERNAME
$HostST    = if ($bios) { $bios.SerialNumber } else { '(unknown)' }
$HostModel = if ($cs)   { "$($cs.Manufacturer) $($cs.Model)" } else { '(unknown)' }

# palette - DARK mode with blue accents
$cBg     = [System.Drawing.Color]::FromArgb(22,24,29)     # window background
$cCard   = [System.Drawing.Color]::FromArgb(33,36,43)     # card panels
$cCard2  = [System.Drawing.Color]::FromArgb(43,47,56)     # device card inner
$cField  = [System.Drawing.Color]::FromArgb(48,52,62)     # textboxes / combos / buttons
$cInk    = [System.Drawing.Color]::FromArgb(232,234,238)  # primary text
$cMuted  = [System.Drawing.Color]::FromArgb(150,157,167)  # secondary text
$cHead   = [System.Drawing.Color]::FromArgb(74,158,255)   # blue accent (headers)
$cAccent = [System.Drawing.Color]::FromArgb(0,120,215)    # primary button
$cGreen  = [System.Drawing.Color]::FromArgb(64,200,110)
$cYellow = [System.Drawing.Color]::FromArgb(235,185,45)
$cRed    = [System.Drawing.Color]::FromArgb(235,95,95)
$fBig    = New-Object System.Drawing.Font('Segoe UI',15,[System.Drawing.FontStyle]::Bold)
$fMed    = New-Object System.Drawing.Font('Segoe UI',10)
$fSmall  = New-Object System.Drawing.Font('Segoe UI',8)
$fHead   = New-Object System.Drawing.Font('Segoe UI',9,[System.Drawing.FontStyle]::Bold)

# row model held by UI (merged auto + manual)
$Script:Rows         = New-Object System.Collections.ArrayList   # row objects
$Script:LastAutoLbl  = ''
$Script:LastAutoSig  = ''     # device signature at last auto-capture (prevents re-capture of same setup)
$Script:ManualSeq    = 0
$Script:ToastUntil   = Get-Date
$Script:CardIdsShown = ''
$Script:UndoSnapshot = $null   # CSV content before last capture ($null = file did not exist)
$Script:UndoLabel    = ''      # desk label of last capture (for the Undo button text)
$Script:CsvHeader    = 'Timestamp,DeskLabel,Building,Floor,Side,DeskNumber,IsOffice,DeviceType,Model,ServiceTag,Confidence,Source,Manual,Warning,Hostname,Tech'

# shared ToolTip for the confidence/source TIL
$tt = New-Object System.Windows.Forms.ToolTip
$tt.AutoPopDelay = 30000; $tt.InitialDelay = 250; $tt.ReshowDelay = 100; $tt.IsBalloon = $false

function Get-ConfidenceHelp {
    @"
CONFIDENCE = how sure we are this Service Tag is what's at THIS desk, right now.
Dot color:  green >=90    yellow 50-89    red <50

Where the value comes from (highest score wins):
  95  Dell Command | Monitor - live read from the dock over WMI
  95  Monitor - WmiMonitorID, the tag Dell burns into the screen's EDID
  90  Dell log 'Connected' event, model matches the dock plugged in, < 10 min old
 50-85 same log event but older (less sure the dock didn't change since)
  45  Monitor returned a serial number, not a 7-char Service Tag (old panel - check sticker)
  20  dock seen on USB but no log entry yet ('waiting' - give it 5-10s)

Docks have no tag in USB - we read it from Dell's logs:
  1) TechHub  C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent
  2) DDPM     C:\ProgramData\Dell\DDPM.Subagent  (2.3+ hashes it, so skipped)

Click 'Sources' on a card to see every candidate and why one won.
A manual Edit always wins (conf 100) - your eyes beat the sensor.
"@
}

function New-ConfColor($c) {
    if ($c -ge 90) { return $cGreen } elseif ($c -ge 50) { return $cYellow } else { return $cRed }
}

function Compose-DeskLabel {
    $b = $txtBldg.Text.Trim().ToUpper()
    $fl = $cboFloor.Text.Trim()
    $sd = $cboSide.Text.Trim().ToUpper()
    $nm = $txtNum.Text.Trim()
    if (-not $b -or -not $fl -or -not $sd -or -not $nm) { return '' }
    $ofc = if ($chkOfc.Checked) { 'OFC' } else { '' }
    return ("{0} {1}{2} {3}{4}" -f $b, $fl, $sd, $nm, $ofc)
}

function Test-DeskValid {
    $fl = $cboFloor.Text.Trim()
    $sd = $cboSide.Text.Trim().ToUpper()
    $nm = $txtNum.Text.Trim()
    if ($txtBldg.Text.Trim() -eq '') { return $false }
    if ($fl -notmatch '^[1-5]$') { return $false }
    if ($sd -notin @('N','S')) { return $false }
    if ($nm -notmatch '^\d+$') { return $false }
    return $true
}

function Step-DeskNumber {
    if ($txtNum.Text.Trim() -match '^\d+$') { $txtNum.Text = [string]([int]$txtNum.Text.Trim() + 1) }
}

function Get-DeviceSignature {
    return (($Script:Rows | Sort-Object Id | ForEach-Object { "$($_.Id)=$($_.ServiceTag)" }) -join '|')
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "$AppTitle  v$AppVersion"
$form.Size = New-Object System.Drawing.Size(920, 920)
$form.MinimumSize = New-Object System.Drawing.Size(720, 480)   # allow shrinking to fit small / high-DPI screens
$form.StartPosition = 'CenterScreen'
$form.MaximizeBox = $true
$form.BackColor = $cBg
$form.Font = $fMed

# Scrollable container holding every card. If the window is shorter than the content
# (e.g. 150% scaling on a 1080p laptop), a scrollbar appears instead of cutting cards off.
$root = New-Object System.Windows.Forms.Panel
$root.Dock = 'Fill'
$root.AutoScroll = $true
$root.BackColor = $cBg
$form.Controls.Add($root)

function New-Card($title, $x, $y, $w, $h) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = New-Object System.Drawing.Point($x,$y)
    $p.Size = New-Object System.Drawing.Size($w,$h)
    $p.BackColor = $cCard
    $p.BorderStyle = 'FixedSingle'
    $hd = New-Object System.Windows.Forms.Label
    $hd.Text = $title.ToUpper()
    $hd.Font = $fHead
    $hd.ForeColor = $cHead
    $hd.Location = '12,8'
    $hd.AutoSize = $true
    $p.Controls.Add($hd)
    $root.Controls.Add($p)
    return $p
}

# --- This laptop ---
$cardHost = New-Card 'This laptop' 12 10 880 56
$lblHost = New-Object System.Windows.Forms.Label
$lblHost.Text = "$HostName    ST: $HostST    $HostModel"
$lblHost.Location = '12,28'; $lblHost.AutoSize = $true; $lblHost.ForeColor = $cInk
$cardHost.Controls.Add($lblHost)
$lblTech = New-Object System.Windows.Forms.Label; $lblTech.Text='Tech name'; $lblTech.Location='600,28'; $lblTech.AutoSize=$true; $cardHost.Controls.Add($lblTech)
$txtTech = New-Object System.Windows.Forms.TextBox; $txtTech.Text=$env:USERNAME; $txtTech.Location='672,25'; $txtTech.Size='196,25'; $cardHost.Controls.Add($txtTech)

# --- Desk ---
$cardDesk = New-Card 'Desk' 12 74 880 120
$lblB = New-Object System.Windows.Forms.Label; $lblB.Text='Bldg'; $lblB.Location='12,34'; $lblB.AutoSize=$true; $cardDesk.Controls.Add($lblB)
$txtBldg = New-Object System.Windows.Forms.TextBox; $txtBldg.Text='AUR'; $txtBldg.Location='50,31'; $txtBldg.Size='56,25'; $cardDesk.Controls.Add($txtBldg)
$lblF = New-Object System.Windows.Forms.Label; $lblF.Text='Floor'; $lblF.Location='120,34'; $lblF.AutoSize=$true; $cardDesk.Controls.Add($lblF)
$cboFloor = New-Object System.Windows.Forms.ComboBox; $cboFloor.Location='160,31'; $cboFloor.Size='50,25'; $cboFloor.DropDownStyle='DropDownList'; 1..5|%{[void]$cboFloor.Items.Add("$_")}; $cardDesk.Controls.Add($cboFloor)
$lblSd = New-Object System.Windows.Forms.Label; $lblSd.Text='Side'; $lblSd.Location='224,34'; $lblSd.AutoSize=$true; $cardDesk.Controls.Add($lblSd)
$cboSide = New-Object System.Windows.Forms.ComboBox; $cboSide.Location='258,31'; $cboSide.Size='50,25'; $cboSide.DropDownStyle='DropDownList'; 'N','S'|%{[void]$cboSide.Items.Add($_)}; $cardDesk.Controls.Add($cboSide)
$lblN = New-Object System.Windows.Forms.Label; $lblN.Text='Number'; $lblN.Location='322,34'; $lblN.AutoSize=$true; $cardDesk.Controls.Add($lblN)
$txtNum = New-Object System.Windows.Forms.TextBox; $txtNum.Location='378,31'; $txtNum.Size='64,25'; $cardDesk.Controls.Add($txtNum)
$btnPlus1 = New-Object System.Windows.Forms.Button; $btnPlus1.Text='+1'; $btnPlus1.Location='448,30'; $btnPlus1.Size='40,27'; $cardDesk.Controls.Add($btnPlus1)
$chkOfc = New-Object System.Windows.Forms.CheckBox; $chkOfc.Text='Office (OFC)'; $chkOfc.Location='500,32'; $chkOfc.AutoSize=$true; $cardDesk.Controls.Add($chkOfc)
# row 2
$chkAutoInc = New-Object System.Windows.Forms.CheckBox; $chkAutoInc.Text='Auto +1 number after each capture'; $chkAutoInc.Location='12,70'; $chkAutoInc.AutoSize=$true; $chkAutoInc.Checked=$true; $cardDesk.Controls.Add($chkAutoInc)
# composed label area (right side; clear of the Office checkbox to avoid overlap)
$lblComposedCap = New-Object System.Windows.Forms.Label; $lblComposedCap.Text='THIS DESK'; $lblComposedCap.Font=$fSmall; $lblComposedCap.ForeColor=$cMuted; $lblComposedCap.Location='648,18'; $lblComposedCap.AutoSize=$true; $cardDesk.Controls.Add($lblComposedCap)
$lblComposed = New-Object System.Windows.Forms.Label; $lblComposed.Text='-'; $lblComposed.Font=$fBig; $lblComposed.ForeColor=$cInk; $lblComposed.Location='648,36'; $lblComposed.AutoSize=$true; $cardDesk.Controls.Add($lblComposed)
$lblStable = New-Object System.Windows.Forms.Label; $lblStable.Text=''; $lblStable.Font=$fSmall; $lblStable.Location='650,78'; $lblStable.AutoSize=$true; $cardDesk.Controls.Add($lblStable)

# --- Currently attached (flow of device cards) ---
$cardDev = New-Card 'Currently attached' 12 202 880 360
$lblReady = New-Object System.Windows.Forms.Label; $lblReady.Text=''; $lblReady.Font=$fHead; $lblReady.Location='600,7'; $lblReady.AutoSize=$true; $cardDev.Controls.Add($lblReady)
$lblPoll = New-Object System.Windows.Forms.Label; $lblPoll.Text=''; $lblPoll.Font=$fSmall; $lblPoll.ForeColor=$cMuted; $lblPoll.Location='740,9'; $lblPoll.AutoSize=$true; $cardDev.Controls.Add($lblPoll)
$flow = New-Object System.Windows.Forms.FlowLayoutPanel
$flow.Location = '10,30'; $flow.Size='858,288'; $flow.AutoScroll=$true; $flow.BackColor=$cCard
$cardDev.Controls.Add($flow)
$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text='+ Add device'; $btnAdd.Location='10,324'; $btnAdd.Size='130,28'
$cardDev.Controls.Add($btnAdd)
$lblScan = New-Object System.Windows.Forms.Label; $lblScan.Text=''; $lblScan.Location='160,330'; $lblScan.AutoSize=$true; $lblScan.ForeColor=$cMuted; $cardDev.Controls.Add($lblScan)

# --- Actions ---
$cardAct = New-Card 'Actions' 12 570 880 70
$btnCap = New-Object System.Windows.Forms.Button
$btnCap.Text='CAPTURE  (F1)'; $btnCap.Location='14,28'; $btnCap.Size='180,30'
$btnCap.Font=New-Object System.Drawing.Font('Segoe UI',11,[System.Drawing.FontStyle]::Bold)
$cardAct.Controls.Add($btnCap)
$chkAuto = New-Object System.Windows.Forms.CheckBox; $chkAuto.Text='Auto-capture when stable'; $chkAuto.Location='204,34'; $chkAuto.AutoSize=$true; $cardAct.Controls.Add($chkAuto)
$btnUndo = New-Object System.Windows.Forms.Button; $btnUndo.Text='Undo last'; $btnUndo.Location='398,28'; $btnUndo.Size='96,30'; $btnUndo.Enabled=$false; $cardAct.Controls.Add($btnUndo)
$btnOpen = New-Object System.Windows.Forms.Button; $btnOpen.Text='Open CSV'; $btnOpen.Location='498,28'; $btnOpen.Size='92,30'; $cardAct.Controls.Add($btnOpen)
$btnDiag = New-Object System.Windows.Forms.Button; $btnDiag.Text='Diagnose'; $btnDiag.Location='594,28'; $btnDiag.Size='92,30'; $cardAct.Controls.Add($btnDiag)
$btnPre  = New-Object System.Windows.Forms.Button; $btnPre.Text='Preflight'; $btnPre.Location='690,28'; $btnPre.Size='92,30'; $cardAct.Controls.Add($btnPre)
$btnQuit = New-Object System.Windows.Forms.Button; $btnQuit.Text='Quit'; $btnQuit.Location='786,28'; $btnQuit.Size='82,30'; $cardAct.Controls.Add($btnQuit)
$lblSession = New-Object System.Windows.Forms.Label; $lblSession.Text='Captured: 0 desks / 0 devices'; $lblSession.Font=$fHead; $lblSession.ForeColor=$cHead; $lblSession.Location='628,9'; $lblSession.AutoSize=$true; $cardAct.Controls.Add($lblSession)

# --- History (this run) ---
$cardHist = New-Card 'History (this run)' 12 648 300 210
$lstHist = New-Object System.Windows.Forms.ListBox
$lstHist.Location='10,30'; $lstHist.Size='280,168'
$lstHist.BackColor=[System.Drawing.Color]::FromArgb(28,31,37); $lstHist.ForeColor=$cInk; $lstHist.BorderStyle='FixedSingle'
$lstHist.Font=New-Object System.Drawing.Font('Consolas',9)
$cardHist.Controls.Add($lstHist)

# --- Debug log ---
$cardLog = New-Card 'Debug log' 320 648 572 210
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline=$true; $txtLog.ReadOnly=$true; $txtLog.ScrollBars='Vertical'
$txtLog.Location='10,30'; $txtLog.Size='550,168'
$txtLog.BackColor=[System.Drawing.Color]::FromArgb(24,26,30); $txtLog.ForeColor=[System.Drawing.Color]::FromArgb(180,230,180)
$txtLog.Font=New-Object System.Drawing.Font('Consolas',9)
$cardLog.Controls.Add($txtLog)

# status bar
$status = New-Object System.Windows.Forms.StatusStrip
$status.BackColor=$cCard; $status.ForeColor=$cInk; $status.SizingGrip=$false
$slbl = New-Object System.Windows.Forms.ToolStripStatusLabel; $slbl.Spring=$true; $slbl.TextAlign='MiddleLeft'; $slbl.Text='Starting...'; $slbl.ForeColor=$cInk
[void]$status.Items.Add($slbl)
$form.Controls.Add($status)

# apply dark theme to all plain controls (device cards + dialog style themselves)
function Style-Controls($parent) {
    foreach ($c in $parent.Controls) {
        if     ($c -is [System.Windows.Forms.TextBox])  { if ($c -ne $txtLog) { $c.BackColor=$cField; $c.ForeColor=$cInk; $c.BorderStyle='FixedSingle' } }
        elseif ($c -is [System.Windows.Forms.ComboBox]) { $c.BackColor=$cField; $c.ForeColor=$cInk; $c.FlatStyle='Flat' }
        elseif ($c -is [System.Windows.Forms.Button])   { $c.FlatStyle='Flat'; $c.ForeColor=$cInk; $c.BackColor=$cField; $c.FlatAppearance.BorderColor=$cHead }
        elseif ($c -is [System.Windows.Forms.CheckBox]) { $c.ForeColor=$cInk }
        elseif ($c -is [System.Windows.Forms.Label])    { if ($c.ForeColor -eq [System.Drawing.SystemColors]::ControlText) { $c.ForeColor=$cInk } }
        if ($c.Controls.Count) { Style-Controls $c }
    }
}

# ============================================================================
#  DEVICE CARD RENDERING
# ============================================================================
function New-DeviceCard($row) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Size = New-Object System.Drawing.Size(266,266)
    $p.BackColor = $cCard2
    $p.BorderStyle='FixedSingle'; $p.Margin='6,6,6,6'

    # confidence accent bar across the top (at-a-glance color)
    $bar = New-Object System.Windows.Forms.Panel
    $bar.Location='0,0'; $bar.Size='266,6'
    $p.Controls.Add($bar)

    $type = New-Object System.Windows.Forms.Label
    $type.Text = $row.DeviceType.ToUpper(); $type.Font=$fHead; $type.ForeColor=$cHead; $type.Location='10,14'; $type.AutoSize=$true
    $p.Controls.Add($type)

    $dot = New-Object System.Windows.Forms.Panel
    $dot.Size='16,16'; $dot.Location='234,16'
    $p.Controls.Add($dot)

    $mdl = New-Object System.Windows.Forms.Label
    $mdl.Text=$row.Model; $mdl.Font=$fMed; $mdl.ForeColor=$cMuted; $mdl.Location='12,36'; $mdl.Size='244,22'
    $p.Controls.Add($mdl)

    $st = New-Object System.Windows.Forms.Label
    $st.Text=$row.ServiceTag; $st.Font=$fBig; $st.ForeColor=$cInk; $st.Location='12,62'; $st.Size='244,34'
    $p.Controls.Add($st)

    $warn = New-Object System.Windows.Forms.Label
    $warn.Text=''; $warn.Font=$fSmall; $warn.ForeColor=$cRed; $warn.Location='12,100'; $warn.Size='244,30'
    $p.Controls.Add($warn)

    $src = New-Object System.Windows.Forms.Label
    $src.Text=''; $src.Font=$fSmall; $src.ForeColor=$cMuted; $src.Location='12,134'; $src.Size='244,46'
    $p.Controls.Add($src)

    $btnE = New-Object System.Windows.Forms.Button
    $btnE.Text='Edit'; $btnE.Location='12,196'; $btnE.Size='110,28'
    $btnE.FlatStyle='Flat'; $btnE.ForeColor=$cInk; $btnE.BackColor=$cField; $btnE.FlatAppearance.BorderColor=$cHead
    $p.Controls.Add($btnE)

    $btnS = New-Object System.Windows.Forms.Button
    $btnS.Text='Sources'; $btnS.Location='128,196'; $btnS.Size='110,28'
    $btnS.FlatStyle='Flat'; $btnS.ForeColor=$cInk; $btnS.BackColor=$cField; $btnS.FlatAppearance.BorderColor=$cHead
    $p.Controls.Add($btnS)

    # confidence/source TIL tooltip on the bar, dot, the source line, and the Sources button
    $helpTxt = Get-ConfidenceHelp
    $tt.SetToolTip($bar, $helpTxt)
    $tt.SetToolTip($dot, $helpTxt)
    $tt.SetToolTip($src, $helpTxt)
    $tt.SetToolTip($btnS, $helpTxt)

    $btnE.Add_Click({
        $r = $btnE.Tag
        $vals = Show-EditDialog $r.Model $r.ServiceTag
        if ($vals) {
            $r.Model = $vals.Model; $r.ServiceTag = $vals.ST.ToUpper()
            $r.IsManual = $true; $r.Source='Manual'; $r.Confidence=100
            $r.Warning = if ($r.ServiceTag -match '^[A-Z0-9]{7}$') { '' } else { 'ST not 7-char Dell format' }
            Add-Log INFO "Manual override $($r.DeviceType): $($r.Model) / $($r.ServiceTag)"
            Refresh-CardVisual $r
        }
    }.GetNewClosure())

    $btnS.Add_Click({
        $r = $btnS.Tag
        $lines = if ($r.Candidates -and $r.Candidates.Count) {
            ($r.Candidates | Sort-Object Confidence -Descending | ForEach-Object { "{0,3}  {1,-22} {2}  ({3})" -f $_.Confidence, $_.Source, $_.Value, $_.Age }) -join "`n"
        } else { 'No automatic candidates (manual or waiting).' }
        [void][System.Windows.Forms.MessageBox]::Show("Candidates for $($r.DeviceType) $($r.Model):`n`n$lines`n`nWinner = highest confidence.", 'Source comparison')
    }.GetNewClosure())

    $row.Ctl = @{ Panel=$p; Bar=$bar; Dot=$dot; Model=$mdl; ST=$st; Warn=$warn; Src=$src; BtnE=$btnE; BtnS=$btnS }
    $btnE.Tag = $row; $btnS.Tag = $row
    Refresh-CardVisual $row
    return $p
}

function Refresh-CardVisual($row) {
    if (-not $row.Ctl) { return }
    $row.Ctl.Model.Text = $row.Model
    $row.Ctl.ST.Text    = $row.ServiceTag
    $cc = New-ConfColor $row.Confidence
    $row.Ctl.Dot.BackColor = $cc
    $row.Ctl.Bar.BackColor = $cc
    $row.Ctl.Warn.Text  = if ($row.Warning) { "(!) $($row.Warning)" } else { '' }
    $man = if ($row.IsManual) { '  [MANUAL]' } else { '' }
    $row.Ctl.Src.Text   = ("conf {0}  |  {1}{2}" -f $row.Confidence, $row.Source, $man)
}

function Show-EditDialog($model, $st) {
    $d = New-Object System.Windows.Forms.Form
    $d.Text='Edit device'; $d.Size='340,210'; $d.StartPosition='CenterParent'; $d.FormBorderStyle='FixedDialog'; $d.MaximizeBox=$false; $d.MinimizeBox=$false
    $d.BackColor=$cCard; $d.ForeColor=$cInk; $d.Font=$fMed
    $l1=New-Object System.Windows.Forms.Label; $l1.Text='Model'; $l1.Location='16,18'; $l1.AutoSize=$true; $l1.ForeColor=$cInk; $d.Controls.Add($l1)
    $t1=New-Object System.Windows.Forms.TextBox; $t1.Text=$model; $t1.Location='16,40'; $t1.Size='290,25'; $t1.BackColor=$cField; $t1.ForeColor=$cInk; $t1.BorderStyle='FixedSingle'; $d.Controls.Add($t1)
    $l2=New-Object System.Windows.Forms.Label; $l2.Text='Service Tag (what is physically at this desk)'; $l2.Location='16,74'; $l2.AutoSize=$true; $l2.ForeColor=$cInk; $d.Controls.Add($l2)
    $t2=New-Object System.Windows.Forms.TextBox; $t2.Text=$st; $t2.Location='16,96'; $t2.Size='290,25'; $t2.CharacterCasing='Upper'; $t2.BackColor=$cField; $t2.ForeColor=$cInk; $t2.BorderStyle='FixedSingle'; $d.Controls.Add($t2)
    $ok=New-Object System.Windows.Forms.Button; $ok.Text='Save'; $ok.Location='130,134'; $ok.Size='80,28'; $ok.DialogResult='OK'; $ok.FlatStyle='Flat'; $ok.BackColor=$cAccent; $ok.ForeColor=[System.Drawing.Color]::White; $d.Controls.Add($ok)
    $cn=New-Object System.Windows.Forms.Button; $cn.Text='Cancel'; $cn.Location='226,134'; $cn.Size='80,28'; $cn.DialogResult='Cancel'; $cn.FlatStyle='Flat'; $cn.BackColor=$cField; $cn.ForeColor=$cInk; $d.Controls.Add($cn)
    $d.AcceptButton=$ok; $d.CancelButton=$cn
    if ($d.ShowDialog() -eq 'OK') { return @{ Model=$t1.Text.Trim(); ST=$t2.Text.Trim() } }
    return $null
}

function Sync-DeviceRows {
    # merge $sync.Devices into $Script:Rows, preserving manual rows/edits
    $detected = @($sync.Devices)
    $detById = @{}
    foreach ($d in $detected) { $detById[$d.Id] = $d }

    # update / add auto rows
    foreach ($d in $detected) {
        $existing = $Script:Rows | Where-Object { $_.Id -eq $d.Id } | Select-Object -First 1
        if ($existing) {
            if (-not $existing.IsManual) {
                $existing.Model=$d.Model; $existing.ServiceTag=$d.ServiceTag; $existing.Confidence=$d.Confidence
                $existing.Source=$d.Source; $existing.Warning=$d.Warning; $existing.Candidates=$d.Candidates
            }
        } else {
            [void]$Script:Rows.Add([pscustomobject]@{
                Id=$d.Id; DeviceType=$d.DeviceType; Model=$d.Model; ServiceTag=$d.ServiceTag
                Confidence=$d.Confidence; Source=$d.Source; Warning=$d.Warning; Candidates=$d.Candidates
                IsManual=$false; Ctl=$null
            })
        }
    }
    # remove auto rows no longer present (keep manual + manual-added)
    $toRemove = @()
    foreach ($r in $Script:Rows) {
        if ($r.IsManual) { continue }
        if (-not $detById.ContainsKey($r.Id)) { $toRemove += $r }
    }
    foreach ($r in $toRemove) { $Script:Rows.Remove($r) }

    # rebuild flow only when the set of ids changes
    $ids = if ($Script:Rows.Count) { (($Script:Rows | ForEach-Object { $_.Id }) -join ',') } else { 'EMPTY' }
    if ($ids -ne $Script:CardIdsShown) {
        $flow.Controls.Clear()
        if ($Script:Rows.Count -eq 0) {
            $ph = New-Object System.Windows.Forms.Label
            $ph.Text = "No Dell devices detected yet." + [Environment]::NewLine + "Plug this laptop into the desk's dock - the dock and monitors appear within about 10 seconds (watch the countdown)."
            $ph.Font = $fMed; $ph.ForeColor = $cMuted; $ph.Size = '760,80'; $ph.Location='8,20'
            [void]$flow.Controls.Add($ph)
        } else {
            foreach ($r in $Script:Rows) { [void]$flow.Controls.Add((New-DeviceCard $r)) }
        }
        $Script:CardIdsShown = $ids
    } else {
        foreach ($r in $Script:Rows) { Refresh-CardVisual $r }
    }
}

function Get-CsvDataLines {
    if (-not (Test-Path $CsvPath)) { return @() }
    $all = @(Get-Content -LiteralPath $CsvPath -ErrorAction SilentlyContinue)
    if ($all.Count -le 1) { return @() }
    return @($all[1..($all.Count-1)] | Where-Object { $_.Trim() })
}

function Get-LineDeskLabel($line) {
    $m = [regex]::Match($line, '^"[^"]*","([^"]*)"')
    if ($m.Success) { return $m.Groups[1].Value } else { return '' }
}

function Update-SessionCounts {
    $data = Get-CsvDataLines
    $rows = $data.Count
    $desks = @($data | ForEach-Object { Get-LineDeskLabel $_ } | Select-Object -Unique).Count
    $lblSession.Text = "Captured: $desks desks / $rows devices"
}

function Write-CaptureRows([string]$reason) {
    $label = Compose-DeskLabel
    if (-not (Test-DeskValid)) {
        [void][System.Windows.Forms.MessageBox]::Show('Enter a valid desk: Bldg + Floor(1-5) + Side(N/S) + Number.', 'Desk required','OK','Warning')
        return $false
    }
    if (-not $Script:Rows.Count) {
        $r = [System.Windows.Forms.MessageBox]::Show('No devices detected. Capture empty row anyway?','No devices','YesNo','Question')
        if ($r -ne 'Yes') { return $false }
    }

    # snapshot the whole CSV first so Undo can restore the exact prior state (incl. any overwrite)
    $Script:UndoSnapshot = if (Test-Path $CsvPath) { [System.IO.File]::ReadAllText($CsvPath) } else { $null }

    # keep existing rows EXCEPT ones for this same desk label (recapture overwrites)
    $existing = Get-CsvDataLines
    $kept = @(); $overwrote=$false
    foreach ($line in $existing) {
        if ((Get-LineDeskLabel $line) -eq $label) { $overwrote=$true } else { $kept += $line }
    }

    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $bldg=$txtBldg.Text.Trim().ToUpper(); $fl=$cboFloor.Text.Trim(); $sd=$cboSide.Text.Trim().ToUpper(); $nm=$txtNum.Text.Trim()
    $ofc = if ($chkOfc.Checked) {'Y'} else {'N'}
    $tech = $txtTech.Text.Trim(); if (-not $tech) { $tech = $env:USERNAME }
    $newRows = @(); $n=0
    foreach ($r in $Script:Rows) {
        $man = if ($r.IsManual) {'Y'} else {'N'}
        $newRows += ('"{0}","{1}","{2}","{3}","{4}","{5}","{6}","{7}","{8}","{9}","{10}","{11}","{12}","{13}","{14}","{15}"' -f `
            $ts,$label,$bldg,$fl,$sd,$nm,$ofc,$r.DeviceType,$r.Model,$r.ServiceTag,$r.Confidence,$r.Source,$man,$r.Warning,$HostName,$tech)
        $n++
    }

    Set-Content -LiteralPath $CsvPath -Encoding UTF8 -Value (@($Script:CsvHeader) + $kept + $newRows)

    $Script:UndoLabel = $label
    $btnUndo.Enabled = $true; $btnUndo.Text = "Undo $label"
    Update-SessionCounts

    # history strip (newest at top)
    $ow = if ($overwrote) { ' [overwrote]' } else { '' }
    [void]$lstHist.Items.Insert(0, ("{0}  {1}  ({2} dev){3}" -f (Get-Date -Format 'HH:mm'), $label, $n, $ow))

    Add-Log INFO "Captured $label ($n rows, $reason)$(if($overwrote){' [overwrote prior]'})"
    $Script:ToastUntil = (Get-Date).AddSeconds(4)
    $slbl.Text = "Captured $label  ($n devices)$(if($overwrote){' - overwrote prior'})"
    return $true
}

function Undo-LastCapture {
    if (-not $btnUndo.Enabled) { return }
    # restore the exact pre-capture CSV state
    if ($null -eq $Script:UndoSnapshot) {
        if (Test-Path $CsvPath) { Remove-Item -LiteralPath $CsvPath -Force -ErrorAction SilentlyContinue }
    } else {
        [System.IO.File]::WriteAllText($CsvPath, $Script:UndoSnapshot)
    }
    if ($lstHist.Items.Count) { $lstHist.Items.RemoveAt(0) }
    Update-SessionCounts
    Add-Log INFO "Undo: reverted capture of $($Script:UndoLabel)"
    $slbl.Text = "Undid $($Script:UndoLabel)"
    $Script:ToastUntil = (Get-Date).AddSeconds(4)
    # single-level undo
    $Script:UndoSnapshot = $null; $Script:UndoLabel=''
    $btnUndo.Enabled = $false; $btnUndo.Text = 'Undo last'
}

# ============================================================================
#  EVENTS
# ============================================================================
$btnAdd.Add_Click({
    $vals = Show-EditDialog '' ''
    if ($vals) {
        $Script:ManualSeq++
        [void]$Script:Rows.Add([pscustomobject]@{
            Id="MANUAL|$($Script:ManualSeq)"; DeviceType='Monitor'; Model=$vals.Model; ServiceTag=$vals.ST.ToUpper()
            Confidence=100; Source='Manual'; Warning=$(if($vals.ST.ToUpper() -match '^[A-Z0-9]{7}$'){''}else{'ST not 7-char Dell format'})
            Candidates=@(); IsManual=$true; Ctl=$null
        })
        $Script:CardIdsShown='__force__'
        Add-Log INFO "Manual device added: $($vals.Model)/$($vals.ST)"
    }
})

$btnPlus1.Add_Click({ Step-DeskNumber })
# Enter in the number box = capture this desk (fast one-handed flow)
$txtNum.Add_KeyDown({ if ($_.KeyCode -eq 'Enter') { Invoke-ManualCapture; $_.SuppressKeyPress=$true } })

function Invoke-ManualCapture {
    if (Write-CaptureRows 'manual') {
        $Script:LastAutoSig = Get-DeviceSignature   # don't let auto-capture re-fire on the same setup
        if ($chkAutoInc.Checked) { Step-DeskNumber }
    }
}
$btnCap.Add_Click({ Invoke-ManualCapture })
$btnUndo.Add_Click({ Undo-LastCapture })
$btnOpen.Add_Click({ if (Test-Path $CsvPath) { Start-Process $CsvPath } else { [void][System.Windows.Forms.MessageBox]::Show('No CSV yet - capture a desk first.','Open CSV') } })
$btnQuit.Add_Click({ $form.Close() })

$btnDiag.Add_Click({
    Add-Log INFO '=== DIAGNOSTIC DUMP ==='
    Add-Log INFO "DDPM installed: $($sync.DDPMInstalled)  DCM avail: $($sync.DcmAvailable)"
    Add-Log INFO "DockPresent: $($sync.DockPresent)  Monitors: $($sync.MonitorCount)  Stable: $([math]::Round($sync.StableSeconds,1))s"
    foreach ($r in $Script:Rows) { Add-Log INFO ("row: {0} {1} ST={2} conf={3} src={4} manual={5}" -f $r.DeviceType,$r.Model,$r.ServiceTag,$r.Confidence,$r.Source,$r.IsManual) }
    try {
        Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match 'VID_413C' } | ForEach-Object {
            Add-Log INFO ("pnp: {0} [{1}]" -f $_.FriendlyName, $_.InstanceId)
        }
    } catch {}
    [void][System.Windows.Forms.MessageBox]::Show("Diagnostic written to log:`n$LogPath",'Diagnose')
})

$btnPre.Add_Click({ Run-Preflight $true })

function Run-Preflight($showBox) {
    $checks = New-Object System.Collections.ArrayList

    $ddpm = $false; foreach ($p in $DockLogPatterns) { if (@(Get-ChildItem $p -ErrorAction SilentlyContinue).Count) { $ddpm=$true } }
    [void]$checks.Add(@{ N='Dell dock log source (TechHub / DDPM)'; OK=$ddpm; Sev='CRITICAL for docks';
        Fix='Install Dell Display & Peripheral Manager (DDPM) or Dell TechHub from dell.com/support/home (search your model > Drivers). Then plug the dock in once so it logs a connect event. Monitors still capture without it.' })

    [void]$checks.Add(@{ N='Dell Command | Monitor WMI'; OK=$sync.DcmAvailable; Sev='OPTIONAL';
        Fix='Optional higher-confidence live dock read. Install "Dell Command | Monitor" from dell.com/support. Minor impact if missing - we fall back to the log files, which work fine.' })

    $wmiOk=$false; try { $null=Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction Stop; $wmiOk=$true } catch {}
    [void]$checks.Add(@{ N='WmiMonitorID query (monitor tags)'; OK=$wmiOk; Sev='CRITICAL for monitors';
        Fix='This is a built-in Windows WMI class. If it fails: ensure the "Windows Management Instrumentation" service is running, and that you are on Windows 10/11. Without it, monitor Service Tags cannot be read.' })

    $csvOk=$false; try { $t=Join-Path $BaseDir '.wtest'; Set-Content $t 'x' -ErrorAction Stop; Remove-Item $t -ErrorAction SilentlyContinue; $csvOk=$true } catch {}
    [void]$checks.Add(@{ N='Output folder writable'; OK=$csvOk; Sev='CRITICAL';
        Fix="Cannot write to $BaseDir. Copy the tool to a writable location (e.g. your Desktop) and run it there, or check folder permissions. Captures cannot be saved otherwise." })

    foreach ($c in $checks) { Add-Log $(if($c.OK){'OK'}else{'WARN'}) ("preflight: {0} = {1}" -f $c.N, $(if($c.OK){'PASS'}else{"FAIL ($($c.Sev))"})) }

    if ($showBox) {
        $sb = New-Object System.Text.StringBuilder
        foreach ($c in $checks) {
            if ($c.OK) {
                [void]$sb.AppendLine(("[PASS]  {0}" -f $c.N))
            } else {
                [void]$sb.AppendLine(("[FAIL]  {0}   ({1})" -f $c.N, $c.Sev))
                [void]$sb.AppendLine(("        -> {0}" -f $c.Fix))
            }
            [void]$sb.AppendLine('')
        }
        $anyFail = @($checks | Where-Object { -not $_.OK }).Count
        $title = if ($anyFail) { "Preflight - $anyFail issue(s) found" } else { 'Preflight - all good' }
        $icon  = if ($anyFail) { 'Warning' } else { 'Information' }
        [void][System.Windows.Forms.MessageBox]::Show($sb.ToString(),$title,'OK',$icon)
    }
}

# desk field live compose
$composeHandler = { $lblComposed.Text = $(if (Compose-DeskLabel) { Compose-DeskLabel } else { '-' }) }
$txtBldg.Add_TextChanged($composeHandler); $txtNum.Add_TextChanged($composeHandler)
$cboFloor.Add_SelectedIndexChanged($composeHandler); $cboSide.Add_SelectedIndexChanged($composeHandler); $chkOfc.Add_CheckedChanged($composeHandler)

# F-keys
$form.KeyPreview = $true
$form.Add_KeyDown({
    if ($_.KeyCode -eq 'F1') { Invoke-ManualCapture; $_.Handled=$true }
    elseif ($_.KeyCode -eq 'F3') { $txtNum.Focus(); $txtNum.SelectAll(); $_.Handled=$true }
})

# ============================================================================
#  UI TIMER
# ============================================================================
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = $UiTickMs
$timer.Add_Tick({
    try {
        Sync-DeviceRows

        # log box tail
        $tail = @($sync.LogLines | Select-Object -Last 120)
        $joined = ($tail -join "`r`n")
        if ($txtLog.Text -ne $joined) { $txtLog.Text=$joined; $txtLog.SelectionStart=$txtLog.Text.Length; $txtLog.ScrollToCaret() }

        # stable indicator + readiness badge (computed live so it counts smoothly between scans)
        $stableSec = if ($sync.StableAt) { ((Get-Date) - $sync.StableAt).TotalSeconds } else { 0 }
        $stab = [math]::Round($stableSec,1)
        if ($stableSec -ge $StableThresholdSec) {
            $lblStable.Text="stable OK ($stab s)"; $lblStable.ForeColor=$cGreen
            $lblReady.Text='READY'; $lblReady.ForeColor=$cGreen
        } else {
            $lblStable.Text="settling ($stab s)"; $lblStable.ForeColor=$cMuted
            $lblReady.Text='SCANNING...'; $lblReady.ForeColor=$cYellow
        }

        # next-poll countdown (devices can take 5-10s to fully appear; this shows the next refresh)
        if ($sync.NextScanAt) {
            $rem = ($sync.NextScanAt - (Get-Date)).TotalSeconds
            if ($rem -lt 0) { $rem = 0 }
            $lblPoll.Text = ("next scan in {0:N1}s" -f $rem)
        } else { $lblPoll.Text='' }

        $lblScan.Text = "scan {0}  |  dock present: {1}  |  monitors: {2}" -f $(if($sync.LastScan){$sync.LastScan.ToString('HH:mm:ss')}else{'-'}), $sync.DockPresent, $sync.MonitorCount

        # auto-capture: fire once per physical setup (gated on device signature, not just the label,
        # so the Auto +1 number bump can't cause repeated captures of the same desk)
        if ($chkAuto.Checked -and $stableSec -ge $StableThresholdSec -and (Test-DeskValid) -and $Script:Rows.Count -gt 0) {
            $sig = Get-DeviceSignature
            if ($sig -and $sig -ne $Script:LastAutoSig) {
                if (Write-CaptureRows 'auto') {
                    $Script:LastAutoSig = $sig
                    if ($chkAutoInc.Checked) { Step-DeskNumber }
                }
            }
        }

        if ((Get-Date) -lt $Script:ToastUntil) { $status.BackColor=[System.Drawing.Color]::FromArgb(30,100,55) }
        else {
            $status.BackColor=$cCard
            $ddpm = if ($sync.DDPMInstalled) {'LogSrc:OK'} else {'LogSrc:MISSING'}
            $slbl.Text = "$ddpm  |  CSV: $CsvPath"
        }
    } catch { Add-Log ERROR "ui tick: $_" }
})

$form.Add_Shown({
    # Fit the window to the screen's working area so it never opens larger than the screen
    # (high-DPI / 150% laptops report a small working area). Content scrolls inside $root.
    try {
        $wa = [System.Windows.Forms.Screen]::FromControl($form).WorkingArea
        $w = [Math]::Min($form.Width,  $wa.Width)
        $h = [Math]::Min($form.Height, $wa.Height)
        $form.Size = New-Object System.Drawing.Size($w, $h)
        $form.Location = New-Object System.Drawing.Point(
            ($wa.X + [int](($wa.Width  - $w) / 2)),
            ($wa.Y + [int](($wa.Height - $h) / 2)))
        Add-Log INFO ("Window fit to working area {0}x{1} -> form {2}x{3}" -f $wa.Width,$wa.Height,$w,$h)
    } catch { Add-Log WARN "window fit: $_" }

    Run-Preflight $false
    $cboFloor.SelectedIndex = 2   # default floor 3 (common); tech changes per floor
    $cboSide.SelectedIndex  = 0
    & $composeHandler
    Update-SessionCounts
    $timer.Start()
    $txtNum.Focus()
    if (-not $sync.DDPMInstalled) {
        [void][System.Windows.Forms.MessageBox]::Show("No Dell dock log source detected (TechHub DTP or DDPM). Monitor tags will still capture, but DOCK tags need Dell Display & Peripheral Manager / TechHub installed and the dock connected at least once.",'Log source missing','OK','Warning')
    }
})

$form.Add_FormClosing({
    $timer.Stop()
    $sync.Stop = $true
    Add-Log INFO 'Shutting down'
    try { $psBg.EndInvoke($bgHandle) } catch {}
    try { $runspace.Close() } catch {}
})

# apply dark theme, then make the primary Capture button a solid blue accent
Style-Controls $form
$btnCap.FlatStyle='Flat'; $btnCap.BackColor=$cAccent; $btnCap.ForeColor=[System.Drawing.Color]::White; $btnCap.FlatAppearance.BorderColor=$cAccent

[void]$form.ShowDialog()
