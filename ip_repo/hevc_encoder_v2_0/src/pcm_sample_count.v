`timescale 1ns / 1ps
// Number of planar PCM samples shared by rate estimation, CU replay and
// byte packing. The encoder admits I_PCM at CU sizes 8, 16 and 32.
module pcm_sample_count (
    input wire [1:0] chroma_format,
    input wire [2:0] log2_size,
    output wire [11:0] samples
);
    wire [11:0] luma = log2_size == 5 ? 12'd1024 :
                       log2_size == 4 ? 12'd256 : 12'd64;
    assign samples = chroma_format == 0 ? luma :
                     chroma_format == 1 ? luma + (luma >> 1) :
                     chroma_format == 2 ? luma << 1 : luma + (luma << 1);
endmodule
