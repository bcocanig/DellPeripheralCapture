# Dell Peripheral Capture

Capture the **Service Tags** of Dell **docks** and **monitors** by plugging one laptop into
each desk. Auto-detects what's attached, scores each reading, and writes a row to a CSV.
Single PowerShell file, no install, no admin. Built for walking hundreds of desks fast.

![App](images/screenshot-app.png)

## Features

- **Auto-detects** the attached dock and Dell monitors, with model and Service Tag.
- **Presence-gated** — only reports devices plugged in *right now*, never stale ones.
- **Confidence-scored** — every value shows its source and a colored 0–100 score.
- **Editable** — fix or add any tag by hand; your entry wins.
- **Fast desk flow** — sticky building/floor/side, `+1` numbering, Enter to capture.
- **Overwrite on recapture, Undo, history strip** — clean records while you walk.

## Requirements

The tool installs nothing and needs no admin — it only **reads** data Windows and Dell's
own software already expose. On the laptop the tech carries:

| Requirement | Get it | What it normally does | What we read from it (where / how) |
|-------------|--------|-----------------------|------------------------------------|
| Windows 10/11 + PowerShell 5.1 | Built in | Runs the OS | Runs the script |
| Windows WMI (`WmiMonitorID`) | Built in | Exposes monitor EDID over WMI | **Monitor** Service Tags — `Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID` |
| **Dell Display & Peripheral Manager (DDPM)** | [dell.com/support/ddpm](https://www.dell.com/support/ddpm) | Manages Dell monitors/docks; logs every dock connect | **Dock** Service Tags — from its local log `C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log` |
| Dell Command \| Monitor *(optional)* | [Dell Support](https://www.dell.com/support/product-details/en-us/product/command-monitor/drivers) | Exposes Dell hardware over WMI | Live dock read — `Get-CimInstance -Namespace root\dcim\sysman` (a `DCIM_*` dock class) |

> **Monitors need nothing installed. Docks need DDPM** — a dock doesn't report its tag over
> USB, only Dell's software logs it. Without DDPM, monitors still capture but docks can't.
> Click **Preflight** in the app to check what's present and how to fix anything missing.

## Install & run

1. **Download** this repo and extract it (or `git clone`).
2. **Install DDPM** on the laptop (see Requirements) so dock tags work. Plug a dock in once
   afterward and wait ~30–60s so it logs a connect.
3. **Run:**
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\DellPeripheralCapture.ps1
   ```

## Usage

1. Click **Preflight** once to confirm it's ready.
2. Enter your **Tech name** and set **Building / Floor / Side**.
3. Plug into a desk's dock. Wait for the **READY** badge (~5–10s).
4. Type the desk **Number**, press **Enter** (or **CAPTURE / F1**).
5. With **Auto +1** on, the number advances. Unplug, move on, repeat.
6. Mistake? **Undo last**. Wrong tag (e.g. an old monitor)? **Edit** and type the sticker.

## Output

One row per device in `inventory.csv`, next to the tool. Re-capturing a desk overwrites its
old rows. A timestamped log is saved alongside.

![CSV](images/screenshot-csv.png)

## How it finds the tags

| Source | Where (all local to the PC) | How (command / file) | Why it's a good source |
|--------|-----------------------------|----------------------|------------------------|
| Monitor tags | WMI namespace `root\wmi` | `Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID` (decode EDID) | Dell burns the ST into the monitor's EDID; native, no install |
| Dock presence | PnP device tree | `Get-PnpDevice -PresentOnly` where `InstanceId -match 'VID_413C'` | Proves a dock is attached *now* + its model (the gate) |
| Dock tag (current) | Local log file | `C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log` — read newest `"Connected"` line | Authoritative plaintext dock ST on current builds |
| Dock tag (legacy) | Local log file | `C:\ProgramData\Dell\DDPM.Subagent\*.log` | Fallback; DDPM 2.3+ hashes the tag, so skipped |
| Dock tag (live) | WMI `root\dcim\sysman` | `Get-CimInstance -Namespace root\dcim\sysman` (`DCIM_*` dock class) | Live device read — highest confidence when present |
| Laptop's own tag | WMI | `(Get-CimInstance Win32_BIOS).SerialNumber` | Identifies the capturing laptop |

The two **dock-tag log sources are plain local files** that Dell's own software writes on
that PC — this app only **reads** them locally; nothing is sent anywhere. The dock's tag is
**not** in any USB descriptor, so it's matched from the log line whose model equals the dock
PnP found, and only while that dock is physically present.

## Roll your own

Quick native commands to read the same data without this tool:

- Monitors: `Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID`
- Dock present + model: `Get-PnpDevice -PresentOnly | ? InstanceId -match 'VID_413C'`
- Dock tag (TechHub): `Select-String 'C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log' -Pattern '"DeviceType":"Dock".*"ServiceTag":"([A-Z0-9]+)"'`
- Dock tag (DDPM, legacy): `Select-String 'C:\ProgramData\Dell\DDPM.Subagent\*.log' -Pattern '"ServiceTag":"([A-Z0-9]+)"'`
- Dock via DCM: `Get-CimInstance -Namespace root\dcim\sysman -ClassName (Get-CimClass -Namespace root\dcim\sysman | ? CimClassName -match Dock).CimClassName`
- Laptop's own tag: `(Get-CimInstance Win32_BIOS).SerialNumber`

**Fleet scale instead of walking?** Use Dell Command | Monitor feeding Microsoft MECM (via
Dell's Integration Suite) or Intune scripts running these reads, plus Dell TechDirect to
reconcile Service Tags to warranty/asset records.

## Concept designs

Exploratory mockups (not the current UI) from a design pass:

![Console concept](images/concept-console.png)
![Connections concept](images/concept-connections.png)
