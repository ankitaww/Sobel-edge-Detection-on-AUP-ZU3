// sobel_pipe.v - streaming datapath: 1 pixel per clock in, 1 pixel per clock out.
//
//   in_data -> 2 line buffers -> 3x3 window -> Sobel |gx|+|gy| (clamped to 255)
//           -> threshold / histogram / sums -> out_data
//
// Order of work (n = index of the input pixel, W = columns):
//   * the window centre is pixel n-W-1, so the first W+1 inputs give no output;
//   * the caller therefore sends W*H real pixels followed by W+1 dummy pixels
//     (flush), and gets back exactly W*H outputs, in raster order;
//   * border pixels (first/last row/column) always output 0 and are not counted.
//
// Output value:  mode 0 = magnitude,  mode 1..3 = 255 if magnitude > thresh else 0
// (strict >, thresh is a SIGNED 10-bit value so a negative T makes every interior
// pixel an edge, as in SPEC section 7). In mode 0 the edge counter stays 0.
// The histogram (256 bins of the interior magnitudes), the number of counted
// pixels, their sum and the edge count are collected on the way.
`timescale 1ns/1ps
module sobel_pipe (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        frame_start,    // pulse: clear counters, start histogram clear
    input  wire [8:0]  cols,           // 3..256
    input  wire [8:0]  rows,           // 3..256
    input  wire [16:0] total_px,       // cols*rows
    input  wire signed [9:0] thresh,   // threshold used for this frame (signed)
    input  wire [1:0]  mode,
    input  wire        in_valid,
    input  wire [7:0]  in_data,
    output reg         out_valid,
    output reg  [7:0]  out_data,
    output reg  [16:0] out_idx,        // raster index of out_data
    output wire        out_last,       // out_valid on the last pixel of the frame
    output reg         clr_active,     // histogram clear running (256 clocks)
    output reg  [16:0] acc_n,          // counted (interior) pixels
    output reg  [23:0] acc_sum,        // sum of their magnitudes
    output reg  [16:0] acc_edge,       // how many have magnitude > thresh (0 in mode 0)
    input  wire [7:0]  h_raddr,        // histogram read port for the Otsu engine
    output wire [15:0] h_rdata
);
    // ---------------------------------------------------------------- line buffers
    // Asynchronous-read RAM: r1/r2 are the pixels W and 2W inputs ago.
    (* ram_style = "distributed" *) reg [7:0] lb1 [0:255];
    (* ram_style = "distributed" *) reg [7:0] lb2 [0:255];
    reg  [8:0] x;                       // column of the current input
    wire [7:0] r1 = lb1[x[7:0]];
    wire [7:0] r2 = lb2[x[7:0]];
    always @(posedge clk) if (in_valid) begin
        lb1[x[7:0]] <= in_data;
        lb2[x[7:0]] <= r1;
    end

    // ---------------------------------------------------------------- window
    reg [7:0] w00, w01, w02, w10, w11, w12, w20, w21, w22;   // row, column (0 = oldest)
    always @(posedge clk) if (in_valid) begin
        w00 <= w01;  w01 <= w02;  w02 <= r2;
        w10 <= w11;  w11 <= w12;  w12 <= r1;
        w20 <= w21;  w21 <= w22;  w22 <= in_data;
    end

    // ---------------------------------------------------------------- positions
    reg [16:0] n_in;                    // inputs seen so far
    reg [8:0]  cx, cy;                  // position of the NEXT centre pixel
    reg [16:0] cm;                      // its raster index
    reg        s1_valid;
    reg [8:0]  s1_cx, s1_cy;
    reg [16:0] s1_m;
    wire center_now = in_valid && (n_in >= ({8'd0, cols} + 17'd1));

    always @(posedge clk) begin
        if (!rst_n || frame_start) begin
            x <= 9'd0; n_in <= 17'd0; cx <= 9'd0; cy <= 9'd0; cm <= 17'd0;
            s1_valid <= 1'b0;
        end else begin
            s1_valid <= center_now;
            if (in_valid) begin
                x    <= (x == cols - 9'd1) ? 9'd0 : x + 9'd1;
                n_in <= n_in + 17'd1;
            end
            if (center_now) begin
                s1_cx <= cx; s1_cy <= cy; s1_m <= cm;
                cm <= cm + 17'd1;
                if (cx == cols - 9'd1) begin cx <= 9'd0; cy <= cy + 9'd1; end
                else                   cx <= cx + 9'd1;
            end
        end
    end

    // ---------------------------------------------------------------- Sobel
    wire [10:0] gx_p = {3'b0, w02} + {2'b0, w12, 1'b0} + {3'b0, w22};   // right column
    wire [10:0] gx_n = {3'b0, w00} + {2'b0, w10, 1'b0} + {3'b0, w20};   // left column
    wire [10:0] gy_p = {3'b0, w20} + {2'b0, w21, 1'b0} + {3'b0, w22};   // bottom row
    wire [10:0] gy_n = {3'b0, w00} + {2'b0, w01, 1'b0} + {3'b0, w02};   // top row
    wire [11:0] gx   = {1'b0, gx_p} - {1'b0, gx_n};                     // signed, |gx| <= 1020
    wire [11:0] gy   = {1'b0, gy_p} - {1'b0, gy_n};
    wire [11:0] ax   = gx[11] ? (~gx + 12'd1) : gx;
    wire [11:0] ay   = gy[11] ? (~gy + 12'd1) : gy;
    wire [12:0] msum = {1'b0, ax} + {1'b0, ay};
    wire [7:0]  mag  = (msum > 13'd255) ? 8'd255 : msum[7:0];

    wire interior = (s1_cx != 9'd0) && (s1_cx != cols - 9'd1) &&
                    (s1_cy != 9'd0) && (s1_cy != rows - 9'd1);

    reg        s2_valid, s2_int;
    reg [7:0]  s2_mag;
    reg [16:0] s2_m;
    always @(posedge clk) begin
        if (!rst_n || frame_start) s2_valid <= 1'b0;
        else                       s2_valid <= s1_valid;
        s2_mag <= mag;
        s2_int <= interior;
        s2_m   <= s1_m;
    end

    // ---------------------------------------------------------------- output + stats
    wire signed [10:0] mag_s  = {3'b000, s2_mag};
    wire signed [10:0] thr_s  = {thresh[9], thresh};
    wire       is_edge = (mag_s > thr_s);
    wire [7:0] val     = !s2_int          ? 8'd0   :
                         (mode == 2'd0)   ? s2_mag :
                         is_edge          ? 8'd255 : 8'd0;
    wire       upd     = s2_valid && s2_int;

    always @(posedge clk) begin
        if (!rst_n || frame_start) begin
            out_valid <= 1'b0; out_data <= 8'd0; out_idx <= 17'd0;
            acc_n <= 17'd0; acc_sum <= 24'd0; acc_edge <= 17'd0;
        end else begin
            out_valid <= s2_valid;
            if (s2_valid) begin out_data <= val; out_idx <= s2_m; end
            if (upd) begin
                acc_n   <= acc_n + 17'd1;
                acc_sum <= acc_sum + {16'd0, s2_mag};
                if (is_edge && mode != 2'd0) acc_edge <= acc_edge + 17'd1;
            end
        end
    end
    assign out_last = out_valid && (out_idx == total_px - 17'd1);

    // ---------------------------------------------------------------- histogram
    // Read-modify-write in ONE clock (asynchronous-read RAM), so back-to-back
    // pixels with the same magnitude are counted correctly.
    (* ram_style = "distributed" *) reg [15:0] hist [0:255];
    reg [7:0] clr_cnt;
    wire [15:0] h_cur = hist[s2_mag];
    assign h_rdata = hist[h_raddr];
    always @(posedge clk) begin
        if (clr_active)  hist[clr_cnt] <= 16'd0;
        else if (upd)    hist[s2_mag]  <= h_cur + 16'd1;
    end
    always @(posedge clk) begin
        if (!rst_n) begin clr_active <= 1'b0; clr_cnt <= 8'd0; end
        else if (frame_start) begin clr_active <= 1'b1; clr_cnt <= 8'd0; end
        else if (clr_active) begin
            clr_cnt <= clr_cnt + 8'd1;
            if (clr_cnt == 8'd255) clr_active <= 1'b0;
        end
    end
endmodule
