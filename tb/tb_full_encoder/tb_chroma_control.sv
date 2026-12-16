`timescale 1ns/1ps
// Check slot allocation, CTU totals, raw-bit accounting and PCM tail addresses.
module tb_chroma_control;
    reg clk=0, rst_n=0, start=0;
    reg [7:0] fmt;
    always #5 clk = !clk;
    hevc_encoder_top #(.EXTENDED_PROFILE_EN(1), .FRAME_WIDTH(64), .FRAME_HEIGHT(64)) dut (
        .clk(clk), .rst_n(rst_n), .encode_start(start), .total_frames(16'd1),
        .cfg_format(fmt), .in_valid(1'b0), .cfg_frame_width(12'd64), .cfg_frame_height(12'd64)
    );

    integer f,depth,l2,n,samples,chroma,area;
    initial begin
        for (f=0;f<4;f=f+1) for (depth=8;depth<=12;depth=depth+2) begin
            @(negedge clk);
            rst_n=0;
            fmt=(depth-8)*2+f;
            @(negedge clk);
            rst_n=1;
            start=1;
            @(negedge clk);
            start=0;
            repeat (2) @(negedge clk);
            chroma=f==0 ? 0 : f==1 ? 1024 : f==2 ? 2048 : 4096;
            samples=4096+2*chroma;
            if (dut.active_slot_stride!==samples*2 || dut.active_cr_off!==(4096+chroma)*2 ||
                dut.active_raw_div32!==samples*depth/32)
                $fatal(1,"slot/padding format %h got %0d %0d",fmt,dut.active_slot_stride,dut.active_raw_div32);
            for (area=64;area<=4096;area=area*8) begin
                force dut.fe_eff_area_y=area;
                #1;
                if (dut.next_fe_total_pix_m1!==area*samples/4096-1)
                    $fatal(1,"Wrong CTU area, format=%h area=%0d",fmt,area);
                release dut.fe_eff_area_y;
            end
            for (l2=3;l2<=5;l2=l2+1) begin
                force dut.cabac_cu_l2=l2;
                n=(samples>>(2*(6-l2)))-2;
                force dut.pcm_rp=n;
                #1;
                if (dut.pcm_fe_last!==0) $fatal(1,"Early PCM tail");
                n=n+1;
                force dut.pcm_rp=n;
                #1;
                if (dut.pcm_fe_last!==1) $fatal(1,"Missing PCM tail %d",n);
                release dut.pcm_rp;
                release dut.cabac_cu_l2;
            end
        end
        $display("PASS 12 frame layouts, 36 CTU counts and 36 PCM tails");
        $finish;
    end
endmodule
