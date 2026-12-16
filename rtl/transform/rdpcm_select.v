`timescale 1ns/1ps
// Implicit RDPCM follows the actual prediction angle. For inter TUs,
// compare absolute residual sums with both directional difference sums.
module rdpcm_select (
    input wire clk, valid, enabled, intra,
    input wire [5:0] angle,
    input wire signed [12:0] sample,
    input wire [4:0] x, y,
    output wire [1:0] mode
);
    reg signed [12:0] left;
    reg signed [12:0] above [0:31];
    reg [22:0] raw, horizontal, vertical;
    wire first = x == 0 && y == 0;
    function automatic [13:0] magnitude;
        input signed [13:0] v;
        magnitude = v < 0 ? -v : v;
    endfunction
    wire [13:0] direct = magnitude(sample);
    wire [13:0] h = x == 0 ? direct : magnitude(sample - left);
    wire [13:0] v = y == 0 ? direct : magnitude(sample - above[x]);
    always @(posedge clk) begin
        if (valid && enabled && !intra) begin
            left <= sample;
            above[x] <= sample;
            raw <= first ? direct : raw + direct;
            horizontal <= first ? h : horizontal + h;
            vertical <= first ? v : vertical + v;
        end
    end
    wire [1:0] explicit_mode = horizontal >= raw && vertical >= raw ? 2'd0 :
                               horizontal <= vertical ? 2'd1 : 2'd2;
    wire [1:0] implicit_mode = angle == 10 ? 2'd1 : angle == 26 ? 2'd2 : 2'd0;
    assign mode = !enabled ? 2'd0 : intra ? implicit_mode : explicit_mode;
endmodule
