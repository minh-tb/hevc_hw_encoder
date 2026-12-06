//=============================================================================
// tb_aq_chroma_qp.sv
// Self-checking unit testbench for Workstream 3D (G-11 AQ/VBV/dQP & G-23 Chroma QP Offsets)
// Verifies:
//   1. fwd_quant & inv_quant Main10 QpParam across negative (-12) to high (+57) qPi
//   2. db_filter_chroma PPS-only offsets including negative qpc_s and >=58 wrap
//   3. rate_controller Variance AQ & CTU-level VBV without hardware dividers
//   4. syntax_coeff S_DQP_TU/EG0/SIGN when cbf_y=0 & cbf_cb=1 (Catch #3)
//=============================================================================

`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_aq_chroma_qp;

    logic clk;
    logic rst_n;

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    integer errors;

    // -------------------------------------------------------------------------
    // 1. fwd_quant & inv_quant DUTs
    // -------------------------------------------------------------------------
    logic        fq_in_valid, fq_in_ready, fq_in_last;
    logic [5:0]  fq_qp;
    logic [1:0]  fq_comp;
    logic signed [5:0] fq_cb_off, fq_cr_off;
    logic [2:0]  fq_size_log2;
    logic        fq_is_intra;
    logic signed [15:0] fq_in_coeff;
    logic [9:0]  fq_in_scan;
    logic        fq_out_valid, fq_out_last, fq_out_cbf, fq_out_sign;
    logic signed [15:0] fq_out_level;
    logic [9:0]  fq_out_scan;
    logic [14:0] fq_out_qfl;
    logic [7:0]  fq_out_frac;

    fwd_quant u_fq (
        .clk          (clk),
        .rst_n        (rst_n),
        .qp           (fq_qp),
        .tu_comp      (fq_comp),
        .cb_qp_offset (fq_cb_off),
        .cr_qp_offset (fq_cr_off),
        .tu_size_log2 (fq_size_log2),
        .is_intra     (fq_is_intra),
        .in_valid     (fq_in_valid),
        .in_ready     (fq_in_ready),
        .in_coeff     (fq_in_coeff),
        .in_scan_idx  (fq_in_scan),
        .in_last      (fq_in_last),
        .out_valid    (fq_out_valid),
        .out_ready    (1'b1),
        .out_level    (fq_out_level),
        .out_scan_idx (fq_out_scan),
        .out_last     (fq_out_last),
        .out_cbf      (fq_out_cbf),
        .out_q_floor  (fq_out_qfl),
        .out_frac_q8  (fq_out_frac),
        .out_sign     (fq_out_sign)
    );

    logic        iq_in_valid, iq_in_ready, iq_in_last;
    logic signed [15:0] iq_in_level;
    logic [9:0]  iq_in_scan;
    logic        iq_out_valid, iq_out_last;
    logic signed [15:0] iq_out_coeff;
    logic [9:0]  iq_out_scan;

    inv_quant u_iq (
        .clk          (clk),
        .rst_n        (rst_n),
        .qp           (fq_qp),
        .tu_comp      (fq_comp),
        .cb_qp_offset (fq_cb_off),
        .cr_qp_offset (fq_cr_off),
        .tu_size_log2 (fq_size_log2),
        .in_valid     (iq_in_valid),
        .in_ready     (iq_in_ready),
        .in_level     (iq_in_level),
        .in_scan_idx  (iq_in_scan),
        .in_last      (iq_in_last),
        .out_valid    (iq_out_valid),
        .out_ready    (1'b1),
        .out_coeff    (iq_out_coeff),
        .out_scan_idx (iq_out_scan),
        .out_last     (iq_out_last)
    );

    // -------------------------------------------------------------------------
    // 2. db_filter_chroma DUT
    // -------------------------------------------------------------------------
    logic        db_in_valid, db_in_ready, db_out_valid, db_modified;
    logic [1:0]  db_bs, db_comp;
    logic [5:0]  db_edge_qp;
    logic signed [3:0] db_tc_off;
    logic signed [4:0] db_pps_cb, db_pps_cr;
    logic [9:0]  db_p0, db_p1, db_q0, db_q1;
    logic [9:0]  db_p0_f, db_q0_f, db_p1_p, db_q1_p;

    db_filter_chroma u_db (
        .clk              (clk),
        .rst_n            (rst_n),
        .in_valid         (db_in_valid),
        .in_ready         (db_in_ready),
        .bs               (db_bs),
        .edge_qp          (db_edge_qp),
        .comp             (db_comp),
        .tc_offset_div2   (db_tc_off),
        .pps_cb_qp_offset (db_pps_cb),
        .pps_cr_qp_offset (db_pps_cr),
        .p0               (db_p0),
        .p1               (db_p1),
        .q0               (db_q0),
        .q1               (db_q1),
        .out_valid        (db_out_valid),
        .out_ready        (1'b1),
        .p0_f             (db_p0_f),
        .q0_f             (db_q0_f),
        .p1_pass          (db_p1_p),
        .q1_pass          (db_q1_p),
        .modified         (db_modified)
    );

    // -------------------------------------------------------------------------
    // 3. rate_controller DUT
    // -------------------------------------------------------------------------
    logic        rc_en, rc_fstart, rc_fdone, rc_aq_en, rc_aq_valid;
    logic [1:0]  rc_slice_type;
    logic [2:0]  rc_aq_str;
    logic [5:0]  rc_base_qp, rc_frame_qp, rc_ctu_aq_qp;
    logic signed [6:0] rc_s_dqp;
    logic [15:0] rc_bitrate, rc_vbv_pct;
    logic [19:0] rc_var;
    logic [31:0] rc_act_bits, rc_cur_bits;
    logic [11:0] rc_ctu_idx, rc_total_ctus;

    rate_controller u_rc (
        .clk                 (clk),
        .rst_n               (rst_n),
        .rc_enable           (rc_en),
        .frame_start         (rc_fstart),
        .frame_done          (rc_fdone),
        .slice_type          (rc_slice_type),
        .actual_frame_bits   (rc_act_bits),
        .target_bitrate_kbps (rc_bitrate),
        .fps                 (8'd30),
        .base_qp             (rc_base_qp),
        .frame_qp            (rc_frame_qp),
        .slice_qp_delta      (rc_s_dqp),
        .vbv_fullness_pct    (rc_vbv_pct),
        .cfg_aq_en           (rc_aq_en),
        .cfg_aq_strength     (rc_aq_str),
        .ctu_luma_var        (rc_var),
        .ctu_aq_valid        (rc_aq_valid),
        .cur_frame_bits      (rc_cur_bits),
        .ctu_idx             (rc_ctu_idx),
        .total_ctus          (rc_total_ctus),
        .ctu_aq_qp           (rc_ctu_aq_qp)
    );

    // -------------------------------------------------------------------------
    // 4. syntax_coeff DUT
    // -------------------------------------------------------------------------
    logic        sc_coeff_valid, sc_cu_valid, sc_coeff_done;
    logic [1:0]  sc_comp_id, sc_cu_depth;
    logic        sc_is_intra, sc_is_merge, sc_tu_cbf;
    logic [2:0]  sc_size_log2;
    logic        sc_cu_cbf_cb, sc_cu_cbf_cr;
    logic        sc_dqp_en, sc_cu_code_dqp;
    logic signed [6:0] sc_cu_dqp_val;
    logic        sc_coeff_rd_en;
    logic [11:0] sc_coeff_rd_addr;
    logic        sc_bin_valid, sc_bin_value, sc_bin_is_ep;
    logic [7:0]  sc_bin_ctx_id;

    syntax_coeff u_sc (
        .clk                (clk),
        .rst_n              (rst_n),
        .coeff_valid        (sc_coeff_valid),
        .cu_valid           (sc_cu_valid),
        .cu_depth           (sc_cu_depth),
        .coeff_done         (sc_coeff_done),
        .comp_id            (sc_comp_id),
        .is_intra           (sc_is_intra),
        .is_merge           (sc_is_merge),
        .tu_size_log2       (sc_size_log2),
        .tu_cbf             (sc_tu_cbf),
        .last_sig_pos       (10'd0),
        .scan_mode          (2'd0),
        .tu_cg_mask_en      (1'b0),
        .tu_cg_nonzero_mask (64'd0),
        .real_cbf_en        (1'b1),
        .cu_cbf_cb          (sc_cu_cbf_cb),
        .cu_cbf_cr          (sc_cu_cbf_cr),
        .sdh_en             (1'b1),
        .ts_en              (1'b0),
        .tu_ts_flag         (1'b0),
        .dqp_en             (sc_dqp_en),
        .cu_code_dqp        (sc_cu_code_dqp),
        .cu_dqp_val         (sc_cu_dqp_val),
        .coeff_rd_en        (sc_coeff_rd_en),
        .coeff_rd_addr      (sc_coeff_rd_addr),
        .coeff_rd_data      (16'sd0),
        .bin_valid          (sc_bin_valid),
        .bin_value          (sc_bin_value),
        .bin_ctx_id         (sc_bin_ctx_id),
        .bin_is_ep          (sc_bin_is_ep),
        .bin_rdy            (1'b1)
    );

    // -------------------------------------------------------------------------
    // HM Reference Helpers (ASE 10.1d safe)
    // -------------------------------------------------------------------------
    function automatic int hm_chroma_scale(input int qpi);
        begin
            if      (qpi < 0)  hm_chroma_scale = qpi;
            else if (qpi < 30) hm_chroma_scale = qpi;
            else if (qpi == 30) hm_chroma_scale = 29;
            else if (qpi == 31) hm_chroma_scale = 30;
            else if (qpi == 32) hm_chroma_scale = 31;
            else if (qpi == 33) hm_chroma_scale = 32;
            else if (qpi == 34 || qpi == 35) hm_chroma_scale = 33;
            else if (qpi == 36 || qpi == 37) hm_chroma_scale = 34;
            else if (qpi == 38 || qpi == 39) hm_chroma_scale = 35;
            else if (qpi == 40 || qpi == 41) hm_chroma_scale = 36;
            else if (qpi == 42 || qpi == 43) hm_chroma_scale = 37;
            else hm_chroma_scale = qpi - 6;
        end
    endfunction

    task automatic run_quant_case(
        input int qp_i,
        input int comp_i,
        input int cb_off_i,
        input int cr_off_i,
        input int log2_i,
        input int is_intra_i,
        input int coeff_i
    );
        int qpi, base_qp, per, rem, mf, iqs, ts_shift, qbits, abs_c, exp_abs, exp_lvl;
        int shift, exp_deq;
        longint unsigned off_u, lvl_num;
        longint signed deq_num;
        begin
            if (comp_i == 0) begin
                base_qp = qp_i + 12;
            end else begin
                int ch_off;
                ch_off = (comp_i == 1) ? cb_off_i : cr_off_i;
                qpi = qp_i + ch_off;
                if (qpi < -12) qpi = -12;
                if (qpi > 57)  qpi = 57;
                if (qpi < 0) base_qp = qpi + 12;
                else         base_qp = hm_chroma_scale(qpi) + 12;
            end
            per = base_qp / 6;
            rem = base_qp % 6;
            case (rem)
                0: begin mf = 26214; iqs = 40; end
                1: begin mf = 23302; iqs = 45; end
                2: begin mf = 20560; iqs = 51; end
                3: begin mf = 18396; iqs = 57; end
                4: begin mf = 16384; iqs = 64; end
                default: begin mf = 14564; iqs = 72; end
            endcase
            ts_shift = 15 - 10 - log2_i;
            qbits = 14 + per + ts_shift;
            off_u = is_intra_i ? (((64'd1 << (qbits - 1)) * 64'd171) >> 8)
                               : (((64'd1 << (qbits - 1)) * 64'd85)  >> 8);
            abs_c = (coeff_i < 0) ? -coeff_i : coeff_i;
            lvl_num = (longint'(abs_c) * longint'(mf)) + off_u;
            exp_abs = int'(lvl_num >> qbits);
            exp_lvl = (coeff_i < 0) ? -exp_abs : exp_abs;
            if (exp_lvl > 32767)  exp_lvl = 32767;
            if (exp_lvl < -32768) exp_lvl = -32768;

            shift = 6 - per - ts_shift;
            if (shift > 0) begin
                deq_num = (longint'(exp_lvl) * longint'(iqs) + (longint'(1) << (shift - 1))) >>> shift;
            end else begin
                deq_num = (longint'(exp_lvl) * longint'(iqs)) <<< (-shift);
            end
            exp_deq = int'(deq_num);
            if (exp_deq > 32767)  exp_deq = 32767;
            if (exp_deq < -32768) exp_deq = -32768;

            @(posedge clk);
            fq_qp        <= qp_i[5:0];
            fq_comp      <= comp_i[1:0];
            fq_cb_off    <= cb_off_i[5:0];
            fq_cr_off    <= cr_off_i[5:0];
            fq_size_log2 <= log2_i[2:0];
            fq_is_intra  <= is_intra_i[0];
            fq_in_valid  <= 1'b1;
            fq_in_coeff  <= coeff_i[15:0];
            fq_in_scan   <= 10'd0;
            fq_in_last   <= 1'b1;
            @(posedge clk);
            fq_in_valid  <= 1'b0;

            wait (fq_out_valid === 1'b1);
            if (fq_out_level !== exp_lvl[15:0]) begin
                $display("ERROR [quant] qp=%0d comp=%0d cb=%0d cr=%0d c=%0d: fq got %0d exp %0d",
                         qp_i, comp_i, cb_off_i, cr_off_i, coeff_i, fq_out_level, exp_lvl);
                errors++;
            end

            @(posedge clk);
            iq_in_valid <= 1'b1;
            iq_in_level <= fq_out_level;
            iq_in_scan  <= 10'd0;
            iq_in_last  <= 1'b1;
            @(posedge clk);
            iq_in_valid <= 1'b0;

            wait (iq_out_valid === 1'b1);
            if (iq_out_coeff !== exp_deq[15:0]) begin
                $display("ERROR [dequant] qp=%0d comp=%0d cb=%0d cr=%0d lvl=%0d: iq got %0d exp %0d",
                         qp_i, comp_i, cb_off_i, cr_off_i, exp_lvl, iq_out_coeff, exp_deq);
                errors++;
            end
            @(posedge clk);
        end
    endtask

    task automatic run_db_chroma_case(
        input int bs_i,
        input int edge_qp_i,
        input int comp_i,
        input int pps_cb_i,
        input int pps_cr_i,
        input int tc_off_i,
        input int p0_i,
        input int p1_i,
        input int q0_i,
        input int q1_i
    );
        int ch_off, iqp, qpc, tc_idx, tc8, tc, delta, exp_p0, exp_q0;
        int tc_tbl[0:53];
        begin
            tc_tbl[0]=0; tc_tbl[1]=0; tc_tbl[2]=0; tc_tbl[3]=0; tc_tbl[4]=0; tc_tbl[5]=0;
            tc_tbl[6]=0; tc_tbl[7]=0; tc_tbl[8]=0; tc_tbl[9]=0; tc_tbl[10]=0; tc_tbl[11]=0;
            tc_tbl[12]=0; tc_tbl[13]=0; tc_tbl[14]=0; tc_tbl[15]=0; tc_tbl[16]=0; tc_tbl[17]=0;
            tc_tbl[18]=1; tc_tbl[19]=1; tc_tbl[20]=1; tc_tbl[21]=1; tc_tbl[22]=1; tc_tbl[23]=1;
            tc_tbl[24]=1; tc_tbl[25]=1; tc_tbl[26]=1; tc_tbl[27]=2; tc_tbl[28]=2; tc_tbl[29]=2;
            tc_tbl[30]=2; tc_tbl[31]=3; tc_tbl[32]=3; tc_tbl[33]=3; tc_tbl[34]=3; tc_tbl[35]=4;
            tc_tbl[36]=4; tc_tbl[37]=4; tc_tbl[38]=5; tc_tbl[39]=5; tc_tbl[40]=6; tc_tbl[41]=6;
            tc_tbl[42]=7; tc_tbl[43]=8; tc_tbl[44]=9; tc_tbl[45]=10; tc_tbl[46]=11; tc_tbl[47]=13;
            tc_tbl[48]=14; tc_tbl[49]=16; tc_tbl[50]=18; tc_tbl[51]=20; tc_tbl[52]=22; tc_tbl[53]=24;

            ch_off = (comp_i == 1) ? pps_cb_i : pps_cr_i;
            iqp = edge_qp_i + ch_off;
            if (iqp >= 58) qpc = iqp - 6;
            else if (iqp >= 0) qpc = hm_chroma_scale(iqp);
            else qpc = iqp;
            tc_idx = qpc + 2 + (tc_off_i * 2);
            if (tc_idx < 0) tc_idx = 0;
            if (tc_idx > 53) tc_idx = 53;
            tc = tc_tbl[tc_idx] << 2;

            if (bs_i == 2) begin
                delta = (((q0_i - p0_i) * 4) + p1_i - q1_i + 4) >>> 3;
                if (delta < -tc) delta = -tc;
                if (delta > tc)  delta = tc;
                exp_p0 = p0_i + delta;
                exp_q0 = q0_i - delta;
                if (exp_p0 < 0) exp_p0 = 0; if (exp_p0 > 1023) exp_p0 = 1023;
                if (exp_q0 < 0) exp_q0 = 0; if (exp_q0 > 1023) exp_q0 = 1023;
            end else begin
                exp_p0 = p0_i;
                exp_q0 = q0_i;
            end

            @(posedge clk);
            db_in_valid <= 1'b1;
            db_bs       <= bs_i[1:0];
            db_edge_qp  <= edge_qp_i[5:0];
            db_comp     <= comp_i[1:0];
            db_tc_off   <= tc_off_i[3:0];
            db_pps_cb   <= pps_cb_i[4:0];
            db_pps_cr   <= pps_cr_i[4:0];
            db_p0 <= p0_i[9:0]; db_p1 <= p1_i[9:0];
            db_q0 <= q0_i[9:0]; db_q1 <= q1_i[9:0];
            @(posedge clk);
            db_in_valid <= 1'b0;

            wait (db_out_valid === 1'b1);
            if (db_p0_f !== exp_p0[9:0] || db_q0_f !== exp_q0[9:0]) begin
                $display("ERROR [db_chroma] bs=%0d qp=%0d comp=%0d pps=(%0d,%0d) tc=%0d: got (%0d,%0d) exp (%0d,%0d)",
                         bs_i, edge_qp_i, comp_i, pps_cb_i, pps_cr_i, tc_off_i,
                         db_p0_f, db_q0_f, exp_p0, exp_q0);
                errors++;
            end
            @(posedge clk);
        end
    endtask

    task automatic run_dqp_case(
        input int dqp_val_i,
        input int exp_len_i,
        input logic [31:0] exp_bits_msb_first
    );
        logic [31:0] got_bits;
        int idx;
        begin
            @(posedge clk);
            sc_cu_valid <= 1'b1;
            @(posedge clk);
            sc_cu_valid    <= 1'b0;
            sc_coeff_valid <= 1'b1;
            sc_comp_id     <= 2'd0;
            sc_cu_depth    <= 2'd1; // 32x32 -> S_STUB_CBFCB0 -> S_STUB_CBFCR0 -> S_STUB_CBFLUMA -> S_DQP_*
            sc_is_intra    <= 1'b1;
            sc_is_merge    <= 1'b0;
            sc_size_log2   <= 3'd4;
            sc_tu_cbf      <= 1'b0; // cbf_luma = 0!
            sc_cu_cbf_cb   <= 1'b1; // cbf_cb = 1 (Catch #3!)
            sc_cu_cbf_cr   <= 1'b0;
            sc_dqp_en      <= 1'b1;
            sc_cu_code_dqp <= 1'b1;
            sc_cu_dqp_val  <= dqp_val_i[6:0];
            @(posedge clk);
            sc_coeff_valid <= 1'b0;

            got_bits = 32'd0;
            idx = 0;
            while (!sc_coeff_done) begin
                @(posedge clk);
                if (sc_bin_valid) begin
                    // Depth 1 intra emits: split_tu(0), cbf_cb(1), cbf_cr(2), cbf_luma(3) -> 4 bins before S_DQP_*
                    if (idx == 3 && sc_bin_value !== 1'b0) begin
                        $display("ERROR [syntax_dqp] expected cbf_luma=0 before S_DQP at idx=3");
                        errors++;
                    end
                    if (idx >= 4) begin
                        int d_i;
                        d_i = idx - 4;
                        if (d_i < 32) got_bits = {got_bits[30:0], sc_bin_value};
                    end
                    idx++;
                end
            end
            if ((idx - 4) !== exp_len_i || got_bits !== exp_bits_msb_first) begin
                $display("ERROR [syntax_dqp] dqp=%0d: got len=%0d bits=%0b exp len=%0d bits=%0b",
                         dqp_val_i, (idx - 4), got_bits, exp_len_i, exp_bits_msb_first);
                errors++;
            end
            @(posedge clk);
        end
    endtask

    initial begin
        errors = 0;
        rst_n = 1'b0;
        fq_in_valid = 0; fq_qp = 32; fq_comp = 0; fq_cb_off = 0; fq_cr_off = 0;
        fq_size_log2 = 2; fq_is_intra = 1; fq_in_coeff = 0; fq_in_scan = 0; fq_in_last = 0;
        iq_in_valid = 0; iq_in_level = 0; iq_in_scan = 0; iq_in_last = 0;
        db_in_valid = 0; db_bs = 2; db_edge_qp = 32; db_comp = 1; db_tc_off = 0;
        db_pps_cb = 0; db_pps_cr = 0; db_p0 = 512; db_p1 = 512; db_q0 = 512; db_q1 = 512;
        rc_en = 0; rc_fstart = 0; rc_fdone = 0; rc_aq_en = 0; rc_aq_valid = 0;
        rc_slice_type = 2; rc_aq_str = 2; rc_base_qp = 26; rc_bitrate = 5000;
        rc_var = 4096; rc_act_bits = 0; rc_cur_bits = 0; rc_ctu_idx = 0; rc_total_ctus = 4;
        sc_coeff_valid = 0; sc_cu_valid = 0; sc_comp_id = 0; sc_cu_depth = 1;
        sc_is_intra = 1; sc_is_merge = 0; sc_tu_cbf = 0; sc_size_log2 = 4;
        sc_cu_cbf_cb = 0; sc_cu_cbf_cr = 0; sc_dqp_en = 0; sc_cu_code_dqp = 0; sc_cu_dqp_val = 0;

        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // --- Test 1: Quant/Dequant Main10 QpParam ---
        run_quant_case( 4, 0, -12,  12, 2, 1,  1200); // Luma ignores offsets
        run_quant_case( 4, 1, -12,  12, 2, 1,  1200); // Cb qPi=-8 -> baseQp=4
        run_quant_case( 4, 1, -12,  12, 3, 0, -1500); // 8x8 negative coeff qPi=-8
        run_quant_case(22, 2,  -6,   6, 2, 1,  3000); // Cr qPi=28 -> baseQp=40
        run_quant_case(32, 1,  -6,   4, 2, 0,  4200); // Cb qPi=26
        run_quant_case(51, 2, -12,  12, 2, 1, 18000); // Cr qPi=57 -> QpC=51 -> baseQp=63
        run_quant_case(51, 1,  12, -12, 3, 0, -9000); // Cb 8x8 qPi=57

        // --- Test 2: db_filter_chroma PPS-only ---
        run_db_chroma_case(2,  4, 1, -12, 12,  6, 400, 400, 600, 600); // qpi=-8, qpc=-8, tc_idx=6 -> tc=0
        run_db_chroma_case(2, 16, 1, -12, 12,  7, 400, 400, 600, 600); // qpi=4 -> tc_idx=20 -> tc=4
        run_db_chroma_case(2, 51, 2, -12, 12,  0, 300, 320, 700, 680); // qpi=63 -> qpc=57 -> tc_idx=53 -> tc=96
        run_db_chroma_case(2, 26, 1,   0, 12,  0, 480, 480, 540, 540); // Cb ignores pps_cr
        run_db_chroma_case(1, 32, 2,   0, 12,  4, 480, 480, 540, 540); // bs=1 skips chroma filter

        // --- Test 3: rate_controller Variance AQ & CTU VBV ---
        @(posedge clk); rc_base_qp <= 6'd26; rc_aq_en <= 1'b0; rc_fstart <= 1'b1;
        @(posedge clk); rc_fstart <= 1'b0;
        @(posedge clk); rc_var <= 20'd100; rc_aq_valid <= 1'b1;
        @(posedge clk); rc_aq_valid <= 1'b0;
        @(posedge clk);
        if (rc_ctu_aq_qp !== 6'd26) begin
            $display("ERROR [rc_aq_off] got %0d exp 26", rc_ctu_aq_qp);
            errors++;
        end

        rc_aq_en <= 1'b1; rc_aq_str <= 3'd2;
        @(posedge clk); rc_var <= 20'd100; rc_aq_valid <= 1'b1;
        @(posedge clk); rc_aq_valid <= 1'b0; @(posedge clk);
        if (rc_ctu_aq_qp !== 6'd23) begin
            $display("ERROR [rc_aq_flat] got %0d exp 23", rc_ctu_aq_qp);
            errors++;
        end

        @(posedge clk); rc_var <= 20'd80000; rc_aq_valid <= 1'b1;
        @(posedge clk); rc_aq_valid <= 1'b0; @(posedge clk);
        if (rc_ctu_aq_qp !== 6'd28) begin
            $display("ERROR [rc_aq_tex] got %0d exp 28", rc_ctu_aq_qp);
            errors++;
        end

        // CTU VBV overshoot (+2) with mid variance (0)
        rc_en <= 1'b1; rc_slice_type <= 2'd1; rc_bitrate <= 16'd300; // target_p = 10000 bits
        @(posedge clk); rc_fstart <= 1'b1;
        @(posedge clk); rc_fstart <= 1'b0;
        rc_var <= 20'd8000; rc_ctu_idx <= 12'd2; rc_total_ctus <= 12'd4; rc_cur_bits <= 32'd30000;
        repeat (2) @(posedge clk); // allow 1-stage VBV mult reg to settle
        rc_aq_valid <= 1'b1;
        @(posedge clk); rc_aq_valid <= 1'b0; @(posedge clk);
        if (rc_ctu_aq_qp !== 6'd28) begin
            $display("ERROR [rc_vbv_over] got %0d exp 28", rc_ctu_aq_qp);
            errors++;
        end

        // --- Test 4: syntax_coeff cu_qp_delta (cbf_y=0, cbf_cb=1) ---
        run_dqp_case(  0,  1, 32'b0);
        run_dqp_case(  1,  3, 32'b10_0);
        run_dqp_case( -1,  3, 32'b10_1);
        run_dqp_case(  5,  7, 32'b11111_0_0);
        run_dqp_case( -6,  9, 32'b11111_100_1);
        run_dqp_case( 25, 15, 32'b11111_11110_0101_0);
        run_dqp_case(-26, 15, 32'b11111_11110_0110_1);

        if (errors == 0) begin
            $display("=== PASS: tb_aq_chroma_qp (0 errors) ===");
        end else begin
            $display("=== FAIL: tb_aq_chroma_qp (%0d errors) ===", errors);
            $fatal(1);
        end
        $finish;
    end

endmodule

