/* sobel_app.c - bare-metal Cortex-A53 test for the Verilog Sobel + self-tuning Otsu core.
 *
 * Writes test frames into the core over AXI4-Lite, starts it, reads the result back and compares
 * every pixel and every register with the C reference (sobel_ref.h = SPEC v1.0).
 * Open a serial terminal (115200, 8N1) on the board's UART to see the output.
 * Expected last line:  RESULT: ALL PASS */
#include <stdint.h>
#include "xil_printf.h"
#include "xil_io.h"
#include "sobel_addr.h"
#include "sobel_ref.h"

#define R_CTRL   0x00000
#define R_STATUS 0x00004
#define R_COLS   0x00008
#define R_ROWS   0x0000C
#define R_MODE   0x00010
#define R_THRM   0x00014
#define R_THRU   0x00018
#define R_OTSU   0x0001C
#define R_EDGE   0x00020
#define R_CYC    0x00024
#define R_VER    0x00028
#define R_TREG   0x0002C
#define R_CONF   0x00030
#define R_CMIN   0x00034
#define W_IN     0x40000
#define W_OUT    0x80000
#define VERSION  0x5B310102u

#define WR(o, v) Xil_Out32(SOBEL_BASE + (o), (uint32_t)(v))
#define RD(o)    Xil_In32(SOBEL_BASE + (o))

#define MAXPX (256 * 256)
static uint8_t img[MAXPX], hw[MAXPX], sw[MAXPX];

static uint32_t seed = 1;
static int rnd(int n) { seed = seed * 1664525u + 1013904223u; return (int)((seed >> 16) % (uint32_t)n); }

/* gradient + box + disc + noise; contrast in percent */
static void make_scene(int cols, int rows, int contrast_pct, int noise)
{
    for (int y = 0; y < rows; y++)
        for (int x = 0; x < cols; x++) {
            int v = 40 + (60 * x) / (cols - 1);
            if (y > rows / 5 && y < rows / 2 && x > cols / 6 && x < cols / 2) v = 200;
            int dy = y - rows * 2 / 3, dx = x - cols * 2 / 3, r = (rows < cols ? rows : cols) / 5;
            if (dy * dy + dx * dx < r * r) v = 120;
            v += rnd(2 * noise + 1) - noise;
            v = (v * contrast_pct) / 100;
            img[y * cols + x] = v < 0 ? 0 : v > 255 ? 255 : v;
        }
}

/* flat grey + small sensor noise: a blank wall / lens cap, no real edges */
static void make_blank(int cols, int rows, int noise)
{
    for (int i = 0; i < cols * rows; i++) img[i] = (uint8_t)(100 + rnd(2 * noise + 1) - noise);
}

static int t_reg = REF_T_RESET;       /* mirror of the core's T_REG */
static int conf_min = 0;              /* CONF_MIN written with every frame (0 = gate off) */
static int fails = 0, frames = 0;

/* One frame: load, start, wait, read back, compare with the reference. */
static void run_frame(const char *name, int cols, int rows, int mode, int thr, int reset)
{
    WR(R_COLS, cols); WR(R_ROWS, rows); WR(R_MODE, mode); WR(R_THRM, thr); WR(R_CMIN, conf_min);
    for (int i = 0; i < cols * rows; i++) WR(W_IN + 4 * i, img[i]);

    WR(R_CTRL, reset ? 3 : 1);                    /* bit0 START, bit1 RESET_STATE */
    uint32_t st; int guard = 0;
    do { st = RD(R_STATUS); } while (!(st & 2) && ++guard < 20000000);
    if (reset) t_reg = REF_T_RESET;

    int hw_cycles = (int)RD(R_CYC);
    int thr_used = (int)RD(R_THRU), otsu = (int)RD(R_OTSU), edges = (int)RD(R_EDGE), treg_hw = (int)RD(R_TREG);
    int bad = 0;
    for (int i = 0; i < cols * rows; i++) hw[i] = (uint8_t)RD(W_OUT + 4 * i);

    uint32_t eta_hw = RD(R_CONF), eta_sw;
    ref_result r = ref_frame_c(img, sw, cols, rows, mode, thr, t_reg, conf_min);
    memcpy(&eta_sw, &r.eta, 4);
    int held = (st >> 3) & 1;
    t_reg = r.t_next;
    for (int i = 0; i < cols * rows; i++) if (hw[i] != sw[i]) bad++;
    int ok = (st & 2) && !(st & 4) && !bad && thr_used == r.thresh_used && otsu == r.otsu &&
             edges == r.edges && treg_hw == r.t_next && eta_hw == eta_sw && held == r.held;
    xil_printf("%-26s %3dx%-3d m%d  T=%3d otsu=%3d conf=0.%03d%s edges=%5d next_T=%3d  clk=%6d  px_err=%d  %s\r\n",
               name, cols, rows, mode, thr_used, otsu, (int)(r.eta * 1000.0f), held ? " HELD" : "     ",
               edges, treg_hw, hw_cycles, bad, ok ? "PASS" : "FAIL");
    if (!ok)
        xil_printf("    expected: T=%d otsu=%d edges=%d next_T=%d  status=0x%x\r\n",
                   r.thresh_used, r.otsu, r.edges, r.t_next, (unsigned)st);
    fails += !ok; frames++;
}

int main(void)
{
    xil_printf("\r\n=== Sobel + self-tuning Otsu : hardware test (SPEC v1.0 + v1.1 confidence gate) ===\r\n");
    uint32_t ver = RD(R_VER);
    xil_printf("VERSION = 0x%08x (expect 0x%08x), base = 0x%08x\r\n", ver, VERSION, (unsigned)SOBEL_BASE);
    if (ver != VERSION) {
        xil_printf("FAIL: core not responding. Check the Address Editor / sobel_addr.h, and that the bitstream is loaded.\r\n");
        return 1;
    }

    /* reset_state: T_REG must be 64 */
    WR(R_CTRL, 2);
    if ((int)RD(R_TREG) != REF_T_RESET) { xil_printf("FAIL: T_REG after reset = %d, expected 64\r\n", (int)RD(R_TREG)); fails++; }
    t_reg = REF_T_RESET;

    /* 1. the self-tuning loop: mode 3, contrast alternates 100% / 60% (first frame resets T_REG to 64) */
    for (int k = 0; k < 4; k++) {
        make_scene(64, 48, k % 2 ? 60 : 100, 6);
        run_frame("auto+smooth (mode 3)", 64, 48, 3, 0, k == 0);
    }
    /* 2. mode 2 on a very dark scene -> clamp to 8 .. 200 */
    make_scene(64, 48, 8, 1);
    run_frame("auto dark (mode 2)", 64, 48, 2, 0, 1);
    run_frame("auto dark again", 64, 48, 2, 0, 0);
    /* 3. other modes */
    make_scene(64, 48, 100, 6);
    run_frame("magnitude (mode 0)", 64, 48, 0, 0, 0);
    run_frame("manual T=50 (mode 1)", 64, 48, 1, 50, 0);
    run_frame("manual T=255 (mode 1)", 64, 48, 1, 255, 0);
    run_frame("invalid mode 7 = mode 0", 64, 48, 7, 99, 0);
    /* 4. size limits */
    make_scene(3, 3, 100, 20);
    run_frame("smallest frame", 3, 3, 2, 0, 1);
    make_scene(256, 256, 100, 6);
    run_frame("largest frame (mode 2)", 256, 256, 2, 0, 1);
    run_frame("largest frame (mode 3)", 256, 256, 3, 0, 0);

    /* 6. v1.1 confidence gate, CONF_MIN = 192 (threshold only updated when eta >= 0.75):
     *    scene -> blank wall (low confidence: T held) -> scene again */
    conf_min = 192;
    make_scene(64, 48, 100, 6);
    run_frame("gate: scene", 64, 48, 3, 0, 1);
    make_blank(64, 48, 3);
    run_frame("gate: blank wall (held)", 64, 48, 3, 0, 0);
    run_frame("gate: blank, mode 2 (held)", 64, 48, 2, 0, 0);
    make_scene(64, 48, 60, 6);
    run_frame("gate: scene again", 64, 48, 3, 0, 0);
    conf_min = 0;

    /* 5. size outside 3..256 must set ERR and not hang */
    WR(R_COLS, 2); WR(R_ROWS, 10); WR(R_CTRL, 1);
    uint32_t st = RD(R_STATUS);
    if (!(st & 4) || !(st & 2)) { xil_printf("FAIL: bad size not reported (STATUS=0x%x)\r\n", (unsigned)st); fails++; }
    else xil_printf("bad size (cols=2)          ERR flag set                                              PASS\r\n");

    xil_printf("\r\n");
    if (fails) xil_printf("RESULT: FAIL (%d problems in %d frames)\r\n", fails, frames);
    else       xil_printf("RESULT: ALL PASS (%d frames)\r\n", frames);
    return fails != 0;
}
