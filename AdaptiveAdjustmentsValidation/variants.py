CAL = {"isf_mult": {"adult#001": 3.0, "adult#004": 1.5, "adult#006": 1.5}}
def v(**kw):
    d = dict(CAL); d.update(kw); return d
VARIANTS = {
    "base": v(),
    "ideal": v(ideal=True, arms=["loop"]),
}
REDUCE_PRIORS = {"exerciseEarly": 0.8, "exerciseLate": 0.9, "alcohol": 0.9}
VARIANTS.update({
    "v1": v(arms=["adaptive"], activity=True, meal_after=300, min_episodes=4, rules={"use_weekend": False}),
    "v2": v(arms=["adaptive"], activity=True, meal_after=300, min_episodes=4, rules={"use_weekend": False}, priors=REDUCE_PRIORS),
    "v3": v(arms=["adaptive"], activity=True, meal_after=300, min_episodes=4, rules={"use_weekend": False}, priors=REDUCE_PRIORS, outcome=True),
})
V2 = dict(activity=True, meal_after=300, min_episodes=4, rules={"use_weekend": False}, priors=REDUCE_PRIORS)
NEW = {"ride_prep", "post_target", "tod", "stack_guard"}
WIDE = {"min_scale": 0.5, "max_scale": 1.5, "abs_min": 0.5, "abs_max": 1.5}
VARIANTS.update({
    "alan": v(alan=True, arms=["loop"]),
    "alan_v2": v(alan=True, arms=["adaptive"], **V2),
    "alan_v4": v(alan=True, arms=["adaptive"], features=NEW, **V2),
    "alan_v4w": v(alan=True, arms=["adaptive"], features=NEW, cfg=WIDE, **V2),
    "smoke": v(alan=True, arms=["adaptive"], features=NEW, cfg=WIDE, **V2),
})
VARIANTS.update({
    "alan_v5": v(alan=True, arms=["adaptive"], features={"post_target", "tod"}, **V2),
    "alan_v5w": v(alan=True, arms=["adaptive"], features={"post_target", "tod"}, cfg=WIDE, **V2),
})
VARIANTS.update({
    "alan_oref": v(alan=True, arms=["loop"], controller="oref"),
    "alan_oref_cons": v(alan=True, arms=["loop"], controller="oref", oref={"dynamic_isf": False, "smb_fraction": 0.3}),
    "alan_oref_v5": v(alan=True, arms=["adaptive"], controller="oref", features={"post_target", "tod"}, **V2),
    "smoke_oref": v(alan=True, arms=["loop"], controller="oref"),
})
VARIANTS.update({
    "alan_v5_end": v(alan=True, arms=["adaptive"], features={"post_target", "tod"}, ex_info="end", **V2),
    "alan_v5_motion": v(alan=True, arms=["adaptive"], features={"post_target", "tod"}, ex_info="motion", **V2),
})
VARIANTS.update({
    # No high targets: scale-only prep (25% less, also shrinks meal boluses), live motion detection,
    # learned exercise factors, no automatic boluses during rides and half-size for 3 h after.
    "alan_activity_noTarget": v(alan=True, arms=["adaptive"], features={"ride_prep", "post_cap"}, ex_info="motion",
                                prep_scale=0.75, no_targets=True, **V2),
})
VARIANTS.update({
    "alan_activity_noTarget_tod": v(alan=True, arms=["adaptive"], features={"ride_prep", "post_cap", "tod"}, ex_info="motion",
                                    prep_scale=0.75, no_targets=True, **V2),
})

# Heavier weighting of learned history (Dec 2026 experiment).
NOW_LOOP = dict(alan=True, arms=["adaptive"], features={"ride_prep", "post_cap", "tod"}, ex_info="motion", prep_scale=0.75, no_targets=True)
NOW_OREF = dict(alan=True, arms=["adaptive"], controller="oref", features={"ride_prep", "post_cap"}, ex_info="motion", prep_scale=0.75, no_targets=True)
TOD_FAST = {"step_down": 0.04, "step_up": 0.03, "hi": 1.25, "lo": 0.6}
TOD_FAST_HIGHS = dict(TOD_FAST, high_th=0.15)
LEARN_STRONG = {"prior": 2.0}
V2_STRONG = dict(V2, min_episodes=3)
VARIANTS.update({
    "now_loop": v(**NOW_LOOP, **V2),
    "strong_tod": v(**NOW_LOOP, tod_kw=TOD_FAST, cfg={"max_scale": 1.3}, **V2),
    "strong_all": v(**NOW_LOOP, tod_kw=TOD_FAST_HIGHS, learn_kw=LEARN_STRONG, cfg={"max_scale": 1.3}, **V2_STRONG),
    "now_oref": v(**NOW_OREF, **V2),
    "oref_tod": v(**dict(NOW_OREF, features={"ride_prep", "post_cap", "tod"}), **V2),
    "oref_strong_tod": v(**dict(NOW_OREF, features={"ride_prep", "post_cap", "tod"}), tod_kw=TOD_FAST, cfg={"max_scale": 1.3}, **V2),
})

# Dosing strength levels and auto-tune (Dec 2026): one control instead of many.
for _lv in range(1, 6):
    VARIANTS[f"loop_s{_lv}"] = v(alan=True, arms=["loop"], strength=_lv)
    VARIANTS[f"oref_s{_lv}"] = v(alan=True, arms=["loop"], controller="oref", strength=_lv)
VARIANTS["loop_auto"] = v(alan=True, arms=["loop"], autopilot=3)
VARIANTS["oref_auto"] = v(alan=True, arms=["loop"], controller="oref", autopilot=3)
# Looser step-up gate: lows under 3% (consensus limit is 4%), highs over 12%.
VARIANTS["loop_auto2"] = v(alan=True, arms=["loop"], autopilot=3, pilot_kw={"low_up": 0.03, "high_up": 0.12})
VARIANTS["oref_auto2"] = v(alan=True, arms=["loop"], controller="oref", autopilot=3, pilot_kw={"low_up": 0.03, "high_up": 0.12})
# Highs first (Dec 2026): floor at Balanced, step down only for 6% lows or 1% below 54,
# step up from 8% highs while lows stay under 4%, quicker steps.
_HF = {"lo": 3, "low_down": 0.06, "very_low_down": 0.01, "low_up": 0.04, "high_up": 0.08, "hold_days": 2, "down_hold_days": 3}
VARIANTS["loop_autoH"] = v(alan=True, arms=["loop"], autopilot=3, pilot_kw=_HF)
VARIANTS["oref_autoH"] = v(alan=True, arms=["loop"], controller="oref", autopilot=3, pilot_kw=_HF)
