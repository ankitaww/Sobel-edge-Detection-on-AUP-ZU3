# Sobel + self-tuning Otsu — Vivado (RTL) → Vitis (bare-metal) flow

Implements `spec/SPEC.md` bit for bit (same results as `golden/sobel_golden.py`), including the optional
v1.1 Otsu confidence gate (SPEC §5a; off at power-on, so the default behaviour is exactly v1.0).
VERSION register: **0x5B310102**. Register map: [docs/register_map_rtl_flow.md](../docs/register_map_rtl_flow.md).

**Limit of this flow:** 256 × 256 pixels max (frames live in on-chip BRAM, no DMA). SPEC allows 1920 × 1080,
which needs the streaming HLS/DMA design. Inside 3..256 the behaviour is identical to the spec.

## Files

| Folder | Add to | Files |
|---|---|---|
| `vivado_sources/` | Vivado project (Design Sources) | `sobel_axi.v` (top), `sobel_pipe.v`, `otsu_engine.v`, `fp32_ops.v` (all four) |
| `vitis_sources/` | Vitis application `src/` | `sobel_app.c`, `sobel_ref.h`, `sobel_addr.h`; `sobel_image_app.c` + `img2h.py` / `uart2png.py` for your own picture; `make_vitis.py` (scripted build), `host_test.c` (PC check) |
| `sim/` | optional, PC only | Verilator testbenches and vector generators |

## Vivado

1. Add the 4 files in `vivado_sources/` as design sources. Top module of the RTL: `sobel_axi`.
2. Block design: Zynq UltraScale+ MPSoC (apply the AUP-ZU3 board preset), enable **M_AXI_HPM0_FPD**,
   `pl_clk0` = 100 MHz. Right-click the canvas → **Add Module → sobel_axi**. Run *Connection Automation*
   (adds the AXI interconnect and the Processor System Reset; `aclk` ← `pl_clk0`, `aresetn` ← peripheral_aresetn).
3. Address Editor: `sobel_axi/S_AXI` at **0xA000_0000**, range **1M** (if different, edit `sobel_addr.h`).
4. Validate design → Create HDL wrapper → Generate Bitstream.
5. **File → Export → Export Hardware → Include bitstream** → `.xsa`.
6. Check *Report Timing Summary*: WNS ≥ 0 at 100 MHz. If negative, look at the worst path first.

## Vitis (2024.2 used on the lab laptop; 2025.x also fine)

Either run `vitis -s make_vitis.py C:\path\to\design.xsa`, or in the IDE:

1. New Component → **Platform** → your `.xsa` → OS `standalone`, processor `psu_cortexa53_0` → Build.
2. New Component → **Application** → that platform, domain `standalone_psu_cortexa53_0`, empty application.
   Copy `sobel_app.c`, `sobel_ref.h`, `sobel_addr.h` into its `src` folder → Build.
3. Board in JTAG boot mode, USB-UART connected, terminal 115200 8N1. Run the application on Hardware
   (this programs the bitstream from the XSA first).

Expected output: `VERSION = 0x5b310102 …`, one `PASS` line per frame, then `RESULT: ALL PASS (17 frames)` (13 v1.0 frames + 4 gate frames; the app expects VERSION 0x5B310102 and reports a stale bitstream otherwise).
`core not responding` → wrong base address or old bitstream.

## Re-running the simulation (optional)

From the repo root. The testbenches read `frames.txt` / `fp_vectors.txt` from the current folder,
so they run inside `rtl_flow/sim/` (all outputs there are git-ignored):
```
python rtl_flow/sim/gen_rtl_vectors.py .              # writes rtl_flow/sim/vec/ and frames.txt (161 frames)
cd rtl_flow/sim
verilator --binary --timing tb_sobel_axi.v ../vivado_sources/*.v --top-module tb_sobel_axi
./obj_dir/Vtb_sobel_axi                               # expect: RTL TEST: 161 frames, 0 failed -> ALL PASS
python gen_fp_vectors.py                              # fp_vectors.txt (60000 cases)
verilator --binary --timing tb_fp.v ../vivado_sources/fp32_ops.v --top-module tb_fp -Mdir obj_dir_fp
./obj_dir_fp/Vtb_fp                                   # expect: fp vectors: 60000 checked, 0 mismatches -> PASS
cd ../..
gcc -O2 -ffp-contract=off rtl_flow/vitis_sources/host_test.c -o host_test && ./host_test hls/tb_data
```

## Run your own picture (image in -> edge image out)

Run these inside `rtl_flow/vitis_sources/` (`image_data.h` and the PNGs there are git-ignored):
```
pip install pillow pyserial
python img2h.py photo.jpg                        # -> image_data.h (grayscale, shrunk to <= 256x256)
```
In Vitis: use `sobel_image_app.c` instead of `sobel_app.c`, add `image_data.h` next to it, build, run.
On the PC (terminal closed, same COM port as the board's UART):
```
python uart2png.py --port COM5                   # or: --log capture.txt  (text saved from any serial terminal)
```
You get `<name>_magnitude.png` (gradient strength) and `<name>_edges.png` (black/white edges, threshold self-tuned
by Otsu). A 256x256 image takes about 12 s over the UART. The app also checks every pixel against the C reference.

## Otsu confidence gate (v1.1)
The core also computes Otsu's separability measure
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

## Verification status

| what | result |
|---|---|
| RTL vs golden, Verilator 5.48: 161 frames (all repo vectors ≤ 256×256, 3×3, 3×256, 256×3, 256×256 extremes, 40 random frames in modes 0–3/5/7, 28 gate frames), every pixel and register incl. `OTSU_CONF` and HELD | 0 mismatches (run by the flow's author) |
| float32 operators (`tb_fp.v`) vs numpy, 60 000 random cases | 0 mismatches (run by the flow's author) |
| `host_test.c` (`sobel_ref.h`) vs the 107 `hls/tb_data` frames | ALL PASS |
| `sobel_ref.h` vs the 161 RTL frames (eta bits, HELD) | 0 failed |
| AUP-ZU3 board, Vivado/Vitis 2024.2, `sobel_app.c` | `VERSION = 0x5B310102`, `RESULT: ALL PASS (17 frames)`, 0 pixel errors, 256×256 in 88,787 cycles at 100 MHz; gate held two blank frames at eta 0.654, T stayed at 79 |
| v1.1 bitstream timing (the +5.33 ns WNS was the v1.0 build), resource use, power | not recorded yet: TODO(verify-in-vivado) |

`make_vitis.py` follows the Vitis 2025.x Python API; the board run used the IDE steps above with 2024.2.
