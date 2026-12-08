/* host_test.c - checks sobel_ref.h against the repo's golden vectors (hls/tb_data).
 * Any gcc (also MinGW / WSL / Linux):
 *     gcc -O2 -ffp-contract=off host_test.c -o host_test
 *     ./host_test <path>/hls/tb_data
 * Expect: "ALL PASS (107 frames)". */
#include <stdio.h>
#include <stdlib.h>
#include "sobel_ref.h"

static uint8_t *read_pgm(const char *path, int *w, int *h)
{
    FILE *f = fopen(path, "rb"); int mx;
    if (!f) return NULL;
    if (fscanf(f, "P5 %d %d %d", w, h, &mx) != 3) { fclose(f); return NULL; }
    fgetc(f);                                            /* single whitespace byte */
    uint8_t *b = malloc((size_t)*w * *h);
    if (fread(b, 1, (size_t)*w * *h, f) != (size_t)*w * *h) { free(b); b = NULL; }
    fclose(f);
    return b;
}

int main(int argc, char **argv)
{
    const char *d = argc > 1 ? argv[1] : "../tb_data";
    char p[512], line[1024], inp[256], exp_[256];
    int seq, frame, mode, thr, reset, tu, to, ed, bad = 0, n = 0, last_seq = -1, t_reg = REF_T_RESET;
    snprintf(p, sizeof p, "%s/cases.txt", d);
    FILE *c = fopen(p, "r");
    if (!c) { printf("cannot open %s\n", p); return 2; }
    while (fgets(line, sizeof line, c)) {
        if (line[0] == '#') continue;
        if (sscanf(line, "%d %d %255s %255s %d %d %d %d %d %d",
                   &seq, &frame, inp, exp_, &mode, &thr, &reset, &tu, &to, &ed) != 10) continue;
        int w, h, w2, h2;
        snprintf(p, sizeof p, "%s/%s", d, inp);  uint8_t *in  = read_pgm(p, &w, &h);
        snprintf(p, sizeof p, "%s/%s", d, exp_); uint8_t *exp = read_pgm(p, &w2, &h2);
        if (!in || !exp || w != w2 || h != h2) { printf("cannot read %s / %s\n", inp, exp_); return 2; }
        uint8_t *out = malloc((size_t)w * h);
        if (reset || seq != last_seq) t_reg = REF_T_RESET;
        last_seq = seq;
        ref_result r = ref_frame(in, out, w, h, mode, thr, t_reg);
        t_reg = r.t_next;
        int ok = !memcmp(out, exp, (size_t)w * h) && r.thresh_used == tu && r.otsu == to && r.edges == ed;
        if (!ok) { bad++; printf("MISMATCH seq %d frame %d (%s) mode %d\n", seq, frame, inp, mode); }
        n++; free(in); free(exp); free(out);
    }
    printf(bad ? "FAILED (%d of %d frames)\n" : "ALL PASS (%d frames)\n", bad ? bad : n, n);
    return bad != 0;
}
