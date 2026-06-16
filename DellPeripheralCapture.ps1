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
$ScanIntervalMs     = 1200   # background scan cadence
$UiTickMs           = 400    # UI refresh cadence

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
    LastScan        = $null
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
            try { $lines = Get-Content $f.FullName -ErrorAction Stop } catch { continue }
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
        if (-not $script:dcmChecked) {
            $script:dcmChecked = $true
            try {
                $null = Get-CimClass -Namespace root\dcim\sysman -ErrorAction Stop
                $sync.DcmAvailable = $true
                WLog INFO "DCM namespace root\dcim\sysman available"
            } catch { $sync.DcmAvailable = $false }
        }
        if (-not $sync.DcmAvailable) { return $null }
        try {
            $classes = Get-CimClass -Namespace root\dcim\sysman -ErrorAction SilentlyContinue |
                       Where-Object { $_.CimClassName -match 'Dock' }
            foreach ($c in $classes) {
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
            $warn = if (Test-StFormat $sn) { '' } else { 'ST not 7-char Dell format' }
            $cands = @([pscustomobject]@{ Source='WmiMonitorID'; Value=$sn; Confidence=$sync.Conf.WMIMON; Age='live' })
            $out += [pscustomobject]@{
                Id='MON|'+$m.InstanceName; DeviceType='Monitor'; Model=$name; ServiceTag=$sn
                Confidence=$sync.Conf.WMIMON; Source='WmiMonitorID'; Warning=$warn; Candidates=$cands; Present=$true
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
            $sync.StableSeconds = ((Get-Date) - $script:stableAt).TotalSeconds

            $sync.Devices      = $devices
            $sync.MonitorCount = @($devices | Where-Object DeviceType -eq 'Monitor').Count
            $sync.LastScan     = Get-Date
            $sync.LastError    = ''
        } catch {
            $sync.LastError = $_.ToString()
            WLog ERROR "scan loop: $_"
        }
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

# palette
$cBg     = [System.Drawing.Color]::FromArgb(245,246,248)
$cCard   = [System.Drawing.Color]::White
$cInk    = [System.Drawing.Color]::FromArgb(30,33,38)
$cMuted  = [System.Drawing.Color]::FromArgb(110,116,124)
$cHead   = [System.Drawing.Color]::FromArgb(0,103,184)   # Dell blue-ish
$cGreen  = [System.Drawing.Color]::FromArgb(33,160,80)
$cYellow = [System.Drawing.Color]::FromArgb(206,150,0)
$cRed    = [System.Drawing.Color]::FromArgb(200,55,55)
$fBig    = New-Object System.Drawing.Font('Segoe UI',15,[System.Drawing.FontStyle]::Bold)
$fMed    = New-Object System.Drawing.Font('Segoe UI',10)
$fSmall  = New-Object System.Drawing.Font('Segoe UI',8)
$fHead   = New-Object System.Drawing.Font('Segoe UI',9,[System.Drawing.FontStyle]::Bold)

# row model held by UI (merged auto + manual)
$Script:Rows         = New-Object System.Collections.ArrayList   # row objects
$Script:LastAutoLbl  = ''
$Script:ManualSeq    = 0
$Script:ToastUntil   = Get-Date
$Script:CardIdsShown = ''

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

$form = New-Object System.Windows.Forms.Form
$form.Text = "$AppTitle  v$AppVersion"
$form.Size = New-Object System.Drawing.Size(920, 880)
$form.MinimumSize = New-Object System.Drawing.Size(880, 800)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $cBg
$form.Font = $fMed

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
    $form.Controls.Add($p)
    return $p
}

# --- This laptop ---
$cardHost = New-Card 'This laptop' 12 10 880 56
$lblHost = New-Object System.Windows.Forms.Label
$lblHost.Text = "$HostName    ST: $HostST    $HostModel"
$lblHost.Location = '12,28'; $lblHost.AutoSize = $true; $lblHost.ForeColor = $cInk
$cardHost.Controls.Add($lblHost)

# --- Desk ---
$cardDesk = New-Card 'Desk' 12 74 880 86
$lblB = New-Object System.Windows.Forms.Label; $lblB.Text='Bldg'; $lblB.Location='12,34'; $lblB.AutoSize=$true; $cardDesk.Controls.Add($lblB)
$txtBldg = New-Object System.Windows.Forms.TextBox; $txtBldg.Text='AUR'; $txtBldg.Location='50,31'; $txtBldg.Size='56,25'; $cardDesk.Controls.Add($txtBldg)
$lblF = New-Object System.Windows.Forms.Label; $lblF.Text='Floor'; $lblF.Location='120,34'; $lblF.AutoSize=$true; $cardDesk.Controls.Add($lblF)
$cboFloor = New-Object System.Windows.Forms.ComboBox; $cboFloor.Location='160,31'; $cboFloor.Size='50,25'; $cboFloor.DropDownStyle='DropDownList'; 1..5|%{[void]$cboFloor.Items.Add("$_")}; $cardDesk.Controls.Add($cboFloor)
$lblSd = New-Object System.Windows.Forms.Label; $lblSd.Text='Side'; $lblSd.Location='224,34'; $lblSd.AutoSize=$true; $cardDesk.Controls.Add($lblSd)
$cboSide = New-Object System.Windows.Forms.ComboBox; $cboSide.Location='258,31'; $cboSide.Size='50,25'; $cboSide.DropDownStyle='DropDownList'; 'N','S'|%{[void]$cboSide.Items.Add($_)}; $cardDesk.Controls.Add($cboSide)
$lblN = New-Object System.Windows.Forms.Label; $lblN.Text='Number'; $lblN.Location='322,34'; $lblN.AutoSize=$true; $cardDesk.Controls.Add($lblN)
$txtNum = New-Object System.Windows.Forms.TextBox; $txtNum.Location='378,31'; $txtNum.Size='70,25'; $cardDesk.Controls.Add($txtNum)
$chkOfc = New-Object System.Windows.Forms.CheckBox; $chkOfc.Text='Office (OFC)'; $chkOfc.Location='462,32'; $chkOfc.AutoSize=$true; $cardDesk.Controls.Add($chkOfc)
$lblComposed = New-Object System.Windows.Forms.Label; $lblComposed.Text='-'; $lblComposed.Font=$fBig; $lblComposed.ForeColor=$cInk; $lblComposed.Location='600,24'; $lblComposed.AutoSize=$true; $cardDesk.Controls.Add($lblComposed)
$lblStable = New-Object System.Windows.Forms.Label; $lblStable.Text=''; $lblStable.Font=$fSmall; $lblStable.Location='602,58'; $lblStable.AutoSize=$true; $cardDesk.Controls.Add($lblStable)

# --- Currently attached (flow of device cards) ---
$cardDev = New-Card 'Currently attached' 12 168 880 360
$flow = New-Object System.Windows.Forms.FlowLayoutPanel
$flow.Location = '10,30'; $flow.Size='858,288'; $flow.AutoScroll=$true; $flow.BackColor=$cCard
$cardDev.Controls.Add($flow)
$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text='+ Add device'; $btnAdd.Location='10,324'; $btnAdd.Size='130,28'
$cardDev.Controls.Add($btnAdd)
$lblScan = New-Object System.Windows.Forms.Label; $lblScan.Text=''; $lblScan.Location='160,330'; $lblScan.AutoSize=$true; $lblScan.ForeColor=$cMuted; $cardDev.Controls.Add($lblScan)

# --- Actions ---
$cardAct = New-Card 'Actions' 12 536 880 70
$btnCap = New-Object System.Windows.Forms.Button
$btnCap.Text='CAPTURE  (F1)'; $btnCap.Location='14,28'; $btnCap.Size='200,30'
$btnCap.Font=New-Object System.Drawing.Font('Segoe UI',11,[System.Drawing.FontStyle]::Bold)
$btnCap.BackColor=[System.Drawing.Color]::FromArgb(190,230,195)
$cardAct.Controls.Add($btnCap)
$chkAuto = New-Object System.Windows.Forms.CheckBox; $chkAuto.Text='Auto-capture when stable'; $chkAuto.Location='230,34'; $chkAuto.AutoSize=$true; $cardAct.Controls.Add($chkAuto)
$btnOpen = New-Object System.Windows.Forms.Button; $btnOpen.Text='Open CSV'; $btnOpen.Location='470,28'; $btnOpen.Size='100,30'; $cardAct.Controls.Add($btnOpen)
$btnDiag = New-Object System.Windows.Forms.Button; $btnDiag.Text='Diagnose'; $btnDiag.Location='576,28'; $btnDiag.Size='100,30'; $cardAct.Controls.Add($btnDiag)
$btnPre  = New-Object System.Windows.Forms.Button; $btnPre.Text='Preflight'; $btnPre.Location='682,28'; $btnPre.Size='100,30'; $cardAct.Controls.Add($btnPre)
$btnQuit = New-Object System.Windows.Forms.Button; $btnQuit.Text='Quit'; $btnQuit.Location='788,28'; $btnQuit.Size='80,30'; $cardAct.Controls.Add($btnQuit)

# --- Debug log ---
$cardLog = New-Card 'Debug log' 12 614 880 210
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline=$true; $txtLog.ReadOnly=$true; $txtLog.ScrollBars='Vertical'
$txtLog.Location='10,30'; $txtLog.Size='858,168'
$txtLog.BackColor=[System.Drawing.Color]::FromArgb(24,26,30); $txtLog.ForeColor=[System.Drawing.Color]::FromArgb(180,230,180)
$txtLog.Font=New-Object System.Drawing.Font('Consolas',9)
$cardLog.Controls.Add($txtLog)

# status bar
$status = New-Object System.Windows.Forms.StatusStrip
$slbl = New-Object System.Windows.Forms.ToolStripStatusLabel; $slbl.Spring=$true; $slbl.TextAlign='MiddleLeft'; $slbl.Text='Starting...'
[void]$status.Items.Add($slbl)
$form.Controls.Add($status)

# ============================================================================
#  DEVICE CARD RENDERING
# ============================================================================
function New-DeviceCard($row) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Size = New-Object System.Drawing.Size(266,266)
    $p.BackColor = [System.Drawing.Color]::FromArgb(250,251,252)
    $p.BorderStyle='FixedSingle'; $p.Margin='6,6,6,6'

    $type = New-Object System.Windows.Forms.Label
    $type.Text = $row.DeviceType.ToUpper(); $type.Font=$fHead; $type.ForeColor=$cHead; $type.Location='10,8'; $type.AutoSize=$true
    $p.Controls.Add($type)

    $dot = New-Object System.Windows.Forms.Panel
    $dot.Size='16,16'; $dot.Location='234,10'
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
    $p.Controls.Add($btnE)

    $btnS = New-Object System.Windows.Forms.Button
    $btnS.Text='Sources'; $btnS.Location='128,196'; $btnS.Size='110,28'
    $p.Controls.Add($btnS)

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

    $row.Ctl = @{ Panel=$p; Dot=$dot; Model=$mdl; ST=$st; Warn=$warn; Src=$src; BtnE=$btnE; BtnS=$btnS }
    $btnE.Tag = $row; $btnS.Tag = $row
    Refresh-CardVisual $row
    return $p
}

function Refresh-CardVisual($row) {
    if (-not $row.Ctl) { return }
    $row.Ctl.Model.Text = $row.Model
    $row.Ctl.ST.Text    = $row.ServiceTag
    $row.Ctl.Dot.BackColor = (New-ConfColor $row.Confidence)
    $row.Ctl.Warn.Text  = if ($row.Warning) { "(!) $($row.Warning)" } else { '' }
    $man = if ($row.IsManual) { '  [MANUAL]' } else { '' }
    $row.Ctl.Src.Text   = ("conf {0}  |  {1}{2}" -f $row.Confidence, $row.Source, $man)
}

function Show-EditDialog($model, $st) {
    $d = New-Object System.Windows.Forms.Form
    $d.Text='Edit device'; $d.Size='340,210'; $d.StartPosition='CenterParent'; $d.FormBorderStyle='FixedDialog'; $d.MaximizeBox=$false; $d.MinimizeBox=$false
    $l1=New-Object System.Windows.Forms.Label; $l1.Text='Model'; $l1.Location='16,18'; $l1.AutoSize=$true; $d.Controls.Add($l1)
    $t1=New-Object System.Windows.Forms.TextBox; $t1.Text=$model; $t1.Location='16,40'; $t1.Size='290,25'; $d.Controls.Add($t1)
    $l2=New-Object System.Windows.Forms.Label; $l2.Text='Service Tag (what is physically at this desk)'; $l2.Location='16,74'; $l2.AutoSize=$true; $d.Controls.Add($l2)
    $t2=New-Object System.Windows.Forms.TextBox; $t2.Text=$st; $t2.Location='16,96'; $t2.Size='290,25'; $t2.CharacterCasing='Upper'; $d.Controls.Add($t2)
    $ok=New-Object System.Windows.Forms.Button; $ok.Text='Save'; $ok.Location='130,134'; $ok.Size='80,28'; $ok.DialogResult='OK'; $d.Controls.Add($ok)
    $cn=New-Object System.Windows.Forms.Button; $cn.Text='Cancel'; $cn.Location='226,134'; $cn.Size='80,28'; $cn.DialogResult='Cancel'; $d.Controls.Add($cn)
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
    $ids = (($Script:Rows | ForEach-Object { $_.Id }) -join ',')
    if ($ids -ne $Script:CardIdsShown) {
        $flow.Controls.Clear()
        foreach ($r in $Script:Rows) { [void]$flow.Controls.Add((New-DeviceCard $r)) }
        $Script:CardIdsShown = $ids
    } else {
        foreach ($r in $Script:Rows) { Refresh-CardVisual $r }
    }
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
    if (-not (Test-Path $CsvPath)) {
        Set-Content -LiteralPath $CsvPath -Encoding UTF8 -Value 'Timestamp,DeskLabel,Building,Floor,Side,DeskNumber,IsOffice,DeviceType,Model,ServiceTag,Confidence,Source,Manual,Warning,Hostname,Tech'
    }
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $bldg=$txtBldg.Text.Trim().ToUpper(); $fl=$cboFloor.Text.Trim(); $sd=$cboSide.Text.Trim().ToUpper(); $nm=$txtNum.Text.Trim()
    $ofc = if ($chkOfc.Checked) {'Y'} else {'N'}
    $tech = $env:USERNAME
    $n=0
    foreach ($r in $Script:Rows) {
        $man = if ($r.IsManual) {'Y'} else {'N'}
        $line = '"{0}","{1}","{2}","{3}","{4}","{5}","{6}","{7}","{8}","{9}","{10}","{11}","{12}","{13}","{14}","{15}"' -f `
            $ts,$label,$bldg,$fl,$sd,$nm,$ofc,$r.DeviceType,$r.Model,$r.ServiceTag,$r.Confidence,$r.Source,$man,$r.Warning,$HostName,$tech
        Add-Content -LiteralPath $CsvPath -Value $line -Encoding UTF8
        $n++
    }
    Add-Log INFO "Captured $label ($n rows, $reason)"
    $Script:ToastUntil = (Get-Date).AddSeconds(4)
    $slbl.Text = "Captured $label  ($n devices)"
    return $true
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

$btnCap.Add_Click({ [void](Write-CaptureRows 'manual') })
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
    # DDPM logs
    $ddpm = $false; foreach ($p in $DockLogPatterns) { if (@(Get-ChildItem $p -ErrorAction SilentlyContinue).Count) { $ddpm=$true } }
    [void]$checks.Add(@{ N='Dell dock log source (TechHub/DDPM)'; OK=$ddpm })
    # DCM
    [void]$checks.Add(@{ N='Dell Command|Monitor WMI (optional)'; OK=$sync.DcmAvailable })
    # WmiMonitorID
    $wmiOk=$false; try { $null=Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID -ErrorAction Stop; $wmiOk=$true } catch {}
    [void]$checks.Add(@{ N='WmiMonitorID query'; OK=$wmiOk })
    # CSV writable
    $csvOk=$false; try { $t=Join-Path $BaseDir '.wtest'; Set-Content $t 'x' -ErrorAction Stop; Remove-Item $t -ErrorAction SilentlyContinue; $csvOk=$true } catch {}
    [void]$checks.Add(@{ N='Output folder writable'; OK=$csvOk })

    foreach ($c in $checks) { Add-Log $(if($c.OK){'OK'}else{'WARN'}) ("preflight: {0} = {1}" -f $c.N, $(if($c.OK){'PASS'}else{'FAIL'})) }
    if ($showBox) {
        $txt = ($checks | ForEach-Object { "{0}  {1}" -f $(if($_.OK){'[PASS]'}else{'[FAIL]'}), $_.N }) -join "`n"
        [void][System.Windows.Forms.MessageBox]::Show($txt,'Preflight self-test')
    }
}

# desk field live compose
$composeHandler = { $lblComposed.Text = $(if (Compose-DeskLabel) { Compose-DeskLabel } else { '-' }) }
$txtBldg.Add_TextChanged($composeHandler); $txtNum.Add_TextChanged($composeHandler)
$cboFloor.Add_SelectedIndexChanged($composeHandler); $cboSide.Add_SelectedIndexChanged($composeHandler); $chkOfc.Add_CheckedChanged($composeHandler)

# F-keys
$form.KeyPreview = $true
$form.Add_KeyDown({
    if ($_.KeyCode -eq 'F1') { [void](Write-CaptureRows 'manual'); $_.Handled=$true }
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

        # stable indicator
        $stab = [math]::Round($sync.StableSeconds,1)
        if ($sync.StableSeconds -ge $StableThresholdSec) { $lblStable.Text="stable OK ($stab s)"; $lblStable.ForeColor=$cGreen }
        else { $lblStable.Text="settling ($stab s)"; $lblStable.ForeColor=$cMuted }

        $lblScan.Text = "scan {0}  |  dock present: {1}  |  monitors: {2}" -f $(if($sync.LastScan){$sync.LastScan.ToString('HH:mm:ss')}else{'-'}), $sync.DockPresent, $sync.MonitorCount

        # auto-capture
        if ($chkAuto.Checked -and $sync.StableSeconds -ge $StableThresholdSec -and (Test-DeskValid) -and $Script:Rows.Count -gt 0) {
            $lbl = Compose-DeskLabel
            if ($lbl -and $lbl -ne $Script:LastAutoLbl) {
                if (Write-CaptureRows 'auto') { $Script:LastAutoLbl = $lbl }
            }
        }

        if ((Get-Date) -lt $Script:ToastUntil) { $slbl.BackColor=[System.Drawing.Color]::FromArgb(200,235,200) }
        else {
            $slbl.BackColor=[System.Drawing.Color]::Transparent
            $ddpm = if ($sync.DDPMInstalled) {'LogSrc:OK'} else {'LogSrc:MISSING'}
            $slbl.Text = "$ddpm  |  CSV: $CsvPath"
        }
    } catch { Add-Log ERROR "ui tick: $_" }
})

$form.Add_Shown({
    Run-Preflight $false
    $cboFloor.SelectedIndex = 2   # default floor 3 (common); tech changes per floor
    $cboSide.SelectedIndex  = 0
    & $composeHandler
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

[void]$form.ShowDialog()
