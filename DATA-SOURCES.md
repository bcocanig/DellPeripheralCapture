# Data Sources & Polling Reference

Everything this tool reads, where it reads it, how, and why - plus the native commands so
you can build your own wrapper or validate the values by hand. Ends with the **Dell /
vendor "do this at fleet scale" direction** for an official endpoint-management audit.

All reads are **read-only** and run as a **standard user** (no admin). Nothing is written
to the devices.

---

## Summary of poll points

| # | What | Where (namespace / path) | Why we poll it | Admin? |
|---|------|--------------------------|----------------|--------|
| 1 | Laptop identity | WMI `Win32_BIOS`, `Win32_ComputerSystem` | The carrying laptop's own Service Tag + model (context for each row) | No |
| 2 | Monitor Service Tags | WMI `root\wmi` -> `WmiMonitorID` | Dell burns the ST into the monitor's EDID; this class decodes it | No |
| 3 | Dock presence + model | PnP (`Get-PnpDevice`), Dell USB vendor `VID_413C` | Confirms a dock is physically attached *now*, and which model | No |
| 4 | Dock Service Tag (current) | Log files: `C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log` | Dell TechHub logs each dock connect with the ST in plain text | No |
| 5 | Dock Service Tag (legacy) | Log files: `C:\ProgramData\Dell\DDPM.Subagent\*.log` | Older DDPM source; **2.3+ hashes the ST**, so usually skipped | No |
| 6 | Dock Service Tag (live, optional) | WMI `root\dcim\sysman` (Dell Command \| Monitor) | A live device read on supported models; highest confidence | No |

The tool **presence-gates** everything: a Service Tag from a log (4/5/6) is only trusted
when a live signal (2 for monitors, 3 for docks) confirms the device is attached right now.

---

## 1. Laptop identity

- **Where:** WMI classes `Win32_BIOS` (its `SerialNumber` IS the laptop's Service Tag) and
  `Win32_ComputerSystem` (manufacturer/model).
- **Why:** stamps each captured row with the machine that did the capture.
- **Native:**
  ```powershell
  (Get-CimInstance Win32_BIOS).SerialNumber            # laptop Service Tag
  Get-CimInstance Win32_ComputerSystem | Select Manufacturer, Model
  ```

## 2. Monitor Service Tags (WmiMonitorID)

- **Where:** WMI namespace `root\wmi`, class `WmiMonitorID`.
- **How:** the fields come back as `UInt16[]` arrays of character codes; drop zeros and cast
  to `[char]`. Keep only `ManufacturerName = "DEL"` with a non-empty `SerialNumberID`. On
  current Dell panels `SerialNumberID` is the 7-char Service Tag (programmed into the EDID
  `0xFF` descriptor); on some older panels it is a longer factory serial instead.
- **Why:** no install, no admin - Windows already decodes the monitor EDID.
- **Native:**
  ```powershell
  Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID | ForEach-Object {
    $mfg = -join ($_.ManufacturerName | ? {$_} | % {[char]$_})
    $name= -join ($_.UserFriendlyName | ? {$_} | % {[char]$_})
    $st  = -join ($_.SerialNumberID   | ? {$_} | % {[char]$_})
    [pscustomobject]@{ Mfg=$mfg; Model=$name; ServiceTag=$st }
  } | Where-Object { $_.Mfg -eq 'DEL' -and $_.ServiceTag }
  ```

## 3. Dock presence + model (PnP)

- **Where:** Plug-and-Play device tree; Dell's USB vendor ID is `VID_413C`. The dock shows a
  `FriendlyName` like `Dell Dock WD19S` / `Dell Thunderbolt Dock WD22TB4`.
- **Why:** the dock's Service Tag is **not** in any USB descriptor - only the model is. This
  poll proves a dock is connected now and tells us which model to match in the logs.
- **Native:**
  ```powershell
  Get-PnpDevice -PresentOnly |
    Where-Object { $_.InstanceId -match 'VID_413C' -and $_.FriendlyName -match 'Dock' } |
    Select-Object FriendlyName, InstanceId
  ```

## 4. Dock Service Tag - current source (Dell TechHub / DTP logs)

- **Where:** `C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log`
- **How:** Dell TechHub records a JSON line on every dock connect/disconnect, e.g.
  `{"ConnectionStatus":"Connected","DeviceModelNumber":"WD19S","DeviceType":"Dock","ServiceTag":"CRCXCV3",...}`.
  We take the newest "Connected" event whose model matches the dock found in step 3.
- **Why:** this is the authoritative plaintext dock-ST source on current Dell builds.
- **Native:**
  ```powershell
  Select-String 'C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log' `
    -Pattern '"DeviceType":"Dock".*?"ServiceTag":"([A-Z0-9]+)"' |
    ForEach-Object { $_.Matches.Groups[1].Value } | Select-Object -Last 1
  ```

## 5. Dock Service Tag - legacy source (DDPM logs)

- **Where:** `C:\ProgramData\Dell\DDPM.Subagent\*.log` (same JSON shape as #4).
- **Caveat:** **DDPM 2.3+ stores the ST hashed** as `"ServiceTag":"(HASH)...."`. Our regex
  requires a plaintext `[A-Z0-9]` value, so hashed entries are skipped automatically. Older
  DDPM builds logged it in plain text. Kept as a fallback only.
- **Native:** same `Select-String` as #4 against the DDPM path.

## 6. Dock Service Tag - live, optional (Dell Command | Monitor)

- **Where:** WMI namespace `root\dcim\sysman`, installed by **Dell Command | Monitor**.
- **How:** enumerate classes whose name contains `Dock` (e.g. `DCIM_*`) and read a
  `ServiceTag` / `Tag` / `SerialNumber` property. When present this is a *live* device read,
  so we score it highest (95). Absent on many models (then we use #4).
- **Native:**
  ```powershell
  Get-CimClass -Namespace root\dcim\sysman | Where-Object CimClassName -match 'Dock'
  Get-CimInstance -Namespace root\dcim\sysman -ClassName <DockClassName>
  ```

---

## Build-your-own one-liner

A minimal local capture (monitors + current dock), no GUI:

```powershell
# Monitors
$mon = Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID | ForEach-Object {
  $mfg=-join($_.ManufacturerName|?{$_}|%{[char]$_}); $st=-join($_.SerialNumberID|?{$_}|%{[char]$_})
  $nm =-join($_.UserFriendlyName|?{$_}|%{[char]$_})
  if($mfg -eq 'DEL' -and $st){ "Monitor,$nm,$st" }
}
# Current dock model
$dock = (Get-PnpDevice -PresentOnly | ? {$_.InstanceId -match 'VID_413C' -and $_.FriendlyName -match 'Dock'} |
         Select -First 1).FriendlyName
$model = if($dock -match '(WD\d+\w*|TB\d+\w*|UD\d+\w*)'){$Matches[1]}
# Dock ST from TechHub log, matching that model
$dst = Select-String 'C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log' `
        -Pattern "`"DeviceModelNumber`":`"$model`".*?`"ServiceTag`":`"([A-Z0-9]+)`"" |
        Select -Last 1 | % { $_.Matches.Groups[1].Value }
$mon; "Dock,$model,$dst"
```

---

## Doing this officially through Dell / vendor endpoint management

The walk-around tool is for when you don't have (or don't want to wait on) fleet tooling.
If you want an **official, scalable inventory audit**, point the vendor conversation here:

### Dell-native
- **Dell Command | Monitor (DCM)** - installs the `root\dcim\sysman` WMI provider exposing
  `DCIM_*` classes (chassis, asset tag, and on supported docks the dock asset/Service Tag &
  firmware). This is the supported way to read Dell hardware asset data programmatically.
- **Dell Command | Integration Suite for System Center (DCIS)** - extends **Microsoft
  MECM/SCCM** hardware inventory to collect those DCM/`DCIM_*` classes fleet-wide. Look at
  the chassis/asset and dock classes in the MECM hardware inventory after enabling DCIS.
- **Dell Command | Update / Dell Client Management** - already pulls connected **dock**
  model, firmware, and Service Tag for WD/UD/TB docks during update checks; that data can be
  surfaced to MECM/Intune.
- **Dell Display & Peripheral Manager (DDPM) - enterprise/admin deployment** - centrally
  deployable; the same monitor/dock telemetry this tool reads locally.
- **Dell TechDirect + SupportAssist for Business / Dell Asset & Warranty API** - resolve
  Service Tags to asset, purchase, and warranty records, and pull fleet asset reports by ST.
- **Dell KACE (SMA)** - Dell's own agent-based inventory platform if you want a turnkey
  asset system rather than scripts.

### Generic UEM/MDM (run the same reads at scale)
- **Microsoft Intune / MEM** - device **hardware inventory**, plus **Proactive Remediations**
  or platform scripts that run the exact WMI/log reads above on every machine and report
  results (e.g. to Log Analytics). This is the cleanest "no walking" path if the fleet is
  Intune-managed.
- **VMware Workspace ONE**, **ManageEngine**, etc. - same idea via custom inventory/sensors.

### What to actually look at in an audit
- **Monitors:** EDID-based Service Tags are **not** in standard MECM/Intune hardware
  inventory by default - you need DCM, DDPM, or a custom `WmiMonitorID` script (as above).
- **Docks:** look at DCM `DCIM_*` dock classes and/or Dell Command | Update's dock data; in
  MECM that means enabling DCIS and reviewing the Dell dock/asset classes.
- **Reconciliation:** export Service Tags and resolve them against **Dell TechDirect /
  warranty API** for the authoritative asset record.

In short: for a one-off walk, this tool. For an ongoing official audit, **Dell Command |
Monitor feeding MECM via DCIS (or Intune scripts) + Dell TechDirect for warranty/asset
reconciliation** is the vendor-supported direction.
