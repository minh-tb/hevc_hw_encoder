`timescale 1ns / 1ps
// Byte offsets for eight planar 16-bit DPB pictures, sixteen source slots
// and the segment scratch area. Inputs are derived from coded dimensions.
module picture_memory_layout #(
    parameter EXTENDED_PROFILE_EN = 0
)(
    input wire [1:0] cfg_chroma_format,
    input wire [23:0] luma_samples,
    input wire [11:0] total_ctus,
    output wire [31:0] cb_offset, cr_offset, slot_stride,
    output wire [32:0] source_base, segment_base, memory_end
);
    wire [31:0] luma = {7'd0, luma_samples, 1'b0};
    wire [31:0] chroma = cfg_chroma_format == 0 ? 0 :
                         cfg_chroma_format == 1 ? luma >> 2 :
                         cfg_chroma_format == 2 ? luma >> 1 : luma;
    assign cb_offset = luma;
    assign cr_offset = luma + chroma;
    assign slot_stride = luma + (chroma << 1);
    assign source_base = {slot_stride[29:0], 3'd0};
    assign segment_base = source_base + ({21'd0, total_ctus} << (EXTENDED_PROFILE_EN ? 19 : 18));
    assign memory_end = segment_base + ({21'd0, total_ctus} << (EXTENDED_PROFILE_EN ? 16 : 15));
endmodule
