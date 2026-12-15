`timescale 1ns / 1ps

// ctu_read_budget.v
// H.265 A.3.3, 64x64 Main10 4:2:0. Count read_bits(1) for renormalization
// and bypass only. Neither raw PCM samples nor the end-of-CTU flag count.
module ctu_read_budget(
    input wire clk,rst_n,init,end_ctu,
    input wire [2:0] read_step,
    output reg error
);
    localparam MAX_READS=5*6144*10/3;
    reg [16:0] reads;
    reg ended;
    always @(posedge clk) begin
        if(!rst_n || init) begin
            reads<=0; ended<=0; error<=0;
        end else begin
            // read_step is registered inside range_coder.
            ended<=end_ctu;
            if (ended) reads<=0;
            else reads<=reads+read_step;
            if(reads>MAX_READS) error<=1;
        end
    end
endmodule
