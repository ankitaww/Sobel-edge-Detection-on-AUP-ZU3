/* sobel_image_app.c - bare-metal app: edge-detect YOUR image on the Verilog core.
 *
 *   PC:    python img2h.py photo.jpg            -> image_data.h   (grayscale, max 256x256)
 *   Vitis: replace sobel_app.c by this file, put image_data.h next to it, build, run
 *   PC:    python uart2png.py --port COM5       -> photo_edges.png, photo_magnitude.png
 *
 * The app sends two results over the UART (115200 8N1) as hex text between BEGIN/END markers:
 *   magnitude : the Sobel gradient strength (mode 0)
 *   edges     : black/white edge map with the self-tuned Otsu threshold (mode 2, second pass)
 * Every pixel is also compared with the C reference (CHECK PASS / FAIL). */
#include <stdint.h>
#include "xil_printf.h"
#include "xil_io.h"
#include "sobel_addr.h"
#include "sobel_ref.h"
#include "image_data.h"            /* IMG_COLS, IMG_ROWS, img_data[], IMG_NAME */

#define R_CTRL 0x0000
#define R_STATUS 0x0004
#define R_COLS 0x0008
#define R_ROWS 0x000C
#define R_MODE 0x0010
#define R_THRM 0x0014
#define R_THRU 0x0018
#define R_OTSU 0x001C
#define R_EDGE 0x0020
#define R_VER  0x0028
#define W_IN   0x40000
#define W_OUT  0x80000
#define WR(o, v) Xil_Out32(SOBEL_BASE + (o), (uint32_t)(v))
#define RD(o)    Xil_In32(SOBEL_BASE + (o))

static uint8_t hw[IMG_COLS * IMG_ROWS], sw[IMG_COLS * IMG_ROWS];
static int t_reg = REF_T_RESET;
static int fails = 0;

static int run(int mode, int reset)
{
    const int n = IMG_COLS * IMG_ROWS;
    WR(R_COLS, IMG_COLS); WR(R_ROWS, IMG_ROWS); WR(R_MODE, mode); WR(R_THRM, 64); WR(0x34, 0);   /* CONF_MIN = 0: gate off for still images */
    for (int i = 0; i < n; i++) WR(W_IN + 4 * i, img_data[i]);
    WR(R_CTRL, reset ? 3 : 1);
    uint32_t st;
    do { st = RD(R_STATUS); } while (!(st & 2));
    if (st & 4) { xil_printf("ERROR: size %dx%d rejected (3..256 only)\r\n", IMG_COLS, IMG_ROWS); return -1; }
    if (reset) t_reg = REF_T_RESET;
    for (int i = 0; i < n; i++) hw[i] = (uint8_t)RD(W_OUT + 4 * i);
    ref_result r = ref_frame(img_data, sw, IMG_COLS, IMG_ROWS, mode, 64, t_reg);
    t_reg = r.t_next;
    int bad = 0;
    for (int i = 0; i < n; i++) bad += hw[i] != sw[i];
    int ok = !bad && (int)RD(R_THRU) == r.thresh_used && (int)RD(R_OTSU) == r.otsu && (int)RD(R_EDGE) == r.edges;
    uint32_t eb = RD(0x30), rb; memcpy(&rb, &r.eta, 4);
    ok = ok && eb == rb;
    xil_printf("mode %d: threshold used = %d, otsu = %d, edge pixels = %d, confidence = 0.%03d, check %s\r\n",
               mode, (int)RD(R_THRU), (int)RD(R_OTSU), (int)RD(R_EDGE), (int)(r.eta * 1000.0f), ok ? "PASS" : "FAIL");
    fails += !ok;
    return 0;
}

static void dump(const char *tag)
{
    static const char hexd[] = "0123456789abcdef";
    char line[2 * 64 + 1];
    const int n = IMG_COLS * IMG_ROWS;
    xil_printf("BEGIN %s_%s %d %d\r\n", IMG_NAME, tag, IMG_COLS, IMG_ROWS);
    for (int i = 0; i < n; i += 64) {
        int m = (n - i < 64) ? n - i : 64;
        for (int k = 0; k < m; k++) { line[2*k] = hexd[hw[i+k] >> 4]; line[2*k+1] = hexd[hw[i+k] & 15]; }
        line[2 * m] = 0;
        xil_printf("%s\r\n", line);
    }
    xil_printf("END\r\n");
}

int main(void)
{
    xil_printf("\r\n=== Sobel image run: %s %dx%d ===\r\n", IMG_NAME, IMG_COLS, IMG_ROWS);
    if (RD(R_VER) != 0x5B310102u) { xil_printf("ERROR: core not found (check base address / bitstream)\r\n"); return 1; }

    if (run(0, 1)) return 1;  dump("magnitude");        /* gradient strength */
    if (run(2, 1)) return 1;                            /* pass 1: learn the threshold from this image */
    if (run(2, 0)) return 1;  dump("edges");            /* pass 2: apply it (same as SPEC process_still_auto) */

    xil_printf(fails ? "RESULT: FAIL\r\n" : "RESULT: DONE\r\n");
    return fails != 0;
}
