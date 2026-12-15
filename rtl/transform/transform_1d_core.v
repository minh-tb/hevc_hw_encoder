//=============================================================================
// transform_1d_core.v
// Unified 1D Forward and Inverse Transform Core for HEVC
// Supports:
//   - 4-point, 8-point, 16-point, 32-point 1D DCT-II (HEVC Table 9-15)
//   - 4-point 1D DST-VII for 4x4 Intra Luma (HEVC Table 9-16 / Section 8.4.5.3.1.2)
//
// Mapped from HM 18.0:
//   TLibCommon/TComTrQuant.cpp
//   - partialButterfly4(), partialButterfly8(), partialButterfly16(), partialButterfly32()
//   - fastForwardDst(), fastInverseDst()
//   - partialButterflyInverse4(), partialButterflyInverse8(), etc.
//=============================================================================

`timescale 1ns / 1ps
`include "parameter_pkg.vh"

module transform_1d_core (
    input  wire [1:0]   depth_code,
    input  wire         clk,
    input  wire         rst_n,

    // Control
    input  wire         fwd_inv_n,          // 1=Forward, 0=Inverse
    input  wire [2:0]   tu_size_log2,       // 2=4pt, 3=8pt, 4=16pt, 5=32pt
    input  wire         is_dst7,            // 1=DST-VII (4x4 Intra Luma only)
    input  wire         is_second_pass,     // 0=Row Pass (1st), 1=Col Pass (2nd)

    // Streaming 1D vector input (up to 32 samples)
    input  wire         in_valid,
    output wire         in_ready,
    input  wire [511:0] in_vec,             // 32 x signed 16-bit samples

    // Streaming 1D vector output (up to 32 samples)
    output reg          out_valid,
    input  wire         out_ready,
    output reg  [511:0] out_vec             // 32 x signed 16-bit coefficients
);

    reg s1_fold_active;
    reg s1_fast4_valid;
    reg [3:0] s1_fold_step;
    reg [3:0] s1_max_step;
    reg d1_valid;
    reg [3:0] d1_step;
    reg d1_is_last;
    reg d2_valid;
    reg [3:0] d2_step;
    reg d2_is_last;
    reg s2_valid;
    wire s3_ready  = out_ready | ~out_valid;
    wire pipe_adv  = s3_ready  | ~s2_valid;
    assign in_ready = pipe_adv & ~s1_fold_active & ~(d1_valid & d1_is_last);

    // Unpack input vector
    wire signed [15:0] src [0:31];
    genvar gi;
    generate
        for (gi = 0; gi < 32; gi = gi + 1) begin : gen_src
            assign src[gi] = in_vec[gi*16 +: 16];
        end
    endgenerate

    //-------------------------------------------------------------------------
    // Shift & Rounding Values (Parameterized for BIT_DEPTH = 8 or 10)
    // Forward:
    //   shift_1st = tu_size_log2 - 2 + 1 + BitDepth - 8 = tu_size_log2 + (BitDepth - 9)
    //   shift_2nd = tu_size_log2 - 2 + 8                = tu_size_log2 + 6
    // Inverse:
    //   shift_1st = 7
    //   shift_2nd = 20 - BitDepth (10 for 10-bit, 12 for 8-bit)
    //-------------------------------------------------------------------------
    function automatic [4:0] get_depth(input [1:0] code);
        case (code)
            0: get_depth = 8;
            2: get_depth = 12;
            default: get_depth = 10;
        endcase
    endfunction
    wire [4:0] sample_depth = get_depth(depth_code);
    reg [4:0] shift_val;
    always @(*) begin
        if (fwd_inv_n) begin
            // Forward
            if (!is_second_pass)
                shift_val = {2'd0, tu_size_log2} + sample_depth - 5'd9;
            else
                shift_val = {2'd0, tu_size_log2} + 5'd6;
        end else begin
            // Inverse
            if (!is_second_pass)
                shift_val = 5'd7;
            else
                shift_val = 5'd20 - sample_depth;
        end
    end

    // Clipping helper
    localparam signed [31:0] MIN_VAL = -32768;
    localparam signed [31:0] MAX_VAL = 32767;

    function automatic signed [15:0] clip_s16;
        input signed [31:0] val;
        begin
            if (val > MAX_VAL) clip_s16 = 16'sd32767;
            else if (val < MIN_VAL) clip_s16 = -16'sd32768;
            else clip_s16 = val[15:0];
        end
    endfunction

    //-------------------------------------------------------------------------
    // 1D Transform Transform Computations
    //-------------------------------------------------------------------------
    //-------------------------------------------------------------------------
    // Sign-extended 32-bit input samples
    //-------------------------------------------------------------------------
    wire signed [31:0] s [0:31];
    genvar gs;
    generate
        for (gs = 0; gs < 32; gs = gs + 1) begin : gen_s
            assign s[gs] = $signed({{16{src[gs][15]}}, src[gs]});
        end
    endgenerate

    //=========================================================================
    // Forward Even/Odd Butterfly Cascade
    //=========================================================================
    wire signed [31:0] e32_f [0:15];
    wire signed [31:0] o32_f [0:15];
    genvar k32;
    generate
        for (k32 = 0; k32 < 16; k32 = k32 + 1) begin : gen_bf_32
            assign e32_f[k32] = s[k32] + s[31 - k32];
            assign o32_f[k32] = s[k32] - s[31 - k32];
        end
    endgenerate

    wire signed [31:0] in16 [0:15];
    wire signed [31:0] e16_f [0:7];
    wire signed [31:0] o16_f [0:7];
    genvar k16;
    generate
        for (k16 = 0; k16 < 16; k16 = k16 + 1) begin : gen_in16
            assign in16[k16] = (tu_size_log2 == 3'd5) ? e32_f[k16] : s[k16];
        end
        for (k16 = 0; k16 < 8; k16 = k16 + 1) begin : gen_bf_16
            assign e16_f[k16] = in16[k16] + in16[15 - k16];
            assign o16_f[k16] = in16[k16] - in16[15 - k16];
        end
    endgenerate

    wire signed [31:0] in8 [0:7];
    wire signed [31:0] e8_f [0:3];
    wire signed [31:0] o8_f [0:3];
    genvar k8;
    generate
        for (k8 = 0; k8 < 8; k8 = k8 + 1) begin : gen_in8
            assign in8[k8] = (tu_size_log2 >= 3'd4) ? e16_f[k8] : s[k8];
        end
        for (k8 = 0; k8 < 4; k8 = k8 + 1) begin : gen_bf_8
            assign e8_f[k8] = in8[k8] + in8[7 - k8];
            assign o8_f[k8] = in8[k8] - in8[7 - k8];
        end
    endgenerate

    wire signed [31:0] in4 [0:3];
    genvar k4;
    generate
        for (k4 = 0; k4 < 4; k4 = k4 + 1) begin : gen_in4
            assign in4[k4] = (tu_size_log2 >= 3'd3) ? e8_f[k4] : s[k4];
        end
    endgenerate

    wire signed [31:0] e4_f [0:1];
    wire signed [31:0] o4_f [0:1];
    assign e4_f[0] = in4[0] + in4[3];
    assign e4_f[1] = in4[1] + in4[2];
    assign o4_f[0] = in4[0] - in4[3];
    assign o4_f[1] = in4[1] - in4[2];

    //=========================================================================
    // Multiplexed Odd Vector Inputs (Shared between Forward and Inverse)
    //=========================================================================
    wire signed [31:0] v32 [0:15];
    genvar kv32;
    generate
        for (kv32 = 0; kv32 < 16; kv32 = kv32 + 1) begin : gen_v32
            assign v32[kv32] = fwd_inv_n ? o32_f[kv32] : s[2*kv32 + 1];
        end
    endgenerate

    wire signed [31:0] v16 [0:7];
    genvar kv16;
    generate
        for (kv16 = 0; kv16 < 8; kv16 = kv16 + 1) begin : gen_v16
            assign v16[kv16] = fwd_inv_n ? o16_f[kv16] : ((tu_size_log2 == 3'd5) ? s[4*kv16 + 2] : s[2*kv16 + 1]);
        end
    endgenerate

    wire signed [31:0] v8 [0:3];
    genvar kv8;
    generate
        for (kv8 = 0; kv8 < 4; kv8 = kv8 + 1) begin : gen_v8
            assign v8[kv8] = fwd_inv_n ? o8_f[kv8] : ((tu_size_log2 == 3'd5) ? s[8*kv8 + 4] :
                                                      (tu_size_log2 == 3'd4) ? s[4*kv8 + 2] : s[2*kv8 + 1]);
        end
    endgenerate

    wire signed [31:0] v4 [0:1];
    genvar kv4;
    generate
        for (kv4 = 0; kv4 < 2; kv4 = kv4 + 1) begin : gen_v4
            assign v4[kv4] = fwd_inv_n ? o4_f[kv4] : ((tu_size_log2 == 3'd5) ? s[16*kv4 + 8] :
                                                      (tu_size_log2 == 3'd4) ? s[8*kv4 + 4]  :
                                                      (tu_size_log2 == 3'd3) ? s[4*kv4 + 2]  : s[2*kv4 + 1]);
        end
    endgenerate

    wire signed [31:0] ev4 [0:1];
    assign ev4[0] = fwd_inv_n ? e4_f[0] : s[0];
    assign ev4[1] = fwd_inv_n ? e4_f[1] : ((tu_size_log2 == 3'd5) ? s[16] :
                                           (tu_size_log2 == 3'd4) ? s[8]  :
                                           (tu_size_log2 == 3'd3) ? s[4]  : s[2]);

    //=========================================================================
    // Stage 1 Registers: Capture Input Butterflies, Odd Vectors & Control
    //=========================================================================
    reg                    s1_fwd_inv_n;
    reg [2:0]              s1_tu_size_log2;
    reg                    s1_is_dst7;
    reg [4:0]              s1_shift_val;
    reg signed [20:0]      s1_v32   [0:15];
    reg signed [20:0]      s1_v16   [0:7];
    reg signed [20:0]      s1_v8    [0:3];
    reg signed [31:0]      s1_v4    [0:1];
    reg signed [31:0]      s1_ev4   [0:1];
    reg signed [31:0]      s1_c0_dst, s1_c1_dst, s1_c2_dst, s1_c3_dst, s1_c4_dst;

    // 4-point DST-VII Pre-Butterfly Terms (Stage 1)
    wire signed [31:0] c0_dst = fwd_inv_n ? (s[0] + s[3]) : (s[0] + s[2]);
    wire signed [31:0] c1_dst = fwd_inv_n ? (s[1] + s[3]) : (s[2] + s[3]);
    wire signed [31:0] c2_dst = fwd_inv_n ? (s[0] - s[1]) : (s[0] - s[3]);
    wire signed [31:0] c3_dst = 32'sd74 * (fwd_inv_n ? s[2] : s[1]);
    wire signed [31:0] c4_dst = 32'sd74 * (fwd_inv_n ? (s[0] + s[1] - s[3]) : (s[0] - s[2] + s[3]));

    integer st1_i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1_fold_active  <= 1'b0;
            s1_fast4_valid  <= 1'b0;
            s1_fold_step    <= 4'd0;
            s1_max_step     <= 4'd0;
            s1_fwd_inv_n    <= 1'b1;
            s1_tu_size_log2 <= 3'd2;
            s1_is_dst7      <= 1'b0;
            s1_shift_val    <= 5'd4;
            for (st1_i = 0; st1_i < 16; st1_i = st1_i + 1) s1_v32[st1_i] <= 21'sd0;
            for (st1_i = 0; st1_i < 8;  st1_i = st1_i + 1) s1_v16[st1_i] <= 21'sd0;
            for (st1_i = 0; st1_i < 4;  st1_i = st1_i + 1) s1_v8[st1_i]  <= 21'sd0;
            for (st1_i = 0; st1_i < 2;  st1_i = st1_i + 1) begin
                s1_v4[st1_i]  <= 32'sd0;
                s1_ev4[st1_i] <= 32'sd0;
            end
            s1_c0_dst <= 32'sd0; s1_c1_dst <= 32'sd0; s1_c2_dst <= 32'sd0;
            s1_c3_dst <= 32'sd0; s1_c4_dst <= 32'sd0;
        end else if (pipe_adv) begin
            if (!s1_fold_active) begin
                s1_fast4_valid <= 1'b0;
                if (in_valid && !(d1_valid && d1_is_last)) begin
                    s1_fwd_inv_n    <= fwd_inv_n;
                    s1_tu_size_log2 <= tu_size_log2;
                    s1_is_dst7      <= is_dst7;
                    s1_shift_val    <= shift_val;
                    for (st1_i = 0; st1_i < 16; st1_i = st1_i + 1) s1_v32[st1_i] <= v32[st1_i][20:0];
                    for (st1_i = 0; st1_i < 8;  st1_i = st1_i + 1) s1_v16[st1_i] <= v16[st1_i][20:0];
                    for (st1_i = 0; st1_i < 4;  st1_i = st1_i + 1) s1_v8[st1_i]  <= v8[st1_i][20:0];
                    for (st1_i = 0; st1_i < 2;  st1_i = st1_i + 1) begin
                        s1_v4[st1_i]  <= v4[st1_i];
                        s1_ev4[st1_i] <= ev4[st1_i];
                    end
                    s1_c0_dst <= c0_dst;
                    s1_c1_dst <= c1_dst;
                    s1_c2_dst <= c2_dst;
                    s1_c3_dst <= c3_dst;
                    s1_c4_dst <= c4_dst;

                    if (tu_size_log2 == 3'd2) begin
                        s1_fast4_valid <= 1'b1;
                    end else begin
                        s1_fold_active <= 1'b1;
                        s1_fold_step   <= 4'd0;
                        s1_max_step    <= (tu_size_log2 == 3'd3) ? 4'd0 :
                                          (tu_size_log2 == 3'd4) ? 4'd2 : 4'd10;
                    end
                end
            end else begin
                s1_fast4_valid <= 1'b0;
                if (s1_fold_step == s1_max_step) begin
                    s1_fold_active <= 1'b0;
                    s1_fold_step   <= 4'd0;
                end else begin
                    s1_fold_step <= s1_fold_step + 4'd1;
                end
            end
        end
    end

    //=========================================================================
    // Stage 2A: Time-Multiplexed 32-DSP Basis Multiplier Engine
    //   step 0    : m8[0..3]     (4x4 on p=0..15)
    //   step 1..2 : m16[0..7]    (4x8 per step on p=0..31)
    //   step 3..10: m32[0..15]   (2x16 per step on p=0..31)
    //=========================================================================
    reg signed [20:0] op_a [0:31];
    reg signed [7:0]  op_b [0:31];
    integer op_i;

    always @(*) begin
        for (op_i = 0; op_i < 32; op_i = op_i + 1) begin
            op_a[op_i] = 21'sd0;
            op_b[op_i] = 8'sd0;
        end

        // Operand A muxing (max 3:1 per lane)
        for (op_i = 0; op_i < 16; op_i = op_i + 1) begin
            if (s1_fold_step == 4'd0) begin
                op_a[op_i] = s1_v8[op_i & 3];
            end else if ((s1_fold_step == 4'd1) || (s1_fold_step == 4'd2)) begin
                op_a[op_i] = s1_v16[op_i & 7];
            end else begin
                op_a[op_i] = s1_v32[op_i];
            end
        end
        for (op_i = 16; op_i < 32; op_i = op_i + 1) begin
            if ((s1_fold_step == 4'd1) || (s1_fold_step == 4'd2)) begin
                op_a[op_i] = s1_v16[op_i & 7];
            end else begin
                op_a[op_i] = s1_v32[op_i - 16];
            end
        end

        // Operand B Table 9-15 Coefficient ROM
        case (s1_fold_step)
            4'd0: begin // m8[0..3]
                op_b[0]= 8'sd89;  op_b[1]= 8'sd75;  op_b[2]= 8'sd50;  op_b[3]= 8'sd18;
                op_b[4]= 8'sd75;  op_b[5]=-8'sd18;  op_b[6]=-8'sd89;  op_b[7]=-8'sd50;
                op_b[8]= 8'sd50;  op_b[9]=-8'sd89;  op_b[10]= 8'sd18; op_b[11]= 8'sd75;
                op_b[12]= 8'sd18; op_b[13]=-8'sd50; op_b[14]= 8'sd75; op_b[15]=-8'sd89;
            end
            4'd1: begin // m16[0..3]
                op_b[0]= 8'sd90;  op_b[1]= 8'sd87;  op_b[2]= 8'sd80;  op_b[3]= 8'sd70;  op_b[4]= 8'sd57;  op_b[5]= 8'sd43;  op_b[6]= 8'sd25;  op_b[7]= 8'sd9;
                op_b[8]= 8'sd87;  op_b[9]= 8'sd57;  op_b[10]= 8'sd9;  op_b[11]=-8'sd43; op_b[12]=-8'sd80; op_b[13]=-8'sd90; op_b[14]=-8'sd70; op_b[15]=-8'sd25;
                op_b[16]= 8'sd80; op_b[17]= 8'sd9;  op_b[18]=-8'sd70; op_b[19]=-8'sd87; op_b[20]=-8'sd25; op_b[21]= 8'sd57; op_b[22]= 8'sd90; op_b[23]= 8'sd43;
                op_b[24]= 8'sd70; op_b[25]=-8'sd43; op_b[26]=-8'sd87; op_b[27]= 8'sd9;  op_b[28]= 8'sd90; op_b[29]= 8'sd25; op_b[30]=-8'sd80; op_b[31]=-8'sd57;
            end
            4'd2: begin // m16[4..7]
                op_b[0]= 8'sd57;  op_b[1]=-8'sd80; op_b[2]=-8'sd25; op_b[3]= 8'sd90;  op_b[4]=-8'sd9;  op_b[5]=-8'sd87; op_b[6]= 8'sd43;  op_b[7]= 8'sd70;
                op_b[8]= 8'sd43;  op_b[9]=-8'sd90; op_b[10]= 8'sd57; op_b[11]= 8'sd25; op_b[12]=-8'sd87; op_b[13]= 8'sd70; op_b[14]= 8'sd9;  op_b[15]=-8'sd80;
                op_b[16]= 8'sd25; op_b[17]=-8'sd70; op_b[18]= 8'sd90; op_b[19]=-8'sd80; op_b[20]= 8'sd43; op_b[21]= 8'sd9; op_b[22]=-8'sd57; op_b[23]= 8'sd87;
                op_b[24]= 8'sd9;  op_b[25]=-8'sd25; op_b[26]= 8'sd43; op_b[27]=-8'sd57; op_b[28]= 8'sd70; op_b[29]=-8'sd80; op_b[30]= 8'sd87; op_b[31]=-8'sd90;
            end
            4'd3: begin // m32[0], m32[1]
                op_b[0]= 8'sd90;  op_b[1]= 8'sd90;  op_b[2]= 8'sd88;  op_b[3]= 8'sd85;  op_b[4]= 8'sd82;  op_b[5]= 8'sd78;  op_b[6]= 8'sd73;  op_b[7]= 8'sd67;
                op_b[8]= 8'sd61;  op_b[9]= 8'sd54;  op_b[10]= 8'sd46; op_b[11]= 8'sd38; op_b[12]= 8'sd31; op_b[13]= 8'sd22; op_b[14]= 8'sd13; op_b[15]= 8'sd4;
                op_b[16]= 8'sd90; op_b[17]= 8'sd82; op_b[18]= 8'sd67; op_b[19]= 8'sd46; op_b[20]= 8'sd22; op_b[21]=-8'sd4; op_b[22]=-8'sd31; op_b[23]=-8'sd54;
                op_b[24]=-8'sd73; op_b[25]=-8'sd85; op_b[26]=-8'sd90; op_b[27]=-8'sd88; op_b[28]=-8'sd78; op_b[29]=-8'sd61; op_b[30]=-8'sd38; op_b[31]=-8'sd13;
            end
            4'd4: begin // m32[2], m32[3]
                op_b[0]= 8'sd88;  op_b[1]= 8'sd67;  op_b[2]= 8'sd31;  op_b[3]=-8'sd13; op_b[4]=-8'sd54; op_b[5]=-8'sd82; op_b[6]=-8'sd90; op_b[7]=-8'sd78;
                op_b[8]=-8'sd46;  op_b[9]=-8'sd4;   op_b[10]= 8'sd38; op_b[11]= 8'sd73; op_b[12]= 8'sd90; op_b[13]= 8'sd85; op_b[14]= 8'sd61; op_b[15]= 8'sd22;
                op_b[16]= 8'sd85; op_b[17]= 8'sd46; op_b[18]=-8'sd13; op_b[19]=-8'sd67; op_b[20]=-8'sd90; op_b[21]=-8'sd73; op_b[22]=-8'sd22; op_b[23]= 8'sd38;
                op_b[24]= 8'sd82; op_b[25]= 8'sd88; op_b[26]= 8'sd54; op_b[27]=-8'sd4; op_b[28]=-8'sd61; op_b[29]=-8'sd90; op_b[30]=-8'sd78; op_b[31]=-8'sd31;
            end
            4'd5: begin // m32[4], m32[5]
                op_b[0]= 8'sd82;  op_b[1]= 8'sd22;  op_b[2]=-8'sd54; op_b[3]=-8'sd90; op_b[4]=-8'sd61; op_b[5]= 8'sd13;  op_b[6]= 8'sd78;  op_b[7]= 8'sd85;
                op_b[8]= 8'sd31;  op_b[9]=-8'sd46;  op_b[10]=-8'sd90; op_b[11]=-8'sd67; op_b[12]= 8'sd4; op_b[13]= 8'sd73; op_b[14]= 8'sd88; op_b[15]= 8'sd38;
                op_b[16]= 8'sd78; op_b[17]=-8'sd4;  op_b[18]=-8'sd82; op_b[19]=-8'sd73; op_b[20]= 8'sd13; op_b[21]= 8'sd85; op_b[22]= 8'sd67; op_b[23]=-8'sd22;
                op_b[24]=-8'sd88; op_b[25]=-8'sd61; op_b[26]= 8'sd31; op_b[27]= 8'sd90; op_b[28]= 8'sd54; op_b[29]=-8'sd38; op_b[30]=-8'sd90; op_b[31]=-8'sd46;
            end
            4'd6: begin // m32[6], m32[7]
                op_b[0]= 8'sd73;  op_b[1]=-8'sd31; op_b[2]=-8'sd90; op_b[3]=-8'sd22; op_b[4]= 8'sd78;  op_b[5]= 8'sd67;  op_b[6]=-8'sd38; op_b[7]=-8'sd90;
                op_b[8]=-8'sd13;  op_b[9]= 8'sd82;  op_b[10]= 8'sd61; op_b[11]=-8'sd46; op_b[12]=-8'sd88; op_b[13]=-8'sd4; op_b[14]= 8'sd85; op_b[15]= 8'sd54;
                op_b[16]= 8'sd67; op_b[17]=-8'sd54; op_b[18]=-8'sd78; op_b[19]= 8'sd38; op_b[20]= 8'sd85; op_b[21]=-8'sd22; op_b[22]=-8'sd90; op_b[23]= 8'sd4;
                op_b[24]= 8'sd90; op_b[25]= 8'sd13; op_b[26]=-8'sd88; op_b[27]=-8'sd31; op_b[28]= 8'sd82; op_b[29]= 8'sd46; op_b[30]=-8'sd73; op_b[31]=-8'sd61;
            end
            4'd7: begin // m32[8], m32[9]
                op_b[0]= 8'sd61;  op_b[1]=-8'sd73; op_b[2]=-8'sd46; op_b[3]= 8'sd82;  op_b[4]= 8'sd31;  op_b[5]=-8'sd88; op_b[6]=-8'sd13; op_b[7]= 8'sd90;
                op_b[8]=-8'sd4;   op_b[9]=-8'sd90; op_b[10]= 8'sd22; op_b[11]= 8'sd85; op_b[12]=-8'sd38; op_b[13]=-8'sd78; op_b[14]= 8'sd54; op_b[15]= 8'sd67;
                op_b[16]= 8'sd54; op_b[17]=-8'sd85; op_b[18]=-8'sd4; op_b[19]= 8'sd88; op_b[20]=-8'sd46; op_b[21]=-8'sd61; op_b[22]= 8'sd82; op_b[23]= 8'sd13;
                op_b[24]=-8'sd90; op_b[25]= 8'sd38; op_b[26]= 8'sd67; op_b[27]=-8'sd78; op_b[28]=-8'sd22; op_b[29]= 8'sd90; op_b[30]=-8'sd31; op_b[31]=-8'sd73;
            end
            4'd8: begin // m32[10], m32[11]
                op_b[0]= 8'sd46;  op_b[1]=-8'sd90; op_b[2]= 8'sd38;  op_b[3]= 8'sd54;  op_b[4]=-8'sd90; op_b[5]= 8'sd31;  op_b[6]= 8'sd61;  op_b[7]=-8'sd88;
                op_b[8]= 8'sd22;  op_b[9]= 8'sd67;  op_b[10]=-8'sd85; op_b[11]= 8'sd13; op_b[12]= 8'sd73; op_b[13]=-8'sd82; op_b[14]= 8'sd4; op_b[15]= 8'sd78;
                op_b[16]= 8'sd38; op_b[17]=-8'sd88; op_b[18]= 8'sd73; op_b[19]=-8'sd4; op_b[20]=-8'sd67; op_b[21]= 8'sd90; op_b[22]=-8'sd46; op_b[23]=-8'sd31;
                op_b[24]= 8'sd85; op_b[25]=-8'sd78; op_b[26]= 8'sd13; op_b[27]= 8'sd61; op_b[28]=-8'sd90; op_b[29]= 8'sd54; op_b[30]= 8'sd22; op_b[31]=-8'sd82;
            end
            4'd9: begin // m32[12], m32[13]
                op_b[0]= 8'sd31;  op_b[1]=-8'sd78; op_b[2]= 8'sd90;  op_b[3]=-8'sd61; op_b[4]= 8'sd4;   op_b[5]= 8'sd54;  op_b[6]=-8'sd88; op_b[7]= 8'sd82;
                op_b[8]=-8'sd38;  op_b[9]=-8'sd22; op_b[10]= 8'sd73; op_b[11]=-8'sd90; op_b[12]= 8'sd67; op_b[13]=-8'sd13; op_b[14]=-8'sd46; op_b[15]= 8'sd85;
                op_b[16]= 8'sd22; op_b[17]=-8'sd61; op_b[18]= 8'sd85; op_b[19]=-8'sd90; op_b[20]= 8'sd73; op_b[21]=-8'sd38; op_b[22]=-8'sd4; op_b[23]= 8'sd46;
                op_b[24]=-8'sd78; op_b[25]= 8'sd90; op_b[26]=-8'sd82; op_b[27]= 8'sd54; op_b[28]=-8'sd13; op_b[29]=-8'sd31; op_b[30]= 8'sd67; op_b[31]=-8'sd88;
            end
            4'd10: begin // m32[14], m32[15]
                op_b[0]= 8'sd13;  op_b[1]=-8'sd38; op_b[2]= 8'sd61;  op_b[3]=-8'sd78; op_b[4]= 8'sd88;  op_b[5]=-8'sd90; op_b[6]= 8'sd85;  op_b[7]=-8'sd73;
                op_b[8]= 8'sd54;  op_b[9]=-8'sd31; op_b[10]= 8'sd4;  op_b[11]= 8'sd22; op_b[12]=-8'sd46; op_b[13]= 8'sd67; op_b[14]=-8'sd82; op_b[15]= 8'sd90;
                op_b[16]= 8'sd4;  op_b[17]=-8'sd13; op_b[18]= 8'sd22; op_b[19]=-8'sd31; op_b[20]= 8'sd38; op_b[21]=-8'sd46; op_b[22]= 8'sd54; op_b[23]=-8'sd61;
                op_b[24]= 8'sd67; op_b[25]=-8'sd73; op_b[26]= 8'sd78; op_b[27]=-8'sd82; op_b[28]= 8'sd85; op_b[29]=-8'sd88; op_b[30]= 8'sd90; op_b[31]=-8'sd90;
            end
            default: ;
        endcase
    end

    // Registered 32x DSP48E2 product array (no async reset -> native P/M register packing)
    (* use_dsp = "yes" *) reg signed [28:0] dsp_prod [0:31];
    integer dp_i;
    always @(posedge clk) begin
        if (pipe_adv) begin
            for (dp_i = 0; dp_i < 32; dp_i = dp_i + 1) begin
                dsp_prod[dp_i] <= op_a[dp_i] * op_b[dp_i];
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            d1_valid   <= 1'b0;
            d1_step    <= 4'd0;
            d1_is_last <= 1'b0;
        end else if (pipe_adv) begin
            d1_valid   <= s1_fold_active;
            d1_step    <= s1_fold_step;
            d1_is_last <= s1_fold_active && (s1_fold_step == s1_max_step);
        end
    end

    // Shared 4-level balanced binary adder tree over registered DSP products
    wire signed [31:0] dp_se [0:31];
    genvar gdp;
    generate
        for (gdp = 0; gdp < 32; gdp = gdp + 1) begin : gen_dp_se
            assign dp_se[gdp] = {{3{dsp_prod[gdp][28]}}, dsp_prod[gdp]};
        end
    endgenerate

    wire signed [31:0] sum4_g [0:7];
    genvar gg4;
    generate
        for (gg4 = 0; gg4 < 8; gg4 = gg4 + 1) begin : gen_sum4
            assign sum4_g[gg4] = (dp_se[gg4*4+0] + dp_se[gg4*4+1]) + (dp_se[gg4*4+2] + dp_se[gg4*4+3]);
        end
    endgenerate

    // Stage D2: break DSP48E2 PCOUT-PCIN cascade at 4-term sums before 8/16-term adders
    reg signed [31:0] sum4_r [0:7];
    integer d2_i;
    always @(posedge clk) begin
        if (pipe_adv) begin
            for (d2_i = 0; d2_i < 8; d2_i = d2_i + 1) begin
                sum4_r[d2_i] <= sum4_g[d2_i];
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            d2_valid   <= 1'b0;
            d2_step    <= 4'd0;
            d2_is_last <= 1'b0;
        end else if (pipe_adv) begin
            d2_valid   <= d1_valid;
            d2_step    <= d1_step;
            d2_is_last <= d1_is_last;
        end
    end

    wire signed [31:0] sum8_0 = sum4_r[0] + sum4_r[1];
    wire signed [31:0] sum8_1 = sum4_r[2] + sum4_r[3];
    wire signed [31:0] sum8_2 = sum4_r[4] + sum4_r[5];
    wire signed [31:0] sum8_3 = sum4_r[6] + sum4_r[7];
    wire signed [31:0] sum16_lo = sum8_0 + sum8_1;
    wire signed [31:0] sum16_hi = sum8_2 + sum8_3;

    // Lightweight 2-point Even/Odd & 4-point DST-VII cores
    wire signed [31:0] e4_out [0:1];
    assign e4_out[0] = 32'sd64 * (s1_ev4[0] + s1_ev4[1]);
    assign e4_out[1] = 32'sd64 * (s1_ev4[0] - s1_ev4[1]);

    wire signed [31:0] m4_out [0:1];
    assign m4_out[0] = 32'sd83 * s1_v4[0] + 32'sd36 * s1_v4[1];
    assign m4_out[1] = 32'sd36 * s1_v4[0] - 32'sd83 * s1_v4[1];

    wire signed [31:0] x_dst = (32'sd29 * s1_c0_dst + 32'sd55 * s1_c1_dst) + s1_c3_dst;
    wire signed [31:0] y_dst = (32'sd55 * s1_c2_dst - 32'sd29 * s1_c1_dst) + s1_c3_dst;
    wire signed [31:0] z_dst = (32'sd55 * s1_c0_dst + 32'sd29 * s1_c2_dst) - s1_c3_dst;

    //=========================================================================
    // Stage 2B Registers: Capture Folded Basis Sums & Pipeline Control
    //=========================================================================
    reg                    s2_fwd_inv_n;
    reg [2:0]              s2_tu_size_log2;
    reg                    s2_is_dst7;
    reg [4:0]              s2_shift_val;
    reg signed [31:0]      s2_e4_out  [0:1];
    reg signed [31:0]      s2_m4_out  [0:1];
    reg signed [31:0]      s2_m8_out  [0:3];
    reg signed [31:0]      s2_m16_out [0:7];
    reg signed [31:0]      s2_m32_out [0:15];
    reg signed [31:0]      s2_x_dst, s2_y_dst, s2_z_dst, s2_c4_dst;

    wire s2_commit_vec = s1_fast4_valid || (d2_valid && d2_is_last);
    integer st2_i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s2_valid        <= 1'b0;
            s2_fwd_inv_n    <= 1'b1;
            s2_tu_size_log2 <= 3'd2;
            s2_is_dst7      <= 1'b0;
            s2_shift_val    <= 5'd4;
            for (st2_i = 0; st2_i < 2;  st2_i = st2_i + 1) begin
                s2_e4_out[st2_i] <= 32'sd0;
                s2_m4_out[st2_i] <= 32'sd0;
            end
            for (st2_i = 0; st2_i < 4;  st2_i = st2_i + 1) s2_m8_out[st2_i]  <= 32'sd0;
            for (st2_i = 0; st2_i < 8;  st2_i = st2_i + 1) s2_m16_out[st2_i] <= 32'sd0;
            for (st2_i = 0; st2_i < 16; st2_i = st2_i + 1) s2_m32_out[st2_i] <= 32'sd0;
            s2_x_dst <= 32'sd0; s2_y_dst <= 32'sd0; s2_z_dst <= 32'sd0; s2_c4_dst <= 32'sd0;
        end else if (pipe_adv) begin
            if (d2_valid) begin
                case (d2_step)
                    4'd0: begin
                        s2_m8_out[0] <= sum4_r[0];
                        s2_m8_out[1] <= sum4_r[1];
                        s2_m8_out[2] <= sum4_r[2];
                        s2_m8_out[3] <= sum4_r[3];
                    end
                    4'd1: begin
                        s2_m16_out[0] <= sum8_0;
                        s2_m16_out[1] <= sum8_1;
                        s2_m16_out[2] <= sum8_2;
                        s2_m16_out[3] <= sum8_3;
                    end
                    4'd2: begin
                        s2_m16_out[4] <= sum8_0;
                        s2_m16_out[5] <= sum8_1;
                        s2_m16_out[6] <= sum8_2;
                        s2_m16_out[7] <= sum8_3;
                    end
                    4'd3:  begin s2_m32_out[0]  <= sum16_lo; s2_m32_out[1]  <= sum16_hi; end
                    4'd4:  begin s2_m32_out[2]  <= sum16_lo; s2_m32_out[3]  <= sum16_hi; end
                    4'd5:  begin s2_m32_out[4]  <= sum16_lo; s2_m32_out[5]  <= sum16_hi; end
                    4'd6:  begin s2_m32_out[6]  <= sum16_lo; s2_m32_out[7]  <= sum16_hi; end
                    4'd7:  begin s2_m32_out[8]  <= sum16_lo; s2_m32_out[9]  <= sum16_hi; end
                    4'd8:  begin s2_m32_out[10] <= sum16_lo; s2_m32_out[11] <= sum16_hi; end
                    4'd9:  begin s2_m32_out[12] <= sum16_lo; s2_m32_out[13] <= sum16_hi; end
                    4'd10: begin s2_m32_out[14] <= sum16_lo; s2_m32_out[15] <= sum16_hi; end
                    default: ;
                endcase
            end

            s2_valid <= s2_commit_vec;
            if (s2_commit_vec) begin
                s2_fwd_inv_n    <= s1_fwd_inv_n;
                s2_tu_size_log2 <= s1_tu_size_log2;
                s2_is_dst7      <= s1_is_dst7;
                s2_shift_val    <= s1_shift_val;
                for (st2_i = 0; st2_i < 2; st2_i = st2_i + 1) begin
                    s2_e4_out[st2_i] <= e4_out[st2_i];
                    s2_m4_out[st2_i] <= m4_out[st2_i];
                end
                s2_x_dst  <= x_dst;
                s2_y_dst  <= y_dst;
                s2_z_dst  <= z_dst;
                s2_c4_dst <= s1_c4_dst;
            end
        end
    end

    //=========================================================================
    // Stage 3: Inverse Reconstruction Butterflies, Output Mux, Shift & Clip
    //=========================================================================
    wire signed [31:0] e8_inv [0:3];
    assign e8_inv[0] = s2_e4_out[0] + s2_m4_out[0];
    assign e8_inv[1] = s2_e4_out[1] + s2_m4_out[1];
    assign e8_inv[2] = s2_e4_out[1] - s2_m4_out[1];
    assign e8_inv[3] = s2_e4_out[0] - s2_m4_out[0];

    wire signed [31:0] e16_inv [0:7];
    assign e16_inv[0] = e8_inv[0] + s2_m8_out[0];
    assign e16_inv[1] = e8_inv[1] + s2_m8_out[1];
    assign e16_inv[2] = e8_inv[2] + s2_m8_out[2];
    assign e16_inv[3] = e8_inv[3] + s2_m8_out[3];
    assign e16_inv[4] = e8_inv[3] - s2_m8_out[3];
    assign e16_inv[5] = e8_inv[2] - s2_m8_out[2];
    assign e16_inv[6] = e8_inv[1] - s2_m8_out[1];
    assign e16_inv[7] = e8_inv[0] - s2_m8_out[0];

    wire signed [31:0] e32_inv [0:15];
    genvar kinv16;
    generate
        for (kinv16 = 0; kinv16 < 8; kinv16 = kinv16 + 1) begin : gen_e32_inv
            assign e32_inv[kinv16]      = e16_inv[kinv16] + s2_m16_out[kinv16];
            assign e32_inv[15 - kinv16] = e16_inv[kinv16] - s2_m16_out[kinv16];
        end
    endgenerate

    wire signed [31:0] dst_inv32 [0:31];
    genvar kinv32;
    generate
        for (kinv32 = 0; kinv32 < 16; kinv32 = kinv32 + 1) begin : gen_dst_inv32
            assign dst_inv32[kinv32]      = e32_inv[kinv32] + s2_m32_out[kinv32];
            assign dst_inv32[31 - kinv32] = e32_inv[kinv32] - s2_m32_out[kinv32];
        end
    endgenerate

    // Output Multiplexing & Assembly
    reg signed [31:0] dst_out [0:31];
    integer idx;
    integer i;
    always @(*) begin
        for (idx = 0; idx < 32; idx = idx + 1) begin
            dst_out[idx] = 32'sd0;
        end

        if (s2_is_dst7 && s2_tu_size_log2 == 3'd2) begin
            dst_out[0] = s2_x_dst;
            dst_out[1] = s2_fwd_inv_n ? s2_c4_dst : s2_y_dst;
            dst_out[2] = s2_fwd_inv_n ? s2_z_dst  : s2_c4_dst;
            dst_out[3] = s2_fwd_inv_n ? s2_y_dst  : s2_z_dst;
        end else if (!s2_fwd_inv_n) begin
            // Inverse DCT-II
            case (s2_tu_size_log2)
                3'd2: begin
                    for (idx = 0; idx < 4; idx = idx + 1)
                        dst_out[idx] = e8_inv[idx];
                end
                3'd3: begin
                    for (idx = 0; idx < 8; idx = idx + 1)
                        dst_out[idx] = e16_inv[idx];
                end
                3'd4: begin
                    for (idx = 0; idx < 16; idx = idx + 1)
                        dst_out[idx] = e32_inv[idx];
                end
                3'd5: begin
                    for (idx = 0; idx < 32; idx = idx + 1)
                        dst_out[idx] = dst_inv32[idx];
                end
                default: begin
                    // synthesis translate_off
                    if (rst_n && s2_valid) begin
                        $error("ERROR [transform_1d_core] Unsupported tu_size_log2=%0d at time=%0t", s2_tu_size_log2, $time);
                    end
                    // synthesis translate_on
                end
            endcase
        end else begin
            // Forward DCT-II
            case (s2_tu_size_log2)
                3'd2: begin
                    dst_out[0] = s2_e4_out[0];
                    dst_out[1] = s2_m4_out[0];
                    dst_out[2] = s2_e4_out[1];
                    dst_out[3] = s2_m4_out[1];
                end
                3'd3: begin
                    dst_out[0] = s2_e4_out[0];
                    dst_out[1] = s2_m8_out[0];
                    dst_out[2] = s2_m4_out[0];
                    dst_out[3] = s2_m8_out[1];
                    dst_out[4] = s2_e4_out[1];
                    dst_out[5] = s2_m8_out[2];
                    dst_out[6] = s2_m4_out[1];
                    dst_out[7] = s2_m8_out[3];
                end
                3'd4: begin
                    dst_out[0]  = s2_e4_out[0];
                    dst_out[1]  = s2_m16_out[0];
                    dst_out[2]  = s2_m8_out[0];
                    dst_out[3]  = s2_m16_out[1];
                    dst_out[4]  = s2_m4_out[0];
                    dst_out[5]  = s2_m16_out[2];
                    dst_out[6]  = s2_m8_out[1];
                    dst_out[7]  = s2_m16_out[3];
                    dst_out[8]  = s2_e4_out[1];
                    dst_out[9]  = s2_m16_out[4];
                    dst_out[10] = s2_m8_out[2];
                    dst_out[11] = s2_m16_out[5];
                    dst_out[12] = s2_m4_out[1];
                    dst_out[13] = s2_m16_out[6];
                    dst_out[14] = s2_m8_out[3];
                    dst_out[15] = s2_m16_out[7];
                end
                3'd5: begin
                    dst_out[0]  = s2_e4_out[0];
                    dst_out[1]  = s2_m32_out[0];
                    dst_out[2]  = s2_m16_out[0];
                    dst_out[3]  = s2_m32_out[1];
                    dst_out[4]  = s2_m8_out[0];
                    dst_out[5]  = s2_m32_out[2];
                    dst_out[6]  = s2_m16_out[1];
                    dst_out[7]  = s2_m32_out[3];
                    dst_out[8]  = s2_m4_out[0];
                    dst_out[9]  = s2_m32_out[4];
                    dst_out[10] = s2_m16_out[2];
                    dst_out[11] = s2_m32_out[5];
                    dst_out[12] = s2_m8_out[1];
                    dst_out[13] = s2_m32_out[6];
                    dst_out[14] = s2_m16_out[3];
                    dst_out[15] = s2_m32_out[7];
                    dst_out[16] = s2_e4_out[1];
                    dst_out[17] = s2_m32_out[8];
                    dst_out[18] = s2_m16_out[4];
                    dst_out[19] = s2_m32_out[9];
                    dst_out[20] = s2_m8_out[2];
                    dst_out[21] = s2_m32_out[10];
                    dst_out[22] = s2_m16_out[5];
                    dst_out[23] = s2_m32_out[11];
                    dst_out[24] = s2_m4_out[1];
                    dst_out[25] = s2_m32_out[12];
                    dst_out[26] = s2_m16_out[6];
                    dst_out[27] = s2_m32_out[13];
                    dst_out[28] = s2_m8_out[3];
                    dst_out[29] = s2_m32_out[14];
                    dst_out[30] = s2_m16_out[7];
                    dst_out[31] = s2_m32_out[15];
                end
                default: begin
                    // synthesis translate_off
                    if (rst_n && s2_valid) begin
                        $error("ERROR [transform_1d_core] Unsupported tu_size_log2=%0d at time=%0t", s2_tu_size_log2, $time);
                    end
                    // synthesis translate_on
                end
            endcase
        end
    end

    // Apply Rounding and Shift
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            out_vec   <= 512'd0;
        end else if (s3_ready) begin
            out_valid <= s2_valid;
            if (s2_valid) begin
                for (i = 0; i < 32; i = i + 1) begin
                    out_vec[i*16 +: 16] <= clip_s16((dst_out[i] + (32'sd1 << (s2_shift_val - 5'd1))) >>> s2_shift_val);
                end
            end
        end
    end

endmodule
