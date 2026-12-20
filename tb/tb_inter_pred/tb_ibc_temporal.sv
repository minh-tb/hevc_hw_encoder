`timescale 1ns / 1ps
module tb_ibc_temporal;
    reg clk=0,rst_n=0,start=0;
    always #2 clk=~clk;
    reg [4:0] p=1;
    reg [19:0] idx=8;
    reg [59:0] mv=12'h8f8; // -1800 luma pixels
    reg [83:0] br=0;
    reg tmvp=1;
    wire [23:0] x;
    wire [63:0] alt;
    wire [4:0] valid,merge;
    wire done;
    mvp_predictor #(.PIPELINED(1),.MV_W(12)) dut(
        .clk(clk),.rst_n(rst_n),.valid_in(start),.two_refs(1'b1),
        .append_current(1'b1),.temporal_enable(tmvp),.no_backward(1'b1),.col_from_l0(1'b1),
        .cur_poc(16'd8),.col_poc(16'd5),.ref_pocs({16'd0,16'd0,16'd1,16'd5}),
        .ref_long(4'd2),.col_br(br),.col_ctr(84'd0),.target_ref_idx(4'd0),.target_ref_idx_l1(4'd0),
        .nbr_inter(p),.nbr_pred_l0(p),.nbr_pred_l1(5'd0),.nbr_mv_x_flat(mv),
        .nbr_mv_y_flat(60'd0),.nbr_ref_flat(idx),.nbr_ref_l1_flat(20'd0),.slice_is_b(1'b0),
        .amvp_mv_x_flat(x),.alt0(alt),.merge_valid(valid),.merge_valid_out(done),.merge_valid_s2(merge));
    integer n=0;
    task automatic check(input integer short_x,input integer long_x,input integer mask);
        begin
            @(negedge clk);start=1;@(negedge clk);start=0;
            while(!done) @(negedge clk);
            if($signed(x[11:0])!==short_x || $signed(alt[31:16])!==long_x || merge!==mask)
                $fatal(1,"case %0d got %0d %0d %b",n,$signed(x[11:0]),$signed(alt[31:16]),merge);
            n=n+1;
        end
    endtask
    initial begin
        repeat(5) @(negedge clk);rst_n=1;
        check(0,-7200,0); // current A may only predict a long-term reference
        if(valid!==0) $fatal(1,"spatial merge must stop before IBC");
        p=0;idx=0;
        br[41:0]={2'b11,16'd5,12'h8f8,12'd0};check(0,-7200,3);
        br[41:0]={2'b11,16'd1,12'h8f8,12'd0};check(0,-1800,3);
        tmvp=0;check(0,0,3); // P zero rotation must stop before currPic
        p=5'b00101;idx=20'h00800;mv[11:0]=27;
        check(27,0,1);
        $display("PASS IBC temporal isolation %d cases",n);
        $finish;
    end
    initial #10000 $fatal(1,"timeout");
endmodule
