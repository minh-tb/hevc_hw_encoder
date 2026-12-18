`timescale 1ns/1ps
// Implicit RDPCM follows the actual prediction angle. For inter TUs,
// compare absolute residual sums with both directional difference sums.
module rdpcm_select (
    input wire clk, valid, enabled, intra,
    input wire [5:0] angle,
    input wire signed [15:0] sample,
    input wire [4:0] x, y,
    output wire [1:0] mode
);
    reg signed [15:0] left;
    reg signed [15:0] above [0:31];
    // Register this sample's costs beside the preceding prefix sums.
    // Include the registered tail combinationally so the transform can
    // consume the final decision on the edge immediately after last valid.
    reg [16:0] direct_q, h_q, v_q;
    reg [26:0] raw_prefix, h_prefix, v_prefix;
    wire [26:0] raw = raw_prefix + direct_q;
    wire [26:0] horizontal = h_prefix + h_q;
    wire [26:0] vertical = v_prefix + v_q;
    wire first = x == 0 && y == 0;
    function automatic [16:0] magnitude;
        input signed [16:0] v;
        magnitude = v < 0 ? -v : v;
    endfunction
    wire [16:0] direct = magnitude(sample);
    wire [16:0] h = x == 0 ? direct : magnitude(sample - left);
    wire [16:0] v = y == 0 ? direct : magnitude(sample - above[x]);
    always @(posedge clk) begin
        if (valid && enabled && !intra) begin
            left <= sample;
            above[x] <= sample;
            direct_q <= direct;
            h_q <= h;
            v_q <= v;
            raw_prefix <= first ? 27'd0 : raw;
            h_prefix <= first ? 27'd0 : horizontal;
            v_prefix <= first ? 27'd0 : vertical;
        end
    end
    wire [1:0] explicit_mode = horizontal >= raw && vertical >= raw ? 2'd0 :
                               horizontal <= vertical ? 2'd1 : 2'd2;
    wire [1:0] implicit_mode = angle == 10 ? 2'd1 : angle == 26 ? 2'd2 : 2'd0;
    assign mode = !enabled ? 2'd0 : intra ? implicit_mode : explicit_mode;
endmodule
