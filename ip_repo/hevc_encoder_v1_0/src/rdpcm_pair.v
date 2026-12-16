`timescale 1ns/1ps

// Raster pairs. On encode use the previous residual, on decode accumulate
// deltas at full precision and saturate only the exposed reconstructed values.
// The first row or column initializes history, even for consecutive TUs.
module rdpcm_pair (
    input wire clk, valid, inverse, vertical,
    input wire [4:0] x, y,
    input wire signed [15:0] a, b,
    output wire signed [15:0] p, q
);
    reg signed [20:0] left;
    reg signed [20:0] even [0:15];
    reg signed [20:0] odd  [0:15];
    wire signed [20:0] av = {{5{a[15]}},a};
    wire signed [20:0] bv = {{5{b[15]}},b};
    wire signed [20:0] prev0 = vertical ? (y == 0 ? 21'sd0 : even[x[4:1]])
                                        : (x == 0 ? 21'sd0 : left);
    wire signed [20:0] prev1 = y == 0 ? 21'sd0 : odd[x[4:1]];
    wire signed [20:0] sum0 = av + prev0;
    wire signed [20:0] sum1 = vertical ? bv + prev1 : (av + bv) + prev0;
    function automatic signed [15:0] sat16;
        input signed [20:0] v;
        begin
            if (v > 32767) sat16 = 16'sh7fff;
            else if (v < -32768) sat16 = 16'sh8000;
            else sat16 = v[15:0];
        end
    endfunction
    assign p = sat16(inverse ? sum0 : av - prev0);
    assign q = sat16(inverse ? sum1 : bv - (vertical ? prev1 : av));
    always @(posedge clk) begin
        if (valid && vertical) begin
            even[x[4:1]] <= inverse ? sum0 : av;
            odd[x[4:1]]  <= inverse ? sum1 : bv;
        end
        if (valid && !vertical) left <= inverse ? sum1 : bv;
    end
endmodule
