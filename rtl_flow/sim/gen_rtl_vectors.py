"""Builds sim/vec/*.hex + sim/frames.txt for tb_sobel_axi.v from the repo's golden model.
Run:  python3 gen_rtl_vectors.py <repo-root>"""
import sys, os
import numpy as np
repo = sys.argv[1]
sys.path.insert(0, repo)
from golden.sobel_golden import sobel_otsu_frame, State
from golden.pgm import read_pgm
from golden.sobel_golden import sobel_mag, histogram, T_RESET, otsu_eta   # SPEC v1.1 section 5a


out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "vec")
os.makedirs(out, exist_ok=True)
lines, idx = [], 0

def add(img, mode, thr, reset, state, tag, conf_min=0):
    global idx
    o, info, st = sobel_otsu_frame(img, mode, thr, state, reset)
    eta = otsu_eta(histogram(sobel_mag(img)))
    held = int(mode in (2, 3) and not (eta >= np.float32(conf_min) / np.float32(256.0)))
    if held:
        st = State(t_reg=T_RESET if reset else state.t_reg)
    eta_bits = int(np.array([eta], np.float32).view(np.uint32)[0])
    rows, cols = img.shape
    fi, fo = f"vec/{idx:04d}_in.hex", f"vec/{idx:04d}_exp.hex"
    np.savetxt(os.path.join(out, f"{idx:04d}_in.hex"), img.ravel(), fmt="%02x")
    np.savetxt(os.path.join(out, f"{idx:04d}_exp.hex"), o.ravel(), fmt="%02x")
    lines.append(f"{cols} {rows} {mode} {thr} {int(reset)} {info['thresh_used']} {info['otsu_thresh']} "
                 f"{info['edge_count']} {st.t_reg} {conf_min} {eta_bits} {held} {fi} {fo} {tag.replace(" ", "_")}")
    idx += 1
    return st

# 1) the repo's own vectors (every frame whose size fits the 256x256 core)
cases = [l.split() for l in open(os.path.join(repo, "hls/tb_data/cases.txt")) if not l.startswith("#")]
state = State()
for c in cases:
    seq, frame, inp, exp, mode, thr, reset = c[:7]
    img = read_pgm(os.path.join(repo, "hls/tb_data", inp))
    exp_img = read_pgm(os.path.join(repo, "hls/tb_data", exp))
    rows, cols = img.shape
    if reset == "1": state = State()
    o, info, st2 = sobel_otsu_frame(img, int(mode), int(thr), state, reset == "1")
    assert (o == exp_img).all() and info["thresh_used"] == int(c[7]) and info["otsu_thresh"] == int(c[8]) and info["edge_count"] == int(c[9])
    if rows <= 256 and cols <= 256:
        state = add(img, int(mode), int(thr), reset == "1", state, "repo")
    else:
        state = st2   # frame too large for this core, only track state

# 2) extra directed + random frames for this core (includes 256x256 corner cases)
rng = np.random.default_rng(7)
def scene(rows, cols, contrast=1.0, noise=6, base=40):
    y, x = np.mgrid[0:rows, 0:cols]
    v = base + (60.0 * x / max(cols - 1, 1))
    v[(y > rows // 5) & (y < rows // 2) & (x > cols // 6) & (x < cols // 2)] = 200
    v[((y - rows * 2 // 3) ** 2 + (x - cols * 2 // 3) ** 2) < (min(rows, cols) // 5) ** 2] = 120
    v = v + rng.integers(-noise, noise + 1, size=v.shape)
    return np.clip(v * contrast, 0, 255).astype(np.uint8)

st = State()
st = add(scene(48, 64, 1.0), 3, 0, True, st, "app-like")          # same as the Vitis app
for k in range(1, 4): st = add(scene(48, 64, 0.6 if k % 2 else 1.0), 3, 0, False, st, "app-like")
st = State()
st = add(scene(256, 256, 1.0), 2, 0, True, st, "256x256 auto")
st = add(scene(256, 256, 0.25, noise=2), 2, 0, False, st, "256x256 dark auto")
st = add(scene(256, 256, 1.0), 3, 0, False, st, "256x256 smooth")
st = add(rng.integers(0, 2, (256, 256)).astype(np.uint8) * 255, 1, 128, True, st, "max edges 0/255 noise")
st = add(np.full((256, 256), 77, np.uint8), 2, 0, False, st, "flat (otsu=0)")
st = add(scene(256, 256, 1.0), 0, 0, False, st, "mode 0 magnitude")
st = add(scene(3, 256), 2, 0, True, st, "3x256")
st = add(scene(256, 3), 2, 0, True, st, "256x3")
st = add(scene(3, 3), 3, 0, True, st, "3x3")
for n in range(40):                                                # random fuzz
    rows, cols = int(rng.integers(3, 97)), int(rng.integers(3, 97))
    kind = n % 4
    if kind == 0: img = rng.integers(0, 256, (rows, cols)).astype(np.uint8)
    elif kind == 1: img = scene(rows, cols, float(rng.uniform(0.1, 1.2)), int(rng.integers(0, 20)))
    elif kind == 2: img = (rng.integers(0, 2, (rows, cols)) * int(rng.integers(30, 256))).astype(np.uint8)
    else: img = np.clip(np.cumsum(rng.integers(-20, 21, (rows, cols)), axis=1) + 128, 0, 255).astype(np.uint8)
    reset = n % 5 == 0
    mode = int(rng.choice([0, 1, 2, 2, 3, 3, 3, 5, 7]))
    thr = int(rng.integers(0, 256))
    st = add(img, mode, thr, reset, st, f"fuzz{n}")
# 3) v1.1 confidence gate: CONF_MIN = 192 (eta >= 0.75 required)
st = State()
st = add(scene(64, 48, 1.0), 3, 0, True, st, "gate scene", 192)
st = add(np.clip(100 + rng.integers(-3, 4, (48, 64)), 0, 255).astype(np.uint8), 3, 0, False, st, "gate blank+noise held", 192)
st = add(np.full((48, 64), 90, np.uint8), 2, 0, False, st, "gate flat held", 192)
st = add(scene(64, 48, 0.6), 3, 0, False, st, "gate scene again", 192)
st = add(np.clip(100 + rng.integers(-3, 4, (48, 64)), 0, 255).astype(np.uint8), 2, 0, True, st, "gate held after reset", 192)
st = add(scene(256, 256, 1.0), 2, 0, False, st, "gate 256 strict held", 256)
st = add(scene(64, 48, 1.0), 1, 50, False, st, "gate mode1 never held", 256)
st = add(scene(64, 48, 1.0), 2, 0, False, st, "gate off", 0)
for n in range(20):
    rows, cols = int(rng.integers(3, 80)), int(rng.integers(3, 80))
    img = scene(rows, cols, float(rng.uniform(0.1, 1.2)), int(rng.integers(0, 20))) if n % 2 else \
          np.clip(100 + rng.integers(-5, 6, (rows, cols)), 0, 255).astype(np.uint8)
    st = add(img, int(rng.choice([2, 3])), 0, n % 7 == 0, st, f"gatefuzz{n}", int(rng.integers(0, 257)))
open(os.path.join(os.path.dirname(out), "frames.txt"), "w").write("\n".join(lines) + "\n")
print(idx, "frames")
