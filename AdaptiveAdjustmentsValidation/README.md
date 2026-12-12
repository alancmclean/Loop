# Adaptive Adjustments — validation

Offline tools used to test the Adaptive Adjustments layer without testing on a person.
Not part of the app build.

## Simulation (`run.py`)
- Virtual patients: UVA/Padova model via the `simglucose` package (`pip install simglucose`).
- Controller: a simplified Loop-style controller (`controller.py`: exponential insulin model,
  carb entries, retrospective correction, temp basal + 40% automatic bolus, suspend on predicted low).
- World (`world.py`): hidden effects the layer never sees directly — exercise (−45% during/2 h, −20% to 12 h),
  short sleep (+20%), site day 3 (12% less absorption), site failures, illness (+35%), hidden stress (+15%),
  alcohol (−20% delayed), dawn phenomenon, day-to-day noise; carb entries undercounted, 15% of meals
  never entered, unannounced snacks.
- `adaptive.py` mirrors the Swift logic.

Run: `python3 run.py out.json 50 30 --variant v2` (30 days learning, 20 days evaluated).

### Results (6 virtual adults, 20 evaluated days each; plain Loop: TIR 91.6%, <70 3.75%)
| Version | Δ TIR | Δ time <70 | Δ time <54 |
|---|---|---|---|
| Original (delivered insulin, 3 h meal window, weekend signal) | +0.06 | −0.31 | +0.09 |
| v1: insulin activity, 5 h meal exclusion, ≥4 episodes, no weekend signal | +0.63 | −0.39 | −0.13 |
| **v2: v1 + reduce-only priors (exercise, alcohol) — shipped** | **+0.68** | **−0.86** | **−0.24** |
| v3: v2 + outcome feedback tuning — not shipped (noisy factors, no gain) | +0.52 | −0.80 | −0.25 |

## Real-data replay (`parse_health.py`, `analyze_real.py`)
Replays the analysis on an Apple Health export, offline. Findings that changed the design:
- Recent-sensitivity (autosens) measured against scheduled basal was biased upward every day
  (median 1.11, never below 0.9) — it was measuring a settings mismatch. Now compared with the
  person's own 30-day baseline; even then day-to-day values didn't persist (lag-1 correlation −0.3),
  so it is **off by default**.
- Exercise next to meals/boluses means the insulin-based learner rarely sees clean post-exercise
  hours; glucose outcomes still showed more lows after exercise. Hence the reduce-only exercise priors.
- Weekend showed no effect; the weekend signal is removed.

## Round 2: new strategies (person-like world)
World adds habitual rides (~4/week, 8:00 or 16:30, 30–45 min), 15% lower needs 15:00–20:00 daily,
frequent small no-carb correction boluses, and low treatment (16 g) for everyone.
Plain Loop: TIR 91.0%, <70 2.81%, >180 6.2%.

| Version | Δ TIR | Δ <70 | Δ >180 |
|---|---|---|---|
| v2 (round 1 winner) | +0.84 | −0.20 | −0.63 |
| **v5: + post-exercise target 150 + time-of-day profile — default** | **+0.99** | **−0.58** | **−0.41** |
| v4: v5 + workout prep (auto) + stacking guard | +0.56 | −0.79 | +0.23 |
| v5w: v5 with 50–150% limits | +0.74 | −0.76 | +0.02 |
| v4w: v4 with 50–150% limits | +0.51 | −1.00 | +0.49 |

Wider limits cut lows further but raise highs — offered as a setting, not the default.

Real-data replay of the new ideas (`replay_new.py`):
- Habitual-workout prediction: only ~30% of predicted windows were followed by a ride; ~20% of rides
  were predicted → automatic prep is off by default; a "Workout soon" button is provided instead.
- 44% of 4–9 pm lows occurred within 8 h after a ride → post-exercise target is on by default.
- Stacking guard was active before 28% of lows vs 19% of random times (weak) → off by default.

## Round 3: realistic exercise timing (correction)
Earlier rounds let the simulated phone know about a workout the moment it started. On a real phone,
Apple Health receives a workout only when it ends (Strava rides only after upload). Re-run with
realistic visibility (`ex_info`), same world as round 2:

| v5 (post-exercise target + time-of-day profile) | Δ TIR | Δ <70 | Δ >180 |
|---|---|---|---|
| Unrealistic: workout known at start (round 2 number) | +0.99 | −0.58 | −0.41 |
| **Realistic: known 30 min after it ends** | **+0.84** | **−0.32** | −0.53 |
| **Realistic + motion detection (known 10 min in, ~1 false detection/week)** | +0.55 | **−0.51** | −0.04 |

So round 2 overstated the low reduction by about half. Live motion detection recovers most of it,
at the cost of fewer high reductions (false detections, higher target during rides).

Real data (`ride_timing.py`, 124 rides): 41 rides had a low during the ride or within 30 min of the end
(before Health would know), 78 lows came 3–12 h after; 82% of rides started with >2 U of bolus insulin
on board (median 3.5 U, median 76 min after a manual bolus).

Not simulated yet: the 25%/2 h "Workout soon" defaults (round 2 tested 15%/90 min, automatic).

## Round 4: activity without high targets
Realistic exercise timing with motion detection (as round 3), person-like world. Changes vs plain Loop:

| Version | Δ TIR | Δ <70 | Δ >180 |
|---|---|---|---|
| Round 3: targets 150 + time-of-day + motion | +0.55 | −0.51 | −0.04 |
| No targets: 25% less insulin before/during rides, no auto-boluses during, half-size 3 h after | +0.46 | −0.25 | −0.21 |
| **No targets + time-of-day profile (new default in Loop mode)** | **+1.23** | **−0.56** | **−0.67** |

All 6 virtual patients improved time in range with the new default. In OpenAPS mode only the activity
parts run (row 2 is the closest simulated equivalent, but the simulator's controller is Loop-like).

Real data (`rollercoaster.py`): 40% of highs were followed by a low within 5 h, and 25% of lows by a
high within 3 h; insulin in the 2 h after a high was similar whether or not it ended low (~5 U).

## Weekly report
`AdaptiveOverrideReport.swift` (logic) and `WeeklyReportView.swift` (screens). Prototyped first on a real
week with `weekly_report.py` and `stack_check.py` (both take the parsed export folder and an end date).

Finding that shaped it (`stack_check.py`, 4 weeks, 587 manual boluses): manual boluses given above 180 were
followed by a low within 4 h 54% of the time, vs about 33% for other boluses; the median bolus insulin
already active at those corrections was about 9.5 U. That is the main over-correction signal in the report.

Fix found while building it: Loop keeps only 7 days of glucose and insulin on the phone
(`LOOP_LOCAL_CACHE_DURATION_DAYS = 7`), so the "30-day" learning and 60-day day model had been seeing one
week. Older history is now read from Apple Health (`AdaptiveOverrideHealthHistory.swift`).

Never commit health data to this repository.

## Round 5: weighting learned history more heavily (Dec 2026)
Same person-like world and realistic exercise timing with motion detection as round 4; 6 virtual adults,
30 days learning, 20 evaluated. `variants.py`: `now_loop`, `strong_tod`, `strong_all`, `now_oref`, `oref_tod`,
`oref_strong_tod`. Changes vs plain Loop / plain OpenAPS:

| Loop mode | Δ TIR | Δ <70 | Δ <54 | Δ >180 | TIR up |
|---|---|---|---|---|---|
| Current (round 4 default) | +1.23 | −0.56 | −0.04 | −0.67 | 6/6 |
| Time-of-day profile 2× steps, 60–125%, max 130% | +1.35 | −0.58 | +0.01 | −0.77 | 5/6 |
| **Strong: + highs threshold 15%, pattern shrinkage 2, ≥3 episodes — new default** | **+1.84** | −0.43 | −0.02 | **−1.41** | 6/6 |

| OpenAPS mode | Δ TIR | Δ <70 | Δ <54 | Δ >180 | TIR up |
|---|---|---|---|---|---|
| Current: activity adjustments only | +1.02 | −0.01 | −0.01 | −1.01 | 4/6 |
| + time-of-day profile | +1.52 | −0.77 | −0.12 | −0.75 | 4/6 |
| **+ strong time-of-day profile — new default** | **+1.75** | **−0.72** | **−0.21** | −1.03 | 4/6 |

Strong learning roughly doubles the reduction in highs in Loop mode at the cost of a slightly smaller
reduction in lows (still below plain Loop; severe lows unchanged). In OpenAPS mode the time-of-day profile
had been off; turning it on is the larger gain, mainly in lows. Only the time-of-day profile was simulated
with OpenAPS, so other learned patterns stay off in OpenAPS mode.

## Round 6: one dosing strength level with auto-tune (Dec 2026)
`strength.py` (mirrors `Loop/Managers/DosingStrength.swift`). Instead of separate settings for dosing
strategy, partial application, SMB, UAM, max SMB minutes, SMB delivery ratio, Dynamic ISF and the bolus
calculator percentage, one level (1 Gentle … 5 Strong) sets all of them for the algorithm in use.
Auto-tune moves the level once a day: down one after >4% of 3 days below 70 (or >1% below 54), up one
when >12% of 3 days is above 180 with lows under 3% (3 and 7 days), at least 3 days between steps and a
week after a step down. Same person-like world, plain controllers (adaptive layer off), 6 virtual adults,
21 days with the last 14 evaluated. `variants.py`: `loop_s1…5`, `oref_s1…5`, `loop_auto`, `oref_auto`,
`*_auto2` (the shipped thresholds; `strength.py` defaults now match `auto2`).

| Loop | TIR | <70 | <54 | >180 |
|---|---|---|---|---|
| Plain Loop (40% automatic bolus) | 91.4 | 2.03 | 0.13 | 6.5 |
| Level 1 Gentle | 91.0 | 1.59 | 0.10 | 7.4 |
| Level 3 Balanced | 91.6 | 1.91 | 0.13 | 6.5 |
| Level 5 Strong | 91.9 | 2.12 | 0.14 | 6.0 |
| **Auto-tune (from 3)** | 91.6 | **1.73** | 0.12 | 6.7 |

| OpenAPS | TIR | <70 | <54 | >180 |
|---|---|---|---|---|
| Plain OpenAPS (SMB, UAM, Dynamic ISF) | 90.7 | 3.23 | 0.33 | 6.0 |
| Level 1 Gentle (no SMB) | 88.5 | 0.83 | 0.05 | 10.7 |
| Level 3 Balanced | 89.5 | 4.21 | 0.47 | 6.3 |
| Level 5 Strong | 90.3 | 4.35 | 0.50 | 5.3 |
| **Auto-tune (from 3)** | 89.9 | **1.31** | 0.13 | 8.8 |

Levels are ordered as intended in both modes (more strength: fewer highs, more lows). With Loop the spread
is small; with OpenAPS turning SMB off (level 1) is a big step. Auto-tune spread the virtual patients across
levels 1–5 and mainly cut lows (OpenAPS: −60%, severe lows −60%), at the cost of more time above 180.
It can't tell lows caused by dosing from lows caused by exercise or food, so it sometimes steps down when
that doesn't help (patient 6 with OpenAPS kept 2.2% lows at level 1). Short evaluation (14 days, still
settling). Levels 2 and 4 were not run to completion.

### Round 6b: highs first (shipped)
Alan cares most about highs and can treat lows. Auto-tune now steps up when >8% of 3 days is above 180
with lows under 4% (7 days) and no severe lows, at most every 2 days (3 after a step down); it steps
down only for >6% below 70 or >1% below 54, and for ordinary lows never below Balanced (`variants.py`:
`*_autoH`; the "severe lows can go below Balanced" exception was added after this run).

| | TIR | <70 | <54 | >180 |
|---|---|---|---|---|
| Loop, auto-tune (lows first, 6a) | 91.5 | 1.73 | 0.11 | 6.8 |
| **Loop, auto-tune (highs first)** | 91.8 | 1.88 | 0.14 | 6.4 |
| Loop, level 5 fixed | 91.9 | 2.12 | 0.14 | 6.0 |
| OpenAPS, auto-tune (lows first, 6a) | 89.9 | 1.31 | 0.13 | 8.8 |
| **OpenAPS, auto-tune (highs first)** | 89.6 | 4.43 | 0.48 | 6.0 |
| OpenAPS, level 5 fixed | 90.3 | 4.35 | 0.50 | 5.3 |

Highs first undoes the extra time high of 6a. Within 14 days it ended most patients at levels 3–5;
starting at level 5 (Strong) gives the fewest highs.

## Stuck high and the episode breakdown (Dec 2026, not simulated yet)
- **Stuck high** (`AOStuckHighDetector`): above 180 for 2 h+, at least the usual insulin on board for the
  hour (and 2 U), not coming down over 30 min. It can't go through the hourly learner: picked out by high
  glucose with insulin, the learner's "insulin + glucose left above baseline" estimate would always read
  as "needed more". It is judged by what happened next instead: a low within 5 h → 0.85, still above 180
  3 h after it came on (no low) → 1.15, otherwise 1.0; episodes with a meal around them are left out.
  Median, shrunk toward 1.0, nothing below the minimum episodes. Loop mode only. On Alan's earlier data
  (`rollercoaster.py`) 40% of highs were followed by a low within 5 h, so it may well learn a *decrease*.
- **Episode breakdown**: the learner now records every episode it saw and why unusable ones were left
  out (near a meal or bolus, alongside another signal, nothing to compare). Suspected gap: "just woke"
  hours usually fall near breakfast, and "moving around" overlaps them, so it may rarely reach 3 usable
  episodes. The settings screen now shows this on the phone.
