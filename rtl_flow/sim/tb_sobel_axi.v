// tb_sobel_axi.v - runs frames.txt (made by gen_rtl_vectors.py from the golden model)
// through sobel_axi over AXI4-Lite, like the Vitis app does, and compares output pixels and registers.
`timescale 1ns/1ps
module tb_sobel_axi;
    reg clk = 0; always #5 clk = ~clk;
    reg aresetn = 0;
    reg  [19:0] awaddr = 0; reg awvalid = 0; wire awready;
    reg  [31:0] wdata = 0;  reg wvalid = 0;  wire wready;
    wire [1:0]  bresp; wire bvalid; reg bready = 1;
    reg  [19:0] araddr = 0; reg arvalid = 0; wire arready;
    wire [31:0] rdata; wire [1:0] rresp; wire rvalid; reg rready = 1;

    sobel_axi dut (.aclk(clk), .aresetn(aresetn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b0), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(3'b0), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready));

    reg aw_done, w_done;
    task axi_write(input [19:0] a, input [31:0] d);
        begin
            @(posedge clk); #1; awaddr = a; awvalid = 1; wdata = d; wvalid = 1; aw_done = 0; w_done = 0;
            while (!(aw_done && w_done)) begin
                @(posedge clk);
                if (awvalid && awready) aw_done = 1;
                if (wvalid && wready) w_done = 1;
                #1;
                if (aw_done) awvalid = 0;
                if (w_done) wvalid = 0;
            end
            @(posedge clk); while (!bvalid) @(posedge clk);
        end
    endtask
    reg [31:0] rd;
    task axi_read(input [19:0] a);
        begin
            @(posedge clk); #1; araddr = a; arvalid = 1;
            @(posedge clk); while (!arready) @(posedge clk);
            #1; arvalid = 0;
            @(posedge clk); while (!rvalid) @(posedge clk);
            rd = rdata;
        end
    endtask

    localparam R_CTRL=20'h00000, R_STATUS=20'h00004, R_COLS=20'h00008, R_ROWS=20'h0000C, R_MODE=20'h00010,
               R_THRM=20'h00014, R_THRU=20'h00018, R_OTSU=20'h0001C, R_EDGE=20'h00020, R_CYC=20'h00024,
               R_VER=20'h00028, R_TREG=20'h0002C, R_CONF=20'h00030, R_CMIN=20'h00034, W_IN=20'h40000, W_OUT=20'h80000;

    reg [7:0] img [0:65535];
    reg [7:0] exp_img [0:65535];
    integer fd, rc, i, nframes, nbad, bad_px, cols, rows, mode, thr, rst, e_thr, e_otsu, e_edge, e_treg, cmin, e_eta, e_held;
    reg [8*64-1:0] fin, fout, tag;
    reg ok;

    initial begin
        repeat (5) @(posedge clk); #1; aresetn = 1; repeat (3) @(posedge clk);
        axi_read(R_VER);
        $display("VERSION = %h", rd);
        if (rd !== 32'h5B310102) begin $display("FAIL: wrong VERSION"); $finish; end
        axi_read(R_TREG);
        if (rd !== 32'd64) begin $display("FAIL: power-on T_REG is %0d, expected 64", rd); $finish; end

        fd = $fopen("frames.txt", "r"); nframes = 0; nbad = 0;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%d %d %d %d %d %d %d %d %d %d %d %d %s %s %s\n", cols, rows, mode, thr, rst,
                         e_thr, e_otsu, e_edge, e_treg, cmin, e_eta, e_held, fin, fout, tag);
            if (rc == 15) begin
                $readmemh(fin, img); $readmemh(fout, exp_img);
                axi_write(R_COLS, cols); axi_write(R_ROWS, rows); axi_write(R_MODE, mode); axi_write(R_THRM, thr); axi_write(R_CMIN, cmin);
                for (i = 0; i < cols * rows; i = i + 1) axi_write(W_IN + 4 * i, {24'd0, img[i]});
                axi_write(R_CTRL, rst ? 32'd3 : 32'd1);
                axi_read(R_STATUS); while (!(rd & 2)) axi_read(R_STATUS);
                ok = !(rd & 4);
                if (((rd >> 3) & 1) !== e_held) begin ok = 0; $display("  held %0d exp %0d", (rd >> 3) & 1, e_held); end
                axi_read(R_THRU);  if ($signed(rd) !== e_thr)  begin ok = 0; $display("  thresh_used %0d exp %0d", $signed(rd), e_thr); end
                axi_read(R_OTSU);  if ($signed(rd) !== e_otsu) begin ok = 0; $display("  otsu %0d exp %0d", $signed(rd), e_otsu); end
                axi_read(R_EDGE);  if ($signed(rd) !== e_edge) begin ok = 0; $display("  edges %0d exp %0d", $signed(rd), e_edge); end
                axi_read(R_TREG);  if ($signed(rd) !== e_treg) begin ok = 0; $display("  t_reg %0d exp %0d", $signed(rd), e_treg); end
                axi_read(R_CONF);  if (rd !== e_eta) begin ok = 0; $display("  eta %h exp %h", rd, e_eta); end
                bad_px = 0;
                for (i = 0; i < cols * rows; i = i + 1) begin
                    axi_read(W_OUT + 4 * i);
                    if (rd[7:0] !== exp_img[i] || rd[31:8] !== 24'd0) bad_px = bad_px + 1;
                end
                if (bad_px != 0) ok = 0;
                axi_read(R_CYC);
                nframes = nframes + 1;
                if (!ok) begin nbad = nbad + 1; $display("FRAME %0d (%0s) %0dx%0d mode %0d: FAIL, %0d bad pixels", nframes - 1, tag, cols, rows, mode, bad_px); end
                else if (nframes % 10 == 1 || cols * rows > 10000) $display("frame %0d (%0s) %0dx%0d mode %0d ok  (%0d clocks)", nframes - 1, tag, cols, rows, mode, rd);
            end
        end
        $display("RTL TEST: %0d frames, %0d failed -> %s", nframes, nbad, nbad == 0 ? "ALL PASS" : "FAIL");
        $finish;
    end
    initial begin #2000000000; $display("TIMEOUT"); $finish; end
endmodule
