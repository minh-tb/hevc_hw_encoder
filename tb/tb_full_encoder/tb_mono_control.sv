`timescale 1ns/1ps
// Exercise frame setup, RQT syntax selection and the separate PCM replay port.
module tb_mono_control;
    reg clk=0, rst_n=0, start=0;
    reg [7:0] fmt;
    always #5 clk = !clk;
    hevc_encoder_top #(.EXTENDED_PROFILE_EN(1), .FRAME_WIDTH(64), .FRAME_HEIGHT(64)) dut (
        .clk(clk), .rst_n(rst_n), .encode_start(start), .total_frames(16'd1),
        .cfg_format(fmt), .in_valid(1'b0), .cfg_frame_width(12'd64), .cfg_frame_height(12'd64)
    );

    integer depth, l2, n;
    initial begin
        for (depth=8; depth<=12; depth=depth+2) begin
            @(negedge clk);
            rst_n=0;
            fmt=(depth-8)*2;
            @(negedge clk);
            rst_n=1;
            start=1;
            @(negedge clk);
            start=0;
            repeat (2) @(negedge clk);
            if (dut.active_slot_stride !== 8192 || dut.active_cb_off !== 8192 ||
                dut.active_cr_off !== 8192 || dut.active_raw_div32 !== 128*depth)
                $fatal(1, "monochrome stride=%d raw_bits/32=%d depth=%d",
                       dut.active_slot_stride, dut.active_raw_div32, depth);
            force dut.cabac_top_td=0;
            force dut.cabac_top_blk=3;
            force dut.cabac_top_pcb=1;
            force dut.cabac_top_pcr=1;
            for (l2=2; l2<=5; l2=l2+1) begin
                force dut.cabac_top_l2=l2;
                #1;
                if ({dut.cabac_top_emit_cb,dut.cabac_top_emit_cr,dut.cabac_top_need_c,
                     dut.cabac_top_eff_cb,dut.cabac_top_eff_cr} !== 5'b0)
                    $fatal(1,"Chroma syntax at TU log2=%d", l2);
                if (l2>2) begin
                    force dut.cabac_cu_l2=l2;
                    n=(1<<(2*l2))-2;
                    force dut.pcm_rp=n;
                    #1;
                    if (dut.pcm_fe_last !== 0) $fatal(1,"PCM ended early");
                    n=n+1;
                    force dut.pcm_rp=n;
                    #1;
                    if (dut.pcm_fe_last !== 1) $fatal(1,"PCM continued past Y");
                    release dut.pcm_rp;
                    release dut.cabac_cu_l2;
                end
                release dut.cabac_top_l2;
            end
            release dut.cabac_top_td;
            release dut.cabac_top_blk;
            release dut.cabac_top_pcb;
            release dut.cabac_top_pcr;
        end
        $display("PASS monochrome picture setup, luma-only CABAC and PCM replay");
        $finish;
    end
endmodule
