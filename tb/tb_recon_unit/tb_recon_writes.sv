`timescale 1ns/1ps
// Exercise the registered v1 and v2 prediction write port using alternating
// banks. Read the previous TU while filling the next one, with gaps.
module tb_recon_writes #(parameter W=12);
    reg clk=0,rst_n=0;
    always #1 clk=~clk;
    reg wr=0,rd=0;
    reg [W-1:0] pixel;
    reg [5:0] x,y,u,v;
    reg [1:0] comp;
    wire ready,valid,rd_ready;
    wire [W-1:0] result;
    wire [1:0] plane;
    wire last;
    recon_unit #(.PIXEL_WIDTH(W),.REGISTER_PRED_WR(1)) dut(
        .clk(clk),.rst_n(rst_n),.depth_code(W==10 ? 2'd1 : 2'd2),.comp(comp),
        .pred_valid(wr),.pred_ready(ready),.pred_x(x),.pred_y(y),.pred_pixel(pixel),
        .pred_last(x==31 && y[4:0]==31),.res_valid(rd),.res_ready(rd_ready),.res_coeff(16'sd0),
        .res_x_pu(u),.res_y_pu(v),.res_x_ctu(u),.res_y_ctu(v),.res_last(u==31 && v[4:0]==31),
        .out_valid(valid),.out_ready(1'b1),.out_pixel(result),.out_last(last),.out_comp(plane));
    integer bank,t,seen=0;
    function automatic [W-1:0] value(input integer n,input integer p);
        value=(n*689+p*19+11)&((1<<W)-1);
    endfunction
    always @(negedge clk) if(rst_n && valid) begin
        if(result!==value(seen/1024,seen%1024) || plane!==(seen/1024)%3 || last!==(seen%1024==1023))
            $fatal(1,"sample %0d got %0d",seen,result);
        seen=seen+1;
    end
    initial begin
        repeat(4) @(negedge clk);rst_n=1;
        for(bank=0;bank<=6;bank=bank+1) begin
            for(t=0;t<1024;t=t+1) begin
                @(negedge clk);
                if(t%13==5) begin
                    wr=0;rd=0;pixel=0;x=0;y=0;
                    @(negedge clk);
                end
                wr=bank<6;rd=bank>0;
                x=t%32;y=32*(bank%2)+t/32;pixel=value(bank,t);
                u=x;v=y^32;comp=bank>0?(bank-1)%3:0;
                if(!ready || !rd_ready) $fatal(1,"unexpected stall");
            end
        end
        @(negedge clk);wr=0;rd=0;
        repeat(4) @(negedge clk);
        if(seen!=6144) $fatal(1,"missing data %d",seen);
        $display("PASS registered prediction writes, %0d bits, %0d pixels in alternating banks",W,seen);
        $finish;
    end
endmodule
