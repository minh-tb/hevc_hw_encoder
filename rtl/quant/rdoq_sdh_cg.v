//=============================================================================
// rdoq_sdh_cg.v
// Coefficient-Group (CG) RDOQ + Sign Data Hiding (SDH) Post-Quantization Engine
//
// Operates on 16-coefficient (4x4) Coefficient Groups arriving in reverse CG
// order (cg = max_cg down to 0) at 2 coefficients/cycle from fwd_quant_0/1:
//   - Ping-pong 2-bank CG capture & processing buffer
//   - Workstream 3A (G-22): Normative Sign Data Hiding (SBH_THRESHOLD = 4)
//     matching HM 18.0 TComTrQuant::signBitHidingHDQ()
//   - Workstream 3B (G-19): Hardware-friendly 3-stage reverse-CG RDOQ
//     (Level RDOQ -> Last-Sig Truncation -> CG Zero-Out -> All-Zero TU)
//=============================================================================

`timescale 1ns / 1ps
`include "parameter_pkg.vh"

module rdoq_sdh_cg (
    input  wire         clk,
    input  wire         rst_n,

    // TU control (pulse tu_start before streaming each TU)
    input  wire         tu_start,
    input  wire [1:0]   slice_type,       // 0=B, 1=P, 2=I
    input  wire [1:0]   tu_comp,          // 0=Y, 1=Cb, 2=Cr
    input  wire [2:0]   tu_size_log2,     // 2..5
    input  wire [5:0]   qp,               // Effective Y or C QP for lambda table
    input  wire signed [5:0] cb_qp_offset, // X/Z-safe pps + slice cb_qp_offset (-24..+24)
    input  wire signed [5:0] cr_qp_offset, // X/Z-safe pps + slice cr_qp_offset (-24..+24)
    input  wire         is_intra,
    input  wire         rdoq_en,          // 1 = enable G-19 RDOQ
    input  wire         sdh_en,           // 1 = enable G-22 Sign Data Hiding

    // Dual-lane stream in from fwd_quant_0/1 (reverse CG order, sub 0..15 asc)
    input  wire         in_valid,
    output wire         in_ready,
    input  wire [9:0]   in_scan_idx_0,
    input  wire         in_last,
    input  wire signed [15:0] in_level_0,
    input  wire signed [15:0] in_level_1,
    input  wire [14:0]  in_q_floor_0,
    input  wire [14:0]  in_q_floor_1,
    input  wire [7:0]   in_frac_q8_0,
    input  wire [7:0]   in_frac_q8_1,
    input  wire         in_sign_0,
    input  wire         in_sign_1,

    // Dual-lane stream out to inv_quant_0/1 & coeff_buffer
    output reg          out_valid,
    input  wire         out_ready,
    output reg  [9:0]   out_scan_idx_0,
    output reg  [9:0]   out_scan_idx_1,
    output reg          out_last,
    output reg  signed [15:0] out_level_0,
    output reg  signed [15:0] out_level_1,
    output reg          out_tu_force_zero,
    output reg  [31:0]  out_tu_rd_cost,
    output reg  [15:0]  out_tu_est_bits_q2,
    output wire         busy,
    // Pair address presented to the output registers in S_EMIT.
    output wire [8:0]   emit_pair_idx
);

    // -------------------------------------------------------------------------
    // Ping-Pong 2-Bank 16-Coeff CG Buffers
    // -------------------------------------------------------------------------
    reg signed [15:0] bank_lvl   [0:1][0:15];
    reg        [14:0] bank_qfl   [0:1][0:15];
    reg        [7:0]  bank_frac  [0:1][0:15];
    reg               bank_sign  [0:1][0:15];
    reg        [5:0]  bank_cg_idx   [0:1];
    reg               bank_is_last  [0:1];
    reg               bank_has_nz   [0:1];
    reg               bank_has_rdoq [0:1];
    reg        [1:0]  bank_full;

    reg               cap_bank;
    reg        [2:0]  cap_ptr;
    reg               cap_has_nz;
    reg               cap_has_rdoq;

    reg               proc_bank;
    reg               eff_rdoq_r;
    reg               eff_sdh_r;
    reg        [1:0]  slice_type_r;
    reg        [1:0]  tu_comp_r;
    reg        [2:0]  tu_size_log2_r;
    reg        [5:0]  qp_r;
    reg               is_intra_r;

    // -------------------------------------------------------------------------
    // Capture Logic (8 beats per 4x4 CG)
    // -------------------------------------------------------------------------
    assign in_ready = !bank_full[cap_bank];

    wire beat_nz   = (in_level_0 != 16'sd0) || (in_level_1 != 16'sd0);
    wire beat_rdoq = (in_q_floor_0 != 15'd0) || (in_frac_q8_0 > 8'd128) ||
                     (in_q_floor_1 != 15'd0) || (in_frac_q8_1 > 8'd128);

    // -------------------------------------------------------------------------
    // Processing FSM
    // -------------------------------------------------------------------------
    localparam [3:0]
        S_PROC_IDLE  = 4'd0,
        S_RDOQ_S1    = 4'd1,
        S_RDOQ_S2    = 4'd2,
        S_RDOQ_LAST  = 4'd3,
        S_RDOQ_CG_DEC= 4'd4,
        S_SDH_SCAN   = 4'd5,
        S_SDH_FIND   = 4'd6,
        S_SDH_APPLY  = 4'd7,
        S_EMIT       = 4'd8,
        S_RDOQ_S1B   = 4'd9,
        S_RDOQ_TU_DEC= 4'd10;

    reg [3:0]  state;
    reg        found_last_cg;
    reg        cg_has_nz;
    reg [3:0]  scan_cnt;
    reg [2:0]  emit_ptr;
    assign emit_pair_idx = {bank_cg_idx[proc_bank], emit_ptr};

    // QP-invariant lambda (quarter-bits in 65536 = 1 level^2 units)
    reg [11:0] lambda_q2_r;

    // Intra-CG RDOQ registers
    reg signed [29:0] rdoq_gain_buf [0:15];
    reg        [15:0] rdoq_nz_mask;
    reg        [4:0]  rdoq_sig_zero_cnt;
    reg        [3:0]  rdoq_c1_cnt;
    reg               rdoq_gt1_seen;
    reg signed [47:0] cg_net_gain;
    reg signed [47:0] tu_net_gain;
    reg        [5:0]  tu_highest_nz_cg;
    reg               tu_force_zero_r;
    reg        [31:0] tu_rd_cost_r;
    reg        [9:0]  non_rdoq_nz_acc;
    reg        [15:0] tu_bits_acc_q2;
    reg               cg_sdh_hid_sign;

    // Coarse quantized-level CABAC quarter-bit estimator for G-08 RQT comparison
    function automatic [5:0] est_out_lvl_bits_q2;
        input signed [15:0] lvl;
        reg [14:0] mag;
        begin
            mag = lvl[15] ? (~lvl[14:0] + 15'd1) : lvl[14:0];
            if      (mag == 15'd0)  est_out_lvl_bits_q2 = 6'd2;  // zero sig_coeff_flag (~0.5 bit)
            else if (mag == 15'd1)  est_out_lvl_bits_q2 = 6'd12; // sig + gt1=0 + sign (~3 bits)
            else if (mag == 15'd2)  est_out_lvl_bits_q2 = 6'd16; // sig + gt1=1 + gt2=0 + sign (~4 bits)
            else if (mag <= 15'd4)  est_out_lvl_bits_q2 = 6'd22;
            else if (mag <= 15'd8)  est_out_lvl_bits_q2 = 6'd28;
            else if (mag <= 15'd16) est_out_lvl_bits_q2 = 6'd34;
            else if (mag <= 15'd32) est_out_lvl_bits_q2 = 6'd40;
            else                    est_out_lvl_bits_q2 = 6'd48;
        end
    endfunction

    // 2-stage pipelined RDOQ S1 -> S2 registers (180 MHz safe)
    reg        [9:0]  s1_q_c;
    reg        [19:0] s1_q2;
    reg        [17:0] s1_qu;
    reg        [18:0] s1_rcost_q;
    reg        [18:0] s1_rcost_qp1;
    reg signed [17:0] s1_dsave_step;
    reg               s1_q_zero;
    reg               s1_q_maxed;
    reg        [14:0] s1_q_orig;
    reg               s1_sign;
    reg        [3:0]  s1_pos;
    reg signed [37:0] s1b_g_q;
    reg signed [37:0] s1b_g_qp1;
    reg               cg_surv_nz_r;

    // SDH registers
    reg        sdh_found_first;
    reg [3:0]  sdh_first_nz;
    reg [3:0]  sdh_last_nz;
    reg        sdh_first_sgn;
    reg [4:0]  sdh_nz_cnt;
    reg        sdh_sum_lsb;
    reg        sdh_is_highest_nz_cg;

    reg        sdh_best_valid;
    reg signed [25:0] sdh_best_cost;
    reg [3:0]  sdh_best_pos;
    reg signed [1:0]  sdh_best_chg;

    wire cb_off_known = (^cb_qp_offset === 1'b0) || (^cb_qp_offset === 1'b1);
    wire cr_off_known = (^cr_qp_offset === 1'b0) || (^cr_qp_offset === 1'b1);
    wire signed [5:0] eff_cb_off = cb_off_known ? cb_qp_offset : 6'sd0;
    wire signed [5:0] eff_cr_off = cr_off_known ? cr_qp_offset : 6'sd0;

    wire       out_stall = out_valid && !out_ready;
    assign     busy      = (bank_full != 2'b00) || (state != S_PROC_IDLE) || out_valid || (cap_ptr != 3'd0);

    // Table 8-10 Chroma QP map & QP%6 LUT for normalized lambda
    function automatic [5:0] map_chroma_qp;
        input [5:0] qp_y;
        begin
            if      (qp_y < 6'd30)                    map_chroma_qp = qp_y;
            else if (qp_y <= 6'd33)                   map_chroma_qp = qp_y - 6'd1;
            else if (qp_y == 6'd34 || qp_y == 6'd35)  map_chroma_qp = 6'd33;
            else if (qp_y == 6'd36 || qp_y == 6'd37)  map_chroma_qp = 6'd34;
            else if (qp_y == 6'd38 || qp_y == 6'd39)  map_chroma_qp = 6'd35;
            else if (qp_y == 6'd40 || qp_y == 6'd41)  map_chroma_qp = 6'd36;
            else if (qp_y == 6'd42 || qp_y == 6'd43)  map_chroma_qp = 6'd37;
            else                                      map_chroma_qp = qp_y - 6'd6;
        end
    endfunction

    function automatic [11:0] get_lambda_q2;
        input [1:0] sl_type;
        input [5:0] qp_in_f;
        input [1:0] comp_in_f;
        input signed [5:0] cb_off_f;
        input signed [5:0] cr_off_f;
        reg signed [5:0] ch_off;
        reg signed [7:0] qpi_r;
        reg signed [7:0] qpi_c;
        reg signed [7:0] base_q;
        reg [5:0] eqp_bd;
        reg [2:0] qmod6;
        begin
            if (comp_in_f == 2'd0) begin
                eqp_bd = qp_in_f + 6'd12;
            end else begin
                ch_off = (comp_in_f == 2'd1) ? cb_off_f : cr_off_f;
                qpi_r  = $signed({2'b00, qp_in_f}) + $signed({{2{ch_off[5]}}, ch_off});
                if      (qpi_r < -8'sd12) qpi_c = -8'sd12;
                else if (qpi_r > 8'sd57)  qpi_c = 8'sd57;
                else                      qpi_c = qpi_r;

                if (qpi_c < 8'sd0)
                    base_q = qpi_c + 8'sd12;
                else
                    base_q = $signed({2'b00, map_chroma_qp(qpi_c[5:0])}) + 8'sd12;

                if      (base_q < 8'sd0)  eqp_bd = 6'd0;
                else if (base_q > 8'sd63) eqp_bd = 6'd63;
                else                      eqp_bd = base_q[5:0];
            end

            if      (eqp_bd >= 6'd60) qmod6 = eqp_bd - 6'd60;
            else if (eqp_bd >= 6'd54) qmod6 = eqp_bd - 6'd54;
            else if (eqp_bd >= 6'd48) qmod6 = eqp_bd - 6'd48;
            else if (eqp_bd >= 6'd42) qmod6 = eqp_bd - 6'd42;
            else if (eqp_bd >= 6'd36) qmod6 = eqp_bd - 6'd36;
            else if (eqp_bd >= 6'd30) qmod6 = eqp_bd - 6'd30;
            else if (eqp_bd >= 6'd24) qmod6 = eqp_bd - 6'd24;
            else if (eqp_bd >= 6'd18) qmod6 = eqp_bd - 6'd18;
            else if (eqp_bd >= 6'd12) qmod6 = eqp_bd - 6'd12;
            else if (eqp_bd >= 6'd6)  qmod6 = eqp_bd - 6'd6;
            else                      qmod6 = eqp_bd[2:0];
            case (sl_type)
                2'd2: begin // I-slice (c = 0.57)
                    case (qmod6)
                        3'd0: get_lambda_q2 = 12'd1494;
                        3'd1: get_lambda_q2 = 12'd1488;
                        3'd2: get_lambda_q2 = 12'd1459;
                        3'd3: get_lambda_q2 = 12'd1472;
                        3'd4: get_lambda_q2 = 12'd1471;
                        default: get_lambda_q2 = 12'd1464;
                    endcase
                end
                2'd1: begin // P-slice (c = 0.68)
                    case (qmod6)
                        3'd0: get_lambda_q2 = 12'd1782;
                        3'd1: get_lambda_q2 = 12'd1774;
                        3'd2: get_lambda_q2 = 12'd1740;
                        3'd3: get_lambda_q2 = 12'd1756;
                        3'd4: get_lambda_q2 = 12'd1754;
                        default: get_lambda_q2 = 12'd1747;
                    endcase
                end
                default: begin // B-slice (c = 0.85)
                    case (qmod6)
                        3'd0: get_lambda_q2 = 12'd2228;
                        3'd1: get_lambda_q2 = 12'd2218;
                        3'd2: get_lambda_q2 = 12'd2176;
                        3'd3: get_lambda_q2 = 12'd2194;
                        3'd4: get_lambda_q2 = 12'd2193;
                        default: get_lambda_q2 = 12'd2184;
                    endcase
                end
            endcase
        end
    endfunction

    // Static CABAC rate estimate (quarter-bits, delta vs sig=0) for magnitude L >= 1
    function automatic [6:0] est_level_rate_q2;
        input [14:0] mag;
        input [5:0]  cg_idx;
        input [3:0]  pos_in_cg;
        input [3:0]  c1_cnt_i;
        input        gt1_seen_i;
        reg [6:0] r;
        reg [6:0] sig_d;
        reg [14:0] rem;
        begin
            // sig(1) - sig(0) + sign(4 qtr-bits)
            if (cg_idx == 6'd0 && pos_in_cg == 4'd0)
                sig_d = 7'd3;
            else if (cg_idx == 6'd0)
                sig_d = 7'd5;
            else
                sig_d = 7'd6;

            r = sig_d + 7'd4; // + sign

            if (c1_cnt_i < 4'd8) begin
                if (mag == 15'd1) begin
                    r = r + 7'd1; // gt1 = 0
                end else if (!gt1_seen_i) begin
                    r = r + 7'd7; // gt1 = 1
                    if (mag == 15'd2)
                        r = r + 7'd3; // gt2 = 0
                    else begin
                        r = r + 7'd5; // gt2 = 1
                        rem = mag - 15'd3;
                        if      (rem < 15'd4)  r = r + 7'd4;
                        else if (rem < 15'd12) r = r + 7'd12;
                        else if (rem < 15'd28) r = r + 7'd20;
                        else                   r = r + 7'd32;
                    end
                end else begin
                    r = r + 7'd7; // gt1 = 1, no gt2
                    rem = mag - 15'd2;
                    if      (rem < 15'd4)  r = r + 7'd4;
                    else if (rem < 15'd12) r = r + 7'd12;
                    else if (rem < 15'd28) r = r + 7'd20;
                    else                   r = r + 7'd32;
                end
            end else begin
                rem = mag - 15'd1;
                if      (rem < 15'd4)  r = r + 7'd4;
                else if (rem < 15'd12) r = r + 7'd12;
                else if (rem < 15'd28) r = r + 7'd20;
                else                   r = r + 7'd32;
            end
            est_level_rate_q2 = r;
        end
    endfunction

    // Combinational evaluation signals for current proc_bank[scan_cnt]
    wire signed [15:0] cur_lvl_s    = bank_lvl[proc_bank][scan_cnt];
    wire        [14:0] cur_qfl_s    = bank_qfl[proc_bank][scan_cnt];
    wire        [7:0]  cur_frac_s   = bank_frac[proc_bank][scan_cnt];
    wire               cur_sign_s   = bank_sign[proc_bank][scan_cnt];
    wire        [15:0] cur_abs_s    = cur_lvl_s[15] ? (~cur_lvl_s + 16'd1) : cur_lvl_s;
    wire        [5:0]  cur_cg_s     = bank_cg_idx[proc_bank];

    // S1 combinational helpers
    wire               w_q_zero     = (cur_qfl_s == 15'd0);
    wire               w_q_maxed    = (cur_qfl_s == 15'd32767);
    wire        [9:0]  w_q_c        = (cur_qfl_s > 15'd1023) ? 10'd1023 : cur_qfl_s[9:0];
    wire        [14:0] w_q_p1       = w_q_maxed ? 15'd32767 : (cur_qfl_s + 15'd1);
    wire        [6:0]  w_rate_q_q2  = w_q_zero ? 7'd0 : est_level_rate_q2(cur_qfl_s, cur_cg_s, scan_cnt, rdoq_c1_cnt, rdoq_gt1_seen);
    wire        [6:0]  w_rate_qp1_q2= est_level_rate_q2(w_q_p1, cur_cg_s, scan_cnt, rdoq_c1_cnt, rdoq_gt1_seen);

    // Q8 residual quantization offset: true_mag_q8 - abs_level_q8
    wire signed [25:0] cur_delta_u  = $signed({3'd0, cur_qfl_s, cur_frac_s}) - $signed({2'd0, cur_abs_s, 8'd0});
    wire signed [25:0] cur_neg_du   = -cur_delta_u;

    reg                sdh_cand_valid;
    reg signed [25:0]  sdh_cand_cost;
    reg signed [1:0]   sdh_cand_chg;

    always @(*) begin
        sdh_cand_valid = 1'b1;
        sdh_cand_cost  = 26'sd0;
        sdh_cand_chg   = 2'sd1;
        if (cur_lvl_s != 16'sd0) begin
            if (cur_delta_u > 26'sd0) begin
                sdh_cand_cost = cur_neg_du;
                sdh_cand_chg  = 2'sd1;
            end else if ((scan_cnt == sdh_first_nz) && (cur_abs_s == 16'd1)) begin
                // HM TComTrQuant.cpp:1060-1062: cannot decrement firstNZ of mag 1 to 0
                sdh_cand_valid = 1'b0;
            end else begin
                sdh_cand_cost = cur_delta_u;
                sdh_cand_chg  = -2'sd1;
            end
        end else begin
            // HM TComTrQuant.cpp:1073-1090: zero before firstNZ requires matching sign
            if ((scan_cnt < sdh_first_nz) && (cur_sign_s != sdh_first_sgn)) begin
                sdh_cand_valid = 1'b0;
            end else begin
                sdh_cand_cost = cur_neg_du;
                sdh_cand_chg  = 2'sd1;
            end
        end
    end

    integer bi, bj;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bank_full            <= 2'b00;
            cap_bank             <= 1'b0;
            cap_ptr              <= 3'd0;
            cap_has_nz           <= 1'b0;
            cap_has_rdoq         <= 1'b0;
            proc_bank            <= 1'b0;
            eff_rdoq_r           <= 1'b0;
            eff_sdh_r            <= 1'b0;
            slice_type_r         <= 2'd2;
            tu_comp_r            <= 2'd0;
            tu_size_log2_r       <= 3'd2;
            qp_r                 <= 6'd32;
            is_intra_r           <= 1'b1;
            state                <= S_PROC_IDLE;
            found_last_cg        <= 1'b0;
            cg_has_nz            <= 1'b0;
            scan_cnt             <= 4'd0;
            emit_ptr             <= 3'd0;
            sdh_found_first      <= 1'b0;
            sdh_first_nz         <= 4'd0;
            sdh_last_nz          <= 4'd0;
            sdh_first_sgn        <= 1'b0;
            sdh_nz_cnt           <= 5'd0;
            sdh_sum_lsb          <= 1'b0;
            sdh_is_highest_nz_cg <= 1'b0;
            sdh_best_valid       <= 1'b0;
            sdh_best_cost        <= 26'sd0;
            sdh_best_pos         <= 4'd0;
            sdh_best_chg         <= 2'sd0;
            lambda_q2_r          <= 12'd1494;
            rdoq_nz_mask         <= 16'd0;
            rdoq_sig_zero_cnt    <= 5'd0;
            rdoq_c1_cnt          <= 4'd0;
            rdoq_gt1_seen        <= 1'b0;
            cg_net_gain          <= 48'sd0;
            tu_net_gain          <= 48'sd0;
            tu_highest_nz_cg     <= 6'd0;
            tu_force_zero_r      <= 1'b0;
            tu_rd_cost_r         <= 32'h8000_0000;
            non_rdoq_nz_acc      <= 10'd0;
            s1_q_c               <= 10'd0;
            s1_q2                <= 20'd0;
            s1_qu                <= 18'd0;
            s1_rcost_q           <= 19'd0;
            s1_rcost_qp1         <= 19'd0;
            s1_dsave_step        <= 18'sd0;
            s1_q_zero            <= 1'b1;
            s1_q_maxed           <= 1'b0;
            s1_q_orig            <= 15'd0;
            s1_sign              <= 1'b0;
            s1_pos               <= 4'd0;
            s1b_g_q              <= 38'sd0;
            s1b_g_qp1            <= 38'sd0;
            cg_surv_nz_r         <= 1'b0;
            tu_bits_acc_q2       <= 16'd0;
            cg_sdh_hid_sign      <= 1'b0;
            out_valid            <= 1'b0;
            out_scan_idx_0       <= 10'd0;
            out_scan_idx_1       <= 10'd1;
            out_last             <= 1'b0;
            out_level_0          <= 16'sd0;
            out_level_1          <= 16'sd0;
            out_tu_force_zero    <= 1'b0;
            out_tu_rd_cost       <= 32'h8000_0000;
            out_tu_est_bits_q2   <= 16'd0;
            for (bi = 0; bi < 2; bi = bi + 1) begin
                bank_cg_idx[bi]   <= 6'd0;
                bank_is_last[bi]  <= 1'b0;
                bank_has_nz[bi]   <= 1'b0;
                bank_has_rdoq[bi] <= 1'b0;
                for (bj = 0; bj < 16; bj = bj + 1) begin
                    bank_lvl[bi][bj]  <= 16'sd0;
                    bank_qfl[bi][bj]  <= 15'd0;
                    bank_frac[bi][bj] <= 8'd0;
                    bank_sign[bi][bj] <= 1'b0;
                end
            end
            for (bj = 0; bj < 16; bj = bj + 1) begin
                rdoq_gain_buf[bj] <= 30'sd0;
            end
        end else if (tu_start) begin
            bank_full            <= 2'b00;
            cap_bank             <= 1'b0;
            cap_ptr              <= 3'd0;
            cap_has_nz           <= 1'b0;
            cap_has_rdoq         <= 1'b0;
            proc_bank            <= 1'b0;
            eff_rdoq_r           <= (rdoq_en === 1'b1);
            eff_sdh_r            <= (sdh_en  === 1'b1);
            slice_type_r         <= slice_type;
            tu_comp_r            <= tu_comp;
            tu_size_log2_r       <= tu_size_log2;
            qp_r                 <= qp;
            is_intra_r           <= is_intra;
            lambda_q2_r          <= get_lambda_q2(slice_type, qp, tu_comp, eff_cb_off, eff_cr_off);
            state                <= S_PROC_IDLE;
            found_last_cg        <= 1'b0;
            cg_has_nz            <= 1'b0;
            scan_cnt             <= 4'd0;
            emit_ptr             <= 3'd0;
            rdoq_nz_mask         <= 16'd0;
            cg_net_gain          <= 48'sd0;
            tu_net_gain          <= 48'sd0;
            tu_highest_nz_cg     <= 6'd0;
            tu_force_zero_r      <= 1'b0;
            tu_rd_cost_r         <= 32'h8000_0000;
            non_rdoq_nz_acc      <= 10'd0;
            tu_bits_acc_q2       <= 16'd0;
            cg_sdh_hid_sign      <= 1'b0;
            s1b_g_q              <= 38'sd0;
            s1b_g_qp1            <= 38'sd0;
            cg_surv_nz_r         <= 1'b0;
            out_valid            <= 1'b0;
            out_last             <= 1'b0;
            out_tu_force_zero    <= 1'b0;
            out_tu_rd_cost       <= 32'h8000_0000;
            out_tu_est_bits_q2   <= 16'd0;
        end else begin
            // Clear out_valid once consumed unless driven below in S_EMIT
            if (out_valid && out_ready) begin
                out_valid         <= 1'b0;
                out_last          <= 1'b0;
                out_tu_force_zero <= 1'b0;
            end

            // -----------------------------------------------------------------
            // Concurrent Capture into cap_bank
            // -----------------------------------------------------------------
            if (in_valid && in_ready) begin
                bank_lvl[cap_bank][{cap_ptr, 1'b0}]  <= in_level_0;
                bank_lvl[cap_bank][{cap_ptr, 1'b1}]  <= in_level_1;
                bank_qfl[cap_bank][{cap_ptr, 1'b0}]  <= in_q_floor_0;
                bank_qfl[cap_bank][{cap_ptr, 1'b1}]  <= in_q_floor_1;
                bank_frac[cap_bank][{cap_ptr, 1'b0}] <= in_frac_q8_0;
                bank_frac[cap_bank][{cap_ptr, 1'b1}] <= in_frac_q8_1;
                bank_sign[cap_bank][{cap_ptr, 1'b0}] <= in_sign_0;
                bank_sign[cap_bank][{cap_ptr, 1'b1}] <= in_sign_1;

                if (cap_ptr == 3'd0) begin
                    bank_cg_idx[cap_bank] <= in_scan_idx_0[9:4];
                    cap_has_nz            <= beat_nz;
                    cap_has_rdoq          <= beat_rdoq;
                end else begin
                    cap_has_nz            <= cap_has_nz   | beat_nz;
                    cap_has_rdoq          <= cap_has_rdoq | beat_rdoq;
                end

                if (cap_ptr == 3'd7) begin
                    bank_full[cap_bank]     <= 1'b1;
                    bank_is_last[cap_bank]  <= in_last;
                    bank_has_nz[cap_bank]   <= (cap_ptr == 3'd0) ? beat_nz   : (cap_has_nz   | beat_nz);
                    bank_has_rdoq[cap_bank] <= (cap_ptr == 3'd0) ? beat_rdoq : (cap_has_rdoq | beat_rdoq);
                    cap_bank                <= ~cap_bank;
                    cap_ptr                 <= 3'd0;
                end else begin
                    cap_ptr <= cap_ptr + 3'd1;
                end
            end

            // -----------------------------------------------------------------
            // CG Processing & Emission FSM
            // -----------------------------------------------------------------
            case (state)
                S_PROC_IDLE: begin
                    if (bank_full[proc_bank]) begin
                        cg_has_nz         <= bank_has_nz[proc_bank];
                        rdoq_nz_mask      <= 16'd0;
                        rdoq_sig_zero_cnt <= 5'd0;
                        rdoq_c1_cnt       <= 4'd0;
                        rdoq_gt1_seen     <= 1'b0;
                        cg_net_gain       <= 48'sd0;
                        if (eff_rdoq_r) begin
                            if (!bank_has_nz[proc_bank] && !bank_has_rdoq[proc_bank]) begin
                                // Deadzone fast-skip: all coeffs already guaranteed 0
                                state <= S_RDOQ_CG_DEC;
                            end else begin
                                scan_cnt <= 4'd15;
                                state    <= S_RDOQ_S1;
                            end
                        end else begin
                            if (!bank_has_nz[proc_bank]) begin
                                cg_sdh_hid_sign <= 1'b0;
                                if (bank_is_last[proc_bank]) begin
                                    tu_rd_cost_r <= 32'h8000_0000 - {21'd0, non_rdoq_nz_acc, 1'b0};
                                end
                                emit_ptr <= 3'd0;
                                state    <= S_EMIT;
                            end else if (eff_sdh_r) begin
                                sdh_found_first      <= 1'b0;
                                sdh_first_nz         <= 4'd15;
                                sdh_last_nz          <= 4'd0;
                                sdh_first_sgn        <= 1'b0;
                                sdh_nz_cnt           <= 5'd0;
                                sdh_sum_lsb          <= 1'b0;
                                sdh_is_highest_nz_cg <= !found_last_cg;
                                cg_sdh_hid_sign      <= 1'b0;
                                scan_cnt             <= 4'd0;
                                state                <= S_SDH_SCAN;
                            end else begin
                                if (!found_last_cg) begin
                                    found_last_cg    <= 1'b1;
                                    tu_highest_nz_cg <= cur_cg_s;
                                end
                                cg_sdh_hid_sign <= 1'b0;
                                non_rdoq_nz_acc <= non_rdoq_nz_acc + 10'd1;
                                if (bank_is_last[proc_bank]) begin
                                    tu_rd_cost_r <= 32'h8000_0000 - {21'd0, non_rdoq_nz_acc + 10'd1, 1'b0};
                                end
                                emit_ptr <= 3'd0;
                                state    <= S_EMIT;
                            end
                        end
                    end
                end

                // Stage (1a): Pipelined RDOQ operand & cost multiply
                S_RDOQ_S1: begin
                    s1_q_c        <= w_q_c;
                    s1_q2         <= w_q_c * w_q_c;
                    s1_qu         <= w_q_c * cur_frac_s;
                    s1_rcost_q    <= w_rate_q_q2   * lambda_q2_r;
                    s1_rcost_qp1  <= w_rate_qp1_q2 * lambda_q2_r;
                    s1_dsave_step <= ($signed({1'b0, cur_frac_s}) <<< 9) - 18'sd65536;
                    s1_q_zero     <= w_q_zero;
                    s1_q_maxed    <= w_q_maxed;
                    s1_q_orig     <= cur_qfl_s;
                    s1_sign       <= cur_sign_s;
                    s1_pos        <= scan_cnt;
                    state         <= S_RDOQ_S1B;
                end

                // Stage (1b): Register g_q and g_qp1 deltas (splits 21-level compare/add chain for 180 MHz)
                S_RDOQ_S1B: begin : rdoq_s1b_blk
                    reg signed [37:0] ds_q;
                    reg signed [37:0] ds_qp1;
                    if (s1_q_zero) begin
                        ds_q   = 38'sd0;
                        ds_qp1 = {{20{s1_dsave_step[17]}}, s1_dsave_step};
                    end else begin
                        ds_q   = $signed({2'd0, s1_q2, 16'd0}) + $signed({11'd0, s1_qu, 9'd0});
                        ds_qp1 = ds_q + {{20{s1_dsave_step[17]}}, s1_dsave_step};
                    end
                    s1b_g_q   <= ds_q   - $signed({19'd0, s1_rcost_q});
                    s1b_g_qp1 <= ds_qp1 - $signed({19'd0, s1_rcost_qp1});
                    state     <= S_RDOQ_S2;
                end

                // Stage (1c): Pick best of {0, q_floor, q_floor+1} maximizing gain_vs_zero
                S_RDOQ_S2: begin : rdoq_s2_blk
                    reg signed [37:0] best_g;
                    reg        [14:0] win_mag;
                    reg signed [15:0] win_lvl;

                    best_g  = 38'sd0;
                    win_mag = 15'd0;
                    if (!s1_q_zero && (s1b_g_q > best_g)) begin
                        best_g  = s1b_g_q;
                        win_mag = s1_q_orig;
                    end
                    if (!s1_q_maxed && (s1b_g_qp1 > best_g)) begin
                        best_g  = s1b_g_qp1;
                        win_mag = s1_q_orig + 15'd1;
                    end

                    win_lvl = (win_mag == 15'd0) ? 16'sd0 :
                              (s1_sign ? (-$signed({1'b0, win_mag})) : $signed({1'b0, win_mag}));
                    bank_lvl[proc_bank][s1_pos] <= win_lvl;

                    if (best_g > 38'sd536870911)
                        rdoq_gain_buf[s1_pos] <= 30'sd536870911;
                    else
                        rdoq_gain_buf[s1_pos] <= best_g[29:0];

                    if (win_mag != 15'd0) begin
                        rdoq_nz_mask[s1_pos] <= 1'b1;
                        cg_net_gain          <= cg_net_gain + {{10{best_g[37]}}, best_g};
                        if (rdoq_c1_cnt < 4'd8)
                            rdoq_c1_cnt <= rdoq_c1_cnt + 4'd1;
                        if (win_mag > 15'd1)
                            rdoq_gt1_seen <= 1'b1;
                    end else begin
                        rdoq_sig_zero_cnt <= rdoq_sig_zero_cnt + 5'd1;
                    end

                    if (s1_pos == 4'd0) begin
                        if (!found_last_cg && ((rdoq_nz_mask != 16'd0) || (win_mag != 15'd0))) begin
                            scan_cnt <= 4'd15;
                            state    <= S_RDOQ_LAST;
                        end else begin
                            state <= S_RDOQ_CG_DEC;
                        end
                    end else begin
                        scan_cnt <= s1_pos - 4'd1;
                        state    <= S_RDOQ_S1;
                    end
                end

                // Stage (2): Trailing Last-Sig Truncation (highest non-zero CG only)
                S_RDOQ_LAST: begin : rdoq_last_blk
                    reg signed [15:0] l_val;
                    reg        [15:0] l_abs;
                    reg signed [29:0] tail_thresh;
                    l_val = bank_lvl[proc_bank][scan_cnt];
                    l_abs = l_val[15] ? (~l_val + 16'd1) : l_val;
                    tail_thresh = ((cur_cg_s > 6'd0) || (scan_cnt > 4'd4))
                                ? $signed({15'd0, lambda_q2_r, 3'd0})  // +8 qtr-bits (~2 bits LastXY)
                                : $signed({16'd0, lambda_q2_r, 2'd0}); // +4 qtr-bits (~1 bit)
                    if (l_val == 16'sd0) begin
                        if (scan_cnt == 4'd0)
                            state <= S_RDOQ_CG_DEC;
                        else
                            scan_cnt <= scan_cnt - 4'd1;
                    end else if ((l_abs == 16'd1) && (rdoq_gain_buf[scan_cnt] < tail_thresh)) begin
                        bank_lvl[proc_bank][scan_cnt] <= 16'sd0;
                        rdoq_nz_mask[scan_cnt]        <= 1'b0;
                        rdoq_sig_zero_cnt             <= rdoq_sig_zero_cnt + 5'd1;
                        cg_net_gain                   <= cg_net_gain - {{18{rdoq_gain_buf[scan_cnt][29]}}, rdoq_gain_buf[scan_cnt]};
                        if (scan_cnt == 4'd0)
                            state <= S_RDOQ_CG_DEC;
                        else
                            scan_cnt <= scan_cnt - 4'd1;
                    end else begin
                        state <= S_RDOQ_CG_DEC;
                    end
                end

                // Stage (3a): Per-CG Zero-Out (cg > 0), registered before TU decision
                S_RDOQ_CG_DEC: begin : rdoq_cg_dec_blk
                    reg               surv_nz;
                    reg signed [47:0] eff_cg_gain;
                    reg        [17:0] cg_ovhd_prod;
                    reg signed [47:0] cg_ovhd;
                    reg        [5:0]  cg_mult;
                    integer           zi;

                    surv_nz     = (rdoq_nz_mask != 16'd0);
                    eff_cg_gain = cg_net_gain;

                    if ((cur_cg_s > 6'd0) && surv_nz) begin
                        cg_mult      = {1'b0, rdoq_sig_zero_cnt} + (found_last_cg ? 6'd5 : 6'd12);
                        cg_ovhd_prod = {6'd0, lambda_q2_r} * {12'd0, cg_mult};
                        cg_ovhd      = $signed({30'd0, cg_ovhd_prod});
                        if (eff_cg_gain <= cg_ovhd) begin
                            for (zi = 0; zi < 16; zi = zi + 1)
                                bank_lvl[proc_bank][zi] <= 16'sd0;
                            rdoq_nz_mask <= 16'd0;
                            surv_nz      = 1'b0;
                            eff_cg_gain  = 48'sd0;
                        end
                    end

                    sdh_is_highest_nz_cg <= !found_last_cg;
                    if (surv_nz && !found_last_cg) begin
                        found_last_cg    <= 1'b1;
                        tu_highest_nz_cg <= cur_cg_s;
                    end
                    tu_net_gain  <= tu_net_gain + eff_cg_gain;
                    cg_surv_nz_r <= surv_nz;

                    if (bank_is_last[proc_bank]) begin
                        state <= S_RDOQ_TU_DEC;
                    end else begin
                        // Stage (4): SDH runs ONLY if CG survives non-zero
                        cg_has_nz <= surv_nz;
                        if (eff_sdh_r && surv_nz) begin
                            sdh_found_first <= 1'b0;
                            sdh_first_nz    <= 4'd15;
                            sdh_last_nz     <= 4'd0;
                            sdh_first_sgn   <= 1'b0;
                            sdh_nz_cnt      <= 5'd0;
                            sdh_sum_lsb     <= 1'b0;
                            scan_cnt        <= 4'd0;
                            state           <= S_SDH_SCAN;
                        end else begin
                            cg_sdh_hid_sign <= 1'b0;
                            emit_ptr        <= 3'd0;
                            state           <= S_EMIT;
                        end
                    end
                end

                // Stage (3b): All-Zero TU Check at cg == 0 (isolated second DSP/compare stage for 180 MHz)
                S_RDOQ_TU_DEC: begin : rdoq_tu_dec_blk
                    reg        [17:0] tu_ovhd_prod;
                    reg signed [47:0] tu_ovhd;
                    reg        [5:0]  tu_mult;
                    reg        [5:0]  last_xy_q2;
                    reg               final_surv_nz;
                    integer           zi;

                    if      (tu_highest_nz_cg == 6'd0)  last_xy_q2 = 6'd8;
                    else if (tu_highest_nz_cg <= 6'd3)  last_xy_q2 = 6'd16;
                    else if (tu_highest_nz_cg <= 6'd15) last_xy_q2 = 6'd24;
                    else                                last_xy_q2 = 6'd32;
                    tu_mult      = last_xy_q2 + ((tu_comp_r == 2'd0) ? (is_intra_r ? 6'd4 : 6'd8) : 6'd6);
                    tu_ovhd_prod = {6'd0, lambda_q2_r} * {12'd0, tu_mult};
                    tu_ovhd      = $signed({30'd0, tu_ovhd_prod});

                    final_surv_nz = cg_surv_nz_r;
                    if (found_last_cg && (tu_net_gain <= tu_ovhd)) begin
                        tu_force_zero_r <= 1'b1;
                        for (zi = 0; zi < 16; zi = zi + 1)
                            bank_lvl[proc_bank][zi] <= 16'sd0;
                        rdoq_nz_mask  <= 16'd0;
                        final_surv_nz = 1'b0;
                        tu_rd_cost_r  <= 32'h8000_0000;
                    end else begin
                        tu_force_zero_r <= 1'b0;
                        if (!found_last_cg)
                            tu_rd_cost_r <= 32'h8000_0000;
                        else begin : cost_norm_blk
                            reg signed [47:0] net_adv;
                            reg signed [39:0] adv_s40;
                            net_adv = tu_net_gain - tu_ovhd;
                            adv_s40 = net_adv[47:8];
                            if (adv_s40 > 40'sd2000000000)
                                tu_rd_cost_r <= 32'd147483648;
                            else if (adv_s40 < -40'sd2000000000)
                                tu_rd_cost_r <= 32'd4147483648;
                            else
                                tu_rd_cost_r <= 32'h8000_0000 - adv_s40[31:0];
                        end
                    end

                    // Stage (4): SDH runs ONLY if CG survives non-zero and TU not forced zero
                    cg_has_nz <= final_surv_nz;
                    if (eff_sdh_r && final_surv_nz) begin
                        sdh_found_first <= 1'b0;
                        sdh_first_nz    <= 4'd15;
                        sdh_last_nz     <= 4'd0;
                        sdh_first_sgn   <= 1'b0;
                        sdh_nz_cnt      <= 5'd0;
                        sdh_sum_lsb     <= 1'b0;
                        scan_cnt        <= 4'd0;
                        state           <= S_SDH_SCAN;
                    end else begin
                        cg_sdh_hid_sign <= 1'b0;
                        emit_ptr        <= 3'd0;
                        state           <= S_EMIT;
                    end
                end

                // Stage (4a): Locate first/last non-zero coeff & parity in CG (n = 0..15)
                S_SDH_SCAN: begin
                    if (cur_lvl_s != 16'sd0) begin
                        if (!sdh_found_first) begin
                            sdh_found_first <= 1'b1;
                            sdh_first_nz    <= scan_cnt;
                            sdh_first_sgn   <= cur_lvl_s[15];
                        end
                        sdh_last_nz <= scan_cnt;
                        sdh_nz_cnt  <= sdh_nz_cnt + 5'd1;
                        sdh_sum_lsb <= sdh_sum_lsb ^ cur_lvl_s[0];
                    end

                    if (scan_cnt == 4'd15) begin : sdh_scan_done
                        reg        fin_found;
                        reg [3:0]  fin_first;
                        reg [3:0]  fin_last;
                        reg        fin_fsgn;
                        reg [4:0]  fin_nz;
                        reg        fin_lsb;
                        fin_found = sdh_found_first || (cur_lvl_s != 16'sd0);
                        fin_first = (!sdh_found_first && (cur_lvl_s != 16'sd0)) ? 4'd15 : sdh_first_nz;
                        fin_last  = (cur_lvl_s != 16'sd0) ? 4'd15 : sdh_last_nz;
                        fin_fsgn  = (!sdh_found_first && (cur_lvl_s != 16'sd0)) ? cur_lvl_s[15] : sdh_first_sgn;
                        fin_nz    = sdh_nz_cnt + ((cur_lvl_s != 16'sd0) ? 5'd1 : 5'd0);
                        fin_lsb   = sdh_sum_lsb ^ ((cur_lvl_s != 16'sd0) ? cur_lvl_s[0] : 1'b0);

                        if (fin_found) begin
                            if (!found_last_cg)
                                tu_highest_nz_cg <= cur_cg_s;
                            found_last_cg <= 1'b1;
                        end
                        cg_sdh_hid_sign <= eff_sdh_r && fin_found && (fin_nz >= 5'd2) && ((fin_last - fin_first) >= 4'd4);

                        if (!eff_rdoq_r) begin
                            non_rdoq_nz_acc <= non_rdoq_nz_acc + {5'd0, fin_nz};
                            if (bank_is_last[proc_bank])
                                tu_rd_cost_r <= 32'h8000_0000 - {21'd0, non_rdoq_nz_acc + {5'd0, fin_nz}, 1'b0};
                        end

                        if (fin_found && (fin_nz >= 5'd2) && ((fin_last - fin_first) >= 4'd4) && (fin_fsgn != fin_lsb)) begin
                            sdh_first_nz   <= fin_first;
                            sdh_first_sgn  <= fin_fsgn;
                            sdh_last_nz    <= fin_last;
                            sdh_best_valid <= 1'b0;
                            sdh_best_cost  <= 26'sd0;
                            sdh_best_pos   <= 4'd0;
                            sdh_best_chg   <= 2'sd0;
                            scan_cnt       <= sdh_is_highest_nz_cg ? fin_last : 4'd15;
                            state          <= S_SDH_FIND;
                        end else begin
                            emit_ptr        <= 3'd0;
                            state           <= S_EMIT;
                        end
                    end else begin
                        scan_cnt <= scan_cnt + 4'd1;
                    end
                end

                // Stage (4b): Evaluate minCostInc across candidate positions down to 0
                S_SDH_FIND: begin
                    if (sdh_cand_valid && (!sdh_best_valid || ($signed(sdh_cand_cost) < $signed(sdh_best_cost)))) begin
                        sdh_best_valid <= 1'b1;
                        sdh_best_cost  <= sdh_cand_cost;
                        sdh_best_pos   <= scan_cnt;
                        sdh_best_chg   <= sdh_cand_chg;
                    end

                    if (scan_cnt == 4'd0) begin
                        state <= S_SDH_APPLY;
                    end else begin
                        scan_cnt <= scan_cnt - 4'd1;
                    end
                end

                // Stage (4c): Apply winning +1/-1 magnitude tweak (clamped to [-32768, 32767])
                S_SDH_APPLY: begin : sdh_apply_blk
                    reg signed [15:0] orig_l;
                    reg signed [1:0]  eff_chg;
                    if (sdh_best_valid) begin
                        orig_l  = bank_lvl[proc_bank][sdh_best_pos];
                        eff_chg = ((orig_l == 16'sd32767) || (orig_l == -16'sd32768)) ? -2'sd1 : sdh_best_chg;
                        if (!bank_sign[proc_bank][sdh_best_pos]) begin
                            bank_lvl[proc_bank][sdh_best_pos] <= orig_l + {{14{eff_chg[1]}}, eff_chg};
                        end else begin
                            bank_lvl[proc_bank][sdh_best_pos] <= orig_l - {{14{eff_chg[1]}}, eff_chg};
                        end
                    end
                    emit_ptr <= 3'd0;
                    state    <= S_EMIT;
                end

                // Stream 8 pairs (16 coeffs) into inv_quant & coeff_buffer
                S_EMIT: begin : rdoq_emit_blk
                    reg signed [15:0] e_lvl0, e_lvl1;
                    reg        [15:0] beat_q2, hdr_q2, sub_q2, next_acc_q2, last_xy_q2;
                    if (!out_valid || out_ready) begin
                        e_lvl0 = bank_lvl[proc_bank][{emit_ptr, 1'b0}];
                        e_lvl1 = bank_lvl[proc_bank][{emit_ptr, 1'b1}];
                        beat_q2 = cg_has_nz
                                ? ({10'd0, est_out_lvl_bits_q2(e_lvl0)} + {10'd0, est_out_lvl_bits_q2(e_lvl1)})
                                : 16'd0;
                        hdr_q2  = (emit_ptr == 3'd0)
                                ? (cg_has_nz
                                    ? ((cur_cg_s > 6'd0 && (cur_cg_s != tu_highest_nz_cg)) ? 16'd4 : 16'd0)
                                    : ((found_last_cg && (cur_cg_s > 6'd0)) ? 16'd4 : 16'd0))
                                : 16'd0;
                        sub_q2  = ((emit_ptr == 3'd7) && cg_sdh_hid_sign && (tu_bits_acc_q2 + beat_q2 + hdr_q2 >= 16'd4))
                                ? 16'd4 : 16'd0;
                        next_acc_q2 = tu_bits_acc_q2 + beat_q2 + hdr_q2 - sub_q2;

                        if      (tu_highest_nz_cg == 6'd0)  last_xy_q2 = 16'd8;
                        else if (tu_highest_nz_cg <= 6'd3)  last_xy_q2 = 16'd16;
                        else if (tu_highest_nz_cg <= 6'd15) last_xy_q2 = 16'd24;
                        else                                last_xy_q2 = 16'd32;

                        tu_bits_acc_q2    <= next_acc_q2;
                        out_valid         <= 1'b1;
                        out_scan_idx_0    <= {emit_pair_idx, 1'b0};
                        out_scan_idx_1    <= {emit_pair_idx, 1'b1};
                        out_level_0       <= e_lvl0;
                        out_level_1       <= e_lvl1;
                        out_last          <= bank_is_last[proc_bank] && (emit_ptr == 3'd7);
                        out_tu_force_zero <= bank_is_last[proc_bank] && (emit_ptr == 3'd7) && tu_force_zero_r;
                        out_tu_rd_cost    <= tu_rd_cost_r;
                        out_tu_est_bits_q2<= (bank_is_last[proc_bank] && (emit_ptr == 3'd7))
                                           ? ((tu_force_zero_r || !found_last_cg) ? 16'd4 : (next_acc_q2 + last_xy_q2 + 16'd4))
                                           : out_tu_est_bits_q2;
                        if (emit_ptr == 3'd7) begin
                            bank_full[proc_bank] <= 1'b0;
                            proc_bank            <= ~proc_bank;
                            state                <= S_PROC_IDLE;
                        end else begin
                            emit_ptr <= emit_ptr + 3'd1;
                        end
                    end
                end

                default: state <= S_PROC_IDLE;
            endcase
        end
    end

endmodule
