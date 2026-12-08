# Sobel + self-tuning Otsu — Vivado (RTL) → Vitis (bare-metal) flow

Matches `spec/SPEC.md` v1.0 of the repo (same results as `golden/sobel_golden.py`, bit for bit), plus the optional v1.1 Otsu confidence gate (off at power-on, so default behaviour is exactly v1.0). Current hardware VERSION register: **0x5B310102**.

## What was wrong in the files you sent, and what changed

| Item | Before | Now (SPEC) |
|---|---|---|
| T_reg power-on / reset value | 128 | **64** |
| Update after a frame, mode 2 | `T_reg = otsu` | `T_reg = clamp(otsu, 8, 200)` |
| Update after a frame, mode 3 | `(T_reg + otsu) / 2` | `clamp((3*T_reg + otsu) >> 2, 8, 200)` |
| Otsu arithmetic | exact integers | **float32, RNE, same operation order as SPEC §5** (new file `fp32_ops.v`) |
| Mode 0 | `THRESH_USED` = T_reg, `EDGE_COUNT` counted | both read **0** |
| Mode > 3 (e.g. 7) | aliased to mode 3 (2-bit register) | behaves as **mode 0** |
| Manual T | 8-bit, wrapped | signed compare; negative → all edges, > 255 → none |
| `sobel_ref.h` (C reference) | exact-integer Otsu, no clamp, T=128 | SPEC float32 Otsu, clamp, 3:1 smoothing, T=64 |
| `host_test.c` | read an old `sim/vectors` hex format | reads the repo's `hls/tb_data` (all 107 frames, incl. 1080p) |
| `sobel_app.c` | 4 frames | 13 frames: modes 0/1/2/3, invalid mode, reset, 3x3, 256x256, bad size → ERR |
| `VERSION` register | 0x5B310100 | **0x5B310101** (so an old bitstream is detected by the app) |

Unchanged on purpose: the Sobel datapath, line buffers, histogram, AXI-Lite register map, memory windows.

**Limit of this flow:** 256 × 256 pixels max (frames live in on-chip BRAM, no DMA). SPEC allows 1920 × 1080,
which needs the streaming HLS/DMA design. Inside 3..256 the behaviour is identical to the spec.

## Files

| Folder | Add to | Files |
|---|---|---|
| `vivado_sources/` | Vivado project (Design Sources) | `sobel_axi.v` (top), `sobel_pipe.v`, `otsu_engine.v`, **`fp32_ops.v` (new — easy to forget)** |
| `vitis_sources/` | Vitis application `src/` | `sobel_app.c`, `sobel_ref.h`, `sobel_addr.h` (+ optional `make_vitis.py`, `host_test.c`) |
| `sim/` | optional, PC only | Verilator testbenches and vector generators |

## Vivado

1. Replace your 3 old `.v` files with the 4 in `vivado_sources/` (**add `fp32_ops.v`**). Top module of the RTL: `sobel_axi`.
2. Block design: Zynq UltraScale+ MPSoC (apply the AUP-ZU3 board preset), enable **M_AXI_HPM0_FPD**,
   `pl_clk0` = 100 MHz. Right-click the canvas → **Add Module → sobel_axi**. Run *Connection Automation*
   (adds the AXI interconnect and the Processor System Reset; `aclk` ← `pl_clk0`, `aresetn` ← peripheral_aresetn).
3. Address Editor: `sobel_axi/S_AXI` at **0xA000_0000**, range **1M** (if different, edit `sobel_addr.h`).
4. Validate design → Create HDL wrapper → Generate Bitstream.
5. **File → Export → Export Hardware → Include bitstream** → `.xsa`.
6. Check *Report Timing Summary*: WNS ≥ 0 at 100 MHz. If negative, tell me the worst path.

## Vitis (2024.2 used on the lab laptop; 2025.x also fine)

Either run `vitis -s make_vitis.py C:\path\to\design.xsa`, or in the IDE:

1. New Component → **Platform** → your `.xsa` → OS `standalone`, processor `psu_cortexa53_0` → Build.
2. New Component → **Application** → that platform, domain `standalone_psu_cortexa53_0`, empty application.
   Copy `sobel_app.c`, `sobel_ref.h`, `sobel_addr.h` into its `src` folder → Build.
3. Board in JTAG boot mode, USB-UART connected, terminal 115200 8N1. Run the application on Hardware
   (this programs the bitstream from the XSA first).

Expected output: `VERSION = 0x5b310102 …`, one `PASS` line per frame, then `RESULT: ALL PASS (17 frames)` (13 v1.0 frames + 4 gate frames; the app expects VERSION 0x5B310102 and reports a stale bitstream otherwise).
`core not responding` → wrong base address or old bitstream.

## What was checked, and what was not

Checked here (Verilator 5.48 + gcc): RTL vs golden on 133 frames (v1.0; v1.1 below extends this to 161) (all repo vectors up to 256×256, 256×256
extremes, 3×3, 3×256, 256×3, 40 random frames with modes 0–3, 5, 7), every pixel and every register
(`THRESH_USED`, `OTSU_THRESH`, `EDGE_COUNT`, `T_REG`) – 0 mismatches; float32 operators vs numpy on 60 000
random cases – 0 mismatches; `host_test` on all 107 repo frames – ALL PASS; `sobel_app.c` compiled and run against a software model.
**Not checked:** Vivado synthesis/timing, Vitis build, the real board (no Vivado/Vitis/board here).
`make_vitis.py` follows the 2025.x Python API from documentation; if it errors, use the IDE steps above.

## Re-running the simulation (optional)

```
python3 sim/gen_rtl_vectors.py <repo-root>            # writes vec/ and frames.txt
verilator --binary --timing sim/tb_sobel_axi.v vivado_sources/*.v --top-module tb_sobel_axi
./obj_dir/Vtb_sobel_axi                               # expect: RTL TEST: 161 frames, 0 failed -> ALL PASS
gcc -O2 -ffp-contract=off vitis_sources/host_test.c -o host_test && ./host_test <repo-root>/hls/tb_data
```

## Run your own picture (image in -> edge image out)

```
pip install pillow pyserial
python vitis_sources/img2h.py photo.jpg          # -> image_data.h (grayscale, shrunk to <= 256x256)
```
In Vitis: use `sobel_image_app.c` instead of `sobel_app.c`, add `image_data.h` next to it, build, run.
On the PC (terminal closed, same COM port as the board's UART):
```
python vitis_sources/uart2png.py --port COM5     # or: --log capture.txt  (text saved from any serial terminal)
```
You get `<name>_magnitude.png` (gradient strength) and `<name>_edges.png` (black/white edges, threshold self-tuned
by Otsu). A 256x256 image takes about 12 s over the UART. The app also checks every pixel against the C reference.

## v1.1: Otsu confidence gate (VERSION 0x5B310102)
The core now also computes Otsu's separability measure
`eta = sigma_B^2 / sigma_T^2` (0 = no edge/background structure, 1 = perfectly separated)
for every frame, in float32, bit-exact with `sobel_ref.h`.

| Reg | Offset | Meaning |
|---|---|---|
| OTSU_CONF | 0x30 | eta of the last frame, IEEE float bits |
| CONF_MIN | 0x34 | gate level, 0..256 meaning 0..1.0 (power-on 0 = off, v1.0 behaviour) |
| STATUS bit3 | 0x04 | HELD: modes 2/3 kept the old threshold because eta < CONF_MIN/256 |

In modes 2 and 3, T_REG is only updated when `eta >= CONF_MIN/256`. A blank wall, lens cap or
flat noisy frame (eta about 0.66) no longer drags the threshold down; real scenes are about 0.83 to 0.92.
Recommended CONF_MIN = 192 (0.75).

Verification: 161 RTL frames (incl. 28 gate frames) bit-exact vs the Python golden + eta model,
and the C reference matches the same 161 frames. sobel_app.c now runs 17 frames (4 new gate frames).


## What was run on hardware (v1.1)
AUP-ZU3 board, Vivado/Vitis 2024.2, bitstream from `vivado_sources/`: `VERSION = 0x5B310102`, `RESULT: ALL PASS (17 frames)`, 0 pixel errors, 256x256 in 88,787 clock cycles at 100 MHz. Gate test: two blank frames held at eta 0.654, T stayed at 79. The +5.33 ns WNS in the report belongs to the v1.0 build; v1.1 timing was not recorded.
