`timescale 1ns / 1ps

// ctu_read_budget.v
// H.265 A.3.2, A.3.3 and A.3.5, 64x64 4:2:0. Count read_bits(1) for renormalization
// and bypass only. Neither raw PCM samples nor the end-of-CTU flag count.
module ctu_read_budget(
    input wire clk,rst_n,init,end_ctu,
    input wire [1:0] depth_code,
    input wire [2:0] read_step,
    output reg error
);
    // 5 * RawCtuBits / 3 including both chroma planes.
    wire [16:0] max_reads = depth_code == 0 ? 17'd81920 :
                            depth_code == 2 ? 17'd122880 : 17'd102400;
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
            if(reads>max_reads) error<=1;
        end
    end
endmodule
