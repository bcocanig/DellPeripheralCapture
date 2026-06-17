# Dell Peripheral Capture - User Guide

A plain-English guide to what this tool does and how to use it. No technical background
needed.

---

## What is it?

When you want a record of every Dell **dock** and **monitor** at every desk, you normally
have to crawl under desks reading tiny stickers. This tool does it from the keyboard
instead. A technician carries **one laptop**, plugs it into each desk's dock, and the tool
automatically reads the **Service Tag** (Dell's unique ID) of the dock and the attached
monitors. One click records them. Then on to the next desk.

It writes everything to a simple spreadsheet file (CSV) you can open in Excel.

> **Service Tag vs Serial Number:** A Service Tag is the short Dell ID (usually 7
> characters, like `CRCXCV3`) used for warranty and asset tracking. This tool captures
> **Service Tags**, which is what asset management needs.

---

## The screen, top to bottom

**This laptop** - shows the laptop you're carrying (its name and Service Tag) and a box
for the **Tech name** (whoever is doing the walk). The tech name is saved with every record.

**Desk** - where you tell it which desk you're at:
- **Bldg / Floor / Side / Number** build the desk label, e.g. `AUR 3N 24`.
- **Office (OFC)** tick adds `OFC` for offices, e.g. `AUR 3N 24OFC`.
- **+1** button bumps the number to the next desk.
- **Auto +1 after each capture** advances the number for you automatically.
- A big label on the right shows the desk name as it will be saved.
- A small "stable / settling" note tells you whether the readings have settled.

**Currently attached** - the live view of what's plugged in right now. Each dock or
monitor shows as a card with:
- A **colored bar and dot**: green = high confidence, yellow = okay, red = check it.
- The **model** and the big **Service Tag**.
- A warning line if something looks off (e.g. an old monitor that only reports a serial).
- **Edit** to correct or type in a tag by hand. **Sources** to see where the value came from.
- **+ Add device** lets you add something the tool didn't detect.
- A **READY / SCANNING** badge and a **"next scan in..."** countdown tell you when to trust
  the values. Give it about 5-10 seconds after plugging in.

**Actions**
- **CAPTURE (F1)** - save the current desk and its devices to the spreadsheet.
- **Auto-capture when stable** - optional hands-free mode: it saves automatically once the
  readings settle. (Off by default so you stay in control.)
- **Undo last** - removes the last desk you saved (in case of a mistake).
- **Open CSV** - open the spreadsheet of everything captured.
- **Diagnose** - writes detailed troubleshooting info to the log (for support).
- **Preflight** - checks that everything needed is installed and tells you how to fix
  anything missing.
- **Captured: X desks / Y devices** - your running total.

**History (this run)** - a list of the desks you've captured this session, newest first.

**Debug log** - a live technical log. You can ignore it unless something goes wrong.

---

## How a technician uses it (the rhythm)

1. Open the tool. Click **Preflight** once to confirm it's ready (all green, or follow the
   fix steps it shows).
2. Type your **Tech name** and set the **Building / Floor / Side** for the area you're in.
3. Walk to a desk. Plug the laptop into the dock.
4. Wait until the badge says **READY** (about 5-10 seconds) - the dock and monitors appear.
5. Type the desk **Number** and press **Enter** (or click **CAPTURE**).
6. With **Auto +1** on, the number advances itself. Unplug, move to the next desk, repeat.
7. If you fat-finger a desk, click **Undo last**. If a tag looks wrong, click **Edit** and
   type what's on the sticker - your entry always wins.

That's it. At the end, click **Open CSV** for the full list.

---

## A few helpful behaviors

- **It only shows what's actually plugged in now** - it won't accidentally record a monitor
  from the previous desk.
- **Re-capturing a desk overwrites the old record** - if you scan `AUR 3N 1` twice, the
  second scan replaces the first. No duplicates.
- **Old monitors (like the P2217H)**: a few older Dell monitors don't store a Service Tag in
  a way software can read - they only expose a serial number. The tool flags these in
  yellow/red so you can read the sticker and use **Edit**. (This is a limitation of the old
  monitor, not the tool.)
- **Docks take a few seconds**: a dock's tag appears once Dell's software logs the
  connection - usually within 30-60 seconds of plugging in.

---

## What needs to be installed (and why) - for IT approval

The tool itself installs nothing and needs no admin rights. It only **reads** information
Windows and Dell's own software already expose. For full functionality on the **one laptop
the technician carries**, two things matter:

| Software | Why it's needed | If it's missing |
|----------|-----------------|-----------------|
| Windows (built-in) | Monitor Service Tags come straight from Windows. | Nothing to install. |
| **Dell Display & Peripheral Manager (DDPM)** - free Dell app | A dock does not report its Service Tag over USB; only Dell's software logs it. DDPM provides that. | Monitors still work; **docks can't be captured.** |
| Dell Command \| Monitor (optional) | Slightly more reliable live dock reading on some models. | No real loss; the tool falls back to DDPM's data. |

**Why approve the DDPM install?** It is Dell's own free, signed application for managing
Dell monitors and docks. Installing it on a single inventory laptop lets the team capture
dock Service Tags for the whole fleet without buying or deploying anything else. Without it,
dock asset tracking has to go back to reading stickers by hand.

Full details, official download links, and how-to-fix steps are in
**[SUPPORT-SOFTWARE.md](SUPPORT-SOFTWARE.md)**. The in-app **Preflight** button shows the
same guidance live.

---

## Where the data goes

Everything is saved to **`inventory.csv`** next to the tool - one row per device, openable
in Excel, with the desk label, building/floor/side, device type, model, Service Tag,
confidence, and the tech's name. A timestamped log file is saved alongside it for
troubleshooting. Neither contains anything beyond the asset info described here.
