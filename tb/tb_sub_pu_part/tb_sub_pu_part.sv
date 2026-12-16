//=============================================================================
// tb_sub_pu_part.sv
// Phase 4B.1 (G-07a) Unit Testbench:
//   1. syntax_cu: Intra 8x8 PART_NxN (bin=0 @ ctx 8) vs PART_2Nx2N (bin=1 @ ctx 8)
//      across both I-slice and P-slice CUs.
//   2. cabac_enc_top + syntax_pred: Intra PART_NxN exact bin sequence:
//      - 4x grouped prev_intra_luma_pred_flag on ctx 13
//      - 4x sequential MPM/rem EP bins (verifying PU0/PU1/PU2/PU3 sequential
//        neighbor dependencies via left2 & above1)
//      - single intra_chroma_pred_mode (ctx 14 + EP)
//   3. intra_rmd: 4x4 Luma RMD with skip_chroma=1 (verifies clean completion
//      without entering Chroma states, plus directional mode convergence).
//=============================================================================

`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_sub_pu_part;

    logic clk;
    logic rst_n;

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    initial begin
        #1000000;
        $display("[FATAL] Timeout in tb_sub_pu_part!");
        $finish(2);
    end

    int err_cnt;

    // -------------------------------------------------------------------------
    // DUT 1: syntax_cu (Intra 8x8 PART_NxN vs PART_2Nx2N on I & P slices)
    // -------------------------------------------------------------------------
    logic       cu_valid, cu_done;
    logic [1:0] cu_depth, cu_part_mode, cu_skip_ctx, cu_split_ctx;
    logic [2:0] cu_part_mode_3b;
    logic       cu_amp_enabled;
    logic       cu_is_split, slice_is_intra, cu_skip, cu_merge, cu_pred_intra, cu_cbf;
    logic [2:0] cu_merge_idx;
    logic       cu_bin_valid, cu_bin_value, cu_bin_is_ep;
    logic [7:0] cu_bin_ctx_id;

    syntax_cu #(.CTX_ID_W(8)) u_scu (
        .clk           (clk),
        .rst_n         (rst_n),
        .cu_valid      (cu_valid),
        .cu_done       (cu_done),
        .cu_depth      (cu_depth),
        .cu_is_split   (cu_is_split),
        .slice_is_intra(slice_is_intra),
        .cu_skip       (cu_skip),
        .cu_merge      (cu_merge),
        .cu_merge_idx  (cu_merge_idx),
        .cu_pred_intra (cu_pred_intra),
        .cu_part_mode  (cu_part_mode),
        .cu_part_mode_3b(cu_part_mode_3b),
        .amp_enabled   (cu_amp_enabled),
        .cu_cbf        (cu_cbf),
        .cu_skip_ctx   (cu_skip_ctx),
        .cu_split_ctx  (cu_split_ctx),
        .bin_valid     (cu_bin_valid),
        .bin_value     (cu_bin_value),
        .bin_ctx_id    (cu_bin_ctx_id),
        .bin_is_ep     (cu_bin_is_ep),
        .bin_rdy       (1'b1)
    );

    typedef struct {
        logic       val;
        logic [7:0] ctx;
        logic       ep;
    } bin_rec_t;

    bin_rec_t cu_bins[$];
    always @(posedge clk) begin
        if (rst_n && cu_bin_valid) begin
            cu_bins.push_back('{val: cu_bin_value, ctx: cu_bin_ctx_id, ep: cu_bin_is_ep});
        end
    end

    task automatic run_cu_case(
        input logic       is_i_slice,
        input logic [1:0] depth,
        input logic       pred_intra,
        input logic [2:0] part_mode,
        input logic       amp_en,
        input string      tag
    );
        int to;
        cu_bins.delete();
        @(posedge clk);
        slice_is_intra  <= is_i_slice;
        cu_depth        <= depth;
        cu_is_split     <= 1'b0;
        cu_skip         <= 1'b0;
        cu_merge        <= 1'b0;
        cu_merge_idx    <= 3'd0;
        cu_pred_intra   <= pred_intra;
        cu_part_mode    <= part_mode[1:0];
        cu_part_mode_3b <= part_mode;
        cu_amp_enabled  <= amp_en;
        cu_cbf          <= 1'b1;
        cu_skip_ctx    <= 2'd0;
        cu_split_ctx   <= 2'd0;
        cu_valid       <= 1'b1;
        @(posedge clk);
        cu_valid <= 1'b0;
        to = 0;
        while (!cu_done && to < 50) begin
            @(posedge clk);
            to++;
        end
        if (!cu_done) begin
            $display("[FAIL] syntax_cu timeout on %s", tag);
            err_cnt++;
        end
        @(posedge clk);
    endtask

    task automatic expect_cu_bin(
        input int         idx,
        input logic       exp_val,
        input logic [7:0] exp_ctx,
        input logic       exp_ep,
        input string      tag
    );
        if (idx >= cu_bins.size()) begin
            $display("[FAIL] %s missing bin %0d (size=%0d)", tag, idx, cu_bins.size());
            err_cnt++;
        end else if (cu_bins[idx].val !== exp_val || cu_bins[idx].ctx !== exp_ctx || cu_bins[idx].ep !== exp_ep) begin
            $display("[FAIL] %s bin[%0d] got=(v=%0b,ctx=%0d,ep=%0b) exp=(v=%0b,ctx=%0d,ep=%0b)",
                     tag, idx, cu_bins[idx].val, cu_bins[idx].ctx, cu_bins[idx].ep, exp_val, exp_ctx, exp_ep);
            err_cnt++;
        end
    endtask

    // -------------------------------------------------------------------------
    // DUT 2: cabac_enc_top (PART_NxN grouped prev_flag + seq MPM/rem + Chroma)
    // -------------------------------------------------------------------------
    logic        ct_slice_init, ct_pred_req, ct_pred_done, ct_cu_done;
    logic        ct_is_intra_nxn;
    logic [23:0] ct_modes_nxn;
    logic [5:0]  ct_left_mode, ct_above_mode, ct_left2_mode, ct_above1_mode;
    logic [2:0]  ct_chroma_pm;
    logic        ct_byte_valid, ct_enc_busy, ct_ctx_init_busy;
    logic [7:0]  ct_byte_out;

    cabac_enc_top #(.CTX_ID_W(8), .COEFF_W(16), .MVD_W(12), .N_COEFF(16)) u_cabac (
        .chroma_format(2'd1),
        .clk                  (clk),
        .rst_n                (rst_n),
        .slice_init           (ct_slice_init),
        .slice_type           (2'd0),
        .qp_in                (7'd26),
        .cu_req               (1'b0),
        .cu_done              (ct_cu_done),
        .cu_depth             (2'd3),
        .cu_is_split          (1'b0),
        .slice_is_intra       (1'b1),
        .cu_skip              (1'b0),
        .cu_merge             (1'b0),
        .cu_merge_idx         (3'd0),
        .cu_pred_intra        (1'b1),
        .cu_intra_mode        (ct_modes_nxn[5:0]),
        .cu_chroma_pred_mode  (ct_chroma_pm),
        .cu_left_intra_mode   (ct_left_mode),
        .cu_above_intra_mode  (ct_above_mode),
        .cu_is_intra_nxn      (ct_is_intra_nxn),
        .cu_intra_modes_nxn   (ct_modes_nxn),
        .cu_left2_intra_mode  (ct_left2_mode),
        .cu_above1_intra_mode (ct_above1_mode),
        .cu_part_mode         (ct_is_intra_nxn ? 2'd3 : 2'd0),
        .cu_cbf               (1'b1),
        .cu_skip_ctx          (2'd0),
        .cu_split_ctx         (2'd0),
        .pred_req             (ct_pred_req),
        .pred_done            (ct_pred_done),
        .slice_is_b           (1'b0),
        .mvd_l1_zero_flag     (1'b0),
        .inter_dir            (2'd0),
        .ref_idx_l0           (3'd0),
        .mvp_flag_l0          (1'b0),
        .mvd_l0_x             (12'sd0),
        .mvd_l0_y             (12'sd0),
        .ref_idx_l1           (3'd0),
        .mvp_flag_l1          (1'b0),
        .mvd_l1_x             (12'sd0),
        .mvd_l1_y             (12'sd0),
        .coeff_req            (1'b0),
        .coeff_done           (),
        .coeff_comp           (2'd0),
        .coeff_is_intra       (1'b1),
        .coeff_tu_size_log2   (3'd2),
        .coeff_tu_cbf         (1'b0),
        .coeff_last_sig_pos   (10'd0),
        .coeff_scan_mode      (2'd0),
        .tu_cg_mask_en        (1'b0),
        .tu_cg_nonzero_mask   (64'd0),
        .real_cbf_en          (1'b1),
        .cu_cbf_cb            (1'b0),
        .cu_cbf_cr            (1'b0),
        .sdh_en               (1'b0),
        .ts_en                (1'b0),
        .tu_ts_flag           (1'b0),
        .dqp_en               (1'b0),
        .cu_code_dqp          (1'b0),
        .cu_dqp_val           (7'sd0),
        .rqt_mode_en          (1'b0),
        .rqt_emit_root_only   (1'b0),
        .rqt_header_only      (1'b0),
        .rqt_tr_depth         (2'd0),
        .rqt_emit_split       (1'b0),
        .rqt_split_val        (1'b0),
        .rqt_emit_cbf_cb      (1'b0),
        .rqt_emit_cbf_cr      (1'b0),
        .rqt_infer_cbf_luma   (1'b0),
        .rqt_valid_cbf        (1'b0),
        .coeff_rd_en          (),
        .coeff_rd_addr        (),
        .coeff_rd_data        (16'sd0),
        .ctu_x                (6'd0),
        .ctu_y                (6'd0),
        .sao_req              (1'b0),
        .sao_done             (),
        .sao_type             (6'd0),
        .sao_eo_class         (6'd0),
        .sao_eo_offset        (75'd0),
        .sao_band_pos         (15'd0),
        .sao_bo_offset        (60'd0),
        .sao_merge_left       (1'b0),
        .sao_merge_up         (1'b0),
        .ctu_sao_delay_en     (1'b0),
        .ctu_fe_done          (1'b0),
        .ctu_bin_wr_ready     (),
        .ctu_bin_drain_en     (1'b0),
        .ctu_bin_drain_done   (),
        .trm_req              (1'b0),
        .trm_bin_val          (1'b0),
        .flush_req            (1'b0),
        .flush_done           (),
        .byte_valid           (ct_byte_valid),
        .byte_out             (ct_byte_out),
        .byte_ready           (1'b1),
        .enc_busy             (ct_enc_busy),
        .ctx_init_busy        (ct_ctx_init_busy)
    );

    bin_rec_t sp_bins[$];
    wire       probe_sp_valid = u_cabac.sp_bin_valid;
    wire       probe_sp_val   = u_cabac.sp_bin_value;
    wire [7:0] probe_sp_ctx   = u_cabac.sp_ctx_id;
    wire       probe_sp_ep    = u_cabac.sp_is_ep;
    wire       probe_sp_rdy   = u_cabac.cu_bin_rdy;
    always @(posedge clk) begin
        if (rst_n && probe_sp_valid && probe_sp_rdy) begin
            bin_rec_t rec;
            rec.val = probe_sp_val;
            rec.ctx = probe_sp_ctx;
            rec.ep  = probe_sp_ep;
            sp_bins.push_back(rec);
        end
    end

    task automatic expect_sp_bin(
        input int         idx,
        input logic       exp_val,
        input logic [7:0] exp_ctx,
        input logic       exp_ep,
        input string      tag
    );
        if (idx >= sp_bins.size()) begin
            $display("[FAIL] %s missing sp_bin %0d (size=%0d)", tag, idx, sp_bins.size());
            err_cnt++;
        end else if (sp_bins[idx].val !== exp_val || sp_bins[idx].ctx !== exp_ctx || sp_bins[idx].ep !== exp_ep) begin
            $display("[FAIL] %s sp_bin[%0d] got=(v=%0b,ctx=%0d,ep=%0b) exp=(v=%0b,ctx=%0d,ep=%0b)",
                     tag, idx, sp_bins[idx].val, sp_bins[idx].ctx, sp_bins[idx].ep, exp_val, exp_ctx, exp_ep);
            err_cnt++;
        end
    endtask

    // -------------------------------------------------------------------------
    // DUT 3: intra_rmd (4x4 with skip_chroma=1)
    // -------------------------------------------------------------------------
    logic        rmd_start, rmd_ref_valid, rmd_ref_last, rmd_skip_chroma, rmd_done;
    logic [5:0]  rmd_pu_x, rmd_pu_y, rmd_best_mode, rmd_best_chroma_dir;
    logic [2:0]  rmd_pu_size_log2, rmd_best_chroma_pm;
    logic [11:0] rmd_orig_rd_addr;
    logic [9:0]  rmd_orig_c_rd_addr;
    logic [9:0]  rmd_orig_data, rmd_ref_sample;
    logic [7:0]  rmd_ref_idx;
    logic [31:0] rmd_best_cost;
    int          chroma_state_hits;

    // Pure vertical gradient pattern: orig(x, y) = 100 + 32 * x
    wire [5:0] rmd_rx = rmd_orig_rd_addr[5:0] - 6'd4;
    always @(posedge clk) begin
        rmd_orig_data <= 10'd100 + ({4'd0, rmd_rx} << 5);
    end

    intra_rmd u_rmd (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .start                 (rmd_start),
        .pu_x                  (rmd_pu_x),
        .pu_y                  (rmd_pu_y),
        .pu_size_log2          (rmd_pu_size_log2),
        .orig_rd_addr          (rmd_orig_rd_addr),
        .rmd_active            (),
        .orig_rd_data          (rmd_orig_data),
        .orig_c_rd_addr        (rmd_orig_c_rd_addr),
        .orig_u_rd_data        (10'd512),
        .orig_v_rd_data        (10'd512),
        .ref_valid             (rmd_ref_valid),
        .ref_sample            (rmd_ref_sample),
        .ref_idx               (rmd_ref_idx),
        .ref_last              (rmd_ref_last),
        .ref_sample_u          (10'd512),
        .ref_sample_v          (10'd512),
        .mpm_cand0             (6'd0),
        .mpm_cand1             (6'd1),
        .mpm_cand2             (6'd26),
        .lambda_motion_q8      (18'd7798),
        .cfg_full_35_en        (1'b1),
        .skip_chroma           (rmd_skip_chroma),
        .rmd_done              (rmd_done),
        .best_mode             (rmd_best_mode),
        .best_cost             (rmd_best_cost),
        .best_chroma_pred_mode (rmd_best_chroma_pm),
        .best_chroma_dir       (rmd_best_chroma_dir)
    );

    always @(posedge clk) begin
        if (rst_n && (u_rmd.state == 4'd6 || u_rmd.state == 4'd7)) begin
            chroma_state_hits++;
        end
    end

    // -------------------------------------------------------------------------
    // DUT 4: syntax_pred standalone (Phase 4B.2 per-PU merge_flag & bipred restrict)
    // -------------------------------------------------------------------------
    logic               spd_valid, spd_done;
    logic               spd_slice_b, spd_mvp0, spd_mvp1, spd_emit_mrg, spd_is_mrg, spd_bipred_res;
    logic [1:0]         spd_depth, spd_inter_dir;
    logic [2:0]         spd_merge_idx;
    logic signed [11:0] spd_mvd0_x, spd_mvd0_y, spd_mvd1_x, spd_mvd1_y;
    logic               spd_bin_valid, spd_bin_val, spd_bin_ep;
    logic [7:0]         spd_bin_ctx;

    syntax_pred #(.CTX_ID_W(8), .MVD_W(12), .MAX_REF(1)) u_sp_dut (
        .clk                        (clk),
        .rst_n                      (rst_n),
        .pred_valid                 (spd_valid),
        .pred_done                  (spd_done),
        .slice_is_b                 (spd_slice_b),
        .cu_depth                   (spd_depth),
        .inter_dir                  (spd_inter_dir),
        .cu_pred_intra              (1'b0),
        .prev_intra_luma_pred_flag  (1'b0),
        .mpm_idx                    (2'd0),
        .rem_intra_luma_pred_mode   (5'd0),
        .intra_chroma_pred_mode     (3'd4),
        .is_intra_nxn               (1'b0),
        .nxn_prev_flags             (4'd0),
        .nxn_mpm_idx                (8'd0),
        .nxn_rem_mode               (20'd0),
        .ref_idx_l0                 (3'd0),
        .mvp_flag_l0                (spd_mvp0),
        .mvd_l0_x                   (spd_mvd0_x),
        .mvd_l0_y                   (spd_mvd0_y),
        .mvd_l1_zero_flag           (1'b0),
        .ref_idx_l1                 (3'd0),
        .mvp_flag_l1                (spd_mvp1),
        .mvd_l1_x                   (spd_mvd1_x),
        .mvd_l1_y                   (spd_mvd1_y),
        .pu_emit_merge_flag         (spd_emit_mrg),
        .pu_is_merge                (spd_is_mrg),
        .pu_merge_idx               (spd_merge_idx),
        .pu_bipred_restricted       (spd_bipred_res),
        .bin_valid                  (spd_bin_valid),
        .bin_value                  (spd_bin_val),
        .bin_ctx_id                 (spd_bin_ctx),
        .bin_is_ep                  (spd_bin_ep),
        .bin_rdy                    (1'b1)
    );

    bin_rec_t spd_bins[$];
    always @(posedge clk) begin
        if (rst_n && spd_bin_valid) begin
            spd_bins.push_back('{val: spd_bin_val, ctx: spd_bin_ctx, ep: spd_bin_ep});
        end
    end

    task automatic expect_spd_bin(
        input int         idx,
        input logic       exp_val,
        input logic [7:0] exp_ctx,
        input logic       exp_ep,
        input string      tag
    );
        if (idx >= spd_bins.size()) begin
            $display("[FAIL] %s missing spd_bin %0d (size=%0d)", tag, idx, spd_bins.size());
            err_cnt++;
        end else if (spd_bins[idx].val !== exp_val || spd_bins[idx].ctx !== exp_ctx || spd_bins[idx].ep !== exp_ep) begin
            $display("[FAIL] %s spd_bin[%0d] got=(v=%0b,ctx=%0d,ep=%0b) exp=(v=%0b,ctx=%0d,ep=%0b)",
                     tag, idx, spd_bins[idx].val, spd_bins[idx].ctx, spd_bins[idx].ep, exp_val, exp_ctx, exp_ep);
            err_cnt++;
        end
    endtask

    // -------------------------------------------------------------------------
    // DUT 5: mvp_predictor (Phase 4B.2 PU1 mask_a1 / mask_b1 Merge suppression)
    // -------------------------------------------------------------------------
    logic        mvp_valid_in, mvp_valid_out, mvp_mrg_valid_out;
    logic        mvp_mask_a1, mvp_mask_b1;
    logic        mvp_slice_b, mvp_bipred_res;
    logic [4:0]  mvp_nbr_inter, mvp_nbr_pred_l0, mvp_nbr_pred_l1, mvp_mrg_valid_s2;
    logic [59:0] mvp_nbr_mvx, mvp_nbr_mvy, mvp_nbr_mv1_x, mvp_nbr_mv1_y;
    logic [23:0] mvp_amvp_mvx, mvp_amvp_mvy;
    logic [59:0] mvp_mrg_mvx_s2, mvp_mrg_mvy_s2, mvp_mrg_mv1_x_s2, mvp_mrg_mv1_y_s2;
    logic [9:0]  mvp_mrg_dir_s2;

    mvp_predictor #(.MV_W(12)) u_mvp_dut (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .valid_in              (mvp_valid_in),
        .target_ref_idx        (4'd0),
        .nbr_inter             (mvp_nbr_inter),
        .nbr_mv_x_flat         (mvp_nbr_mvx),
        .nbr_mv_y_flat         (mvp_nbr_mvy),
        .nbr_ref_flat          (20'd0),
        .valid_out             (mvp_valid_out),
        .amvp_mv_x_flat        (mvp_amvp_mvx),
        .amvp_mv_y_flat        (mvp_amvp_mvy),
        .merge_valid           (),
        .merge_mv_x_flat       (),
        .merge_mv_y_flat       (),
        .merge_ref_flat        (),
        .slice_is_b            (mvp_slice_b),
        .target_ref_idx_l1     (4'd0),
        .same_ref_poc_l0_l1    (1'b1),
        .nbr_pred_l0           (mvp_slice_b ? mvp_nbr_pred_l0 : mvp_nbr_inter),
        .nbr_pred_l1           (mvp_nbr_pred_l1),
        .nbr_mv_l1_x_flat      (mvp_nbr_mv1_x),
        .nbr_mv_l1_y_flat      (mvp_nbr_mv1_y),
        .nbr_ref_l1_flat       (20'd0),
        .mask_a1               (mvp_mask_a1),
        .mask_b1               (mvp_mask_b1),
        .bipred_restricted     (mvp_bipred_res),
        .amvp_mv_l1_x_flat     (),
        .amvp_mv_l1_y_flat     (),
        .merge_valid_out       (mvp_mrg_valid_out),
        .merge_valid_s2        (mvp_mrg_valid_s2),
        .merge_dir_s2_flat     (mvp_mrg_dir_s2),
        .merge_mv_l0_x_s2_flat (mvp_mrg_mvx_s2),
        .merge_mv_l0_y_s2_flat (mvp_mrg_mvy_s2),
        .merge_mv_l1_x_s2_flat (mvp_mrg_mv1_x_s2),
        .merge_mv_l1_y_s2_flat (mvp_mrg_mv1_y_s2),
        .merge_ref_l0_s2_flat  (),
        .merge_ref_l1_s2_flat  ()
    );

    // -------------------------------------------------------------------------
    // DUT 6: mc_window_fetch (Phase 4B.2 non-power-of-2 rectangular bounds)
    // -------------------------------------------------------------------------
    logic               mcwf_start, mcwf_rect_en, mcwf_win_valid, mcwf_win_last, mcwf_busy;
    logic [1:0]         mcwf_comp;
    logic [2:0]         mcwf_l2, mcwf_fx, mcwf_fy;
    logic signed [12:0] mcwf_bx, mcwf_by;
    logic [5:0]         mcwf_ww, mcwf_wh, mcwf_wx, mcwf_wy;
    logic [13:0]        mcwf_ra, mcwf_rb;
    logic [9:0]         mcwf_da, mcwf_db;

    always @(posedge clk) begin
        mcwf_da <= mcwf_ra[9:0];
        mcwf_db <= mcwf_rb[9:0];
    end

    mc_window_fetch #(.PW(10), .FRAME_W_Y(128), .FRAME_H_Y(128), .ADDR_W(14)) u_mcwf_dut (
        .clk         (clk),
        .rst_n       (rst_n),
        .start       (mcwf_start),
        .comp        (mcwf_comp),
        .tu_size_log2(mcwf_l2),
        .base_x      (mcwf_bx),
        .base_y      (mcwf_by),
        .frac_x      (mcwf_fx),
        .frac_y      (mcwf_fy),
        .rd_hold     (1'b0),
        .rd_addr_a   (mcwf_ra),
        .rd_addr_b   (mcwf_rb),
        .rd_data_a   (mcwf_da),
        .rd_data_b   (mcwf_db),
        .win_valid   (mcwf_win_valid),
        .win_flat    (),
        .win_x       (mcwf_wx),
        .win_y       (mcwf_wy),
        .win_last    (mcwf_win_last),
        .busy        (mcwf_busy),
        .rect_en     (mcwf_rect_en),
        .win_w       (mcwf_ww),
        .win_h       (mcwf_wh)
    );

    initial begin
        int k, to;
        err_cnt           = 0;
        chroma_state_hits = 0;
        rst_n             = 1'b0;
        cu_valid          = 1'b0;
        cu_depth          = 2'd0;
        cu_is_split       = 1'b0;
        slice_is_intra    = 1'b1;
        cu_skip           = 1'b0;
        cu_merge          = 1'b0;
        cu_merge_idx      = 3'd0;
        cu_pred_intra     = 1'b1;
        cu_part_mode      = 2'd0;
        cu_part_mode_3b   = 3'd0;
        cu_amp_enabled    = 1'b0;
        cu_cbf            = 1'b1;
        spd_valid         = 1'b0;
        spd_slice_b       = 1'b0;
        spd_depth         = 2'd1;
        spd_inter_dir     = 2'd0;
        spd_mvp0          = 1'b0;
        spd_mvp1          = 1'b0;
        spd_mvd0_x        = 12'sd0;
        spd_mvd0_y        = 12'sd0;
        spd_mvd1_x        = 12'sd0;
        spd_mvd1_y        = 12'sd0;
        spd_emit_mrg      = 1'b0;
        spd_is_mrg        = 1'b0;
        spd_merge_idx     = 3'd0;
        spd_bipred_res    = 1'b0;
        mvp_valid_in      = 1'b0;
        mvp_mask_a1       = 1'b0;
        mvp_mask_b1       = 1'b0;
        mvp_slice_b       = 1'b0;
        mvp_bipred_res    = 1'b0;
        mvp_nbr_inter     = 5'd0;
        mvp_nbr_pred_l0   = 5'd0;
        mvp_nbr_pred_l1   = 5'd0;
        mvp_nbr_mvx       = 60'd0;
        mvp_nbr_mvy       = 60'd0;
        mvp_nbr_mv1_x     = 60'd0;
        mvp_nbr_mv1_y     = 60'd0;
        mcwf_start        = 1'b0;
        mcwf_rect_en      = 1'b0;
        mcwf_comp         = 2'd0;
        mcwf_l2           = 3'd5;
        mcwf_bx           = 13'sd0;
        mcwf_by           = 13'sd0;
        mcwf_fx           = 3'd0;
        mcwf_fy           = 3'd0;
        mcwf_ww           = 6'd0;
        mcwf_wh           = 6'd0;
        cu_skip_ctx       = 2'd0;
        cu_split_ctx      = 2'd0;
        ct_slice_init     = 1'b0;
        ct_pred_req       = 1'b0;
        ct_is_intra_nxn   = 1'b0;
        ct_modes_nxn      = 24'd0;
        ct_left_mode      = 6'd1;
        ct_above_mode     = 6'd1;
        ct_left2_mode     = 6'd1;
        ct_above1_mode    = 6'd1;
        ct_chroma_pm      = 3'd4;
        rmd_start         = 1'b0;
        rmd_pu_x          = 6'd4;
        rmd_pu_y          = 6'd4;
        rmd_pu_size_log2  = 3'd2;
        rmd_ref_valid     = 1'b0;
        rmd_ref_sample    = 10'd512;
        rmd_ref_idx       = 8'd0;
        rmd_ref_last      = 1'b0;
        rmd_skip_chroma   = 1'b1;

        repeat (5) @(posedge clk);
        rst_n <= 1'b1;
        repeat (2) @(posedge clk);

        // =====================================================================
        // Test 1: syntax_cu Intra 8x8 PART_NxN vs PART_2Nx2N (I & P slices)
        // =====================================================================
        run_cu_case(1'b1, 2'd3, 1'b1, 3'd3, 1'b0, "I_8x8_NxN");
        if (cu_bins.size() != 1) begin $display("[FAIL] I_8x8_NxN size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(0, 1'b0, 8'd8, 1'b0, "I_8x8_NxN");

        run_cu_case(1'b1, 2'd3, 1'b1, 3'd0, 1'b0, "I_8x8_2Nx2N");
        if (cu_bins.size() != 1) begin $display("[FAIL] I_8x8_2Nx2N size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(0, 1'b1, 8'd8, 1'b0, "I_8x8_2Nx2N");

        run_cu_case(1'b0, 2'd3, 1'b1, 3'd3, 1'b0, "P_8x8_NxN");
        if (cu_bins.size() != 3) begin $display("[FAIL] P_8x8_NxN size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(0, 1'b0, 8'd3,  1'b0, "P_8x8_NxN_skip");
        expect_cu_bin(1, 1'b1, 8'd12, 1'b0, "P_8x8_NxN_pred");
        expect_cu_bin(2, 1'b0, 8'd8,  1'b0, "P_8x8_NxN_part");

        run_cu_case(1'b0, 2'd3, 1'b1, 3'd0, 1'b0, "P_8x8_2Nx2N");
        if (cu_bins.size() != 3) begin $display("[FAIL] P_8x8_2Nx2N size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(0, 1'b0, 8'd3,  1'b0, "P_8x8_2Nx2N_skip");
        expect_cu_bin(1, 1'b1, 8'd12, 1'b0, "P_8x8_2Nx2N_pred");
        expect_cu_bin(2, 1'b1, 8'd8,  1'b0, "P_8x8_2Nx2N_part");

        if (err_cnt == 0)
            $display("[PASS] Test 1: syntax_cu Intra 8x8 PART_NxN / PART_2Nx2N (I & P slices) verified.");

        // =====================================================================
        // Test 2: cabac_enc_top + syntax_pred Intra PART_NxN bin ordering & MPMs
        // =====================================================================
        @(posedge clk);
        ct_slice_init <= 1'b1;
        @(posedge clk);
        ct_slice_init <= 1'b0;
        to = 0;
        while ((ct_ctx_init_busy || ct_enc_busy) && to < 500) begin
            @(posedge clk);
            to++;
        end

        // 2a: Sequential MPM test:
        //   left0=10, above0=26 -> MPM0={10,26,0}; m0=15 (non-MPM, rem=15-2=13=5'b01101)
        //   left1=m0=15, above1=18 -> MPM1={15,18,0}; m1=18 (cand1 -> mpm_idx=1={1,0})
        //   left2=10, above2=m0=15 -> MPM2={10,15,0}; m2=0 (cand2 -> mpm_idx=2={1,1})
        //   left3=m2=0, above3=m1=18 -> MPM3={0,18,1}; m3=0 (cand0 -> mpm_idx=0={0})
        //   chroma_pm=2 -> 1@ctx14, 1@EP, 0@EP
        sp_bins.delete();
        @(posedge clk);
        ct_is_intra_nxn <= 1'b1;
        ct_left_mode    <= 6'd10;
        ct_above_mode   <= 6'd26;
        ct_above1_mode  <= 6'd18;
        ct_left2_mode   <= 6'd10;
        ct_modes_nxn    <= {6'd0, 6'd0, 6'd18, 6'd15};
        ct_chroma_pm    <= 3'd2;
        ct_pred_req     <= 1'b1;
        @(posedge clk);
        ct_pred_req <= 1'b0;
        to = 0;
        while (!ct_pred_done && to < 300) begin
            @(posedge clk);
            to++;
        end
        if (!ct_pred_done) begin
            $display("[FAIL] Test 2a timeout waiting for pred_done");
            err_cnt++;
        end
        repeat (2) @(posedge clk);

        if (sp_bins.size() != 17) begin
            $display("[FAIL] Test 2a sp_bins size=%0d exp=17", sp_bins.size());
            err_cnt++;
        end
        // Grouped 4x prev_intra_luma_pred_flag on ctx 13
        expect_sp_bin(0, 1'b0, 8'd13, 1'b0, "nxn_prev0");
        expect_sp_bin(1, 1'b1, 8'd13, 1'b0, "nxn_prev1");
        expect_sp_bin(2, 1'b1, 8'd13, 1'b0, "nxn_prev2");
        expect_sp_bin(3, 1'b1, 8'd13, 1'b0, "nxn_prev3");
        // PU0: rem=13=5'b01101
        expect_sp_bin(4, 1'b0, 8'd0,  1'b1, "pu0_rem4");
        expect_sp_bin(5, 1'b1, 8'd0,  1'b1, "pu0_rem3");
        expect_sp_bin(6, 1'b1, 8'd0,  1'b1, "pu0_rem2");
        expect_sp_bin(7, 1'b0, 8'd0,  1'b1, "pu0_rem1");
        expect_sp_bin(8, 1'b1, 8'd0,  1'b1, "pu0_rem0");
        // PU1: mpm_idx=1={1,0}
        expect_sp_bin(9,  1'b1, 8'd0, 1'b1, "pu1_mpm0");
        expect_sp_bin(10, 1'b0, 8'd0, 1'b1, "pu1_mpm1");
        // PU2: mpm_idx=2={1,1}
        expect_sp_bin(11, 1'b1, 8'd0, 1'b1, "pu2_mpm0");
        expect_sp_bin(12, 1'b1, 8'd0, 1'b1, "pu2_mpm1");
        // PU3: mpm_idx=0={0}
        expect_sp_bin(13, 1'b0, 8'd0, 1'b1, "pu3_mpm0");
        // Single Chroma pred mode = 2
        expect_sp_bin(14, 1'b1, 8'd14, 1'b0, "chr_ctx14");
        expect_sp_bin(15, 1'b1, 8'd0,  1'b1, "chr_b1");
        expect_sp_bin(16, 1'b0, 8'd0,  1'b1, "chr_b0");

        // 2b: All non-MPM modes + Chroma DM (chroma_pm=4 -> 1 bin): 4 + 20 + 1 = 25 bins
        //   left0=1, above0=1 -> MPM0={0,1,26}; m0=5 (rem=3=00011)
        //   left1=5, above1=1 -> MPM1={5,1,0}; m1=30 (rem=27=11011)
        //   left2=1, above2=5 -> MPM2={1,5,0}; m2=20 (rem=17=10001)
        //   left3=20, above3=30 -> MPM3={20,30,0}; m3=34 (rem=31=11111)
        sp_bins.delete();
        @(posedge clk);
        ct_is_intra_nxn <= 1'b1;
        ct_left_mode    <= 6'd1;
        ct_above_mode   <= 6'd1;
        ct_above1_mode  <= 6'd1;
        ct_left2_mode   <= 6'd1;
        ct_modes_nxn    <= {6'd34, 6'd20, 6'd30, 6'd5};
        ct_chroma_pm    <= 3'd4;
        ct_pred_req     <= 1'b1;
        @(posedge clk);
        ct_pred_req <= 1'b0;
        to = 0;
        while (!ct_pred_done && to < 300) begin
            @(posedge clk);
            to++;
        end
        if (!ct_pred_done || sp_bins.size() != 25) begin
            $display("[FAIL] Test 2b pred_done=%0b size=%0d exp=25", ct_pred_done, sp_bins.size());
            err_cnt++;
        end
        for (k = 0; k < 4; k++) expect_sp_bin(k, 1'b0, 8'd13, 1'b0, "2b_prev0");
        // PU3 rem=31 -> 11111 on bins 19..23, followed by chroma DM=0 @ ctx 14 on bin 24
        for (k = 19; k < 24; k++) expect_sp_bin(k, 1'b1, 8'd0, 1'b1, "2b_pu3_rem31");
        expect_sp_bin(24, 1'b0, 8'd14, 1'b0, "2b_chr_dm");

        if (err_cnt == 0)
            $display("[PASS] Test 2: cabac_enc_top + syntax_pred PART_NxN grouped prev_flag, sequential MPM/rem, and Chroma verified.");

        // =====================================================================
        // Test 3: intra_rmd 4x4 Luma with skip_chroma=1 (verifies 0 Chroma states)
        // =====================================================================
        chroma_state_hits = 0;
        @(posedge clk);
        rmd_pu_x         <= 6'd4;
        rmd_pu_y         <= 6'd4;
        rmd_pu_size_log2 <= 3'd2;
        rmd_skip_chroma  <= 1'b1;
        rmd_start        <= 1'b1;
        @(posedge clk);
        rmd_start <= 1'b0;

        // Feed 17 ref samples (idx=0..16): corner/top(1..8)=100+32*(x%4), left(9..16)=100
        for (k = 0; k <= 16; k++) begin
            rmd_ref_valid  <= 1'b1;
            rmd_ref_idx    <= k[7:0];
            rmd_ref_last   <= (k == 16);
            if (k >= 1 && k <= 4)
                rmd_ref_sample <= 10'd100 + ({4'd0, k[2:0] - 3'd1} << 5);
            else if (k >= 5 && k <= 8)
                rmd_ref_sample <= 10'd196;
            else
                rmd_ref_sample <= 10'd100;
            @(posedge clk);
        end
        rmd_ref_valid <= 1'b0;
        rmd_ref_last  <= 1'b0;

        to = 0;
        while (!rmd_done && to < 2000) begin
            @(posedge clk);
            to++;
        end
        if (!rmd_done) begin
            $display("[FAIL] Test 3 intra_rmd 4x4 timeout");
            err_cnt++;
        end
        if (chroma_state_hits != 0) begin
            $display("[FAIL] Test 3 intra_rmd entered Chroma states %0d times with skip_chroma=1", chroma_state_hits);
            err_cnt++;
        end
        if (rmd_best_mode != 6'd26) begin
            $display("[FAIL] Test 3 intra_rmd vertical pattern best_mode=%0d exp=26", rmd_best_mode);
            err_cnt++;
        end
        $display("[PASS] Test 3: intra_rmd 4x4 skip_chroma=1 done cleanly (mode=%0d cost=%0d chroma_hits=%0d).",
                 rmd_best_mode, rmd_best_cost, chroma_state_hits);

        // =====================================================================
        // Test 4: syntax_cu 7 Inter part_mode_3b values & amp_enabled at d=1,2,3
        // =====================================================================
        // depth=1, amp=0: 2Nx2N -> split=0,skip=0,pred=0,part0=1,mrg=0 (5 bins)
        run_cu_case(1'b0, 2'd1, 1'b0, 3'd0, 1'b0, "Inter_d1_2Nx2N");
        if (cu_bins.size() != 5) begin $display("[FAIL] d1_2Nx2N size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b1, 8'd8, 1'b0, "d1_2Nx2N_p0");
        expect_cu_bin(4, 1'b0, 8'd6, 1'b0, "d1_2Nx2N_mrg");

        // depth=1, amp=0: 2NxN & Nx2N -> exact 2 part bins (split,skip,pred,p0,p1 = 5 bins)
        run_cu_case(1'b0, 2'd1, 1'b0, 3'd1, 1'b0, "Inter_d1_2NxN_noamp");
        if (cu_bins.size() != 5) begin $display("[FAIL] d1_2NxN_noamp size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b0, 8'd8, 1'b0, "d1_2NxN_noamp_p0");
        expect_cu_bin(4, 1'b1, 8'd9, 1'b0, "d1_2NxN_noamp_p1");

        run_cu_case(1'b0, 2'd1, 1'b0, 3'd2, 1'b0, "Inter_d1_Nx2N_noamp");
        if (cu_bins.size() != 5) begin $display("[FAIL] d1_Nx2N_noamp size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b0, 8'd8, 1'b0, "d1_Nx2N_noamp_p0");
        expect_cu_bin(4, 1'b0, 8'd9, 1'b0, "d1_Nx2N_noamp_p1");

        // depth=1 & depth=2 with amp=1: 2NxN / Nx2N emit bin2=1 @ ctx 11
        run_cu_case(1'b0, 2'd2, 1'b0, 3'd1, 1'b1, "Inter_d2_2NxN_amp");
        if (cu_bins.size() != 6) begin $display("[FAIL] d2_2NxN_amp size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b0, 8'd8,  1'b0, "d2_2NxN_amp_p0");
        expect_cu_bin(4, 1'b1, 8'd9,  1'b0, "d2_2NxN_amp_p1");
        expect_cu_bin(5, 1'b1, 8'd11, 1'b0, "d2_2NxN_amp_p3");

        run_cu_case(1'b0, 2'd2, 1'b0, 3'd2, 1'b1, "Inter_d2_Nx2N_amp");
        if (cu_bins.size() != 6) begin $display("[FAIL] d2_Nx2N_amp size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b0, 8'd8,  1'b0, "d2_Nx2N_amp_p0");
        expect_cu_bin(4, 1'b0, 8'd9,  1'b0, "d2_Nx2N_amp_p1");
        expect_cu_bin(5, 1'b1, 8'd11, 1'b0, "d2_Nx2N_amp_p3");

        // depth=1, amp=1: all 4 AMP modes (4,5,6,7) emit 7 bins ending in {0@ctx11, ep}
        run_cu_case(1'b0, 2'd1, 1'b0, 3'd4, 1'b1, "Inter_d1_2NxnU");
        if (cu_bins.size() != 7) begin $display("[FAIL] 2NxnU size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b0, 8'd8,  1'b0, "2NxnU_p0");
        expect_cu_bin(4, 1'b1, 8'd9,  1'b0, "2NxnU_p1");
        expect_cu_bin(5, 1'b0, 8'd11, 1'b0, "2NxnU_amp");
        expect_cu_bin(6, 1'b0, 8'd0,  1'b1, "2NxnU_ep");

        run_cu_case(1'b0, 2'd1, 1'b0, 3'd5, 1'b1, "Inter_d1_2NxnD");
        if (cu_bins.size() != 7) begin $display("[FAIL] 2NxnD size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b0, 8'd8,  1'b0, "2NxnD_p0");
        expect_cu_bin(4, 1'b1, 8'd9,  1'b0, "2NxnD_p1");
        expect_cu_bin(5, 1'b0, 8'd11, 1'b0, "2NxnD_amp");
        expect_cu_bin(6, 1'b1, 8'd0,  1'b1, "2NxnD_ep");

        run_cu_case(1'b0, 2'd1, 1'b0, 3'd6, 1'b1, "Inter_d1_nLx2N");
        if (cu_bins.size() != 7) begin $display("[FAIL] nLx2N size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b0, 8'd8,  1'b0, "nLx2N_p0");
        expect_cu_bin(4, 1'b0, 8'd9,  1'b0, "nLx2N_p1");
        expect_cu_bin(5, 1'b0, 8'd11, 1'b0, "nLx2N_amp");
        expect_cu_bin(6, 1'b0, 8'd0,  1'b1, "nLx2N_ep");

        run_cu_case(1'b0, 2'd1, 1'b0, 3'd7, 1'b1, "Inter_d1_nRx2N");
        if (cu_bins.size() != 7) begin $display("[FAIL] nRx2N size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(3, 1'b0, 8'd8,  1'b0, "nRx2N_p0");
        expect_cu_bin(4, 1'b0, 8'd9,  1'b0, "nRx2N_p1");
        expect_cu_bin(5, 1'b0, 8'd11, 1'b0, "nRx2N_amp");
        expect_cu_bin(6, 1'b1, 8'd0,  1'b1, "nRx2N_ep");

        // depth=3, amp=1: skip split_cu_flag AND omit ctx 11 (skip,pred,p0,p1 = 4 bins)
        run_cu_case(1'b0, 2'd3, 1'b0, 3'd1, 1'b1, "Inter_d3_2NxN_amp1");
        if (cu_bins.size() != 4) begin $display("[FAIL] d3_2NxN size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(2, 1'b0, 8'd8, 1'b0, "d3_2NxN_p0");
        expect_cu_bin(3, 1'b1, 8'd9, 1'b0, "d3_2NxN_p1");

        run_cu_case(1'b0, 2'd3, 1'b0, 3'd2, 1'b1, "Inter_d3_Nx2N_amp1");
        if (cu_bins.size() != 4) begin $display("[FAIL] d3_Nx2N size=%0d", cu_bins.size()); err_cnt++; end
        expect_cu_bin(2, 1'b0, 8'd8, 1'b0, "d3_Nx2N_p0");
        expect_cu_bin(3, 1'b0, 8'd9, 1'b0, "d3_Nx2N_p1");

        if (err_cnt == 0)
            $display("[PASS] Test 4: syntax_cu all 7 Inter part_mode_3b & amp_enabled (d=1,2,3) verified.");

        // =====================================================================
        // Test 5: syntax_pred per-PU merge_flag (Merge=0..4, AMVP, bipred_res)
        // =====================================================================
        // 5a1: Merge idx=0 -> {1@ctx6, 0@ctx7}
        spd_bins.delete();
        @(posedge clk);
        spd_emit_mrg <= 1'b1; spd_is_mrg <= 1'b1; spd_merge_idx <= 3'd0;
        spd_bipred_res <= 1'b0; spd_slice_b <= 1'b1; spd_depth <= 2'd1;
        spd_valid <= 1'b1;
        @(posedge clk); spd_valid <= 1'b0;
        to = 0; while (!spd_done && to < 50) begin @(posedge clk); to++; end
        if (!spd_done || spd_bins.size() != 2) begin $display("[FAIL] Test 5a1 size=%0d", spd_bins.size()); err_cnt++; end
        expect_spd_bin(0, 1'b1, 8'd6, 1'b0, "5a1_mrg");
        expect_spd_bin(1, 1'b0, 8'd7, 1'b0, "5a1_idx0");

        // 5a2: Merge idx=2 -> {1@ctx6, 1@ctx7, 1@EP, 0@EP}
        spd_bins.delete();
        @(posedge clk);
        spd_emit_mrg <= 1'b1; spd_is_mrg <= 1'b1; spd_merge_idx <= 3'd2;
        spd_valid <= 1'b1;
        @(posedge clk); spd_valid <= 1'b0;
        to = 0; while (!spd_done && to < 50) begin @(posedge clk); to++; end
        if (!spd_done || spd_bins.size() != 4) begin $display("[FAIL] Test 5a2 size=%0d", spd_bins.size()); err_cnt++; end
        expect_spd_bin(0, 1'b1, 8'd6, 1'b0, "5a2_mrg");
        expect_spd_bin(1, 1'b1, 8'd7, 1'b0, "5a2_idx0");
        expect_spd_bin(2, 1'b1, 8'd0, 1'b1, "5a2_idx1");
        expect_spd_bin(3, 1'b0, 8'd0, 1'b1, "5a2_idx2");

        // 5a3: Merge idx=4 -> {1@ctx6, 1@ctx7, 1@EP, 1@EP, 1@EP}
        spd_bins.delete();
        @(posedge clk);
        spd_emit_mrg <= 1'b1; spd_is_mrg <= 1'b1; spd_merge_idx <= 3'd4;
        spd_valid <= 1'b1;
        @(posedge clk); spd_valid <= 1'b0;
        to = 0; while (!spd_done && to < 50) begin @(posedge clk); to++; end
        if (!spd_done || spd_bins.size() != 5) begin $display("[FAIL] Test 5a3 size=%0d", spd_bins.size()); err_cnt++; end
        expect_spd_bin(4, 1'b1, 8'd0, 1'b1, "5a3_idx3");

        // 5b: AMVP Bi-pred (merge=0, bipred_res=0, depth=1, inter_dir=2, mvp0=1, mvd0=(0,1), mvp1=0, mvd1=(-2,0))
        spd_bins.delete();
        @(posedge clk);
        spd_emit_mrg <= 1'b1; spd_is_mrg <= 1'b0; spd_bipred_res <= 1'b0;
        spd_slice_b <= 1'b1; spd_depth <= 2'd1; spd_inter_dir <= 2'd2;
        spd_mvp0 <= 1'b1; spd_mvd0_x <= 12'sd0;  spd_mvd0_y <= 12'sd1;
        spd_mvp1 <= 1'b0; spd_mvd1_x <= -12'sd2; spd_mvd1_y <= 12'sd0;
        spd_valid <= 1'b1;
        @(posedge clk); spd_valid <= 1'b0;
        to = 0; while (!spd_done && to < 80) begin @(posedge clk); to++; end
        if (!spd_done || spd_bins.size() != 14) begin $display("[FAIL] Test 5b size=%0d exp=14", spd_bins.size()); err_cnt++; end
        expect_spd_bin(0,  1'b0, 8'd6,   1'b0, "5b_mrg0");
        expect_spd_bin(1,  1'b1, 8'd20,  1'b0, "5b_dir_bi");
        expect_spd_bin(2,  1'b0, 8'd26,  1'b0, "5b_mvd0x_gt0");
        expect_spd_bin(3,  1'b1, 8'd26,  1'b0, "5b_mvd0y_gt0");
        expect_spd_bin(4,  1'b0, 8'd27,  1'b0, "5b_mvd0y_gt1");
        expect_spd_bin(5,  1'b0, 8'd0,   1'b1, "5b_mvd0y_sgn");
        expect_spd_bin(6,  1'b1, 8'd180, 1'b0, "5b_mvp0");
        expect_spd_bin(7,  1'b1, 8'd26,  1'b0, "5b_mvd1x_gt0");
        expect_spd_bin(8,  1'b0, 8'd26,  1'b0, "5b_mvd1y_gt0");
        expect_spd_bin(9,  1'b1, 8'd27,  1'b0, "5b_mvd1x_gt1");
        expect_spd_bin(10, 1'b0, 8'd0,   1'b1, "5b_mvd1x_eg0");
        expect_spd_bin(11, 1'b0, 8'd0,   1'b1, "5b_mvd1x_eg1");
        expect_spd_bin(12, 1'b1, 8'd0,   1'b1, "5b_mvd1x_sgn");
        expect_spd_bin(13, 1'b0, 8'd180, 1'b0, "5b_mvp1");

        // 5c: AMVP pu_bipred_restricted=1 -> skip bin0 inter_dir, emit L1=1 @ ctx 23
        spd_bins.delete();
        @(posedge clk);
        spd_emit_mrg <= 1'b1; spd_is_mrg <= 1'b0; spd_bipred_res <= 1'b1;
        spd_slice_b <= 1'b1; spd_depth <= 2'd2; spd_inter_dir <= 2'd1;
        spd_mvp1 <= 1'b0; spd_mvd1_x <= 12'sd0; spd_mvd1_y <= 12'sd0;
        spd_valid <= 1'b1;
        @(posedge clk); spd_valid <= 1'b0;
        to = 0; while (!spd_done && to < 50) begin @(posedge clk); to++; end
        if (!spd_done || spd_bins.size() != 5) begin $display("[FAIL] Test 5c size=%0d exp=5", spd_bins.size()); err_cnt++; end
        expect_spd_bin(0, 1'b0, 8'd6,   1'b0, "5c_mrg0");
        expect_spd_bin(1, 1'b1, 8'd23,  1'b0, "5c_dir_b1");
        expect_spd_bin(2, 1'b0, 8'd26,  1'b0, "5c_mvd1x_gt0");
        expect_spd_bin(3, 1'b0, 8'd26,  1'b0, "5c_mvd1y_gt0");
        expect_spd_bin(4, 1'b0, 8'd180, 1'b0, "5c_mvp1");

        if (err_cnt == 0)
            $display("[PASS] Test 5: syntax_pred per-PU merge_flag (Merge 0..4, AMVP Bi, bipred_res) verified.");

        // =====================================================================
        // Test 6: mvp_predictor mask_a1 / mask_b1 (suppress Merge only, not AMVP)
        // =====================================================================
        // Setup A1(0)=(10,20), B1(2)=(30,40), B0(3)=(50,60), A0(1)=0, B2(4)=0
        mvp_nbr_inter = 5'b01101;
        mvp_nbr_mvx   = {12'sd0, 12'sd50, 12'sd30, 12'sd0, 12'sd10};
        mvp_nbr_mvy   = {12'sd0, 12'sd60, 12'sd40, 12'sd0, 12'sd20};

        // 6a: mask_a1=0, mask_b1=0 (AMVP Above scan is B0->B1->B2 => cand0=A1=10, cand1=B0=50)
        @(posedge clk); mvp_mask_a1 <= 1'b0; mvp_mask_b1 <= 1'b0; mvp_valid_in <= 1'b1;
        @(posedge clk); mvp_valid_in <= 1'b0;
        while (!mvp_valid_out) @(posedge clk);
        if (mvp_amvp_mvx[11:0] != 12'sd10 || mvp_amvp_mvx[23:12] != 12'sd50) begin
            $display("[FAIL] Test 6a AMVP mvx=(%0d,%0d)", $signed(mvp_amvp_mvx[11:0]), $signed(mvp_amvp_mvx[23:12])); err_cnt++;
        end
        while (!mvp_mrg_valid_out) @(posedge clk);
        if (mvp_mrg_valid_s2 != 5'b01111 ||
            mvp_mrg_mvx_s2[11:0] != 12'sd10 || mvp_mrg_mvx_s2[23:12] != 12'sd30 || mvp_mrg_mvx_s2[35:24] != 12'sd50) begin
            $display("[FAIL] Test 6a Merge s2=(%0d,%0d,%0d)",
                     $signed(mvp_mrg_mvx_s2[11:0]), $signed(mvp_mrg_mvx_s2[23:12]), $signed(mvp_mrg_mvx_s2[35:24])); err_cnt++;
        end

        // 6b: mask_a1=1, mask_b1=0 (V-split PU1: AMVP keeps A1+B0, Merge skips A1 -> idx0=B1, idx1=B0)
        @(posedge clk); mvp_mask_a1 <= 1'b1; mvp_mask_b1 <= 1'b0; mvp_valid_in <= 1'b1;
        @(posedge clk); mvp_valid_in <= 1'b0;
        while (!mvp_valid_out) @(posedge clk);
        if (mvp_amvp_mvx[11:0] != 12'sd10 || mvp_amvp_mvx[23:12] != 12'sd50) begin
            $display("[FAIL] Test 6b AMVP changed under mask_a1!"); err_cnt++;
        end
        while (!mvp_mrg_valid_out) @(posedge clk);
        if (mvp_mrg_mvx_s2[11:0] != 12'sd30 || mvp_mrg_mvx_s2[23:12] != 12'sd50 || mvp_mrg_mvx_s2[35:24] != 12'sd0) begin
            $display("[FAIL] Test 6b Merge s2=(%0d,%0d,%0d) exp=(30,50,0)",
                     $signed(mvp_mrg_mvx_s2[11:0]), $signed(mvp_mrg_mvx_s2[23:12]), $signed(mvp_mrg_mvx_s2[35:24])); err_cnt++;
        end

        // 6c: mask_a1=0, mask_b1=1 (H-split PU1: AMVP keeps A1+B0, Merge skips B1 -> idx0=A1, idx1=B0)
        @(posedge clk); mvp_mask_a1 <= 1'b0; mvp_mask_b1 <= 1'b1; mvp_valid_in <= 1'b1;
        @(posedge clk); mvp_valid_in <= 1'b0;
        while (!mvp_valid_out) @(posedge clk);
        if (mvp_amvp_mvx[11:0] != 12'sd10 || mvp_amvp_mvx[23:12] != 12'sd50) begin
            $display("[FAIL] Test 6c AMVP changed under mask_b1!"); err_cnt++;
        end
        while (!mvp_mrg_valid_out) @(posedge clk);
        if (mvp_mrg_mvx_s2[11:0] != 12'sd10 || mvp_mrg_mvx_s2[23:12] != 12'sd50 || mvp_mrg_mvx_s2[35:24] != 12'sd0) begin
            $display("[FAIL] Test 6c Merge s2=(%0d,%0d,%0d) exp=(10,50,0)",
                     $signed(mvp_mrg_mvx_s2[11:0]), $signed(mvp_mrg_mvx_s2[23:12]), $signed(mvp_mrg_mvx_s2[35:24])); err_cnt++;
        end

        if (err_cnt == 0)
            $display("[PASS] Test 6: mvp_predictor mask_a1/mask_b1 suppresses Merge only (AMVP intact).");

        // =====================================================================
        // Test 7: mc_window_fetch rect_en=1 on non-power-of-2 24x16 Y & 12x8 C
        // =====================================================================
        begin
            int beat_cnt, exp_x, exp_y, last_seen;
            // 7a: 24x16 Luma (384 beats)
            beat_cnt = 0; exp_x = 0; exp_y = 0; last_seen = 0;
            @(posedge clk);
            mcwf_rect_en <= 1'b1; mcwf_comp <= 2'd0; mcwf_l2 <= 3'd5;
            mcwf_ww <= 6'd24; mcwf_wh <= 6'd16;
            mcwf_fx <= 3'd0; mcwf_fy <= 3'd0; mcwf_bx <= 13'sd8; mcwf_by <= 13'sd8;
            mcwf_start <= 1'b1;
            @(posedge clk); mcwf_start <= 1'b0;
            to = 0;
            while (!last_seen && to < 2000) begin
                @(posedge clk);
                if (mcwf_win_valid) begin
                    if (mcwf_wx !== exp_x[5:0] || mcwf_wy !== exp_y[5:0]) begin
                        $display("[FAIL] Test 7a coord (%0d,%0d) exp=(%0d,%0d)", mcwf_wx, mcwf_wy, exp_x, exp_y);
                        err_cnt++;
                    end
                    if (mcwf_win_last !== ((exp_x == 23) && (exp_y == 15))) begin
                        $display("[FAIL] Test 7a win_last=%0b at (%0d,%0d)", mcwf_win_last, exp_x, exp_y);
                        err_cnt++;
                    end
                    if (mcwf_win_last) last_seen = 1;
                    beat_cnt++;
                    if (exp_x == 23) begin exp_x = 0; exp_y++; end else exp_x++;
                end
                to++;
            end
            if (!last_seen || beat_cnt != 384) begin
                $display("[FAIL] Test 7a 24x16 beats=%0d exp=384 last=%0d", beat_cnt, last_seen); err_cnt++;
            end

            // 7b: 12x8 Chroma w/ subpel frac=(2,3) (96 beats)
            repeat (3) @(posedge clk);
            beat_cnt = 0; exp_x = 0; exp_y = 0; last_seen = 0;
            @(posedge clk);
            mcwf_rect_en <= 1'b1; mcwf_comp <= 2'd1; mcwf_l2 <= 3'd4;
            mcwf_ww <= 6'd12; mcwf_wh <= 6'd8;
            mcwf_fx <= 3'd2; mcwf_fy <= 3'd3; mcwf_bx <= 13'sd4; mcwf_by <= 13'sd4;
            mcwf_start <= 1'b1;
            @(posedge clk); mcwf_start <= 1'b0;
            to = 0;
            while (!last_seen && to < 2000) begin
                @(posedge clk);
                if (mcwf_win_valid) begin
                    if (mcwf_wx !== exp_x[5:0] || mcwf_wy !== exp_y[5:0]) begin
                        $display("[FAIL] Test 7b coord (%0d,%0d) exp=(%0d,%0d)", mcwf_wx, mcwf_wy, exp_x, exp_y);
                        err_cnt++;
                    end
                    if (mcwf_win_last !== ((exp_x == 11) && (exp_y == 7))) begin
                        $display("[FAIL] Test 7b win_last=%0b at (%0d,%0d)", mcwf_win_last, exp_x, exp_y);
                        err_cnt++;
                    end
                    if (mcwf_win_last) last_seen = 1;
                    beat_cnt++;
                    if (exp_x == 11) begin exp_x = 0; exp_y++; end else exp_x++;
                end
                to++;
            end
            if (!last_seen || beat_cnt != 96) begin
                $display("[FAIL] Test 7b 12x8 beats=%0d exp=96 last=%0d", beat_cnt, last_seen); err_cnt++;
            end
            if (err_cnt == 0)
                $display("[PASS] Test 7: mc_window_fetch rect_en=1 24x16 Luma (384) & 12x8 Chroma (96) verified.");
        end

        // =====================================================================
        // Test 8 (Phase 4D.1): mvp_predictor 8x4/4x8 isBipredRestriction in B-slice
        // =====================================================================
        begin
            mvp_slice_b     = 1'b1;
            mvp_mask_a1     = 1'b0;
            mvp_mask_b1     = 1'b0;
            mvp_nbr_inter   = 5'b00101;
            mvp_nbr_pred_l0 = 5'b00001;
            mvp_nbr_pred_l1 = 5'b00101;
            mvp_nbr_mvx     = 60'd0;
            mvp_nbr_mvy     = 60'd0;
            mvp_nbr_mv1_x   = 60'd0;
            mvp_nbr_mv1_y   = 60'd0;
            mvp_nbr_mvx[0*12 +: 12]   = 12'sd16;
            mvp_nbr_mvy[0*12 +: 12]   = 12'sd8;
            mvp_nbr_mv1_x[0*12 +: 12] = -12'sd12;
            mvp_nbr_mv1_y[0*12 +: 12] = 12'sd4;
            mvp_nbr_mv1_x[2*12 +: 12] = 12'sd8;
            mvp_nbr_mv1_y[2*12 +: 12] = -12'sd4;

            mvp_bipred_res = 1'b0;
            @(negedge clk); mvp_valid_in = 1'b1;
            @(negedge clk); mvp_valid_in = 1'b0;
            to = 0;
            while (!mvp_mrg_valid_out && to < 10) begin @(posedge clk); to++; end
            if (!mvp_mrg_valid_out || (mvp_mrg_dir_s2[1:0] !== 2'd2) || !mvp_mrg_valid_s2[2] || (mvp_mrg_dir_s2[5:4] !== 2'd2)) begin
                $display("[FAIL] Test 8 ctrl bipred_res=0 v=%b d0=%0d d2=%0d", mvp_mrg_valid_s2, mvp_mrg_dir_s2[1:0], mvp_mrg_dir_s2[5:4]);
                err_cnt++;
            end

            mvp_bipred_res = 1'b1;
            @(negedge clk); mvp_valid_in = 1'b1;
            @(negedge clk); mvp_valid_in = 1'b0;
            to = 0;
            while (!mvp_mrg_valid_out && to < 10) begin @(posedge clk); to++; end
            if (!mvp_mrg_valid_out || (mvp_mrg_dir_s2[1:0] !== 2'd0) || (mvp_mrg_dir_s2[3:2] !== 2'd1) ||
                ($signed(mvp_mrg_mvx_s2[0*12 +: 12]) !== 12'sd16) || ($signed(mvp_mrg_mvy_s2[0*12 +: 12]) !== 12'sd8)) begin
                $display("[FAIL] Test 8 bipred_res=1 demotion d0=%0d d1=%0d mv0=(%0d,%0d)",
                         mvp_mrg_dir_s2[1:0], mvp_mrg_dir_s2[3:2],
                         $signed(mvp_mrg_mvx_s2[0*12 +: 12]), $signed(mvp_mrg_mvy_s2[0*12 +: 12]));
                err_cnt++;
            end
            for (k = 0; k < 5; k++) begin
                if (mvp_mrg_valid_s2[k] && (mvp_mrg_dir_s2[k*2 +: 2] == 2'd2)) begin
                    $display("[FAIL] Test 8 bipred_res=1 allowed BI in Merge slot %0d!", k);
                    err_cnt++;
                end
            end
            mvp_slice_b    = 1'b0;
            mvp_bipred_res = 1'b0;
            if (err_cnt == 0)
                $display("[PASS] Test 8: mvp_predictor 8x4/4x8 bipred_restricted demotes PF_BI->PF_L0 & suppresses combined BI.");
        end

        // =====================================================================
        // Test 9 (Phase 4D.1): mc_window_fetch 2-px Chroma & 16x16 AMP bounds
        // =====================================================================
        begin : mcwf_4d1_blk
            int cnt, max_wx, max_wy;
            logic [5:0] dims_w [0:7];
            logic [5:0] dims_h [0:7];
            logic [1:0] dims_c [0:7];
            dims_c[0]=2'd0; dims_w[0]=6'd8;  dims_h[0]=6'd4;
            dims_c[1]=2'd0; dims_w[1]=6'd4;  dims_h[1]=6'd16;
            dims_c[2]=2'd0; dims_w[2]=6'd12; dims_h[2]=6'd16;
            dims_c[3]=2'd1; dims_w[3]=6'd4;  dims_h[3]=6'd2;
            dims_c[4]=2'd2; dims_w[4]=6'd2;  dims_h[4]=6'd4;
            dims_c[5]=2'd1; dims_w[5]=6'd2;  dims_h[5]=6'd8;
            dims_c[6]=2'd2; dims_w[6]=6'd6;  dims_h[6]=6'd8;
            dims_c[7]=2'd1; dims_w[7]=6'd8;  dims_h[7]=6'd2;

            for (int c_idx = 0; c_idx < 8; c_idx++) begin
                @(negedge clk);
                mcwf_comp    = dims_c[c_idx];
                mcwf_l2      = (dims_c[c_idx] == 2'd0) ? 3'd4 : 3'd3;
                mcwf_rect_en = 1'b1;
                mcwf_ww      = dims_w[c_idx];
                mcwf_wh      = dims_h[c_idx];
                mcwf_bx      = 13'sd16;
                mcwf_by      = 13'sd16;
                mcwf_fx      = (dims_c[c_idx] == 2'd0) ? 3'd2 : 3'd5;
                mcwf_fy      = (dims_c[c_idx] == 2'd0) ? 3'd1 : 3'd3;
                mcwf_start   = 1'b1;
                @(negedge clk);
                mcwf_start   = 1'b0;
                cnt = 0; max_wx = -1; max_wy = -1;
                to  = 0;
                while (to < 1200) begin
                    @(posedge clk);
                    to++;
                    if (mcwf_win_valid) begin
                        cnt++;
                        if (int'(mcwf_wx) >= int'(dims_w[c_idx]) || int'(mcwf_wy) >= int'(dims_h[c_idx])) begin
                            $display("[FAIL] Test 9 case %0d out-of-bounds (%0d,%0d) >= (%0d,%0d)",
                                     c_idx, mcwf_wx, mcwf_wy, dims_w[c_idx], dims_h[c_idx]);
                            err_cnt++;
                        end
                        if (int'(mcwf_wx) > max_wx) max_wx = int'(mcwf_wx);
                        if (int'(mcwf_wy) > max_wy) max_wy = int'(mcwf_wy);
                        if (mcwf_win_last) break;
                    end
                end
                @(posedge clk);
                if (cnt !== (int'(dims_w[c_idx]) * int'(dims_h[c_idx])) ||
                    max_wx !== (int'(dims_w[c_idx]) - 1) || max_wy !== (int'(dims_h[c_idx]) - 1)) begin
                    $display("[FAIL] Test 9 case %0d comp=%0d (%0dx%0d) cnt=%0d exp=%0d max=(%0d,%0d)",
                             c_idx, dims_c[c_idx], dims_w[c_idx], dims_h[c_idx], cnt,
                             int'(dims_w[c_idx])*int'(dims_h[c_idx]), max_wx, max_wy);
                    err_cnt++;
                end
            end
            mcwf_rect_en = 1'b0;
            if (err_cnt == 0)
                $display("[PASS] Test 9: mc_window_fetch 8x4/16x16-AMP Luma & 2-px Chroma (4x2/2x4/2x8/6x8/8x2) verified.");
        end

        if (err_cnt == 0) begin
            $display("ALL TESTS PASSED: tb_sub_pu_part");
            $finish(0);
        end else begin
            $display("FAILED: tb_sub_pu_part (%0d errors)", err_cnt);
            $finish(1);
        end
    end

endmodule
