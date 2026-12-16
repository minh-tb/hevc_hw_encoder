`timescale 1ns/1ps
// Verify that the final luma bin ends intra syntax without a chroma flag.
module tb_mono_pred;
    reg clk=0,rst_n=0,start=0,nxn=0,mpm=0;
    integer count=0,cycle=0,i;
    wire ready=cycle%4!=2;
    wire valid,done;
    always #1 clk=!clk;
    syntax_pred pred(.monochrome(1'b1),.clk(clk),.rst_n(rst_n),.pred_valid(start),.pred_done(done),
        .cu_pred_intra(1'b1),.slice_is_b(1'b0),.is_intra_nxn(nxn),
        .prev_intra_luma_pred_flag(mpm),.mpm_idx(2'd0),.rem_intra_luma_pred_mode(5'd21),
        .nxn_prev_flags({4{mpm}}),.nxn_mpm_idx(8'd0),.nxn_rem_mode({4{5'd21}}),
        .intra_chroma_pred_mode(3'd4),.bin_rdy(ready),.bin_valid(valid));
    always @(posedge clk) begin
        cycle<=cycle+1;
        if (valid && ready) count<=count+1;
    end
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(i=0;i<4;i=i+1) begin
            nxn=i[1]; mpm=i[0]; start=1; count=0;
            @(negedge clk); start=0;
            while(!done) @(negedge clk);
            if (count!==(nxn ? 4 : 1)*(mpm ? 2 : 6))
                $fatal(1,"unexpected bins=%0d NxN=%d MPM=%d",count,nxn,mpm);
            @(negedge clk);
        end
        $display("PASS mono MPM and remainder syntax, square and NxN, stalled");
        $finish;
    end
    initial #5000 $fatal(1,"timeout");
endmodule
