`timescale 1ns/1ps
module tb_ibc_ref_idx;
    reg clk=0,rst_n=0,go=0,dual,append_current,is_b,list1;
    always #1 clk=~clk;
    reg [2:0] idx;
    wire done,valid,value,ep;
    wire [7:0] ctx;
    integer cycle=0,base,extra,r,k,count,limit,tests=0;
    wire ready=cycle%4!=1;
    syntax_pred dut(.clk(clk),.rst_n(rst_n),.pred_valid(go),.pred_done(done),
        .cu_pred_intra(1'b0),.slice_is_b(is_b),.cu_depth(2'd3),.inter_dir({1'b0,list1}),
        .two_refs(dual),.append_current(append_current),
        .ref_idx_l0(idx),.ref_idx_l1(idx),.mvp_flag_l0(1'b0),.mvp_flag_l1(1'b0),
        .mvd_l0_x(12'd0),.mvd_l0_y(12'd0),.mvd_l1_x(12'd0),.mvd_l1_y(12'd0),
        .mvd_l1_zero_flag(1'b0),.pu_emit_merge_flag(1'b0),.pu_is_merge(1'b0),.pu_bipred_restricted(1'b0),
        .bin_valid(valid),.bin_rdy(ready),.bin_value(value),.bin_is_ep(ep),.bin_ctx_id(ctx));
    always @(posedge clk) begin
        cycle<=cycle+1;
        if(valid && ready) begin
            if(ep) $fatal(1,"excess bypass ref bin");
            if(ctx==24 || ctx==25) begin
                if(ctx!==24+count || value!==(idx>count)) $fatal(1,"bad truncated unary bin");
                count=count+1;
            end
        end
    end
    initial begin
        repeat(3) @(negedge clk);rst_n=1;
        for(base=1;base<=2;base=base+1) for(extra=0;extra<2;extra=extra+1)
            for(k=0;k<3;k=k+1) begin
                is_b=k!=0;list1=k==2;dual=base==2;append_current=extra;
                limit=base+(list1?0:extra);
                for(r=0;r<limit;r=r+1) begin
                    idx=r;count=0;go=1;@(negedge clk);go=0;
                    while(!done) @(negedge clk);
                    if(count!=(r==limit-1?r:r+1)) $fatal(1,"refs=%d idx=%d count=%d",limit,r,count);
                    tests=tests+1;@(negedge clk);
                end
            end
        $display("PASS IBC truncated unary reference indices in %0d P/B tests",tests);
        $finish;
    end
    initial #15000 $fatal(1,"timeout");
endmodule
