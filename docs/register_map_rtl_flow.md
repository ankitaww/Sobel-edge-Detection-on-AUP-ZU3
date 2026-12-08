# Register map — `rtl_flow` Verilog core (`sobel_axi`)

This page is for the **Verilog + bare-metal flow** in [rtl_flow/](../rtl_flow/).
The HLS IP of the PYNQ flow has a different map: see [register_map.md](register_map.md).

Source of truth for the offsets: the address decode in
[rtl_flow/vivado_sources/sobel_axi.v](../rtl_flow/vivado_sources/sobel_axi.v)
(`wreg` / `araddr_r[7:2]` for registers, `addr[19:18]` for the windows). Every
offset below was checked against that file. The C apps define the same
offsets in `sobel_app.c` and `sobel_image_app.c`.

Meaning of the values: [spec/SPEC.md](../spec/SPEC.md) §3–§5, gate §5a (v1.1).

## Address windows

Base address `0xA0000000` (Vivado Address Editor, M_AXI_HPM0_FPD, range 1 MB;
change `rtl_flow/vitis_sources/sobel_addr.h` if you assign another one).

| offset | window | access | layout |
|---|---|---|---|
| `0x00000` | registers | r/w | table below |
| `0x40000` | input image | write only (reads return 0) | one pixel per 32-bit word in bits 7:0, index = (offset − 0x40000) / 4 = y·COLS + x |
| `0x80000` | output image | read only | same layout, bits 31:8 read 0 |

## Registers

| offset | name | access | reset | meaning |
|---|---|---|---|---|
| `0x00` | CTRL | W | – | bit0 START, bit1 RESET_STATE (`T_REG := 64`; with START, i.e. `CTRL = 3`, applied before the frame). Reads 0 |
| `0x04` | STATUS | R | 0 | bit0 BUSY, bit1 DONE (sticky until next START), bit2 ERR (bad size), bit3 HELD (v1.1) |
| `0x08` | COLS | RW | 64 | 3..256 |
| `0x0C` | ROWS | RW | 48 | 3..256 |
| `0x10` | MODE | RW | 2 | 0 magnitude, 1 manual, 2 auto, 3 auto + smoothing; any other value acts as 0 (reads back the raw value) |
| `0x14` | THRESH_MANUAL | RW | 64 | signed int for mode 1 (< 0: all interior pixels are edges, > 255: none) |
| `0x18` | THRESH_USED | R | 0 | T applied to the last frame, sign-extended (0 in mode 0) |
| `0x1C` | OTSU_THRESH | R | 0 | Otsu threshold of the last frame (every mode) |
| `0x20` | EDGE_COUNT | R | 0 | interior pixels output as 255 (0 in mode 0) |
| `0x24` | CYCLES | R | 0 | clocks from START to DONE |
| `0x28` | VERSION | R | `0x5B310102` | v1.0 behaviour + v1.1 gate (v1.0 core was `0x5B310101`) |
| `0x2C` | T_REG | R | 64 | threshold the next auto frame will use |
| `0x30` | OTSU_CONF | R | 0 | v1.1: eta of the last frame as IEEE binary32 bits (0.0..1.0) |
| `0x34` | CONF_MIN | RW | 0 | v1.1: gate level 0..256 = 0..1.0. 0 = gate off (exactly v1.0); 192 (0.75) recommended |

Gate (v1.1, SPEC §5a): in modes 2 and 3 `T_REG` is updated only if
`OTSU_CONF >= CONF_MIN/256`; otherwise it keeps its value and STATUS.HELD = 1.
Modes 0 and 1 never set HELD.

## Behaviour of this core that the SPEC leaves open

* Register writes (except CTRL) are ignored while BUSY = 1. Image writes while
  BUSY corrupt the frame.
* START with COLS/ROWS outside 3..256 sets ERR and DONE without processing.
  Writing a value ≥ 512 to COLS/ROWS stores 0 (always invalid).
* Writing CONF_MIN > 256 stores 256 (SPEC: undefined; the golden model rejects it).
* Only address bits 7:2 select a register, so the 14 registers repeat every
  0x100 bytes inside `0x00000–0x3FFFF`; unused offsets read 0. Bits 19:18 = `11`
  (`0xC0000`) read 0.
