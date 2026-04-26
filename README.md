# HnS Anti-Cheat  –  CS 1.6 AMX Mod X Plugin

Anti-cheat for Hide & Seek servers targeting bhop/KZ cheats.  
Detects **AutoBhop**, **scroll/timing scripts**, **strafe helpers**, and **speed hacks**.  
Notifies online admins in chat and logs every detection to `addons/amxmodx/logs/`.

---

## Detection methods

### 1. FOG / JOF  (Frames On Ground / Jump On First-frame)
Every CS 1.6 server frame (~10 ms) the plugin counts how many frames the player
stays on the ground between jumps.

| FOG | Classification |
|-----|----------------|
| 1   | **JOF** – first-frame jump, near-impossible for humans consistently |
| ≤ 2 | Suspicious – counted as "perfect" jump |
| ≥ 3 | Normal – consecutive counter resets |

Flags raised when:
- `consec_perfect ≥ 10` → score +4 (MEDIUM alert)
- `consec_perfect ≥ 20` → score +8 (HIGH alert)
- JOF ratio `> 70 %` of total jumps → score +6

### 2. Timing variance (script detection)
Samples up to 30 jump intervals and computes the standard deviation (σ).

| σ        | Verdict            | Score |
|----------|--------------------|-------|
| < 7 ms   | Script (robotic)   | +12   |
| < 18 ms  | Suspicious timing  | +5    |
| ≥ 18 ms  | Normal             | –     |

Only active when the player is jumping fast enough to be a bhopper.

### 3. Strafe Helper — velocity efficiency
While airborne with A or D held, the plugin measures the actual velocity gain
versus the theoretical maximum for that server-tick and speed.

At 250 u/s the ideal gain is ~3.5 u/frame; strafe helpers stay near 100 % of
this consistently.  Humans average 60–80 %.

| Efficiency | Consecutive | Score  |
|-----------|-------------|--------|
| > 93 %    | ≥ 8         | +3     |
| > 93 %    | ≥ 15        | +7     |

### 4. Yaw-sync score
Optimal strafing requires the mouse to rotate by  `asin(accel·dt / speed)`
per frame.  Strafe helpers apply exactly this rotation every frame.  
The plugin correlates the player's actual Δyaw against the optimal value.  
`avg_sync ≥ 97 %` combined with high efficiency → score +5.

### 5. Speed hack
XY speed measured while on ground.  Above `320 + 60 = 380 u/s` → score +6.

---

## Score / suspicion levels

| Score  | Level    | Chat colour |
|--------|----------|-------------|
| 0–24   | –        | –           |
| 25–54  | LOW      | yellow      |
| 55–89  | MEDIUM   | orange      |
| 90–129 | HIGH     | red         |
| 130+   | CRITICAL | bright red  |

Score **decays** by 3 points every 10 seconds when no new detections fire,
preventing permanent flags on players who had a lucky streak.

---

## Admin commands

| Command        | Description |
|----------------|-------------|
| `say /acstatus`| Table of all suspicious players (admins only) |
| `say /accheck` | Detailed stats for every connected player |

Requires `ADMIN_CHEATS` flag (`d`).

---

## Installation

```
addons/amxmodx/scripting/hns_anticheat.sma   ← compile this
addons/amxmodx/plugins/hns_anticheat.amxx    ← put compiled here
addons/amxmodx/configs/plugins.ini           ← add: hns_anticheat.amxx
```

Optionally copy `configs/hns_anticheat.cfg` and `exec` it from `server.cfg`.

### Dependencies
- AMX Mod X 1.8.3+
- Modules: `engine`, `fakemeta`, `hamsandwich`

---

## AMXBans integration

Every detection writes a line to `addons/amxmodx/logs/`:
```
[AC] PlayerName | STEAM_0:1:12345 | 1.2.3.4 | score:95 level:3 | AutoBhop – FOG:1 consec:21 JOF:18
```
AMXBans can be configured to tail this log and auto-ban on CRITICAL detections.
Direct `amx_ban` integration is planned for v3.0.

---

## Tuning tips

- **Too many false positives?**  Raise `FOG_SUSPICIOUS` to 3, raise `CONSEC_PERFECT_WARN` to 15, and increase `TIMING_STDDEV_SUSPI` to 0.025.
- **Cheaters slipping through?**  Lower `CONSEC_PERFECT_WARN` to 7 or `TIMING_STDDEV_SCRIPT` to 0.005.
- **128-tick server?**  Halve the `fIdeal` constant in `module_strafe()` (each frame is shorter so per-frame gain is smaller).
