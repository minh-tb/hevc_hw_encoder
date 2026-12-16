`timescale 1ns / 1ps
//=============================================================================
// scaling_list_lookup.v
// HEVC Quantization Scaling Matrix Weight & Custom Matrix Address Generator
//
// Storage order is raster within each signalled matrix. Only the true
// top-left coefficient uses the separately signalled DC value.
//=============================================================================

module scaling_list_lookup (
    input  wire [1:0] mode,
    input  wire [1:0] comp,
    input  wire [2:0] log2_size,
    input  wire       intra,
    input  wire [4:0] x,
    input  wire [4:0] y,
    output wire [9:0] addr,
    input  wire [7:0] data,
    output wire [7:0] weight
);

    localparam [511:0] INTRA8 = 512'h7358412f241d1918584636291f19161541362c231b1613122f29231e18141111241f1b18151210101d1916141211101019161311101010101815121110101010;
    localparam [511:0] INTER8 = 512'h5b473629211c1918473629211c1918143629211c1918141229211c1918141211211c1918141211101c1918141211101019181412111010101814121110101010;

    wire [2:0] matrix_id = (intra ? 3'd0 : 3'd3) + {1'b0, comp};
    // Only luma IDs 0 and 3 are sent for sizeId 3. A 32x32 chroma TU
    // inherits its own 16x16 matrix and DC, with 4x4 coefficient replication.
    wire inherit_chroma = log2_size == 3'd5 && comp != 0;
    wire       dc        = (log2_size >= 3'd4) && (x == 5'd0) && (y == 5'd0);

    wire [5:0] pos = (log2_size == 3'd2) ? {2'd0, y[1:0], x[1:0]} :
                     (log2_size == 3'd3) ? {y[2:0], x[2:0]} :
                     (log2_size == 3'd4) ? {y[3:1], x[3:1]} : {y[4:2], x[4:2]};

    wire [9:0] base = (log2_size == 3'd2) ? 16 * matrix_id :
                      (log2_size == 3'd3) ? 96 + 64 * matrix_id :
                      (log2_size == 3'd4 || inherit_chroma) ? 480 + 64 * matrix_id : 864 + (intra ? 0 : 64);

    assign addr = dc ? ((log2_size == 3'd4 || inherit_chroma) ? (992 + matrix_id) : (998 + !intra)) : (base + pos);

    wire [7:0] default_w = (log2_size == 3'd2 || dc) ? 8'd16 :
                           intra ? INTRA8[pos*8 +: 8] : INTER8[pos*8 +: 8];

    assign weight = (mode == 2'd2) ? data :
                    (mode == 2'd1) ? default_w : 8'd16;

endmodule
