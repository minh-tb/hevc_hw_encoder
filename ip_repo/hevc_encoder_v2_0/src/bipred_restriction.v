`timescale 1ns/1ps
// H.265 8.5.3.2.1, equations 8-102 and 8-103. Check complete luma
// vectors in quarter-pel units. Only a bi-predictive caller consumes
// the result. The 4x8 and 8x4 restriction is handled independently.
module bipred_restriction #(
    parameter MV_W = 12
) (
    input wire two_versions, block_8x8, same_picture,
    input wire [MV_W-1:0] x0, y0, x1, y1,
    output wire drop_l1
);
    wire frac0 = |{x0[1:0],y0[1:0]};
    wire frac1 = |{x1[1:0],y1[1:0]};
    wire identical = same_picture && x0==x1 && y0==y1;
    assign drop_l1 = two_versions && block_8x8 && frac0 && frac1 && !identical;
endmodule
