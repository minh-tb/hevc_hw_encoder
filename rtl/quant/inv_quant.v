//=============================================================================
// inv_quant.v
// Inverse Quantization Unit
//
// Mapped from HM source:
//   TLibCommon/TComTrQuant.cpp  xDeQuant()
//
// HEVC inverse quantization formula (HM xDeQuant, ScalingList=OFF):
//   coeff = Clip3(CoeffMin, CoeffMax,
//             (level * g_invQuantScales[QP%6] * (1 << (QP/6))) >> rightShift)
//   where:
//     g_invQuantScales[QP%6] (HM TComTrQuant.cpp):
//       QP%6:  0     1     2     3     4     5
//       IQ:   40    45    51    57    64    72
//     rightShift = IQUANT_SHIFT - QP/6
//               = 6 - QP/6
//       BUT when QP/6 >= 6 (QP >= 36), shift becomes negative
//       → left shift instead: leftShift = QP/6 - 6
//     For 10-bit:
//       rightShift += (bitDepthAdjust = 2)
//       i.e. rightShift = 6 + bitDepthAdjust - QP/6 = 8 - QP/6
//
//     HM handles left/right shift cases:
//       if (rightShift > 0):
//         add = 1 << (rightShift-1)   (round half-up)
//         coeff = (level * IQ_scale + add) >> rightShift
//       else (leftShift >= 0):
//         coeff = (level * IQ_scale) << leftShift
//
// g_invQuantScales (HM TComTrQuant.cpp):
//   QP%6: 0  1  2  3  4  5
//   IQS: 40 45 51 57 64 72
//
// Clip bounds (HM):
//   CoeffMin = -(1 << (maxLog2TrDynamicRange))
//   CoeffMax =  (1 << (maxLog2TrDynamicRange)) - 1
//   maxLog2TrDynamicRange = 15 for main10 profile
//   → clips to [-32768, 32767]  (Short range)
//
// Config:
//   QP=32, ScalingList=0, BIT_DEPTH=10
//   For QP=32: QP%6=2, IQS=51, QP/6=5
//     rightShift = 8 - 5 = 3  (positive → right shift)
//     add = 1<<2 = 4
//
// Pipeline:
//   Single-cycle combinational IQ per coefficient.
//   Two elastic stages (matches fwd_quant latency).
//=============================================================================

`include "parameter_pkg.vh"

module inv_quant #(
    // Same contract as fwd_quant. The TU parameters are available one
    // clock before in_valid in the integrated encoder.
    parameter PREPARE_TU_SCALE = 0
) (
    input  wire scaling_en,
    input  wire [7:0] weight,
    input  wire         clk,
    input  wire         rst_n,

    input  wire         tq_bypass,
    input  wire [5:0]   qp,
    input  wire [1:0]   tu_comp,            // 0=Y, 1=Cb, 2=Cr
    input  wire signed [5:0] cb_qp_offset,  // X/Z-safe pps + slice cb_qp_offset (-24..+24)
    input  wire signed [5:0] cr_qp_offset,  // X/Z-safe pps + slice cr_qp_offset (-24..+24)
    input  wire [2:0]   tu_size_log2,       // 2=4x4..5=32x32, used for iTransformShift

    // Input quantized level stream
    input  wire         in_valid,
    output wire         in_ready,
    input  wire signed [`COEFF_WIDTH-1:0] in_level,
    input  wire [9:0]   in_scan_idx,
    input  wire         in_last,

    // Output dequantized coefficient stream
    output reg          out_valid,
    input  wire         out_ready,
    output reg  signed [`COEFF_WIDTH-1:0] out_coeff,
    output reg  [9:0]   out_scan_idx,
    output reg          out_last
);

    //-------------------------------------------------------------------------
    // HEVC Table 8-10 Chroma QP Mapping (ITU-T H.265 Section 8.4.3)
    //-------------------------------------------------------------------------
    function automatic [5:0] chroma_qp_map;
        input [5:0] qp_y;
        begin
            if      (qp_y < 30) chroma_qp_map = qp_y;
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
            // HEVC Table 8-10: for qPi > 43, QpC = qPi - 6
            else chroma_qp_map = qp_y - 6'd6;
        end
    endfunction

    //-------------------------------------------------------------------------
    // g_invQuantScales — HM TComTrQuant.cpp
    //-------------------------------------------------------------------------
    function automatic [6:0] inv_quant_scale;
        input [2:0] qp_mod6;
        case (qp_mod6)
            3'd0: inv_quant_scale = 7'd40;
            3'd1: inv_quant_scale = 7'd45;
            3'd2: inv_quant_scale = 7'd51;
            3'd3: inv_quant_scale = 7'd57;
            3'd4: inv_quant_scale = 7'd64;
            3'd5: inv_quant_scale = 7'd72;
            default: inv_quant_scale = 7'd40;
        endcase
    endfunction

    //-------------------------------------------------------------------------
    // QP decomposition (Main10 QpParam with extended Chroma QP offsets)
    //-------------------------------------------------------------------------
    localparam IQUANT_SHIFT         = 6;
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

    wire [6:0] decoded_iqs = inv_quant_scale(qp_mod6);
    reg [6:0] prepared_iqs;
    always @(posedge clk) prepared_iqs <= decoded_iqs;
    wire [6:0] IQS = PREPARE_TU_SCALE ? prepared_iqs : decoded_iqs;

    // iTransformShift compensates for forward quant's TU-size-dependent shift
    wire signed [6:0] iTransformShift = $signed(MAX_TR_DYNAMIC_RANGE) - $signed(`BIT_DEPTH) - $signed({4'b0, tu_size_log2});
    
    wire signed [6:0] shift_full = $signed(IQUANT_SHIFT) - $signed({2'b0, cQP_per}) - iTransformShift + (scaling_en===1'b1 ? 7'sd4 : 7'sd0);

    wire        do_right_shift = (shift_full > 0);
    wire [4:0]  right_shift    = do_right_shift ? shift_full[4:0] : 5'd0;
    wire [6:0]  neg_shift_full = -shift_full;
    wire [4:0]  left_shift     = do_right_shift ? 5'd0 : neg_shift_full[4:0];

    //-------------------------------------------------------------------------
    // IQ computation — combinational
    //
    // product = level * IQS
    // After shift: clips to [-32768, 32767]
    //-------------------------------------------------------------------------
    localparam signed [15:0] COEFF_MAX =  16'sd32767;
    localparam signed [16:0] COEFF_MIN = -17'sd32768;

    // HM xDeQuant applies the scaling list to 4x4 transform skip too.
    // Keep sufficient signed headroom before the final transform clip.
    wire [14:0] scale=IQS*(scaling_en===1'b1 ? weight : 8'd1);
    wire signed [34:0] product=$signed(in_level)*$signed({1'b0,scale});

    // Stage 1: Product & Shift Parameter Pipeline Registers
    reg               s1_valid;
    reg signed [34:0] s1_product;
    reg               s1_do_right_shift;
    reg [4:0]         s1_right_shift;
    reg [4:0]         s1_left_shift;
    reg [9:0]         s1_scan_idx;
    reg               s1_last;

    wire s2_ready = out_ready | ~out_valid;
    assign in_ready = s2_ready | ~s1_valid;

    always @(posedge clk) begin
        if (!rst_n) begin
            s1_valid          <= 1'b0;
            s1_product        <= 32'sd0;
            s1_do_right_shift <= 1'b1;
            s1_right_shift    <= 5'd0;
            s1_left_shift     <= 5'd0;
            s1_scan_idx       <= 10'd0;
            s1_last           <= 1'b0;
        end else if (in_ready) begin
            s1_valid <= in_valid;
            if (in_valid) begin
                s1_product        <= (tq_bypass===1'b1) ? {{19{in_level[15]}},in_level} : product;
                s1_do_right_shift <= do_right_shift;
                s1_right_shift    <= (tq_bypass===1'b1) ? 0 : right_shift;
                s1_left_shift     <= (tq_bypass===1'b1) ? 0 : left_shift;
                s1_scan_idx       <= in_scan_idx;
                s1_last           <= in_last;
            end
        end
    end

    // Stage 2: Right/Left Shift & Clip (2-cycle total latency)
    // Right shift path (most common: QP <= 48)
    wire [31:0] add_right    = (s1_right_shift > 5'd0) ?
                               (32'd1 << (s1_right_shift - 5'd1)) : 32'd0;
    wire signed [34:0] sum_right = s1_product + $signed(add_right);
    wire signed [34:0] coeff_right = (s1_do_right_shift && s1_right_shift > 5'd0) ?
                                     (sum_right >>> s1_right_shift) :
                                     s1_product;  // right_shift=0: no shift

    // No rounding for shift <= 0. With a scaling list this includes 4x4 QP >= 30.
    wire signed [34:0] coeff_left = s1_product <<< s1_left_shift;

    // Select shift direction
    wire signed [34:0] coeff_unclipped = s1_do_right_shift ? coeff_right : coeff_left;

    // Clip to Short range [-32768, 32767] (HM CoeffMin/CoeffMax)
    wire signed [`COEFF_WIDTH-1:0] coeff_clipped =
        (coeff_unclipped > $signed(32'sd32767))  ? COEFF_MAX :
        (coeff_unclipped < $signed(-32'sd32768)) ? COEFF_MIN :
        coeff_unclipped[`COEFF_WIDTH-1:0];

    //-------------------------------------------------------------------------
    // Output register — 2-cycle total latency
    //-------------------------------------------------------------------------
    always @(posedge clk) begin
        if (!rst_n) begin
            out_valid    <= 1'b0;
            out_coeff    <= {`COEFF_WIDTH{1'b0}};
            out_scan_idx <= 10'd0;
            out_last     <= 1'b0;
        end else if (s2_ready) begin
            out_valid    <= s1_valid;
            out_coeff    <= s1_valid ? coeff_clipped : {`COEFF_WIDTH{1'b0}};
            out_scan_idx <= s1_scan_idx;
            out_last     <= s1_last;
        end
    end

    //-------------------------------------------------------------------------
    // Simulation checks
    //-------------------------------------------------------------------------
    // synthesis translate_off
    always @(posedge clk) begin
        if (rst_n && in_valid && in_ready) begin
            if (PREPARE_TU_SCALE && prepared_iqs !== decoded_iqs)
                $fatal(1, "inv_quant TU scale was not ready at level acceptance");
            if (qp > `QP_MAX)
                $display("ERROR [inv_quant] QP=%0d out of range at time=%0t",
                         qp, $time);
            // Warn if input level seems too large (possible upstream overflow)
            if (in_level > 16'sd8192 || in_level < -16'sd8192)
                $display("WARN  [inv_quant] large level=%0d at scan=%0d time=%0t",
                         in_level, in_scan_idx, $time);
        end
    end
    // synthesis translate_on

endmodule