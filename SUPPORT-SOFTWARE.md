# Required & Supporting Software

This tool reads Service Tags from data Windows and Dell's own software expose. Most of
it is **already on a corporate Dell laptop**. This page explains exactly what each piece
is for, how important it is, and where to get it.

> TL;DR — **Monitors need nothing installed.** **Docks need Dell Display & Peripheral
> Manager (DDPM)** (a free Dell app). Everything else is optional.

You can confirm what's present at any time with the **Preflight** button in the app —
it lists each component, whether it passed, and how to fix a failure.

---

## At a glance

| Software | What it gives us | Importance | Install needed? |
|----------|------------------|------------|-----------------|
| Windows PowerShell 5.1 | Runs the tool | **Required** | No — built into Windows 10/11 |
| Windows WMI (`WmiMonitorID`) | **Monitor** Service Tags | **Required** | No — built into Windows |
| Dell Display & Peripheral Manager (DDPM) | **Dock** Service Tags | **Critical for docks** | **Yes** — free Dell download |
| Dell Command \| Monitor (DCM) | Higher-confidence live dock read | Optional (nice-to-have) | Optional Dell download |

---

## 1. Windows PowerShell 5.1  —  *Required, already installed*

The tool is a single PowerShell script. Windows 10 and 11 ship with PowerShell 5.1, so
there is nothing to install. Launch with:

```powershell
powershell -ExecutionPolicy Bypass -File .\DellPeripheralCapture.ps1
```

**If it fails:** you are likely on a very old OS, or script execution is blocked by
policy. The `-ExecutionPolicy Bypass` switch above handles the common case.

---

## 2. Windows WMI / `WmiMonitorID`  —  *Required for monitors, already installed*

Monitor Service Tags come straight from Windows. Dell burns the Service Tag into each
monitor's EDID, and Windows exposes it through the built-in `WmiMonitorID` WMI class.
**No install, no admin, no Dell software needed for monitors.**

- **Importance:** Critical for monitor capture — but it is part of Windows, so it's
  essentially always available.
- **If Preflight shows it failing:** make sure the *Windows Management Instrumentation*
  service is running. Without it, monitor tags cannot be read.
- **Note on older monitors (e.g. P2217H):** a few older Dell panels store a 12-character
  factory **serial number** in the EDID instead of the 7-character Service Tag. The tool
  flags these (lower confidence + a warning) so the tech can read the sticker and use
  **Edit**. This is a hardware limitation, not a missing-software problem.

---

## 3. Dell Display & Peripheral Manager (DDPM)  —  *Critical for docks*

**This is the one piece you most likely need to install.**

A Dell dock does **not** expose its Service Tag over USB — only its model. The tag is
only available from Dell's own software, which logs a connect/disconnect event (including
the dock's Service Tag) every time a dock is attached. DDPM installs the Dell telemetry
components (Dell TechHub / "DTP") that write those logs, which is what this tool reads.

- **Importance:** **Critical** if you want dock Service Tags. Without it, docks show
  `(waiting for log)` in the app and cannot be captured. Monitors are unaffected.
- **Where to get it:**
  - Short link: **https://www.dell.com/support/ddpm**
  - Product / Drivers & Downloads page:
    https://www.dell.com/support/product-details/en-us/product/dell-display-peripheral-manager/drivers
  - Windows KB / overview:
    https://www.dell.com/support/kbdoc/en-us/000287285/dell-display-and-peripheral-manager-for-windows
  - Marketing/landing page: https://www.dell.com/en-us/lp/ddpm
- **Install:** download, run the installer (no reboot needed), accept defaults. It is a
  standard user-level Dell app.
- **After installing — important:** plug the dock in once and wait ~30-60 seconds. DDPM
  needs to log a fresh "Connected" event before the tool can show that dock's tag. In the
  app you'll see the dock card go from `(waiting for log)` to a green, high-confidence tag.

### Note on DDPM version 2.3 and newer
Newer DDPM builds (2.3+) **hash** the Service Tag inside their *own* `DDPMSubagent` logs
(stored as `(HASH)...`), which is useless for inventory. That is expected — the tool
ignores hashed values and instead reads the **Dell TechHub `DTP.Instrumentation` logs**,
which still record the tag in plain text. A normal DDPM install gives you both, so you do
**not** need to downgrade or do anything special. (For the curious, the tool scans
`C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log` first, then the legacy
`C:\ProgramData\Dell\DDPM.Subagent\*.log`.)

---

## 4. Dell Command | Monitor (DCM)  —  *Optional, nice-to-have*

Dell Command | Monitor adds a WMI provider (`root\dcim\sysman`) that, on some models, can
report the attached dock's Service Tag via a **live device read**. When present and the
model supports it, the tool treats this as the highest-confidence source (95).

- **Importance:** **Optional.** If it's missing or the model doesn't expose a dock class,
  the tool simply falls back to the DDPM/TechHub logs, which work fine. Minor benefit.
- **Where to get it:**
  - Drivers & Downloads page:
    https://www.dell.com/support/product-details/en-us/product/command-monitor/drivers
- **Install:** quick (under a minute), no reboot. Supported on Latitude, OptiPlex,
  Precision, XPS, and tablets running Windows.

---

## Recommended setup for the capture laptop

For the one laptop a technician carries desk-to-desk:

1. Confirm it's a Dell on Windows 10/11 (PowerShell 5.1 + `WmiMonitorID` come for free).
2. **Install DDPM** (Section 3) — this is the must-have for dock tags.
3. *(Optional)* Install Dell Command | Monitor (Section 4) for a live dock read on
   supported models.
4. Launch the tool and click **Preflight** — you want the dock log source and
   `WmiMonitorID` to show **PASS**. DCM showing FAIL is fine (it's optional).
5. Plug into a dock once and confirm the dock card resolves to a green tag.

---

## How to download Dell software (general)

If a link above changes, go to Dell Support and search by name:

- Dell Support home: https://www.dell.com/support/home
- How to download & install Dell drivers/software (KB):
  https://www.dell.com/support/kbdoc/en-us/000183911/how-to-download-and-install-dell-drivers

Search for "Dell Display and Peripheral Manager" or "Dell Command Monitor", choose the
Windows build, download, and run the installer.
