`timescale 1ns / 1ps
//=============================================================================
// wp_blend.v
// HEVC Main10 Explicit Weighted Prediction Blender
//
// Shared by integer motion estimation (tz_search), fractional motion
// estimation (fme_search), and final motion compensation reconstruction.
// Inputs carry four fractional bits (including integer samples: pel << 4),
// blended with explicit log2_weight_denom = 6 and rounded once to 10-bit [0, 1023].
//=============================================================================

module wp_blend (
    input  wire signed [15:0] pred0,
    input  wire signed [15:0] pred1,
    input  wire        [15:0] tap0,
    input  wire        [15:0] tap1,
    input  wire               bi,
    output wire         [9:0] pixel
);

    wire signed [24:0] a      = pred0 * $signed({1'b0, tap0[7:0]});
    wire signed [24:0] b      = pred1 * $signed({1'b0, tap1[7:0]});
    wire signed [10:0] o0     = $signed(tap0[15:8]) * 4;
    wire signed [10:0] o1     = $signed(tap1[15:8]) * 4;
    wire signed [25:0] result = bi ?
        (a + b + ((o0 + o1 + 26'sd1) <<< 10)) >>> 11 :
        ((a + 26'sd512) >>> 10) + o0;

    assign pixel = (result < 0)    ? 10'd0 :
                   (result > 1023) ? 10'd1023 : result[9:0];

endmodule
