`timescale 1ns / 1ps

// ctu_read_budget.v
// H.265 A.3.2, A.3.3 and A.3.5, 64x64 CTU. Count read_bits(1) for renormalization
// and bypass only. Neither raw PCM samples nor the end-of-CTU flag count.
module ctu_read_budget(
    input wire clk,rst_n,init,end_ctu,
    input wire [1:0] depth_code,
    input wire [1:0] chroma_format,
    input wire [2:0] read_step,
    output reg error
);
    // Floor of 5 * RawCtuBits / 3. The 12-bit 4:4:4 bound is
    // 245760 read bits, leaving enough headroom for the final read_step.
    reg [17:0] max_reads, reads;
    always @* begin
        case (chroma_format)
            0: max_reads = depth_code == 0 ? 18'd54613 :
                           depth_code == 2 ? 18'd81920 : 18'd68266;
            2: max_reads = depth_code == 0 ? 18'd109226 :
                           depth_code == 2 ? 18'd163840 : 18'd136533;
            3: max_reads = depth_code == 0 ? 18'd163840 :
                           depth_code == 2 ? 18'd245760 : 18'd204800;
            default: max_reads = depth_code == 0 ? 18'd81920 :
                                 depth_code == 2 ? 18'd122880 : 18'd102400;
        endcase
    end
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
