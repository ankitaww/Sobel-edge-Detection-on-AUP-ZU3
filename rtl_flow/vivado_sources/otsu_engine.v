// otsu_engine.v - Otsu threshold search, float32, bit-exact with SPEC section 5
//                 (golden/sobel_golden.py::otsu_threshold).
//
// For every t = 0..254 (t = 255 is always skipped because W == N there):
//     W += h[t];  S += t*h[t]
//     skip if W == 0 or W == N
//     w0 = float(W)            w1 = float(N-W)
//     mB = float(S)/w0         mF = float(ST-S)/w1
//     d  = mB - mF             var = ((w0*w1)*d)*d          (every op: binary32, RNE)
//     if var > best_var: best_var = var, best_t = t         (strict >, lowest t wins ties)
// Result: best_t, or 0 if no t was valid.
//
// CONFIDENCE (v1.1 addition): Otsu's separability measure
//     eta = sigma_B^2 / sigma_T^2   (0 = no two-class structure, 1 = perfectly separated)
// In integer counts: eta = best_var / D,  D = N*Q - ST^2,  Q = sum i^2 * h[i]  (D < 2^49, exact integer)
//     fD  = float(D)        (round to nearest even)
//     eta = best_var / fD   (binary32 RNE);  eta = 0 when no t was valid, D == 0 or best_var == 0
// The divide reuses the Otsu divider, ~45 extra clocks per frame.
//
// All integers are < 2^24 (N <= 65536 interior pixels, S <= 255*N), so every
// int->float conversion is exact. The operators live in fp32_ops.v and take a few
// to ~30 clocks each, so one threshold step needs ~100 clocks: the whole search
// is ~25 000 clocks (0.25 ms at 100 MHz) - negligible next to the frame itself.
`timescale 1ns/1ps
module otsu_engine (
    input  wire        clk,
    input  wire        rst_n,       // synchronous, active low
    input  wire        start,       // 1-cycle pulse while idle
    input  wire [16:0] n_total,     // N = number of counted pixels (<= 64516)
    input  wire [23:0] sum_all,     // ST = sum of all counted magnitudes (< 2^24)
    output wire [7:0]  h_raddr,     // histogram bin to read (asynchronous read)
    input  wire [15:0] h_rdata,     // h[h_raddr]
    output reg  [7:0]  t_out,       // result, valid when done pulses
    output reg  [31:0] eta_out,     // separability (binary32), valid when done pulses
    output reg         busy,
    output reg         done         // 1-cycle pulse
);
    // exact conversion of an unsigned integer < 2^24 to binary32
    function [31:0] i2f;
        input [23:0] v;
        integer k;
        reg [4:0]  p;
        reg [23:0] m;
        begin
            p = 5'd0;
            for (k = 0; k < 24; k = k + 1) if (v[k]) p = k[4:0];
            m = v << (5'd23 - p);
            i2f = (v == 24'd0) ? 32'd0 : {1'b0, 8'd127 + {3'd0, p}, m[22:0]};
        end
    endfunction

    localparam [4:0] S_IDLE = 5'd0,  S_BIN  = 5'd1,  S_CHK  = 5'd2,  S_CVT  = 5'd3,
                     S_DIV1 = 5'd4,  S_DIV1W= 5'd5,  S_DIV2 = 5'd6,  S_DIV2W= 5'd7,
                     S_SUB  = 5'd8,  S_SUBW = 5'd9,  S_MUL1 = 5'd10, S_MUL1W= 5'd11,
                     S_MUL2 = 5'd12, S_MUL2W= 5'd13, S_MUL3 = 5'd14, S_MUL3W= 5'd15,
                     S_CMP  = 5'd16, S_NEXT = 5'd17,
                     S_L255 = 5'd18, S_E1   = 5'd19, S_E2   = 5'd20, S_E3   = 5'd21,
                     S_E4   = 5'd22, S_E5   = 5'd23, S_EDIV = 5'd24, S_EDIVW= 5'd25;

    // RNE conversion of an unsigned integer < 2^49 to binary32
    function [31:0] u49_to_f;
        input [48:0] v;
        integer k;
        reg [5:0]  p;
        reg [48:0] sh;
        reg [24:0] mi;
        reg        g, s;
        reg [8:0]  ex;
        begin
            p = 6'd0;
            for (k = 0; k < 49; k = k + 1) if (v[k]) p = k[5:0];
            if (p <= 6'd23) begin
                sh = v << (6'd23 - p); g = 1'b0; s = 1'b0;
            end else begin
                sh = v >> (p - 6'd23);
                g  = v[p - 6'd24];
                s  = |(v & ((49'd1 << (p - 6'd24)) - 49'd1));
            end
            mi = {1'b0, sh[23:0]} + {24'd0, g & (s | sh[0])};
            ex = 9'd127 + {3'd0, p};
            if (mi[24]) begin mi = mi >> 1; ex = ex + 9'd1; end
            u49_to_f = (v == 49'd0) ? 32'd0 : {1'b0, ex[7:0], mi[22:0]};
        end
    endfunction

    reg [4:0]  st;
    reg [7:0]  t;
    assign h_raddr = t;

    reg [16:0] wB, wF;
    reg [23:0] sB, sF;
    wire [23:0] bin_prod = t * h_rdata;           // t * h[t]
    wire [15:0] t_sq     = t * t;
    wire [31:0] bin_q    = t_sq * h_rdata;        // t^2 * h[t]  (sum < 2^32)
    reg  [31:0] q_acc;
    reg  [48:0] prod_nq, prod_ss, d_int;
    reg  [31:0] f_d_tot;

    // float registers
    reg [31:0] f_w0, f_w1, f_s0, f_s1, f_mb, f_mf, f_d, f_p1, f_p2, f_var;
    reg [31:0] best_var;
    reg [7:0]  best_t;
    reg        have_best;

    // operators: one divider, one subtractor, one multiplier
    reg  [31:0] div_a, div_b, mul_a, mul_b;
    wire [31:0] div_y, sub_y, mul_y;
    wire        div_done, sub_done, mul_done;
    wire div_go = (st == S_DIV1) || (st == S_DIV2) || (st == S_EDIV);
    wire mul_go = (st == S_MUL1) || (st == S_MUL2) || (st == S_MUL3);
    wire sub_go = (st == S_SUB);
    fp32_div u_div (.clk(clk), .start(div_go), .a(div_a),  .b(div_b),  .done(div_done), .y(div_y));
    fp32_mul u_mul (.clk(clk), .start(mul_go), .a(mul_a),  .b(mul_b),  .done(mul_done), .y(mul_y));
    fp32_sub u_sub (.clk(clk), .start(sub_go), .a(f_mb),   .b(f_mf),   .done(sub_done), .y(sub_y));

    always @(posedge clk) begin
        done <= 1'b0;
        if (!rst_n) begin
            st <= S_IDLE; busy <= 1'b0; t_out <= 8'd0; t <= 8'd0;
            wB <= 17'd0; wF <= 17'd0; sB <= 24'd0; sF <= 24'd0;
            have_best <= 1'b0; best_t <= 8'd0; best_var <= 32'd0;
            q_acc <= 32'd0; eta_out <= 32'd0;
        end else begin
            case (st)
            S_IDLE: if (start) begin
                t <= 8'd0; wB <= 17'd0; sB <= 24'd0; q_acc <= 32'd0;
                have_best <= 1'b0; best_t <= 8'd0; best_var <= 32'd0;
                busy <= 1'b1; st <= S_BIN;
            end
            S_BIN: begin                           // add bin t to class B
                wB <= wB + {1'b0, h_rdata};
                sB <= sB + bin_prod;
                q_acc <= q_acc + bin_q;
                st <= S_CHK;
            end
            S_CHK: begin
                if (wB == 17'd0 || wB == n_total) st <= S_NEXT;      // one class empty: skip
                else begin
                    wF <= n_total - wB;
                    sF <= sum_all - sB;
                    st <= S_CVT;
                end
            end
            S_CVT: begin
                f_w0 <= i2f({7'd0, wB});  f_w1 <= i2f({7'd0, wF});
                f_s0 <= i2f(sB);          f_s1 <= i2f(sF);
                st <= S_DIV1;
                div_a <= i2f(sB);  div_b <= i2f({7'd0, wB});
            end
            S_DIV1:  st <= S_DIV1W;                                    // start pulse is div_go
            S_DIV1W: if (div_done) begin
                f_mb  <= div_y;
                div_a <= f_s1;  div_b <= f_w1;
                st    <= S_DIV2;
            end
            S_DIV2:  st <= S_DIV2W;
            S_DIV2W: if (div_done) begin f_mf <= div_y; st <= S_SUB; end
            S_SUB:   st <= S_SUBW;
            S_SUBW:  if (sub_done) begin
                f_d   <= sub_y;
                mul_a <= f_w0;  mul_b <= f_w1;
                st    <= S_MUL1;
            end
            S_MUL1:  st <= S_MUL1W;
            S_MUL1W: if (mul_done) begin
                f_p1  <= mul_y;
                mul_a <= mul_y; mul_b <= f_d;
                st    <= S_MUL2;
            end
            S_MUL2:  st <= S_MUL2W;
            S_MUL2W: if (mul_done) begin
                f_p2  <= mul_y;
                mul_a <= mul_y; mul_b <= f_d;
                st    <= S_MUL3;
            end
            S_MUL3:  st <= S_MUL3W;
            S_MUL3W: if (mul_done) begin f_var <= mul_y; st <= S_CMP; end
            S_CMP: begin
                // var >= +0, so the bit patterns compare like the numbers (strict >)
                if (!have_best || f_var > best_var) begin
                    best_var <= f_var; best_t <= t; have_best <= 1'b1;
                end
                st <= S_NEXT;
            end
            S_NEXT: begin
                if (t == 8'd254) begin
                    t_out <= have_best ? best_t : 8'd0;
                    t <= 8'd255; st <= S_L255;              // bin 255 still needed for Q
                end else begin
                    t <= t + 8'd1; st <= S_BIN;
                end
            end
            S_L255: begin q_acc <= q_acc + bin_q; st <= S_E1; end
            S_E1: begin
                prod_nq <= n_total * q_acc;                 // N*Q    < 2^49
                prod_ss <= sum_all * sum_all;               // ST^2   < 2^48
                st <= S_E2;
            end
            S_E2: begin d_int <= prod_nq - prod_ss; st <= S_E3; end   // >= 0 (Cauchy-Schwarz)
            S_E3: begin f_d_tot <= u49_to_f(d_int); st <= S_E4; end
            S_E4: begin
                if (!have_best || d_int == 49'd0 || best_var == 32'd0) begin
                    eta_out <= 32'd0;
                    busy <= 1'b0; done <= 1'b1; st <= S_IDLE;
                end else begin
                    div_a <= best_var; div_b <= f_d_tot; st <= S_E5;
                end
            end
            S_E5:    st <= S_EDIV;
            S_EDIV:  st <= S_EDIVW;
            S_EDIVW: if (div_done) begin
                eta_out <= div_y;
                busy <= 1'b0; done <= 1'b1; st <= S_IDLE;
            end
            default: st <= S_IDLE;
            endcase
        end
    end
endmodule
