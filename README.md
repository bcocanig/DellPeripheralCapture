# Dell Peripheral Capture

A portable, single-file PowerShell + WinForms tool for inventorying **Service Tags**
(not serial numbers) of Dell **docks** and **monitors**. A technician plugs one laptop
into each desk, the tool auto-detects what's attached, and each capture writes a row
to a CSV. Built for walking hundreds of desks quickly.

- **No install, no admin.** Single `.ps1`, PowerShell 5.1, runs from a USB stick or share.
- **Presence-gated.** Only reports devices electrically attached *right now*.
- **Confidence-scored.** Every value carries its source + age + a 0-100 score.
- **Tech is final authority.** Any value can be edited or added by hand.

## Documentation

- **[USER-GUIDE.md](USER-GUIDE.md)** - plain-English guide to every feature (start here, non-technical).
- **[SUPPORT-SOFTWARE.md](SUPPORT-SOFTWARE.md)** - required/optional software, why, and official Dell download links.
- **[DATA-SOURCES.md](DATA-SOURCES.md)** - every data source we poll, native commands to build your own, and the Dell/vendor fleet-audit direction.
- **[SPEC.md](SPEC.md)** - the full design contract.

## Requirements / supporting software

Most of this is already on a corporate Dell laptop. **Monitors need nothing installed;
docks need Dell Display & Peripheral Manager.** Full guide with download links and
how-to-fix steps: **[SUPPORT-SOFTWARE.md](SUPPORT-SOFTWARE.md)**.

| Software | Gives us | Importance | Get it |
|----------|----------|------------|--------|
| Windows PowerShell 5.1 | Runs the tool | **Required** | Built into Windows 10/11 |
| Windows WMI (`WmiMonitorID`) | **Monitor** tags | **Required** | Built into Windows |
| **Dell Display & Peripheral Manager (DDPM)** | **Dock** tags | **Critical for docks** | [dell.com/support/ddpm](https://www.dell.com/support/ddpm) · [Drivers & Downloads](https://www.dell.com/support/product-details/en-us/product/dell-display-peripheral-manager/drivers) |
| Dell Command \| Monitor (optional) | Higher-confidence live dock read | Optional | [Drivers & Downloads](https://www.dell.com/support/product-details/en-us/product/command-monitor/drivers) |

After installing DDPM, plug the dock in once (wait ~30-60s) so it logs a connect event —
then the dock's tag appears in the app. Click **Preflight** in the tool to verify what's
present and get fix instructions for anything missing.

## Run

```powershell
powershell -ExecutionPolicy Bypass -File .\DellPeripheralCapture.ps1
```

## How it finds Service Tags

| Device | Source | Notes |
|--------|--------|-------|
| Monitor | `WmiMonitorID.SerialNumberID` (Dell-filtered) | Dell programs the ST into the EDID; native, no install |
| Dock | Dell log files, presence-gated by PnP | Dock ST is not in any USB descriptor |

Dock Service Tags are read from Dell's log files as JSON connect/disconnect events:

1. **Dell TechHub** `C:\ProgramData\Dell\DTP\Logs\DTP.Instrumentation.SubAgent\*.log`
   (authoritative plaintext on current builds)
2. **DDPM** `C:\ProgramData\Dell\DDPM.Subagent\*.log`
   (legacy; DDPM 2.3+ hashes the ST, so those entries are skipped)

Confidence hierarchy (highest wins): Dell Command | Monitor live WMI (95) >
fresh log "Connected" event matching the present dock model (90, scaled down by age) >
PnP-present but no log match yet ("waiting", 20).

See [SPEC.md](SPEC.md) for the full design contract.

## Output

`inventory.csv` (one row per device per capture) and a per-session log, written next
to the script. Neither is committed to the repo.
