"""Tests for the v1.1 Otsu confidence gate (SPEC §5a).

conf_min = 0 must be exactly v1.0; the gate may only change the T_reg handed to
the next frame, never this frame's pixels or registers.
"""
import struct
import sys
from fractions import Fraction
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from golden.sobel_golden import (  # noqa: E402
    State, _int_to_f32, histogram, otsu_eta, sobel_mag, sobel_otsu_frame,
)

GATE = 192   # recommended level, eta >= 0.75


def f32(x) -> float:
    """Round to binary32 (RNE). Fractions are rounded exactly, without a binary64 step."""
    if isinstance(x, Fraction):
        if x == 0:
            return 0.0
        e = x.numerator.bit_length() - x.denominator.bit_length()
        scale = Fraction(2) ** (23 - e)
        m = x * scale
        while m >= 1 << 24:
            m /= 2; scale /= 2
        while m < 1 << 23:
            m *= 2; scale *= 2
        return float(round(m) / scale)          # round() on a Fraction is half-to-even
    return struct.unpack("f", struct.pack("f", x))[0]


def naive_eta(hist):
    """SPEC §5a from scratch: struct-based float32, exact Fraction for float(D)."""
    hist = [int(h) for h in hist]
    n, st = sum(hist), sum(i * h for i, h in enumerate(hist))
    best, w, s = -1.0, 0, 0
    for t in range(256):
        w += hist[t]; s += t * hist[t]
        if w == 0 or w == n:
            continue
        w0, w1 = f32(w), f32(n - w)
        d = f32(f32(f32(s) / w0) - f32(f32(st - s) / w1))
        best = max(best, f32(f32(f32(w0 * w1) * d) * d))
    dtot = n * sum(i * i * h for i, h in enumerate(hist)) - st * st
    return f32(best / f32(Fraction(dtot))) if best > 0 and dtot else 0.0


def scene(rows, cols, rng, contrast=1.0, noise=6):
    """Gradient + bright box + disc + noise (same shape as the rtl_flow test scenes)."""
    y, x = np.mgrid[0:rows, 0:cols]
    v = 40 + 60.0 * x / (cols - 1)
    v[(y > rows // 5) & (y < rows // 2) & (x > cols // 6) & (x < cols // 2)] = 200
    v[((y - rows * 2 // 3) ** 2 + (x - cols * 2 // 3) ** 2) < (min(rows, cols) // 5) ** 2] = 120
    v = v + rng.integers(-noise, noise + 1, size=v.shape)
    return np.clip(v * contrast, 0, 255).astype(np.uint8)


def blank(rows, cols, rng, noise=3):
    """Blank wall / lens cap: flat grey plus a little sensor noise."""
    return np.clip(100 + rng.integers(-noise, noise + 1, (rows, cols)), 0, 255).astype(np.uint8)


def eta_of(img):
    return otsu_eta(histogram(sobel_mag(img)))


# ---------------------------------------------------------------- eta itself
@pytest.mark.parametrize("seed", range(6))
def test_eta_matches_naive(seed):
    rng = np.random.default_rng(seed)
    for img in (scene(40, 50, rng), blank(30, 30, rng), rng.integers(0, 256, (20, 33)).astype(np.uint8)):
        h = histogram(sobel_mag(img))
        assert float(otsu_eta(h)) == naive_eta(h)
        assert 0.0 <= float(otsu_eta(h)) <= 1.0


def test_eta_zero_cases():
    flat = np.full((10, 10), 7, np.uint8)            # one bin only: no valid t
    assert otsu_eta(histogram(sobel_mag(flat))) == 0.0
    assert otsu_eta(np.zeros(256, np.int64)) == 0.0


def test_int_to_f32_single_rounding():
    """Above 2^53, float32(float(D)) can double-round; SPEC §5a wants one RNE rounding."""
    bad = (1 << 60) + (1 << 36) + 1                  # 2^36 rounds to even in binary64, sticky lost
    assert float(_int_to_f32(bad)) == f32(Fraction(bad))
    assert float(np.float32(float(bad))) != f32(Fraction(bad))   # the naive way is wrong here
    rng = np.random.default_rng(3)
    for _ in range(2000):
        v = int(rng.integers(0, 1 << 62)) >> int(rng.integers(0, 62))
        assert float(_int_to_f32(v)) == f32(Fraction(v))


# ---------------------------------------------------------------- gate behaviour
@pytest.mark.parametrize("mode", [0, 1, 2, 3, 7])
def test_gate_off_equals_v10(mode):
    rng = np.random.default_rng(10 + mode)
    st_a = st_b = State()
    for k in range(6):
        img = blank(24, 31, rng) if k % 2 else scene(24, 31, rng, 0.5 + 0.1 * k)
        oa, ia, st_a = sobel_otsu_frame(img, mode, 40, st_a, reset=k == 0)
        ob, ib, st_b = sobel_otsu_frame(img, mode, 40, st_b, reset=k == 0, conf_min=0)
        assert (oa == ob).all() and ia == ib and st_a == st_b


def test_scene_accepted_and_blank_held():
    rng = np.random.default_rng(1)
    img_s, img_b = scene(48, 64, rng), blank(48, 64, rng)
    assert eta_of(img_s) >= 0.75 > eta_of(img_b)

    _, info, st = sobel_otsu_frame(img_s, 2, state=State(), reset=True, conf_min=GATE)
    assert st.t_reg == min(max(info["otsu_thresh"], 8), 200)       # accepted: normal update
    t_scene = st.t_reg
    for mode in (2, 3):
        out_g, info_g, st_g = sobel_otsu_frame(img_b, mode, state=st, conf_min=GATE)
        out_0, info_0, st_0 = sobel_otsu_frame(img_b, mode, state=st)
        assert st_g.t_reg == t_scene != st_0.t_reg                  # held vs. dragged down
        assert (out_g == out_0).all() and info_g == info_0          # this frame is unaffected


def test_held_after_reset_keeps_64():
    rng = np.random.default_rng(2)
    _, _, st = sobel_otsu_frame(blank(20, 20, rng), 3, state=State(t_reg=150), reset=True, conf_min=GATE)
    assert st.t_reg == 64


def test_strict_gate_holds_scene():
    rng = np.random.default_rng(4)
    _, _, st = sobel_otsu_frame(scene(40, 40, rng), 2, state=State(t_reg=99), conf_min=256)
    assert st.t_reg == 99


@pytest.mark.parametrize("mode", [0, 1, 5, 7])
def test_modes_without_update_unaffected(mode):
    rng = np.random.default_rng(5)
    img = blank(30, 30, rng)
    for cm in (0, GATE, 256):
        o, i, st = sobel_otsu_frame(img, mode, 30, State(t_reg=111), conf_min=cm)
        o0, i0, st0 = sobel_otsu_frame(img, mode, 30, State(t_reg=111))
        assert st.t_reg == st0.t_reg == 111 and i == i0 and (o == o0).all()


def test_conf_min_range():
    img = np.zeros((5, 5), np.uint8)
    for bad in (-1, 257):
        with pytest.raises(ValueError):
            sobel_otsu_frame(img, 2, conf_min=bad)
