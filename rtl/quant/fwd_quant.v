//=============================================================================
// fwd_quant.v
// Forward Quantization Unit
//
// Mapped from HM source:
//   TLibCommon/TComTrQuant.cpp  xQuant()
//   TLibCommon/TComTrQuant.cpp  xQuantCGSkipOnce() (RDOQ disabled path)
//
// HEVC quantization formula (HM xQuant, ScalingList=OFF):
//   level = (abs(coeff) * MF + offset) >> qbits
//   sign  = sign(coeff)
//   where:
//     MF     = g_quantScales[QP%6]          (multiply factor, flat matrix)
//     qbits  = QUANT_SHIFT + QP/6 + log2(N) - TRANSFORM_MATRIX_SHIFT - bitDepthAdjust
//     offset = (1 << (qbits-1)) for inter   (round to nearest)
//              floor((1<<qbits)*1/3+0.5) for intra (see HM xQuant deadzone)
//
// g_quantScales (HM TComTrQuant.cpp):
//   QP%6:  0      1      2      3      4      5
//   MF:  26214  23302  20560  18396  16384  14564
//
// qbits derivation (HM, flat matrix, 10-bit):
//   QUANT_SHIFT          = 14         (HM constant)
//   TRANSFORM_MATRIX_SHIFT = 6        (g_transformMatrixShift[FORWARD])
//   bitDepthAdjust       = max(BIT_DEPTH-8,0) = 2  (for 10-bit)
//   log2(N)              = tu_size_log2  (2,3,4,5 for 4,8,16,32)
//   qbits = 14 + QP/6 + tu_size_log2 - 6 - 2
//         = 6 + QP/6 + tu_size_log2
//   For QP=32, tu_size_log2=2 (4x4):
//     qbits = 6 + 5 + 2 = 13
// Config:
//   QP             = 32  (fixed, MaxDeltaQP=0)
//   ScalingList    = 0   (flat matrix → constant MF per QP)
//   RDOQ           = 0   (disabled per config)
//   RDOQTS         = 0   (transform skip: pass-through when ts_flag)
//   IntraQPOffset  = -3  (applied at slice level before this unit)
//
// Pipeline:
//   Two elastic stages, product followed by rounding and clipping.
//   The encoder prepares the per-TU scale before the first coefficient.
//=============================================================================

`include "parameter_pkg.vh"

module fwd_quant #(
    // Set when QP, component and offsets are stable at least one cycle
    // before in_valid. Direct stream users may change QP on every beat.
    parameter PREPARE_TU_SCALE = 0
) (
    input  wire scaling_en,
    input  wire [7:0] weight,
    input  wire         clk,
    input  wire         rst_n,

    // QP input — fixed at QP_DEFAULT=32 when MaxDeltaQP=0
    // Accept as port for future delta-QP extension
    input  wire         tq_bypass,
    input  wire [5:0]   qp,                     // 0..51
    input  wire [1:0]   tu_comp,                // 0=Y, 1=Cb, 2=Cr
    input  wire signed [5:0] cb_qp_offset,      // X/Z-safe pps + slice cb_qp_offset (-24..+24)
    input  wire signed [5:0] cr_qp_offset,      // X/Z-safe pps + slice cr_qp_offset (-24..+24)

    // TU context
    input  wire [2:0]   tu_size_log2,           // 2=4x4 .. 5=32x32
    input  wire         is_intra,               // 1=intra slice (affects deadzone)

    // Input coefficient stream (post-DCT, serial)
    input  wire         in_valid,
    output wire         in_ready,
    input  wire signed [`COEFF_WIDTH-1:0] in_coeff,   // one coefficient per cycle
    input  wire [9:0]   in_scan_idx,            // diagonal scan position 0..1023
    input  wire         in_last,                // last coeff in TU

    // Output quantized level stream
    output reg          out_valid,
    input  wire         out_ready,
    output reg  signed [`COEFF_WIDTH-1:0] out_level,  // quantized level (signed)
    output reg  [9:0]   out_scan_idx,
    output reg          out_last,
    output reg          out_cbf,                // coded block flag: 1 if any non-zero
    output reg  [14:0]  out_q_floor,            // unrounded floor(|coeff|*MF >> qbits)
    output reg  [7:0]   out_frac_q8,            // top 8 fractional bits in Q8
    output reg          out_sign                // sign of input coeff (1=negative)
);

    //-------------------------------------------------------------------------
    // g_quantScales — HM TComTrQuant.cpp
    // Indexed by QP%6
    //-------------------------------------------------------------------------
    // Use function-style LUT via case
    function automatic [16:0] quant_scale;  // 17-bit: max=26214
        input [2:0] qp_mod6;
        case (qp_mod6)
            3'd0: quant_scale = 17'd26214;
            3'd1: quant_scale = 17'd23302;
            3'd2: quant_scale = 17'd20560;
            3'd3: quant_scale = 17'd18396;
            3'd4: quant_scale = 17'd16384;
            3'd5: quant_scale = 17'd14564;
            default: quant_scale = 17'd26214;
        endcase
    endfunction

    //-------------------------------------------------------------------------
    // HEVC Table 8-10 Extended Chroma QP Mapping & Main10 QpParam
    //-------------------------------------------------------------------------
    function automatic [5:0] chroma_qp_map;
        input [5:0] qp_y;
        begin
            if      (qp_y < 30)  chroma_qp_map = qp_y;
            else if (qp_y == 30) chroma_qp_map = 29;
            else if (qp_y == 31) chroma_qp_map = 30;
            else if (qp_y == 32) chroma_qp_map = 31;
            else if (qp_y == 33) chroma_qp_map = 32;
            else if (qp_y == 34) chroma_qp_map = 33;
            else if (qp_y == 35) chroma_qp_map = 33;
            else if (qp_y == 36) chroma_qp_map = 34;
            else if (qp_y == 37) chroma_qp_map = 34;
            else if (qp_y == 38) chroma_qp_map = 35;
            else if (qp_y == 39) chroma_qp_map = 35;
            else if (qp_y == 40) chroma_qp_map = 36;
            else if (qp_y == 41) chroma_qp_map = 36;
            else if (qp_y == 42) chroma_qp_map = 37;
            else if (qp_y == 43) chroma_qp_map = 37;
            // HEVC Table 8-10: for qPi 44..57, QpC = qPi - 6
            else                 chroma_qp_map = qp_y - 6'd6;
        end
    endfunction

    localparam QUANT_SHIFT          = 14;
    localparam MAX_TR_DYNAMIC_RANGE = 15;
    localparam BIT_DEPTH_ADJ        = (`BIT_DEPTH > 8) ? (`BIT_DEPTH - 8) : 0;
    localparam integer QP_BD_OFF_C  = 6 * BIT_DEPTH_ADJ;

    wire cb_off_known = (^cb_qp_offset === 1'b0) || (^cb_qp_offset === 1'b1);
    wire cr_off_known = (^cr_qp_offset === 1'b0) || (^cr_qp_offset === 1'b1);
    wire signed [5:0] eff_cb_off = cb_off_known ? cb_qp_offset : 6'sd0;
    wire signed [5:0] eff_cr_off = cr_off_known ? cr_qp_offset : 6'sd0;
    wire signed [5:0] act_ch_off = (tu_comp == 2'd1) ? eff_cb_off :
                                   (tu_comp == 2'd2) ? eff_cr_off : 6'sd0;

    reg signed [7:0] qpi_raw_s;
    reg signed [7:0] qpi_clip_s;
    reg signed [7:0] base_qp_s;
    reg        [5:0] qp_bd_eff;
    reg        [4:0] cQP_per;
    reg        [2:0] qp_mod6;

    always @(*) begin
        if (tu_comp == 2'd0) begin
            qpi_raw_s  = 8'sd0;
            qpi_clip_s = 8'sd0;
            base_qp_s  = $signed({2'b00, qp}) + $signed(QP_BD_OFF_C);
        end else begin
            qpi_raw_s  = $signed({2'b00, qp}) + $signed({{2{act_ch_off[5]}}, act_ch_off});
            if      (qpi_raw_s < -$signed(QP_BD_OFF_C)) qpi_clip_s = -$signed(QP_BD_OFF_C);
            else if (qpi_raw_s > 8'sd57)                qpi_clip_s = 8'sd57;
            else                                        qpi_clip_s = qpi_raw_s;

            if (qpi_clip_s < 8'sd0)
                base_qp_s = qpi_clip_s + $signed(QP_BD_OFF_C);
            else
                base_qp_s = $signed({2'b00, chroma_qp_map(qpi_clip_s[5:0])}) + $signed(QP_BD_OFF_C);
        end

        if      (base_qp_s < 8'sd0)  qp_bd_eff = 6'd0;
        else if (base_qp_s > 8'sd63) qp_bd_eff = 6'd63;
        else                         qp_bd_eff = base_qp_s[5:0];

        if      (qp_bd_eff >= 6'd60) begin cQP_per = 5'd10; qp_mod6 = qp_bd_eff - 6'd60; end
        else if (qp_bd_eff >= 6'd54) begin cQP_per = 5'd9;  qp_mod6 = qp_bd_eff - 6'd54; end
        else if (qp_bd_eff >= 6'd48) begin cQP_per = 5'd8;  qp_mod6 = qp_bd_eff - 6'd48; end
        else if (qp_bd_eff >= 6'd42) begin cQP_per = 5'd7;  qp_mod6 = qp_bd_eff - 6'd42; end
        else if (qp_bd_eff >= 6'd36) begin cQP_per = 5'd6;  qp_mod6 = qp_bd_eff - 6'd36; end
        else if (qp_bd_eff >= 6'd30) begin cQP_per = 5'd5;  qp_mod6 = qp_bd_eff - 6'd30; end
        else if (qp_bd_eff >= 6'd24) begin cQP_per = 5'd4;  qp_mod6 = qp_bd_eff - 6'd24; end
        else if (qp_bd_eff >= 6'd18) begin cQP_per = 5'd3;  qp_mod6 = qp_bd_eff - 6'd18; end
        else if (qp_bd_eff >= 6'd12) begin cQP_per = 5'd2;  qp_mod6 = qp_bd_eff - 6'd12; end
        else if (qp_bd_eff >= 6'd6)  begin cQP_per = 5'd1;  qp_mod6 = qp_bd_eff - 6'd6;  end
        else                         begin cQP_per = 5'd0;  qp_mod6 = qp_bd_eff[2:0];    end
    end

    wire signed [6:0] iTransformShift = MAX_TR_DYNAMIC_RANGE - `BIT_DEPTH - {4'b0, tu_size_log2};
    wire signed [6:0] qbits_full      = $signed(QUANT_SHIFT) + $signed({2'b0, cQP_per}) + iTransformShift;
    wire [4:0] qbits = qbits_full[4:0];

    // Decode the per-TU QP in parallel with the coefficient RAM read.
    // This removes chroma QP mapping from the two scaling-list DSPs
    // while preserving the original coefficient and reconstruction timing.
    wire [16:0] decoded_mf = quant_scale(qp_mod6);
    reg [16:0] prepared_mf;
    always @(posedge clk) prepared_mf <= decoded_mf;
    wire [16:0] MF = PREPARE_TU_SCALE ? prepared_mf : decoded_mf;

    //-------------------------------------------------------------------------
    // Deadzone offset
    // HM xQuant:
    //   inter: offset = 1<<(qbits-1)           (round half-up)
    //   intra: offset = floor((1<<qbits)/3 + 0.5)
    //                 ≈ (1<<qbits)*171 >> 9      (HM integer approximation)
    //                 = (1<<(qbits-1)) * 171/256
    //   In practice HM uses:
    //     iAdd = uiQ > 0 ? 0 : (iAdd * 171 >> 9)   for intra   [simplified]
    // qbits can reach 27 (14+8+5), requiring offset_base to be 27-bit
    //-------------------------------------------------------------------------
    wire [7:0]  dz_const = is_intra ? 8'd171 : 8'd85;
    wire [26:0] offset   = (qbits >= 5'd9) ? ({19'd0, dz_const} << (qbits - 5'd9))
                                           : ({19'd0, dz_const} >> (5'd9 - qbits));

    //-------------------------------------------------------------------------
    // Quantization — combinational
    // level = (abs(coeff) * MF + offset) >> qbits
    //
    // Bit width analysis:
    //   abs(coeff) max = 32767          (16-bit after DCT clip)
    //   MF max         = 26214          (17-bit)
    //   product max    = 32767*26214 ≈  859M  → 30-bit
    //   + offset max   = 512K           → still 30-bit
    //   >> qbits_min=6 → max level = 859M >> 6 ≈ 13.4M → 24-bit
    //   But practical max quantized level << 32767 (COEFF_WIDTH=16 sufficient)
    //   Use 32-bit intermediate to be safe
    //-------------------------------------------------------------------------
    wire signed [`COEFF_WIDTH-1:0] coeff_abs;
    wire                            coeff_sign;

    assign coeff_sign = in_coeff[`COEFF_WIDTH-1];
    assign coeff_abs  = coeff_sign ? (-in_coeff) : in_coeff;

    // Stage 1: Product, Offset & Control Pipeline Registers
    // HM floor((quantScale << 4)/weight). A ceiling reciprocal in Q28
    // is exact after truncation since 419424/2^28 < 1/255.
    reg [28:0] reciprocal[0:255];
    integer ri;
    initial begin
        reciprocal[0]=0;
        for (ri=1;ri<256;ri=ri+1) reciprocal[ri]=(268435456+ri-1)/ri;
    end
    wire [47:0] scaled_mf={MF,4'b0}*reciprocal[weight];
    wire [18:0] effective_mf=scaling_en===1'b1 ? scaled_mf[46:28] : MF;
    wire [33:0] product=$unsigned(coeff_abs)*effective_mf;

    reg        s1_valid;
    reg [33:0] s1_product;
    reg [26:0] s1_offset;
    reg [4:0]  s1_qbits;
    reg        s1_sign;
    reg [9:0]  s1_scan_idx;
    reg        s1_last;

    wire s2_ready = out_ready | ~out_valid;
    assign in_ready = s2_ready | ~s1_valid;

    always @(posedge clk) begin
        if (!rst_n) begin
            s1_valid    <= 1'b0;
            s1_product  <= 33'd0;
            s1_offset   <= 27'd0;
            s1_qbits    <= 5'd13;
            s1_sign     <= 1'b0;
            s1_scan_idx <= 10'd0;
            s1_last     <= 1'b0;
        end else if (in_ready) begin
            s1_valid <= in_valid;
            if (in_valid) begin
                s1_product  <= (tq_bypass===1'b1) ? {18'd0,coeff_abs} : product;
                s1_offset   <= (tq_bypass===1'b1) ? 0 : offset;
                s1_qbits    <= (tq_bypass===1'b1) ? 0 : qbits;
                s1_sign     <= coeff_sign;
                s1_scan_idx <= in_scan_idx;
                s1_last     <= in_last;
            end
        end
    end

    // Stage 2: Offset Add, Shift, Sign Restore & Clip (2-cycle pipeline)
    wire [33:0] sum = s1_product + {7'b0, s1_offset};

    // Arithmetic right shift by s1_qbits (variable shift)
    // s1_qbits range 6..27, sum is 34-bit unsigned
    wire [33:0] level_unclipped = sum >> s1_qbits;

    // Restore sign
    wire signed [34:0] level_signed =
        s1_sign ? (-$signed({1'b0, level_unclipped})) :
                    $signed({1'b0, level_unclipped});

    // Clip to COEFF_WIDTH (16-bit signed)
    // Levels above 32767 are extremely rare in practice at QP=32
    wire signed [`COEFF_WIDTH-1:0] level_clipped =
        (level_signed >  32767) ?  16'sd32767 :
        (level_signed < -32768) ? -17'sd32768 :
        level_signed[`COEFF_WIDTH-1:0];

    //-------------------------------------------------------------------------
    // Final level select & fractional remainder in Q8
    //-------------------------------------------------------------------------
    wire signed [`COEFF_WIDTH-1:0] final_level = level_clipped;

    wire [4:0]  q8_rshift   = (s1_qbits >= 5'd8) ? (s1_qbits - 5'd8) : 5'd0;
    wire [33:0] prod_q8_w   = (s1_qbits >= 5'd8) ? (s1_product >> q8_rshift)
                                                 : (s1_product << (5'd8 - s1_qbits));
    wire [14:0] q_floor_w   = (prod_q8_w[33:23] != 11'd0) ? 15'd32767 : prod_q8_w[22:8];
    wire [7:0]  frac_q8_w   = prod_q8_w[7:0];

    //-------------------------------------------------------------------------
    // CBF tracking — asserted if any non-zero level in this TU
    // Reset at start of each TU (s1_scan_idx == 0 with s1_valid)
    //-------------------------------------------------------------------------
    reg cbf_accum;

    always @(posedge clk) begin
        if (!rst_n) begin
            cbf_accum <= 1'b0;
        end else if (s2_ready && s1_valid) begin
            if (s1_scan_idx == 10'd0)
                cbf_accum <= (final_level != 16'sd0);
            else
                cbf_accum <= cbf_accum | (final_level != 16'sd0);
        end
    end

    //-------------------------------------------------------------------------
    // Output register — 2-cycle total latency
    // Backpressure from out_ready stalls the upstream coefficient stream cleanly
    //-------------------------------------------------------------------------
    always @(posedge clk) begin
        if (!rst_n) begin
            out_valid    <= 1'b0;
            out_level    <= {`COEFF_WIDTH{1'b0}};
            out_scan_idx <= 10'd0;
            out_last     <= 1'b0;
            out_cbf      <= 1'b0;
            out_q_floor  <= 15'd0;
            out_frac_q8  <= 8'd0;
            out_sign     <= 1'b0;
        end else if (s2_ready) begin
            out_valid    <= s1_valid;
            out_level    <= s1_valid ? final_level : {`COEFF_WIDTH{1'b0}};
            out_scan_idx <= s1_scan_idx;
            out_last     <= s1_last;
            out_q_floor  <= s1_valid ? q_floor_w : 15'd0;
            out_frac_q8  <= s1_valid ? frac_q8_w : 8'd0;
            out_sign     <= s1_valid ? s1_sign   : 1'b0;
            // CBF output on last coefficient of TU
            if (s1_valid) begin
                out_cbf <= s1_last ? ((s1_scan_idx == 10'd0) ? (final_level != 16'sd0)
                                                              : (cbf_accum | (final_level != 16'sd0)))
                                   : cbf_accum;
            end else begin
                out_cbf <= cbf_accum;
            end
        end
    end

    //-------------------------------------------------------------------------
    // Simulation checks
    //-------------------------------------------------------------------------
    // synthesis translate_off
    always @(posedge clk) begin
        if (rst_n && in_valid && in_ready) begin
            if (PREPARE_TU_SCALE && prepared_mf !== decoded_mf)
                $fatal(1, "fwd_quant TU scale was not ready at coefficient acceptance");
            if (qp > `QP_MAX)
                $display("ERROR [fwd_quant] QP=%0d out of range at time=%0t",
                         qp, $time);
            if (tu_size_log2 < `TU_LOG2_MIN || tu_size_log2 > `TU_LOG2_MAX)
                $display("ERROR [fwd_quant] tu_size_log2=%0d invalid at time=%0t",
                         tu_size_log2, $time);
        end
    end
    // synthesis translate_on

endmodule

// Storage order is raster within each signalled matrix. Only the true
// top-left coefficient uses the separately signalled DC value.
module scaling_list_lookup(
    input wire [1:0] mode,comp,
    input wire [2:0] log2_size,
    input wire intra,
    input wire [4:0] x,y,
    output wire [9:0] addr,
    input wire [7:0] data,
    output wire [7:0] weight
);
    localparam [511:0] INTRA8=512'h7358412f241d1918584636291f19161541362c231b1613122f29231e18141111241f1b18151210101d1916141211101019161311101010101815121110101010;
    localparam [511:0] INTER8=512'h5b473629211c1918473629211c1918143629211c1918141229211c1918141211211c1918141211101c1918141211101019181412111010101814121110101010;
    wire [2:0] matrix_id=(intra ? 0 : 3)+(log2_size==5 ? 0 : comp);
    wire dc=log2_size>=4 && x==0 && y==0;
    wire [5:0] pos=log2_size==2 ? {2'd0,y[1:0],x[1:0]} :
                   log2_size==3 ? {y[2:0],x[2:0]} :
                   log2_size==4 ? {y[3:1],x[3:1]} : {y[4:2],x[4:2]};
    wire [9:0] base=log2_size==2 ? 16*matrix_id :
                    log2_size==3 ? 96+64*matrix_id :
                    log2_size==4 ? 480+64*matrix_id : 864+(intra ? 0 : 64);
    assign addr=dc ? (log2_size==4 ? 992+matrix_id : 998+!intra) : base+pos;
    wire [7:0] default_w=log2_size==2 || dc ? 16 : intra ? INTRA8[pos*8 +: 8] : INTER8[pos*8 +: 8];
    assign weight=mode==2 ? data : mode==1 ? default_w : 16;
endmodule
