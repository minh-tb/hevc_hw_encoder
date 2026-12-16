//=============================================================================
// db_filter_chroma.v
// Deblocking Filter — Chroma Edge Filter
//
// Mapped from HM source:
//   TLibCommon/TComLoopFilter.cpp
//   xEdgeFilterChroma()      — outer loop over 2-sample groups
//   xPelFilterChroma()       — per-sample chroma filter
//
// HEVC spec: Section 8.7.2.5 (filtering process for chroma samples)
//
// Key differences from luma filter:
//   1. Only ONE filter (no strong/weak decision for chroma)
//   2. Operates on 2 samples each side: p[0..1], q[0..1]
//   3. Only applied when BS=2 (intra boundary)
//      BS=1 does NOT filter chroma (per HEVC spec Table 8-10)
//   4. Chroma QP is derived from luma QP via chroma QP table
//      (QpC table from spec Table 8-15)
//   5. Uses Tc table only (no Beta table for chroma)
//
// Chroma QP mapping (HEVC spec Table 8-15):
//   QpC = QpCTable[max(0, QpY + pps_cb_qp_offset)]
//   Config: SliceCbQpOffsetIntraOrPeriodic=0, SliceCrQpOffsetIntraOrPeriodic=0
//   → QpC = QpCTable[QpY] (no offset)
//
// Filter formula (HM xPelFilterChroma):
//   delta = Clip3(-tc, tc, ((((q0-p0)<<2) + p1 - q1 + 4) >> 3))
//   p0' = Clip1(p0 + delta)
//   q0' = Clip1(q0 - delta)
//   (p1, q1 are NOT modified in chroma — only p0/q0)
//
// Tc table: same as luma (spec Table 8-11), indexed by QpC + 2*(BS-1)
//   For chroma BS=2: Tc index = QpC + 2
//
// Pipeline:
//   Input:  p0,p1,q0,q1 (4 samples, 10-bit), BS, edge_qp (luma QP)
//   Output: p0_f, q0_f (2 filtered samples — p1/q1 unchanged)
//   Latency: 2 cycles (QP remap + filter)
//=============================================================================

`include "parameter_pkg.vh"

module db_filter_chroma #(parameter PIXEL_WIDTH=10) (
    input  wire         clk,
    input  wire [1:0] depth_code,
    input wire [1:0] chroma_format,
    input  wire         rst_n,

    input  wire         in_valid,
    output wire         in_ready,

    input  wire [1:0]   bs,             // from boundary_strength
    input  wire [5:0]   edge_qp,        // luma QP from boundary_strength
    input  wire [1:0]   comp,           // 1=Cb, 2=Cr (for QP offset selection)
    input  wire signed [3:0] tc_offset_div2, // X/Z-safe slice/PPS tc_offset_div2
    input  wire signed [4:0] pps_cb_qp_offset, // X/Z-safe PPS-only cb_qp_offset (-12..+12)
    input  wire signed [4:0] pps_cr_qp_offset, // X/Z-safe PPS-only cr_qp_offset (-12..+12)

    // 4 chroma samples (10-bit)
    input  wire [PIXEL_WIDTH-1:0] p0, p1,
    input  wire [PIXEL_WIDTH-1:0] q0, q1,

    // Output — only p0/q0 modified
    output reg          out_valid,
    input  wire         out_ready,

    output reg  [PIXEL_WIDTH-1:0] p0_f,
    output reg  [PIXEL_WIDTH-1:0] q0_f,
    output reg  [PIXEL_WIDTH-1:0] p1_pass,   // p1 passed through unchanged
    output reg  [PIXEL_WIDTH-1:0] q1_pass,   // q1 passed through unchanged
    output reg          modified        // 1=samples were modified
);
    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;


    //-------------------------------------------------------------------------
    // Chroma QP mapping table (HEVC spec Table 8-15)
    // QpC = QpCTable[QpY], QpY range 0..51
    // Config: no Cb/Cr QP offsets (SliceCbQpOffset=0, SliceCrQpOffset=0)
    //-------------------------------------------------------------------------
    function automatic [5:0] chroma_qp_table;
        input [5:0] qpy;
        case (qpy)
            6'd0:  chroma_qp_table = 6'd0;  6'd1:  chroma_qp_table = 6'd1;
            6'd2:  chroma_qp_table = 6'd2;  6'd3:  chroma_qp_table = 6'd3;
            6'd4:  chroma_qp_table = 6'd4;  6'd5:  chroma_qp_table = 6'd5;
            6'd6:  chroma_qp_table = 6'd6;  6'd7:  chroma_qp_table = 6'd7;
            6'd8:  chroma_qp_table = 6'd8;  6'd9:  chroma_qp_table = 6'd9;
            6'd10: chroma_qp_table = 6'd10; 6'd11: chroma_qp_table = 6'd11;
            6'd12: chroma_qp_table = 6'd12; 6'd13: chroma_qp_table = 6'd13;
            6'd14: chroma_qp_table = 6'd14; 6'd15: chroma_qp_table = 6'd15;
            6'd16: chroma_qp_table = 6'd16; 6'd17: chroma_qp_table = 6'd17;
            6'd18: chroma_qp_table = 6'd18; 6'd19: chroma_qp_table = 6'd19;
            6'd20: chroma_qp_table = 6'd20; 6'd21: chroma_qp_table = 6'd21;
            6'd22: chroma_qp_table = 6'd22; 6'd23: chroma_qp_table = 6'd23;
            6'd24: chroma_qp_table = 6'd24; 6'd25: chroma_qp_table = 6'd25;
            6'd26: chroma_qp_table = 6'd26; 6'd27: chroma_qp_table = 6'd27;
            6'd28: chroma_qp_table = 6'd28; 6'd29: chroma_qp_table = 6'd29;
            6'd30: chroma_qp_table = 6'd29; 6'd31: chroma_qp_table = 6'd30;
            6'd32: chroma_qp_table = 6'd31; 6'd33: chroma_qp_table = 6'd32;
            6'd34: chroma_qp_table = 6'd33; 6'd35: chroma_qp_table = 6'd33;
            6'd36: chroma_qp_table = 6'd34; 6'd37: chroma_qp_table = 6'd34;
            6'd38: chroma_qp_table = 6'd35; 6'd39: chroma_qp_table = 6'd35;
            6'd40: chroma_qp_table = 6'd36; 6'd41: chroma_qp_table = 6'd36;
            6'd42: chroma_qp_table = 6'd37; 6'd43: chroma_qp_table = 6'd37;
            6'd44: chroma_qp_table = 6'd38; 6'd45: chroma_qp_table = 6'd39;
            6'd46: chroma_qp_table = 6'd40; 6'd47: chroma_qp_table = 6'd41;
            6'd48: chroma_qp_table = 6'd42; 6'd49: chroma_qp_table = 6'd43;
            6'd50: chroma_qp_table = 6'd44; 6'd51: chroma_qp_table = 6'd45;
            // HEVC Table 8-10: for qPi 44..57, QpC = qPi - 6
            default: chroma_qp_table = (qpy >= 6'd44) ? ((qpy <= 6'd57) ? (qpy - 6'd6) : 6'd51) : 6'd0;
        endcase
    endfunction

    //-------------------------------------------------------------------------
    // Tc table (same as luma, spec Table 8-11)
    // Indexed by QpC + 2 (chroma always uses BS=2 path)
    //-------------------------------------------------------------------------
    function automatic [6:0] tc_table;
        input [6:0] idx;
        case (idx)
            7'd0,7'd1,7'd2,7'd3,7'd4,7'd5,7'd6,7'd7,
            7'd8,7'd9,7'd10,7'd11,7'd12,7'd13,7'd14,7'd15,
            7'd16,7'd17: tc_table = 7'd0;
            7'd18,7'd19,7'd20,7'd21,7'd22,7'd23,
            7'd24,7'd25,7'd26: tc_table = 7'd1;
            7'd27,7'd28,7'd29,7'd30: tc_table = 7'd2;
            7'd31,7'd32,7'd33,7'd34: tc_table = 7'd3;
            7'd35,7'd36,7'd37: tc_table = 7'd4;
            7'd38,7'd39: tc_table = 7'd5;
            7'd40,7'd41: tc_table = 7'd6;
            7'd42: tc_table = 7'd7;
            7'd43: tc_table = 7'd8;
            7'd44: tc_table = 7'd9;
            7'd45: tc_table = 7'd10;
            7'd46: tc_table = 7'd11;
            7'd47: tc_table = 7'd13;
            7'd48: tc_table = 7'd14;
            7'd49: tc_table = 7'd16;
            7'd50: tc_table = 7'd18;
            7'd51: tc_table = 7'd20;
            7'd52: tc_table = 7'd22;
            7'd53: tc_table = 7'd24;
            default: tc_table = (idx >= 7'd53) ? 7'd24 : 7'd0;
        endcase
    endfunction

    //-------------------------------------------------------------------------
    // Clip helpers
    //-------------------------------------------------------------------------
    wire signed [PIXEL_WIDTH+1:0] CLIP1_MAX = (1 << sample_depth) - 1;

    function automatic [PIXEL_WIDTH-1:0] clip1;
        input signed [PIXEL_WIDTH+1:0] val;
        begin
            if      (val > CLIP1_MAX) clip1 = CLIP1_MAX[PIXEL_WIDTH-1:0];
            else if (val < 12'sd0)    clip1 = {PIXEL_WIDTH{1'b0}};
            else                      clip1 = val[PIXEL_WIDTH-1:0];
        end
    endfunction

    function automatic signed [PIXEL_WIDTH+1:0] clip3;
        input signed [PIXEL_WIDTH+1:0] lo, hi, val;
        begin
            if      (val < lo) clip3 = lo;
            else if (val > hi) clip3 = hi;
            else               clip3 = val;
        end
    endfunction

    //-------------------------------------------------------------------------
    // Stage 1 register — QP remap + threshold lookup
    //-------------------------------------------------------------------------
    reg [PIXEL_WIDTH-1:0] s1_p0, s1_p1, s1_q0, s1_q1;
    reg [PIXEL_WIDTH-1:0]  s1_tc;
    reg [1:0]  s1_bs;
    reg        s1_valid;
    reg        s1_filter_enable;

    assign in_ready = !s1_valid || (out_ready | ~out_valid);

    // Chroma QP: HM TComLoopFilter::xEdgeFilterChroma adds PPS-only cb/cr offset (never slice offset)
    wire pps_cb_known = (^pps_cb_qp_offset === 1'b0) || (^pps_cb_qp_offset === 1'b1);
    wire pps_cr_known = (^pps_cr_qp_offset === 1'b0) || (^pps_cr_qp_offset === 1'b1);
    wire signed [4:0] eff_pps_cb_off = pps_cb_known ? pps_cb_qp_offset : 5'sd0;
    wire signed [4:0] eff_pps_cr_off = pps_cr_known ? pps_cr_qp_offset : 5'sd0;
    wire signed [4:0] act_pps_ch_off = (comp == 2'd1) ? eff_pps_cb_off :
                                       (comp == 2'd2) ? eff_pps_cr_off : 5'sd0;

    wire [5:0] eff_edge_qp = (edge_qp > 6'd51) ? 6'd51 : edge_qp;
    reg signed [7:0] ch_qpi_s;
    reg signed [7:0] ch_qpc_s;
    always @(*) begin
        ch_qpi_s = $signed({2'b00, eff_edge_qp}) + $signed({{3{act_pps_ch_off[4]}}, act_pps_ch_off});
        if (chroma_format[1] === 1'b1)
            ch_qpc_s = (ch_qpi_s > 8'sd51) ? 8'sd51 : ch_qpi_s;
        else if (ch_qpi_s >= 8'sd58)
            ch_qpc_s = ch_qpi_s - 8'sd6;
        else if (ch_qpi_s >= 8'sd0)
            ch_qpc_s = $signed({2'b00, chroma_qp_table(ch_qpi_s[5:0])});
        else
            ch_qpc_s = ch_qpi_s;
    end

    // Tc index: Clip3(0, 53, QpC + 2*(BS-1) + 2*tc_offset_div2). Chroma only filters at BS=2
    wire              tc_off_known = (^tc_offset_div2 === 1'b0) || (^tc_offset_div2 === 1'b1);
    wire signed [3:0] eff_tc_off   = tc_off_known ? tc_offset_div2 : 4'sd0;
    wire signed [7:0] raw_tc_idx   = ch_qpc_s + 8'sd2 + ($signed({{4{eff_tc_off[3]}}, eff_tc_off}) <<< 1);
    wire [6:0]        tc_idx       = (raw_tc_idx < 8'sd0)  ? 7'd0 :
                                     (raw_tc_idx > 8'sd53) ? 7'd53 : raw_tc_idx[6:0];
    wire [PIXEL_WIDTH-1:0] tc_val = {3'b0, tc_table(tc_idx)} << (sample_depth - 8);

    always @(posedge clk) begin
        if (!rst_n) begin
            s1_valid <= 1'b0;
            s1_filter_enable <= 1'b0;
            s1_tc <= 10'd0;
        end else if (in_ready) begin
            s1_valid <= in_valid;
            s1_filter_enable <= (bs == 2'd2); // Chroma only filters at BS=2 per HEVC spec
            s1_p0 <= p0; s1_p1 <= p1;
            s1_q0 <= q0; s1_q1 <= q1;
            s1_bs <= bs;
            s1_tc <= tc_val;
        end
    end

    //-------------------------------------------------------------------------
    // Stage 2 — filter computation (combinational)
    //
    // HM xPelFilterChroma():
    //   delta = Clip3(-tc, tc, ((((q0-p0) << 2) + p1 - q1 + 4) >> 3))
    //   p0'   = Clip1(p0 + delta)
    //   q0'   = Clip1(q0 - delta)
    //-------------------------------------------------------------------------
    wire signed [PIXEL_WIDTH+3:0] q0_minus_p0  = $signed({4'b0, s1_q0})
                                    - $signed({4'b0, s1_p0});
    wire signed [PIXEL_WIDTH+3:0] p1_minus_q1  = $signed({4'b0, s1_p1})
                                    - $signed({4'b0, s1_q1});

    wire signed [PIXEL_WIDTH+3:0] raw_sum = (q0_minus_p0 <<< 2)
                                + p1_minus_q1
                                + 14'sd4;

    wire signed [PIXEL_WIDTH:0] raw_delta = raw_sum >>> 3;

    wire signed [PIXEL_WIDTH+1:0] tc_pos  =  $signed({2'b0, s1_tc});
    wire signed [PIXEL_WIDTH+1:0] tc_neg  = -$signed({2'b0, s1_tc});

    wire signed [PIXEL_WIDTH+1:0] delta   = clip3(tc_neg, tc_pos, {{1{raw_delta[PIXEL_WIDTH]}}, raw_delta});

    wire [PIXEL_WIDTH-1:0] p0_filtered = clip1($signed({2'b0, s1_p0}) + delta);
    wire [PIXEL_WIDTH-1:0] q0_filtered = clip1($signed({2'b0, s1_q0}) - delta);

    //-------------------------------------------------------------------------
    // Output register
    //-------------------------------------------------------------------------
    always @(posedge clk) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            modified  <= 1'b0;
        end else if (out_ready || !out_valid) begin
            out_valid <= s1_valid;

            if (s1_valid && s1_filter_enable) begin
                p0_f    <= p0_filtered;
                q0_f    <= q0_filtered;
                p1_pass <= s1_p1;
                q1_pass <= s1_q1;
                modified<= (s1_tc != 7'd0);  // no modification if Tc=0
            end else if (s1_valid) begin
                // Pass through unmodified (BS=0 or BS=1)
                p0_f    <= s1_p0;
                q0_f    <= s1_q0;
                p1_pass <= s1_p1;
                q1_pass <= s1_q1;
                modified<= 1'b0;
            end
        end
    end

    //-------------------------------------------------------------------------
    // Simulation checks
    //-------------------------------------------------------------------------
    // synthesis translate_off
`ifndef QUIET_SIM
    always @(posedge clk) begin
        if (rst_n && in_valid && in_ready && bs == 2'd1)
            $display("INFO  [db_filter_chroma] BS=1 chroma edge skipped (spec correct) QP=%0d",
                     edge_qp);
    end
`endif
    // synthesis translate_on

endmodule