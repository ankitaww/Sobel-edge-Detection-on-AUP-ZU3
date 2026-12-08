// fp32_ops.v - small multi-cycle IEEE-754 binary32 operators for the Otsu engine.
//
// SPEC section 5 requires float32 maths with round-to-nearest-even (RNE) on every
// operation, so the hardware matches golden/sobel_golden.py bit for bit. These
// operators implement exactly the cases the Otsu loop needs:
//   * operands are zero or normal numbers (no NaN / Inf / subnormal inputs),
//   * results never overflow or underflow in this application
//     (values stay between ~1e-10 and ~1e14),
//   * fp32_sub only gets NON-NEGATIVE operands (a - b, the result may be negative).
// Every operator: pulse `start` for one clock while idle, `done` pulses for one
// clock when `y` is valid (y stays valid until the next start).
`timescale 1ns/1ps

// ---------------------------------------------------------------------------
// y = a * b      (4 clocks)
// ---------------------------------------------------------------------------
module fp32_mul (
    input  wire        clk,
    input  wire        start,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output reg         done,
    output reg  [31:0] y
);
    function [31:0] pack_rne;            // round to nearest even and pack
        input        sgn;
        input [9:0]  e;
        input [23:0] m;
        input        g, s;
        reg          up;
        reg  [24:0]  mi;
        reg  [9:0]   ee;
        begin
            up = g & (s | m[0]);
            mi = {1'b0, m} + {24'd0, up};
            ee = e;
            if (mi[24]) begin mi = mi >> 1; ee = e + 10'd1; end
            pack_rne = {sgn, ee[7:0], mi[22:0]};
        end
    endfunction

    reg [2:0]  ph = 3'd0;
    reg        sgn, zero;
    reg [9:0]  e, e2;
    reg [23:0] ma, mb, m;
    reg [47:0] p0, p;
    reg        g, s;

    always @(posedge clk) begin
        done <= 1'b0;
        case (ph)
        3'd0: if (start) begin
            sgn  <= a[31] ^ b[31];
            zero <= (a[30:23] == 8'd0) || (b[30:23] == 8'd0);
            e    <= {2'b00, a[30:23]} + {2'b00, b[30:23]} - 10'd127;
            ma   <= {1'b1, a[22:0]};
            mb   <= {1'b1, b[22:0]};
            ph   <= 3'd1;
        end
        3'd1: begin p0 <= ma * mb; ph <= 3'd2; end       // two register stages so the
        3'd2: begin p  <= p0;      ph <= 3'd3; end       // multiplier maps onto DSP48s
        3'd3: begin                                       // normalise (product in [2^46, 2^48))
            if (p[47]) begin m <= p[47:24]; g <= p[23]; s <= |p[22:0]; e2 <= e + 10'd1; end
            else       begin m <= p[46:23]; g <= p[22]; s <= |p[21:0]; e2 <= e;          end
            ph <= 3'd4;
        end
        3'd4: begin
            y    <= zero ? {sgn, 31'd0} : pack_rne(sgn, e2, m, g, s);
            done <= 1'b1;
            ph   <= 3'd0;
        end
        default: ph <= 3'd0;
        endcase
    end
endmodule

// ---------------------------------------------------------------------------
// y = a / b      (about 30 clocks, bit-serial restoring divider; b must be non-zero)
// ---------------------------------------------------------------------------
module fp32_div (
    input  wire        clk,
    input  wire        start,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output reg         done,
    output reg  [31:0] y
);
    function [31:0] pack_rne;
        input        sgn;
        input [9:0]  e;
        input [23:0] m;
        input        g, s;
        reg          up;
        reg  [24:0]  mi;
        reg  [9:0]   ee;
        begin
            up = g & (s | m[0]);
            mi = {1'b0, m} + {24'd0, up};
            ee = e;
            if (mi[24]) begin mi = mi >> 1; ee = e + 10'd1; end
            pack_rne = {sgn, ee[7:0], mi[22:0]};
        end
    endfunction

    reg [1:0]  ph = 2'd0;
    reg        sgn, zero;
    reg [9:0]  e, e2;
    reg [24:0] rem;
    reg [23:0] den;
    reg [25:0] q;
    reg [4:0]  cnt;
    reg [23:0] m;
    reg        g, s;
    wire        ge    = (rem >= {1'b0, den});
    wire [24:0] rem_n = ge ? (rem - {1'b0, den}) : rem;

    always @(posedge clk) begin
        done <= 1'b0;
        case (ph)
        2'd0: if (start) begin
            sgn  <= a[31] ^ b[31];
            zero <= (a[30:23] == 8'd0);
            e    <= {2'b00, a[30:23]} - {2'b00, b[30:23]} + 10'd127;
            rem  <= {2'b01, a[22:0]};                    // 1.mantissa of a
            den  <= {1'b1, b[22:0]};                     // 1.mantissa of b
            q    <= 26'd0;
            cnt  <= 5'd0;
            ph   <= 2'd1;
        end
        2'd1: begin                                       // 26 quotient bits: floor(ma * 2^25 / mb)
            q <= {q[24:0], ge};
            if (cnt == 5'd25) begin rem <= rem_n; ph <= 2'd2; end
            else begin rem <= {rem_n[23:0], 1'b0}; cnt <= cnt + 5'd1; end
        end
        2'd2: begin
            if (q[25]) begin m <= q[25:2]; g <= q[1]; s <= q[0] | (|rem); e2 <= e;          end
            else       begin m <= q[24:1]; g <= q[0]; s <= (|rem);        e2 <= e - 10'd1; end
            ph <= 2'd3;
        end
        2'd3: begin
            y    <= zero ? {sgn, 31'd0} : pack_rne(sgn, e2, m, g, s);
            done <= 1'b1;
            ph   <= 2'd0;
        end
        endcase
    end
endmodule

// ---------------------------------------------------------------------------
// y = a - b   for a >= 0, b >= 0      (5 clocks)
// ---------------------------------------------------------------------------
module fp32_sub (
    input  wire        clk,
    input  wire        start,
    input  wire [31:0] a,
    input  wire [31:0] b,
    output reg         done,
    output reg  [31:0] y
);
    function [31:0] pack_rne;
        input        sgn;
        input [9:0]  e;
        input [23:0] m;
        input        g, s;
        reg          up;
        reg  [24:0]  mi;
        reg  [9:0]   ee;
        begin
            up = g & (s | m[0]);
            mi = {1'b0, m} + {24'd0, up};
            ee = e;
            if (mi[24]) begin mi = mi >> 1; ee = e + 10'd1; end
            pack_rne = {sgn, ee[7:0], mi[22:0]};
        end
    endfunction

    function [4:0] lzc27;                 // leading zeros of a 27-bit value
        input [26:0] v;
        integer k;
        reg found;
        begin
            lzc27 = 5'd27; found = 1'b0;
            for (k = 26; k >= 0; k = k - 1)
                if (!found && v[k]) begin lzc27 = 5'd26 - k[4:0]; found = 1'b1; end
        end
    endfunction

    reg [2:0]  ph = 3'd0;
    wire       lt = (a[30:0] < b[30:0]);              // |a| < |b|
    wire [31:0] xx = lt ? b : a;                      // larger magnitude
    wire [31:0] yy = lt ? a : b;                      // smaller magnitude

    reg        sgn, eq, yzero;
    reg [31:0] xbits;
    reg [7:0]  ex, ey;
    reg [26:0] mx, my, my_s, r;
    reg [9:0]  e2;
    reg [4:0]  lz;
    reg [26:0] rn;

    wire [7:0]  diff  = ex - ey;
    wire [4:0]  dsh   = (diff > 8'd31) ? 5'd31 : diff[4:0];
    wire [53:0] wide  = {my, 27'd0} >> dsh;           // upper 27 = shifted, lower 27 = lost bits

    always @(posedge clk) begin
        done <= 1'b0;
        case (ph)
        3'd0: if (start) begin
            sgn   <= lt;
            eq    <= (a[30:0] == b[30:0]);
            yzero <= (yy[30:23] == 8'd0);
            xbits <= {1'b0, xx[30:0]};
            ex    <= xx[30:23];
            ey    <= yy[30:23];
            mx    <= {1'b1, xx[22:0], 3'b000};
            my    <= {1'b1, yy[22:0], 3'b000};
            ph    <= 3'd1;
        end
        3'd1: begin                                   // align the smaller operand, keep a sticky bit
            my_s <= {wide[53:28], wide[27] | (|wide[26:0])};
            ph   <= 3'd2;
        end
        3'd2: begin                                   // subtract
            r  <= mx - my_s;
            ph <= 3'd3;
        end
        3'd3: begin                                   // normalise
            lz <= lzc27(r);
            rn <= r << lzc27(r);
            e2 <= {2'b00, ex} - {5'd0, lzc27(r)};
            ph <= 3'd4;
        end
        3'd4: begin
            if (eq)         y <= 32'd0;                                   // exact zero -> +0
            else if (yzero) y <= {sgn, xbits[30:0]};                      // x - 0
            else            y <= pack_rne(sgn, e2, rn[26:3], rn[2], |rn[1:0]);
            done <= 1'b1;
            ph   <= 3'd0;
        end
        default: ph <= 3'd0;
        endcase
    end
endmodule
