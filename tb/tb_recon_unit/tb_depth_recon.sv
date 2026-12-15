`timescale 1ns/1ps
module tb_depth_recon;
    reg clk=0, rst_n=0;
    always #5 clk=~clk;
    reg [1:0] depth, plane;
    reg [11:0] original, pred;
    reg input_valid=0, ready=1;
    wire diff_valid, valid;
    wire signed [12:0] diff;
    reg signed [15:0] override_res;
    reg override_en;
    wire signed [15:0] residual = override_en ? override_res : {{3{diff[12]}},diff};
    wire [11:0] result;
    wire [1:0] out_comp;
    wire last;
    residual_sub #(.PIXEL_WIDTH(12)) u_sub(
        .clk(clk),.rst_n(rst_n),.is_intra(1'b1),
        .orig_valid(input_valid),.orig_pixel(original),
        .intra_pred_valid(input_valid),.intra_pred_pixel(pred),
        .intra_pred_x(6'd0),.intra_pred_y(6'd0),.res_valid(diff_valid),.residual(diff));
    recon_unit #(.PIXEL_WIDTH(12)) dut(
        .clk(clk),.rst_n(rst_n),.depth_code(depth),.comp(plane),
        .pred_valid(input_valid),.pred_pixel(pred),.pred_x(6'd0),.pred_y(6'd0),.pred_last(1'b1),
        .res_valid(diff_valid),.res_coeff(residual),.res_x_pu(6'd0),.res_y_pu(6'd0),
        .res_x_ctu(6'd0),.res_y_ctu(6'd0),.res_last(1'b1),
        .out_valid(valid),.out_ready(ready),.out_pixel(result),.out_last(last),.out_comp(out_comp));
    integer d,c,k,maxval,want,checked=0,high=0;
    reg [63:0] sse;
    initial begin
        repeat(2) @(negedge clk);
        rst_n=1;
        for(d=0;d<3;d=d+1)
        for(c=0;c<3;c=c+1)
        for(k=0;k<40;k=k+1) begin
            depth=d; plane=c; maxval=(1<<(8+2*d))-1;
            pred=(k==0) ? 0 : (k==1) ? maxval : $urandom & maxval;
            original=(k==0) ? maxval : (k==1) ? 0 : $urandom & maxval;
            override_en=(k==2 || k==3);
            override_res=(k==2) ? 16'sh7fff : 16'sh8000;
            want=(k==2) ? maxval : (k==3) ? 0 : original;
            input_valid=1;
            @(negedge clk); input_valid=0;
            if(!diff_valid || $signed(diff)!==$signed({1'b0,original})-$signed({1'b0,pred}))
                $fatal(1,"Residual for %d minus %d = %d",original,pred,diff);
            if(d==2 && k==0) begin
                sse=1024*$signed(diff)*$signed(diff);
                if(sse!==64'd17171481600) $fatal(1,"Unexpected maximum SSE %d",sse);
            end
            repeat (2) @(negedge clk);
            ready=0;
            repeat(2) begin
                @(negedge clk);
                if (!valid || result!==want || !last || out_comp!==plane)
                    $fatal(1,"Depth %d p=%d res=%d expected %d got %d valid %b",d,pred,residual,want,result,valid);
            end
            checked=checked+1;
            if(result>1023) high=high+1;
            ready=1; @(negedge clk);
        end
        if(!high) $fatal(1,"12-bit reconstruction was never exercised");
        $display("PASS %0d reconstructed samples, %0d above 1023, stalls and signed clipping",checked,high);
        $finish;
    end
endmodule
