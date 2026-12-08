/* Base address of the sobel_axi core = the address you gave it in Vivado's Address Editor.
 * Zynq UltraScale+ default for M_AXI_HPM0_FPD is 0xA0000000 (range 1M). If you assigned something
 * else, change it here or compile with -DSOBEL_BASE=0x... */
#ifndef SOBEL_BASE
#define SOBEL_BASE 0xA0000000u
#endif
