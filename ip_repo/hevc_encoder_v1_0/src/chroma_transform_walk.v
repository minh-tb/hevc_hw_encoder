`timescale 1ns/1ps

// Follow luma's Z order, stopping at the smallest 4x4 chroma transform.
// In 4:2:2 the two square blocks share a tree node and a scan slot.
module chroma_transform_walk (
    input  wire [1:0] chroma_format,
    input  wire [2:0] cu_l2,
    input  wire [5:0] cu_x, cu_y,
    input  wire [4:0] split_mask,
    input  wire [3:0] walk_idx,
    input  wire       bottom,
    output wire [4:0] node,
    output wire [3:0] slot,
    output wire [2:0] log2_size,
    output wire [5:0] x, y,
    output wire [3:0] next_walk,
    output wire       last_leaf
);
    wire full_x = chroma_format == 2'd3;
    wire full_y = chroma_format[1];
    wire [2:0] root_l2 = full_x ? cu_l2 : cu_l2 - 3'd1;
    wire branch = split_mask[0] && root_l2 > 3'd2;
    wire child = branch && root_l2 > 3'd3 && split_mask[3'd1 + {1'b0,walk_idx[3:2]}];
    wire [2:0] depth = child ? 3'd2 : branch ? 3'd1 : 3'd0;
    assign node = child ? 5'd5 + {1'b0,walk_idx} :
                  branch ? 5'd1 + {3'b0,walk_idx[3:2]} : 5'd0;
    assign slot = child ? walk_idx : branch ? {walk_idx[3:2],2'b00} : 4'd0;
    assign next_walk = child ? walk_idx + 4'd1 : branch ? walk_idx + 4'd4 : 4'd0;
    assign last_leaf = !branch || (child ? &walk_idx : &walk_idx[3:2]);
    assign log2_size = root_l2 - depth;

    wire [5:0] half_cu = 6'd1 << (cu_l2 - 3'd1);
    wire [5:0] quarter_cu = half_cu >> 1;
    wire [5:0] lx = cu_x | (slot[2] ? half_cu : 6'd0) | (slot[0] ? quarter_cu : 6'd0);
    wire [5:0] ly = cu_y | (slot[3] ? half_cu : 6'd0) | (slot[1] ? quarter_cu : 6'd0);
    assign x = full_x ? lx : lx >> 1;
    assign y = (full_y ? ly : ly >> 1) |
               (bottom && chroma_format == 2'd2 ? (6'd1 << log2_size) : 6'd0);
endmodule
