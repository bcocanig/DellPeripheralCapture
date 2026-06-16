# Dell Peripheral Capture — v2 Build Spec

Single-file PowerShell 5.1 WinForms tool. No admin, no install, portable.
Goal: one tech, one laptop, walk hundreds of desks, record every monitor + dock
Service Tag into a document, fast.

---

## Core principles (earned the hard way in v1)

1. **Presence-gate everything.** A Service Tag is only reported if a live PnP/WMI
   signal confirms the device is electrically attached *right now*. Log/registry
   data is never trusted on its own — it is matched against present hardware.
2. **Confidence, not blind trust.** Every value carries a source + age + score.
   When sources disagree, the tech sees it.
3. **The tech is the final authority.** Any auto-detected value can be overridden
   or added by hand. A manual edit IS ground truth for that desk.

---

## Data sources & confidence hierarchy

### Dock Service Tag
Dock ST is not in PnP/WMI on most models — it lives in Dell's logs. Order of trust:

| Rank | Source | Confidence | Notes |
|------|--------|-----------|-------|
| 1 | Dell Command \| Monitor WMI (`root\dcim\sysman`) | 95 | live device read, when model exposes it |
| 2 | DDPM log, "Connected" event, model matches present dock, fresh (<10 min) | 90 | primary in practice |
| 3 | DDPM log, model matches, older | 50–85, scaled by age | |
| 4 | PnP says dock present, no log match yet | 20 ("waiting") | just plugged in |

Presence gate: a Dell-VID (413C) PnP device whose **FriendlyName** matches `dock`.
(v1 lesson: generic-driver edge cases exist but DDPM reinstall resolved them — we
do NOT overbuild BRDD/TechHub/EDID fallbacks unless a real desk forces it.)

### Monitor Service Tag
| Rank | Source | Confidence | Notes |
|------|--------|-----------|-------|
| 1 | `WmiMonitorID`, Manufacturer=DEL, valid 7-char ST | 95 | only source we use |

Filter: drop non-Dell, drop blank/`0` ST (internal laptop panel).

### Source comparison (idea #22)
When more than one candidate exists for a device, an expandable panel shows all
candidates and which one won + why.

---

## Desk label (idea #4)

Real format: `AUR 2S 47`, `AUR 3N 100`, `AUR 3N 24OFC`.

Structured **sticky-segment** entry (fastest for floor-by-floor walking):

```
[ Building: AUR ] [ Floor: 1-5 ] [ Side: N / S ] [ Number: ____ ] [ ] Office (OFC)
```

- Building / Floor / Side / Office-toggle **persist** between captures.
- Only the **Number** changes desk-to-desk → one field edit per desk.
- Composed label: `AUR {floor}{side} {number}{"OFC" if office}`  →  `AUR 3N 24OFC`.
- Free-text override box also available; structured fields win unless overridden.
- Validation: floor ∈ 1–5, side ∈ {N,S}, number numeric, building non-empty.

---

## Capture behavior

- **Manual capture is the default and always available** (button + F-key).
- **Auto-capture is a TOGGLE, default OFF** (idea #1 — never trap the tech in auto).
  When ON: write a row automatically once **(a)** the device set has been stable
  for N seconds **and (b)** the desk label is valid **and (c)** it differs from the
  last auto-written desk. No prompts (idea #2). A toast confirms the write.
- **Stability metric** is always computed and shown (small "stable ✓" indicator)
  even when auto-capture is off — usable for future triggers.
- **No undock prompt** (idea #2): going to the next desk takes a second; we don't
  interrupt. Undock simply clears the live panel.

---

## Editable override (idea #15)

- Each device row's **Service Tag** (and Model) is editable inline.
- Tech can **add a device row** by hand (a monitor the tool missed, etc.).
- Edited/added values are marked `Source=Manual`, `Confidence=100`, and are what
  gets written. The tech's eyes beat the sensor.

---

## Validation & warnings (idea #11)

- Dell ST = 7 alphanumeric chars. Any captured/edited ST that fails this shows a
  warning badge on that monitor/dock row.
- Warning is non-blocking (override principle) — it flags, it does not refuse.

---

## Preflight self-test (idea #21)

On launch, a checks panel (green/red):
- DDPM installed / log path present & readable
- Dell Command | Monitor WMI namespace available (optional, for rank-1 dock)
- `WmiMonitorID` query succeeds
- Output document folder writable
- Log file writable

---

## UI (idea #3 — modern readable blocks + debug log box)

Card/block layout, large fonts readable from a few feet:

```
┌ This laptop ────────────────────────────────────────────┐
│ host / host ST / model                                   │
├ Desk ────────────────────────────────────────────────────┤
│ [AUR][3][N][ 24 ][ ]OFC   → AUR 3N 24      stable ✓       │
├ Currently attached ──────────────────────────────────────┤
│ ┌ DOCK ─────────┐  ┌ MONITOR ──────┐  ┌ MONITOR ──────┐  │
│ │ WD19S         │  │ P2719HC        │  │ U2419H         │  │
│ │ CRCXCV3  ●90  │  │ HRMJTS2   ●95  │  │ ABC1234   ●95  │  │  ● = confidence dot
│ │ [edit] ▾src   │  │ [edit] ▾src    │  │ [edit] ▾src    │  │
│ └───────────────┘  └────────────────┘  └────────────────┘  │
│ [ + Add device ]                                          │
├ Actions ─────────────────────────────────────────────────┤
│ [CAPTURE (F1)] [Auto-capture ☐] [Open doc] [Diagnose]    │
├ Debug log ───────────────────────────────────────────────┤
│ 13:22:01 scan: dock WD19S/CRCXCV3 (DDPM, fresh)          │  ← live tail,
│ 13:22:01 monitors: 2 Dell                                │     read-only
└───────────────────────────────────────────────────────────┘
```

- Confidence dot: green ≥90, yellow 50–89, red <50; hover = source + age.
- Debug log box: in-app scrolling tail of the same lines written to the log file.

---

## Output document

CSV append (kept simple — no UUID/atomic/JSON/sync per triage). Columns:

```
Timestamp, DeskLabel, Building, Floor, Side, DeskNumber, IsOffice,
DeviceType, Model, ServiceTag, Confidence, Source, Manual, Warning, Hostname, Tech
```

One row per device per capture.

---

## v2.0 launch feature set

Auto-capture toggle (1) · stability metric (2) · modern blocks + debug log box (3) ·
sticky desk-label builder (4) · confidence per device (10, 20) · ST format
warning (11) · manual override + add device (15) · source-comparison panel (22) ·
preflight self-test (21).

Explicitly OUT (per triage): 5–9, 12–14, 16–19, 23–30.

---

## Two interpretation calls I made (correct me if wrong)

1. **Dock ST still comes from DDPM logs.** You marked #17/#18 "not helpful," but DDPM
   logs are the only practical source of dock ST and you reinstalled DDPM to fix
   exactly this. I read #17/#18 as "don't build redundant *extra* sources," not
   "stop reading DDPM." So: DDPM log = primary dock source, DCM WMI = rank-1 override
   when present (#20). If you truly want DDPM dropped, the dock ST has no source.
2. **Desk entry is a structured sticky-segment builder**, not free typing, because it
   guarantees the `AUR 3N 24OFC` format and is faster floor-by-floor. Free-text
   override still present.
