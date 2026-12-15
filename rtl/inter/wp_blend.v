`timescale 1ns / 1ps
//=============================================================================
// wp_blend.v
// HEVC Explicit Weighted Prediction Blender
//
// Shared by integer motion estimation (tz_search), fractional motion
// estimation (fme_search), and final motion compensation reconstruction.
// Unbiased 14-bit interpolation with log2_weight_denom = 6. Round once.
//=============================================================================

module wp_blend #(parameter PIXEL_WIDTH=10) (
    input  wire         [1:0] depth_code,
    input  wire signed [15:0] pred0,
    input  wire signed [15:0] pred1,
    input  wire        [15:0] tap0,
    input  wire        [15:0] tap1,
    input  wire               bi,
    output wire         [PIXEL_WIDTH-1:0] pixel
);

    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;
    wire [3:0] shift = 20 - sample_depth;
    wire [PIXEL_WIDTH-1:0] max_pel = (1 << sample_depth) - 1'b1;
    wire signed [24:0] a      = pred0 * $signed({1'b0, tap0[7:0]});
    wire signed [24:0] b      = pred1 * $signed({1'b0, tap1[7:0]});
    wire signed [12:0] o0 = $signed(tap0[15:8]) <<< (sample_depth - 8);
    wire signed [12:0] o1 = $signed(tap1[15:8]) <<< (sample_depth - 8);
    wire signed [25:0] round_bias = 26'sd1 <<< (shift - 1'b1);
    wire signed [25:0] result = bi ?
        (a + b + ((o0 + o1 + 26'sd1) <<< shift)) >>> (shift + 1'b1) :
        ((a + round_bias) >>> shift) + o0;

    assign pixel = (result < 0) ? 0 :
                   (result > $signed({1'b0,max_pel})) ? max_pel : result[PIXEL_WIDTH-1:0];
endmodule
