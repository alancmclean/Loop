"""Dosing strength levels (1 gentle ... 5 strong) and the auto-tune rule.

Mirrors Loop/Managers/DosingStrength.swift. One level sets every aggressiveness knob for
whichever algorithm is running, so the person picks (or lets Loop pick) one thing.
"""
from controller import LoopController

# Loop: glucose-based partial application of the automatic bolus (near target, at 200 mg/dL).
LOOP_PAF = {1: (0.15, 0.30), 2: (0.20, 0.45), 3: (0.25, 0.60), 4: (0.30, 0.75), 5: (0.35, 0.90)}
# OpenAPS: SMB on/off, UAM, share of insulinReq given as an SMB, SMB cap (minutes of basal), Dynamic ISF.
OREF = {
    1: dict(smb=False, uam=False, smb_fraction=0.5, smb_basal_minutes=30, dynamic_isf=False),
    2: dict(smb=True, uam=False, smb_fraction=0.4, smb_basal_minutes=30, dynamic_isf=False),
    3: dict(smb=True, uam=True, smb_fraction=0.5, smb_basal_minutes=30, dynamic_isf=False),
    4: dict(smb=True, uam=True, smb_fraction=0.6, smb_basal_minutes=60, dynamic_isf=True, adjustment_factor=0.8),
    5: dict(smb=True, uam=True, smb_fraction=0.7, smb_basal_minutes=90, dynamic_isf=True, adjustment_factor=1.0),
}


def apply(ctl, level):
    if isinstance(ctl, LoopController):
        ctl.paf = LOOP_PAF[level]
    else:
        for k, v in OREF[level].items():
            setattr(ctl, {"smb_basal_minutes": "smb_minutes", "dynamic_isf": "dynamic", "adjustment_factor": "af"}.get(k, k), v)


DAY = 1440


class Autopilot:
    """Once a day, highs first: step up while highs persist; step down only for heavy lows; floor at 3."""

    def __init__(self, level, lo=3, hi=5, low_down=0.06, very_low_down=0.01, low_up=0.04, high_up=0.08, hold_days=2, down_hold_days=3):
        self.level, self.lo, self.hi = level, lo, hi
        self.low_down, self.very_low_down, self.low_up, self.high_up = low_down, very_low_down, low_up, high_up
        self.hold_days = hold_days
        self.down_hold_days = down_hold_days
        self.last_change = -10 ** 9
        self.last_down = -10 ** 9

    @staticmethod
    def _stats(cgm, t, days):
        xs = [g for tt, g in cgm if tt > t - days * DAY]
        if len(xs) < days * 288 * 0.7:
            return None
        n = len(xs)
        return dict(low=sum(g < 70 for g in xs) / n, vlow=sum(g < 54 for g in xs) / n, high=sum(g > 180 for g in xs) / n)

    def daily(self, t, cgm):
        s3, s7 = self._stats(cgm, t, 3), self._stats(cgm, t, 7)
        if s3 is None:
            return self.level
        # Down: lows over the last 3 days above the consensus limits. Two days apart at most.
        if (s3["low"] > self.low_down or s3["vlow"] > self.very_low_down) and t - self.last_change >= 2 * DAY:
            if self.level > (1 if s3["vlow"] > self.very_low_down else self.lo):
                self.level -= 1; self.last_change = self.last_down = t
            return self.level
        # Up: highs persist, lows rare over 3 and 7 days, no recent step down.
        if s7 is not None and s3["high"] > self.high_up and s3["low"] < self.low_up * 1.25 and s7["low"] < self.low_up \
                and s3["vlow"] < 0.005 and t - self.last_change >= self.hold_days * DAY and t - self.last_down >= self.down_hold_days * DAY:
            if self.level < self.hi:
                self.level += 1; self.last_change = t
        return self.level
