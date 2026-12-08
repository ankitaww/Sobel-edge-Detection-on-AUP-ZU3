`timescale 1ns/1ps
module tb_fp;
    reg clk = 0; always #5 clk = ~clk;
    reg start_m=0, start_d=0, start_s=0;
    reg [31:0] a, b;
    wire dm, dd, ds; wire [31:0] ym, yd, ys;
    fp32_mul u_m(.clk(clk), .start(start_m), .a(a), .b(b), .done(dm), .y(ym));
    fp32_div u_d(.clk(clk), .start(start_d), .a(a), .b(b), .done(dd), .y(yd));
    fp32_sub u_s(.clk(clk), .start(start_s), .a(a), .b(b), .done(ds), .y(ys));
    integer fd, rc, op, bad, n; reg [31:0] ea, eb, er; reg [31:0] got;
    initial begin
        fd = $fopen("fp_vectors.txt", "r"); bad = 0; n = 0;
        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%d %h %h %h\n", op, ea, eb, er);
            if (rc == 4) begin
                a = ea; b = eb;
                @(posedge clk); #1;
                if (op == 0) start_m = 1; else if (op == 1) start_d = 1; else start_s = 1;
                @(posedge clk); #1; start_m = 0; start_d = 0; start_s = 0;
                if (op == 0) begin while (!dm) @(posedge clk); #0; got = ym; end
                else if (op == 1) begin while (!dd) @(posedge clk); #0; got = yd; end
                else begin while (!ds) @(posedge clk); #0; got = ys; end
                n = n + 1;
                if (got !== er) begin bad = bad + 1; if (bad < 10) $display("MISMATCH op%0d %h %h exp %h got %h", op, ea, eb, er, got); end
            end
        end
        $display("fp vectors: %0d checked, %0d mismatches -> %s", n, bad, bad == 0 ? "PASS" : "FAIL");
        $finish;
    end
endmodule
