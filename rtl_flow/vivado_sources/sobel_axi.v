// sobel_axi.v - top level: AXI4-Lite slave + image memories + frame controller.
//
// The ARM writes a grey image into the INPUT window, writes START, waits for
// DONE and reads the result from the OUTPUT window. No DMA and no DDR needed.
//
// Address map (byte offsets from the base address, 1 MB range):
//   0x00000  CTRL        W   bit0 = START, bit1 = RESET_STATE (T_REG := 64, applied before the frame
//                            when written together with START, i.e. CTRL = 3)
//   0x00004  STATUS      R   bit0 = BUSY, bit1 = DONE (sticky), bit2 = ERR (bad size),
//                            bit3 = HELD (modes 2/3: Otsu confidence < CONF_MIN, T_REG kept unchanged)
//   0x00008  COLS        RW  3..256  (this core: 256x256 max; SPEC allows 1920x1080 via the HLS/DMA flow)
//   0x0000C  ROWS        RW  3..256
//   0x00010  MODE        RW  0 = magnitude, 1 = manual threshold,
//                            2 = auto: T_REG := clamp(otsu, 8, 200)
//                            3 = auto + smoothing: T_REG := clamp((3*T_REG + otsu) >> 2, 8, 200)
//                            any other value behaves as mode 0 (SPEC section 7)
//   0x00014  THRESH_MANUAL RW signed int, normally 0..255 (T < 0: every interior pixel is an edge,
//                            T > 255 behaves like 255: none)
//   0x00018  THRESH_USED R   T applied to the last frame (0 in mode 0)
//   0x0001C  OTSU_THRESH R   Otsu threshold of the last frame's histogram (computed in every mode)
//   0x00020  EDGE_COUNT  R   interior pixels output as 255 (0 in mode 0)
//   0x00024  CYCLES      R   clocks from START to DONE
//   0x00028  VERSION     R   0x5B310102   (spec v1.0 behaviour + v1.1 Otsu confidence gate)
//   0x0002C  T_REG       R   threshold that the NEXT auto frame will use (power-on value 64)
//   0x00030  OTSU_CONF   R   Otsu separability eta of the last frame, IEEE binary32 bits (0.0 .. 1.0)
//   0x00034  CONF_MIN    RW  gate level in 1/256 steps, 0..256 (power-on 0 = gate off).
//                            Modes 2/3 update T_REG only if eta >= CONF_MIN/256, otherwise HELD = 1
//   0x40000  INPUT  window, write only, one pixel per 32-bit word (bits 7:0),
//                            pixel index = (offset - 0x40000) / 4 = y*COLS + x
//   0x80000  OUTPUT window, read only, same layout
// Change COLS/ROWS/MODE/image only while BUSY = 0 (writes while busy are ignored
// for the registers; image writes while busy would corrupt the frame).
`timescale 1ns/1ps
module sobel_axi (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF S_AXI, ASSOCIATED_RESET aresetn" *)
    input  wire        aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire        aresetn,

    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWADDR" *)
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME S_AXI, PROTOCOL AXI4LITE, DATA_WIDTH 32, ADDR_WIDTH 20, HAS_BURST 0, HAS_LOCK 0, HAS_CACHE 0, HAS_QOS 0, HAS_REGION 0, HAS_PROT 1, HAS_WSTRB 1, HAS_BRESP 1, HAS_RRESP 1, SUPPORTS_NARROW_BURST 0, NUM_READ_OUTSTANDING 1, NUM_WRITE_OUTSTANDING 1" *)
    input  wire [19:0] s_axi_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWPROT" *)
    input  wire [2:0]  s_axi_awprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWVALID" *)
    input  wire        s_axi_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWREADY" *)
    output wire        s_axi_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WDATA" *)
    input  wire [31:0] s_axi_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WSTRB" *)
    input  wire [3:0]  s_axi_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WVALID" *)
    input  wire        s_axi_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WREADY" *)
    output wire        s_axi_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BRESP" *)
    output wire [1:0]  s_axi_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BVALID" *)
    output wire        s_axi_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BREADY" *)
    input  wire        s_axi_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARADDR" *)
    input  wire [19:0] s_axi_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARPROT" *)
    input  wire [2:0]  s_axi_arprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARVALID" *)
    input  wire        s_axi_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARREADY" *)
    output wire        s_axi_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RDATA" *)
    output reg  [31:0] s_axi_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RRESP" *)
    output wire [1:0]  s_axi_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RVALID" *)
    output reg         s_axi_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RREADY" *)
    input  wire        s_axi_rready
);
    // ================================================================ AXI write side
    reg        aw_got, w_got, bvalid_r;
    reg [19:0] awaddr_r;
    reg [31:0] wdata_r;
    assign s_axi_awready = ~aw_got & ~bvalid_r;
    assign s_axi_wready  = ~w_got  & ~bvalid_r;
    assign s_axi_bvalid  = bvalid_r;
    assign s_axi_bresp   = 2'b00;
    wire wr_fire = aw_got & w_got & ~bvalid_r;       // one clock per write

    always @(posedge aclk) begin
        if (!aresetn) begin
            aw_got <= 1'b0; w_got <= 1'b0; bvalid_r <= 1'b0;
        end else begin
            if (s_axi_awvalid & s_axi_awready) begin aw_got <= 1'b1; awaddr_r <= s_axi_awaddr; end
            if (s_axi_wvalid  & s_axi_wready)  begin w_got  <= 1'b1; wdata_r  <= s_axi_wdata;  end
            if (wr_fire) begin aw_got <= 1'b0; w_got <= 1'b0; bvalid_r <= 1'b1; end
            else if (bvalid_r & s_axi_bready) bvalid_r <= 1'b0;
        end
    end

    wire [1:0] wregion = awaddr_r[19:18];
    wire [5:0] wreg    = awaddr_r[7:2];
    wire reg_wr        = wr_fire && (wregion == 2'b00);
    wire start_req     = reg_wr && (wreg == 6'h00) && wdata_r[0];
    wire rst_state_req = reg_wr && (wreg == 6'h00) && wdata_r[1];

    // ================================================================ memories
    (* ram_style = "block" *) reg [7:0] in_ram  [0:65535];
    (* ram_style = "block" *) reg [7:0] out_ram [0:65535];

    always @(posedge aclk)
        if (wr_fire && (wregion == 2'b01)) in_ram[awaddr_r[17:2]] <= wdata_r[7:0];

    // ================================================================ registers + frame FSM
    localparam [2:0] ST_IDLE = 3'd0, ST_CLEAR = 3'd1, ST_FEED = 3'd2,
                     ST_DRAIN = 3'd3, ST_OTSU = 3'd4;
    reg [2:0]  st;
    wire [7:0] otsu_t;                    // result of u_otsu
    reg [8:0]  cols, rows;
    reg [31:0] mode_raw, thr_raw;
    reg [7:0]  t_reg, otsu_thresh;
    reg signed [9:0] thresh_used;
    // SPEC section 7: a mode outside 0..3 behaves as mode 0
    wire [1:0] mode = (mode_raw[31:2] == 30'd0) ? mode_raw[1:0] : 2'd0;
    // manual threshold as a signed 10-bit value: negative -> -1 (all interior pixels are edges),
    // above 255 -> 255 (none)
    wire signed [9:0] thr_man = thr_raw[31]        ? -10'sd1 :
                                (|thr_raw[30:8])   ? 10'sd255 : {2'b00, thr_raw[7:0]};
    localparam [7:0] T_RESET = 8'd64, T_MIN = 8'd8, T_MAX = 8'd200;
    // update of T_reg after a frame (SPEC section 4 step 5)
    wire [9:0] smooth_raw = ({2'b00, t_reg} + {1'b0, t_reg, 1'b0} + {2'b00, otsu_t}) >> 2;   // (3*T_reg+otsu)>>2
    wire [9:0] t_new_raw  = (mode == 2'd2) ? {2'b00, otsu_t} : smooth_raw;
    wire [7:0] t_new      = (t_new_raw < {2'b00, T_MIN}) ? T_MIN :
                            (t_new_raw > {2'b00, T_MAX}) ? T_MAX : t_new_raw[7:0];
    reg [16:0] edge_count, total_px, fcnt;
    reg [31:0] cycles;
    reg        busy, done_f, err, held;
    reg [8:0]  conf_min;
    reg [31:0] otsu_conf;
    wire [31:0] otsu_eta;
    // CONF_MIN/256 as binary32 (exact): 0 -> 0.0
    function [31:0] conf_to_f;
        input [8:0] v;
        integer k;
        reg [3:0] p;
        reg [8:0] m;
        begin
            p = 4'd0;
            for (k = 0; k < 9; k = k + 1) if (v[k]) p = k[3:0];
            m = v << (4'd8 - p);
            conf_to_f = (v == 9'd0) ? 32'd0 : {1'b0, 8'd119 + {4'd0, p}, m[7:0], 15'd0};
        end
    endfunction
    wire [31:0] conf_min_f = conf_to_f(conf_min);
    // both values are >= +0, so their bit patterns compare like the numbers
    wire        conf_ok    = (otsu_eta >= conf_min_f);

    // feeder pipeline: address -> RAM read -> pipe input
    reg [15:0] rd_addr;
    reg        v0, real0, v1, real1;
    reg [7:0]  rd_q;
    always @(posedge aclk) rd_q <= in_ram[rd_addr];
    always @(posedge aclk) begin
        if (!aresetn) begin v1 <= 1'b0; real1 <= 1'b0; end
        else begin v1 <= v0; real1 <= real0; end
    end
    wire [7:0] pix_in = real1 ? rd_q : 8'd0;          // dummy flush pixels are 0

    wire        cfg_ok      = (cols >= 9'd3) && (cols <= 9'd256) && (rows >= 9'd3) && (rows <= 9'd256);
    wire        frame_start = (st == ST_IDLE) && start_req && cfg_ok;

    wire        out_valid, out_last, clr_active;
    wire [7:0]  out_data;
    wire [16:0] out_idx, acc_n, acc_edge;
    wire [23:0] acc_sum;
    wire [7:0]  h_raddr;
    wire [15:0] h_rdata;

    sobel_pipe u_pipe (
        .clk(aclk), .rst_n(aresetn), .frame_start(frame_start),
        .cols(cols), .rows(rows), .total_px(total_px),
        .thresh(thresh_used), .mode(mode),
        .in_valid(v1), .in_data(pix_in),
        .out_valid(out_valid), .out_data(out_data), .out_idx(out_idx), .out_last(out_last),
        .clr_active(clr_active),
        .acc_n(acc_n), .acc_sum(acc_sum), .acc_edge(acc_edge),
        .h_raddr(h_raddr), .h_rdata(h_rdata)
    );

    always @(posedge aclk) if (out_valid) out_ram[out_idx[15:0]] <= out_data;

    wire       otsu_start = (st == ST_DRAIN) && out_last;
    wire       otsu_busy, otsu_done;
    otsu_engine u_otsu (
        .clk(aclk), .rst_n(aresetn), .start(otsu_start),
        .n_total(acc_n), .sum_all(acc_sum),
        .h_raddr(h_raddr), .h_rdata(h_rdata),
        .t_out(otsu_t), .eta_out(otsu_eta), .busy(otsu_busy), .done(otsu_done)
    );

    always @(posedge aclk) begin
        if (!aresetn) begin
            st <= ST_IDLE; busy <= 1'b0; done_f <= 1'b0; err <= 1'b0; held <= 1'b0;
            conf_min <= 9'd0; otsu_conf <= 32'd0;
            cols <= 9'd64; rows <= 9'd48; mode_raw <= 32'd2; thr_raw <= 32'd64;
            t_reg <= T_RESET; thresh_used <= 10'sd0; otsu_thresh <= 8'd0;
            edge_count <= 17'd0; total_px <= 17'd0; fcnt <= 17'd0; cycles <= 32'd0;
            rd_addr <= 16'd0; v0 <= 1'b0; real0 <= 1'b0;
        end else begin
            v0 <= 1'b0;
            if (busy) cycles <= cycles + 32'd1;

            if (reg_wr && !busy) begin
                case (wreg)
                    6'h02: cols       <= (|wdata_r[31:9]) ? 9'd0 : wdata_r[8:0];   // out of range -> invalid
                    6'h03: rows       <= (|wdata_r[31:9]) ? 9'd0 : wdata_r[8:0];
                    6'h04: mode_raw   <= wdata_r;
                    6'h05: thr_raw    <= wdata_r;
                    6'h0D: conf_min   <= (|wdata_r[31:9] || wdata_r[8:0] > 9'd256) ? 9'd256 : wdata_r[8:0];
                    default: ;
                endcase
            end
            if (rst_state_req && st == ST_IDLE) t_reg <= T_RESET;

            case (st)
            ST_IDLE: if (start_req) begin
                if (cfg_ok) begin
                    err <= 1'b0; done_f <= 1'b0; busy <= 1'b1; cycles <= 32'd0;
                    total_px    <= cols * rows;
                    thresh_used <= (mode == 2'd0) ? 10'sd0 :
                                   (mode == 2'd1) ? thr_man :
                                   rst_state_req  ? $signed({2'b00, T_RESET}) : $signed({2'b00, t_reg});
                    st <= ST_CLEAR;
                end else begin
                    err <= 1'b1; done_f <= 1'b1;
                end
            end
            ST_CLEAR: if (!clr_active) begin           // histogram cleared
                fcnt <= 17'd0; st <= ST_FEED;
            end
            ST_FEED: begin                              // W*H pixels + W+1 flush pixels
                v0 <= 1'b1; real0 <= (fcnt < total_px); rd_addr <= fcnt[15:0];
                fcnt <= fcnt + 17'd1;
                if (fcnt == total_px + {8'd0, cols}) st <= ST_DRAIN;
            end
            ST_DRAIN: if (out_last) st <= ST_OTSU;      // otsu_start fires here
            ST_OTSU: if (otsu_done) begin
                otsu_thresh <= otsu_t;
                edge_count  <= acc_edge;
                otsu_conf   <= otsu_eta;
                held        <= (mode == 2'd2 || mode == 2'd3) && !conf_ok;
                if ((mode == 2'd2 || mode == 2'd3) && conf_ok) t_reg <= t_new;   // modes 0, 1 or low confidence: unchanged
                busy <= 1'b0; done_f <= 1'b1; st <= ST_IDLE;
            end
            default: st <= ST_IDLE;
            endcase
        end
    end

    // ================================================================ AXI read side
    reg [1:0]  rd_state;
    reg [19:0] araddr_r;
    reg [7:0]  out_q;
    assign s_axi_arready = (rd_state == 2'd0);
    assign s_axi_rresp   = 2'b00;
    always @(posedge aclk) out_q <= out_ram[araddr_r[17:2]];

    reg [31:0] rd_reg;
    always @* begin
        case (araddr_r[7:2])
            6'h01:   rd_reg = {28'd0, held, err, done_f, busy};
            6'h02:   rd_reg = {23'd0, cols};
            6'h03:   rd_reg = {23'd0, rows};
            6'h04:   rd_reg = mode_raw;
            6'h05:   rd_reg = thr_raw;
            6'h06:   rd_reg = {{22{thresh_used[9]}}, thresh_used};
            6'h07:   rd_reg = {24'd0, otsu_thresh};
            6'h08:   rd_reg = {15'd0, edge_count};
            6'h09:   rd_reg = cycles;
            6'h0A:   rd_reg = 32'h5B310102;
            6'h0B:   rd_reg = {24'd0, t_reg};
            6'h0C:   rd_reg = otsu_conf;
            6'h0D:   rd_reg = {23'd0, conf_min};
            default: rd_reg = 32'd0;
        endcase
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            rd_state <= 2'd0; s_axi_rvalid <= 1'b0; s_axi_rdata <= 32'd0; araddr_r <= 20'd0;
        end else begin
            case (rd_state)
            2'd0: if (s_axi_arvalid) begin araddr_r <= s_axi_araddr; rd_state <= 2'd1; end
            2'd1: rd_state <= 2'd2;                       // out_ram read in flight
            2'd2: begin
                case (araddr_r[19:18])
                    2'b00:   s_axi_rdata <= rd_reg;
                    2'b10:   s_axi_rdata <= {24'd0, out_q};
                    default: s_axi_rdata <= 32'd0;
                endcase
                s_axi_rvalid <= 1'b1; rd_state <= 2'd3;
            end
            2'd3: if (s_axi_rready) begin s_axi_rvalid <= 1'b0; rd_state <= 2'd0; end
            endcase
        end
    end
endmodule
