`timescale 1ns/1ps
// Assert reset in the middle of each format. No clock edge may be needed
// to restore the reset midpoint. Sample the selected depth on frame start.
module tb_intra_reference_reset;
    reg clk = 0, rst_n = 1, start = 0;
    reg [7:0] format = 5;
    always #5 clk = !clk;

    hevc_encoder_top #(.EXTENDED_PROFILE_EN(1), .FRAME_WIDTH(64), .FRAME_HEIGHT(64)) dut (
        .clk(clk), .rst_n(rst_n), .encode_start(start), .total_frames(16'd1),
        .cfg_format(format), .in_valid(1'b0)
    );

    task automatic interval(input [7:0] fmt, input [11:0] midpoint);
        begin
            @(negedge clk);
            rst_n = 1;
            format = fmt;
            start = 1;
            @(negedge clk);
            start = 0;
            force dut.ctu_frame_start = 1'b1;
            @(posedge clk);
            #1;
            release dut.ctu_frame_start;
            if (dut.recon_ram_q !== midpoint || dut.intra_ref_active_q !== 0)
                $fatal(1, "Frame midpoint for format %h expected %d, got %d",
                       fmt, midpoint, dut.recon_ram_q);
            @(negedge clk);
            #1 rst_n = 0;
            #1;
            if (dut.recon_ram_q !== 512 || dut.intra_ref_active_q !== 0)
                $fatal(1, "Asynchronous reset after format %h returned %d, expected 512",
                       fmt, dut.recon_ram_q);
        end
    endtask

    initial begin
        #1 rst_n = 0;
        interval(9, 2048);
        interval(1, 128);
        interval(5, 512);
        $display("PASS asynchronous reset from three depths and synchronous frame midpoints");
        $finish;
    end
endmodule
