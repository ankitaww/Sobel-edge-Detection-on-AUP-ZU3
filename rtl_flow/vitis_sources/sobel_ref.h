/* sobel_ref.h - C reference of spec/SPEC.md v1.0 (same maths as golden/sobel_golden.py and the RTL).
 *
 * Used by host_test.c (PC) and sobel_app.c (Vitis, Cortex-A53) as the "expected" result.
 * Float32 note (SPEC section 5): the Otsu search must use binary32 with RNE and NO
 * re-association. Plain gcc does that (there is no multiply-add pair in the loop, so
 * -ffp-contract cannot change anything). Never compile this file with -ffast-math. */
#ifndef SOBEL_REF_H
#define SOBEL_REF_H
#include <stdint.h>
#include <string.h>

#define REF_T_RESET 64
#define REF_T_MIN   8
#define REF_T_MAX   200

typedef struct { int thresh_used, otsu, edges, t_next, held; float eta; } ref_result;

/* SPEC section 5. hist: 256 bins of the INTERIOR magnitudes.
 * v1.1: also returns Otsu's separability eta = best_var / float(N*Q - ST^2) (0 if undefined). */
static inline int ref_otsu_eta(const uint32_t hist[256], float *eta_out)
{
    uint32_t n = 0; uint64_t st = 0;
    for (int i = 0; i < 256; i++) { n += hist[i]; st += (uint64_t)i * hist[i]; }
    float best_var = -1.0f; int best_t = 0;
    uint64_t w = 0, s = 0;
    for (int t = 0; t < 256; t++) {
        w += hist[t]; s += (uint64_t)t * hist[t];
        if (w == 0 || w == n) continue;
        float w0 = (float)w;
        float w1 = (float)(n - w);
        float mb = (float)s / w0;
        float mf = (float)(st - s) / w1;
        float d  = mb - mf;
        float p1 = w0 * w1;
        float p2 = p1 * d;
        float var = p2 * d;                    /* ((w0*w1)*d)*d */
        if (var > best_var) { best_var = var; best_t = t; }
    }
    uint64_t q = 0;
    for (int i = 0; i < 256; i++) q += (uint64_t)i * i * hist[i];
    uint64_t dtot = (uint64_t)n * q - st * st;           /* exact, < 2^49 */
    float eta = 0.0f;
    if (best_var > 0.0f && dtot != 0) eta = best_var / (float)dtot;
    if (eta_out) *eta_out = eta;
    return best_t;
}
static inline int ref_otsu(const uint32_t hist[256]) { return ref_otsu_eta(hist, 0); }

static inline int ref_clamp(int x) { return x < REF_T_MIN ? REF_T_MIN : (x > REF_T_MAX ? REF_T_MAX : x); }

/* One frame. in/out: rows*cols bytes. t_reg = T_reg BEFORE the frame (the caller applies
 * reset_state by passing REF_T_RESET). thr_manual is used in mode 1 only (signed compare). */
/* conf_min: 0..256, gate level CONF_MIN/256 (0 = gate off, the v1.0 behaviour). */
static inline ref_result ref_frame_c(const uint8_t *in, uint8_t *out, int cols, int rows,
                                     int mode, int thr_manual, int t_reg, int conf_min)
{
    ref_result r; uint32_t hist[256]; memset(hist, 0, sizeof hist);
    if (mode < 0 || mode > 3) mode = 0;                         /* SPEC section 7 */
    r.thresh_used = (mode == 0) ? 0 : (mode == 1) ? thr_manual : t_reg;
    r.edges = 0;
    memset(out, 0, (size_t)cols * rows);
    for (int y = 1; y < rows - 1; y++)
        for (int x = 1; x < cols - 1; x++) {
#define P(dy, dx) ((int)in[(y + (dy)) * cols + x + (dx)])
            int gx = (P(-1,1) + 2*P(0,1) + P(1,1)) - (P(-1,-1) + 2*P(0,-1) + P(1,-1));
            int gy = (P(1,-1) + 2*P(1,0) + P(1,1)) - (P(-1,-1) + 2*P(-1,0) + P(-1,1));
#undef P
            int m = (gx < 0 ? -gx : gx) + (gy < 0 ? -gy : gy);
            if (m > 255) m = 255;
            hist[m]++;
            if (mode == 0) out[y * cols + x] = (uint8_t)m;
            else if (m > r.thresh_used) { out[y * cols + x] = 255; r.edges++; }
        }
    r.otsu   = ref_otsu_eta(hist, &r.eta);
    r.held   = (mode == 2 || mode == 3) && !(r.eta >= (float)conf_min / 256.0f);
    r.t_next = r.held     ? t_reg
             : (mode == 2) ? ref_clamp(r.otsu)
             : (mode == 3) ? ref_clamp((3 * t_reg + r.otsu) >> 2)
             : t_reg;
    return r;
}
static inline ref_result ref_frame(const uint8_t *in, uint8_t *out, int cols, int rows,
                                   int mode, int thr_manual, int t_reg)
{ return ref_frame_c(in, out, cols, rows, mode, thr_manual, t_reg, 0); }
#endif
