`timescale 1ns/1ps
module tb_chroma_pred;
    reg clk=0,rst_n=0,start=0,nxn,full_width;
    reg [2:0] mode;
    integer n,f,m,count,cycle=0,groups=0,phase;
    wire valid,done,value,ep;
    wire [7:0] ctx;
    wire ready=cycle%5!=1 && cycle%7!=3;
    always #1 clk=!clk;
    syntax_pred dut(.clk(clk),.rst_n(rst_n),.monochrome(1'b0),.chroma_444(full_width),
        .pred_valid(start),.pred_done(done),.cu_pred_intra(1'b1),.slice_is_b(1'b0),
        .is_intra_nxn(nxn),.prev_intra_luma_pred_flag(1'b1),.mpm_idx(2'd0),
        .nxn_prev_flags(4'hf),.nxn_mpm_idx(8'd0),.intra_chroma_pred_mode(mode),
        .bin_rdy(ready),.bin_valid(valid),.bin_value(value),.bin_ctx_id(ctx),.bin_is_ep(ep));
    always @(posedge clk) begin
        cycle<=cycle+1;
        if(valid && ready) begin
            if(count>=(nxn ? 8 : 2)) begin
                phase=(count-(nxn ? 8:2))%(mode==4 ? 1:3);
                if (phase==0) begin
                    if(ep!==0 || ctx!==14 || value!==(mode!=4)) $fatal(1,"chroma flag");
                    groups=groups+1;
                end else if(ep!==1 || value!==mode[2-phase]) $fatal(1,"chroma suffix");
            end
            count=count+1;
        end
    end
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        for(f=0;f<2;f=f+1) for(n=0;n<2;n=n+1) for(m=0;m<5;m=m+1) begin
            full_width=f; nxn=n; mode=m;
            count=0; start=1;
            @(negedge clk);
            start=0;
            while(!done) @(negedge clk);
            if(count!==(n ? 8:2)+(n && f ? 4:1)*(m==4 ? 1:3))
                $fatal(1,"format=%b nxn=%b mode=%d count=%d",full_width,nxn,mode,count);
            @(negedge clk);
        end
        $display("PASS %0d chroma prediction groups with stalls",groups);
        $finish;
    end
    initial #5000 $fatal(1,"timeout");
endmodule
