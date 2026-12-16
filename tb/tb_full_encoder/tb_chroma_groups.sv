`timescale 1ns/1ps
module tb_chroma_groups;
    reg clk=0,rst_n=0;
    always #5 clk=!clk;
    hevc_encoder_top #(.EXTENDED_PROFILE_EN(1),.FRAME_WIDTH(64),.FRAME_HEIGHT(64)) dut(
        .clk(clk),.rst_n(rst_n),.encode_start(1'b0),.cfg_format(8'h17),.in_valid(1'b0));
    integer c,i;
    initial begin
        repeat(2) @(negedge clk);
        force dut.active_format=8'h17;
        force dut.tq_cu_skip=0;
        force dut.commit_out_tu_force_zero=0;
        force dut.tq_cg_nonzero_mask=0;
        force dut.commit_out_level_0=1;
        force dut.commit_out_level_1=0;
        for (c=0;c<3;c=c+1) begin
            force dut.tq_tu_comp=c;
            for(i=0;i<64;i=i+1) begin
                force dut.commit_out_scan_idx_0=i*16;
                #1;
                if(dut.final_tu_cg_mask!==(64'd1<<i))
                    $fatal(1,"component=%0d group=%0d got mask=%h",c,i,dut.final_tu_cg_mask);
            end
        end
        $display("PASS 192 independent 32x32 coefficient group bits for Y/Cb/Cr");
        $finish;
    end
endmodule
