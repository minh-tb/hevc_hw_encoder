//=============================================================================
// cabac_enc_top.v
// CABAC Encoder Top-Level — integrates all entropy sub-modules
//
// Mapped from HM source:
//   TLibEncoder/TEncSbac.cpp     :: TEncSbac (wrapper for all syntax encoders)
//   TLibEncoder/TEncBinCABAC.cpp :: TEncBinCABAC (arithmetic coder)
//   TLibEncoder/TEncSlice.cpp    :: encodeSlice() — drives the encoding flow
//
// Module hierarchy instantiated here:
//
//   cabac_enc_top
//    ├── ctx_model_store    (186 × 7-bit state SRAM, slice init, read/write)
//    ├── bin_encoder        (ctx lookup → range_coder dispatch, EP bypass)
//    ├── range_coder        (M-coder arithmetic engine, byte output)
//    ├── syntax_cu          (split_flag, skip, merge, pred_mode, part_mode)
//    ├── syntax_pred        (inter_dir, ref_idx, mvp_flag, MVD)
//    └── syntax_coeff       (last_sig, sig_map, gt1, gt2, sign, remaining)
//
// Encoding flow for one CU:
//
//   1. [slice_init] → ctx_model_store reset (186 cycles)
//   2. [cu_req]     → syntax_cu   → bins → bin_encoder → range_coder → bytes
//   3. [pred_req]   → syntax_pred → bins → bin_encoder → range_coder → bytes
//   4. [coeff_req]  → syntax_coeff→ bins → bin_encoder → range_coder → bytes
//   5. [flush_req]  → range_coder flush → final bytes → NAL writer
//
// Bin arbitration:
//   Only one syntax_* module drives bin_encoder at a time.
//   State machine tracks active source: NONE / CU / PRED / COEFF
//   bin_valid is muxed from the active source; bin_rdy is broadcast to all.
//
// External interface:
//   Slice-level: slice_init, slice_type, qp_in → ctx_model_store
//   CU-level:    cu_req + CU fields → syntax_cu (see syntax_cu.v ports)
//   Pred-level:  pred_req + pred fields → syntax_pred
//   Coeff-level: coeff_req + coeff array → syntax_coeff
//   Flush:       flush_req → range_coder (end of slice/NALU)
//   Output:      byte_valid, byte_out → NAL writer / output_fifo
//=============================================================================

`include "parameter_pkg.vh"

module cabac_enc_top #(
    parameter CTX_ID_W  = 8,
    parameter COEFF_W   = 16,
    parameter MVD_W     = 12,
    parameter N_COEFF   = 16    // 4×4 block
)(
    input  wire        clk,
    input  wire        rst_n,

    // ── Slice initialization ─────────────────────────────────────────────
    input  wire        pcm_valid,pcm_raw,
    input  wire [9:0]  pcm_payload,
    output wire [31:0] picture_bins,
    input  wire        arithmetic_restart,
    input  wire        context_restart,
    input  wire        snapshot,restore,subset_trm,
    output wire        record_overflow,
    output wire        ctu_limit_error,
    input  wire        slice_init,     // pulse: reset contexts + range coder
    input  wire [1:0]  slice_type,     // 0=I, 1=P, 2=B
    input  wire [6:0]  qp_in,         // QP (tie to 7'd32 for fixed-QP)

    // ── CU syntax request ────────────────────────────────────────────────
    input  wire        cu_req,
    output wire        cu_done,
    input  wire [1:0]  cu_depth,
    input  wire        tq_enabled, tq_bypass,
    input  wire        cu_is_split,
    input  wire        slice_is_intra,
    input  wire        cu_skip,
    input  wire        cu_merge,
    input  wire [2:0]  cu_merge_idx,
    input  wire        cu_pred_intra,
    input  wire [5:0]  cu_intra_mode,
    input  wire [2:0]  cu_chroma_pred_mode,
    input  wire [5:0]  cu_left_intra_mode,
    input  wire [5:0]  cu_above_intra_mode,
    input  wire        cu_is_intra_nxn,
    input  wire [23:0] cu_intra_modes_nxn,
    input  wire [5:0]  cu_left2_intra_mode,
    input  wire [5:0]  cu_above1_intra_mode,
    input  wire [1:0]  cu_part_mode,
    input  wire        cu_cbf,
    input  wire [1:0]  cu_skip_ctx,
    input  wire [1:0]  cu_split_ctx,

    // Phase 4B.2 optional 3-bit part_mode, AMP, and per-PU merge controls (X/Z-safe)
    input  wire [2:0]  cu_part_mode_3b,
    input  wire        amp_enabled,
    input  wire        pu_emit_merge_flag,
    input  wire        pu_is_merge,
    input  wire [2:0]  pu_merge_idx,
    input  wire        pu_bipred_restricted,

    // ── Prediction syntax request ────────────────────────────────────────
    input  wire        pred_req,
    output wire        pred_done,
    input  wire        slice_is_b,
    input  wire        mvd_l1_zero_flag,
    input  wire [1:0]  inter_dir,
    input wire two_refs,
    input  wire [2:0]  ref_idx_l0,
    input  wire        mvp_flag_l0,
    input  wire signed [MVD_W-1:0] mvd_l0_x,
    input  wire signed [MVD_W-1:0] mvd_l0_y,
    input  wire [2:0]  ref_idx_l1,
    input  wire        mvp_flag_l1,
    input  wire signed [MVD_W-1:0] mvd_l1_x,
    input  wire signed [MVD_W-1:0] mvd_l1_y,

    // ── Coefficient syntax request ───────────────────────────────────────
    input  wire        coeff_req,
    output wire        coeff_done,
    input  wire [1:0]  coeff_comp,
    input  wire        coeff_is_intra,
    input  wire [2:0]  coeff_tu_size_log2,
    input  wire        coeff_tu_cbf,
    input  wire [9:0]  coeff_last_sig_pos,
    input  wire [1:0]  coeff_scan_mode,
    input  wire        tu_cg_mask_en,
    input  wire [63:0] tu_cg_nonzero_mask,
    input  wire        real_cbf_en,
    input  wire        cu_cbf_cb,
    input  wire        cu_cbf_cr,
    input  wire        sdh_en,
    input  wire        ts_en,
    input  wire        tu_ts_flag,
    input  wire        dqp_en,
    input  wire        cu_code_dqp,
    input  wire signed [6:0] cu_dqp_val,
    input  wire        rqt_mode_en,
    input  wire        rqt_emit_root_only,
    input  wire        rqt_header_only,
    input  wire [1:0]  rqt_tr_depth,
    input  wire        rqt_emit_split,
    input  wire        rqt_split_val,
    input  wire        rqt_emit_cbf_cb,
    input  wire        rqt_emit_cbf_cr,
    input  wire        rqt_infer_cbf_luma,
    input  wire        rqt_valid_cbf,
    output wire        coeff_rd_en,
    output wire [11:0] coeff_rd_addr,
    input  wire signed [COEFF_W-1:0] coeff_rd_data,

    // ── SAO syntax request ───────────────────────────────────────────────
    input  wire [5:0]  ctu_x,
    input  wire [5:0]  ctu_y,
    input  wire        sao_req,
    output wire        sao_done,
    input  wire [5:0]  sao_type,
    input  wire [5:0]  sao_eo_class,
    input  wire [74:0] sao_eo_offset,
    input  wire [14:0] sao_band_pos,
    input  wire [59:0] sao_bo_offset,
    input  wire        sao_merge_left,
    input  wire        sao_merge_up,

    // ── SAO CTU delay & drain (T3-13) & 2-bank CTU Ping-Pong ────────────
    input  wire        ctu_sao_delay_en,
    input  wire        ctu_fe_done,
    output wire        ctu_bin_wr_ready,
    input  wire        ctu_bin_drain_en,
    output wire        ctu_bin_drain_done,

    // ── Terminating bin + flush ──────────────────────────────────────────
    input  wire        trm_req,        // encode terminating bin (end of slice)
    input  wire        trm_bin_val,    // 1 for end_of_slice, 0 otherwise
    input  wire        flush_req,      // flush range coder (end of NALU)
    output wire        flush_done,

    // ── Byte output → output_fifo / NAL writer ───────────────────────────
    output wire        byte_valid,
    output wire [7:0]  byte_out,
    input  wire        byte_ready,

    // ── Status ───────────────────────────────────────────────────────────
    output wire        enc_busy,       // 1 while any syntax element being encoded
    output wire        ctx_init_busy   // 1 during 186-cycle context initialization
);

    // =========================================================================
    // ctx_model_store
    // =========================================================================
    wire [CTX_ID_W-1:0] rd_ctx_id;
    wire [6:0]           rd_state;
    wire                 upd_valid;
    wire [CTX_ID_W-1:0] upd_ctx_id;
    wire                 upd_bin;

    ctx_model_store #(.CTX_ID_W(CTX_ID_W)) u_ctx (
        .clk        (clk),
        .rst_n      (rst_n),
        .snapshot(snapshot),.restore(restore),
        .slice_init (slice_init || (context_restart===1'b1)),
        .slice_type (slice_type),
        .qp_in      (qp_in),
        .rd_ctx_id  (rd_ctx_id),
        .rd_state   (rd_state),
        .upd_valid  (upd_valid),
        .upd_ctx_id (upd_ctx_id),
        .upd_bin    (upd_bin),
        .init_busy  (ctx_init_busy)
    );

    // =========================================================================
    // range_coder
    // =========================================================================
    wire [2:0] read_step;
    wire pcm_trm,pcm_finish,pcm_restart,pcm_active,pcm_byte_valid,rc_byte_valid,rc_finished;
    wire [7:0] pcm_byte,rc_byte;
    reg [1:0] pcm_state,pcm_depth;
    reg [31:0] bin_count;
    assign picture_bins=bin_count;
    assign byte_valid = pcm_active ? pcm_byte_valid : rc_byte_valid;
    assign byte_out = pcm_active ? pcm_byte : rc_byte;
    assign flush_done = rc_finished && pcm_state==0;
    wire        rc_bin_valid, rc_bin_value, rc_bin_ready;
    wire [5:0]  rc_pstate;
    wire        rc_valmps;
    wire        rc_ep_valid, rc_ep_value;
    wire        rc_coder_busy;
    wire        rc_muxed_bin_value;

    wire [CTX_ID_W-1:0] rc_ctx_id;
    wire        eff_trm_valid;
    wire        eff_trm_val;

    range_coder u_rc (
        .clk        (clk),
        .rst_n      (rst_n),
        .coder_init (slice_init || pcm_restart || (arithmetic_restart === 1'b1)),
        .bin_valid  (rc_bin_valid),
        .bin_value  (rc_muxed_bin_value),
        .bin_pstate (rc_pstate),
        .bin_valmps (rc_valmps),
        .bin_ctx_id (rc_ctx_id),
        .bin_ready  (rc_bin_ready),
        .ep_valid   (rc_ep_valid),
        .read_step(read_step),.trm_valid  (eff_trm_valid),
        .flush_valid(flush_req || pcm_finish),
        .flush_done (rc_finished),
        .byte_valid (rc_byte_valid),
        .byte_out   (rc_byte),
        .byte_ready (byte_ready && !pcm_active),
        .coder_busy (rc_coder_busy)
    );

    // =========================================================================
    // bin_encoder — arbitrated bin mux feeds into this via 2-entry skid buffer
    // =========================================================================
    wire                 be_bin_valid, be_bin_value;
    wire [CTX_ID_W-1:0] be_ctx_id;
    wire                 be_is_ep;
    wire                 be_bin_rdy;
    wire                 be_skid_in_ready;
    wire                 cu_bin_rdy;

    bin_encoder #(.CTX_ID_W(CTX_ID_W)) u_be (
        .clk         (clk),
        .rst_n       (rst_n),
        .init_busy   (ctx_init_busy),
        .bin_valid   (be_bin_valid),
        .bin_value   (be_bin_value),
        .ctx_id      (be_ctx_id),
        .is_ep       (be_is_ep),
        .bin_rdy_out (be_bin_rdy),
        .rd_ctx_id   (rd_ctx_id),
        .rd_state    (rd_state),
        .upd_valid   (upd_valid),
        .upd_ctx_id  (upd_ctx_id),
        .upd_bin     (upd_bin),
        .rc_bin_valid(rc_bin_valid),
        .rc_bin_value(rc_bin_value),
        .rc_pstate   (rc_pstate),
        .rc_valmps   (rc_valmps),
        .rc_bin_ready(rc_bin_ready),
        .rc_ep_valid (rc_ep_valid),
        .rc_ctx_id   (rc_ctx_id)
    );

    // =========================================================================
    // syntax_cu
    // =========================================================================
    wire sc_bin_valid, sc_bin_value, sc_is_ep;
    wire [CTX_ID_W-1:0] sc_ctx_id;

    syntax_cu #(.CTX_ID_W(CTX_ID_W)) u_scu (
        .clk           (clk),
        .rst_n         (rst_n),
        .cu_valid      (cu_req),
        .cu_done       (cu_done),
        .cu_depth      (cu_depth),
        .tq_enabled(tq_enabled),.tq_bypass(tq_bypass),
        .cu_is_split   (cu_is_split),
        .slice_is_intra(slice_is_intra),
        .cu_skip       (cu_skip),
        .cu_merge      (cu_merge),
        .cu_merge_idx  (cu_merge_idx),
        .cu_pred_intra (cu_pred_intra),
        .cu_part_mode  (cu_part_mode),
        .cu_cbf        (cu_cbf),
        .cu_skip_ctx   (cu_skip_ctx),
        .cu_split_ctx  (cu_split_ctx),
        .cu_part_mode_3b(cu_part_mode_3b),
        .amp_enabled   (amp_enabled),
        .bin_valid     (sc_bin_valid),
        .bin_value     (sc_bin_value),
        .bin_ctx_id    (sc_ctx_id),
        .bin_is_ep     (sc_is_ep),
        .bin_rdy       (cu_bin_rdy)
    );

    // =========================================================================
    // syntax_pred
    // =========================================================================
    wire sp_bin_valid, sp_bin_value, sp_is_ep;
    wire [CTX_ID_W-1:0] sp_ctx_id;

    // Standard HEVC MPM Derivation (Clause 8.4.2 / HM getIntraDirPredictor)
    wire [4:0] mpm_ang_off = cu_left_intra_mode[4:0] - 5'd2;
    reg [5:0] cand0, cand1, cand2;
    always @(*) begin
        if (cu_left_intra_mode == cu_above_intra_mode) begin
            if (cu_left_intra_mode > 6'd1) begin
                cand0 = cu_left_intra_mode;
                cand1 = 6'd2 + {1'b0, (mpm_ang_off + 5'd31)};
                cand2 = 6'd2 + {1'b0, (mpm_ang_off + 5'd1)};
            end else begin
                cand0 = 6'd0;  // Planar
                cand1 = 6'd1;  // DC
                cand2 = 6'd26; // Vertical
            end
        end else begin
            cand0 = cu_left_intra_mode;
            cand1 = cu_above_intra_mode;
            if (cu_left_intra_mode != 6'd0 && cu_above_intra_mode != 6'd0)
                cand2 = 6'd0;
            else if (cu_left_intra_mode != 6'd1 && cu_above_intra_mode != 6'd1)
                cand2 = 6'd1;
            else
                cand2 = 6'd26;
        end
    end

    wire prev_intra_luma_flag = (cu_intra_mode == cand0) || (cu_intra_mode == cand1) || (cu_intra_mode == cand2);
    wire [1:0] intra_mpm_idx  = (cu_intra_mode == cand0) ? 2'd0 :
                                (cu_intra_mode == cand1) ? 2'd1 : 2'd2;

    // Sort MPMs for remaining mode derivation
    reg [5:0] s0, s1, s2;
    reg [5:0] swap_tmp;
    always @(*) begin
        swap_tmp = 6'd0;
        s0 = cand0;
        s1 = cand1;
        s2 = cand2;
        if (s0 > s1) begin swap_tmp = s0; s0 = s1; s1 = swap_tmp; end
        if (s0 > s2) begin swap_tmp = s0; s0 = s2; s2 = swap_tmp; end
        if (s1 > s2) begin swap_tmp = s1; s1 = s2; s2 = swap_tmp; end
    end

    wire [5:0] intra_rem_mode_raw = (cu_intra_mode > s2) ? (cu_intra_mode - 6'd3) :
                                    (cu_intra_mode > s1) ? (cu_intra_mode - 6'd2) :
                                    (cu_intra_mode > s0) ? (cu_intra_mode - 6'd1) :
                                                           cu_intra_mode;
    wire [4:0] intra_rem_mode     = intra_rem_mode_raw[4:0];

    // Phase 4B.1: 4x 4x4 sub-PU sequential MPM/rem derivation for Intra 8x8 PART_NxN
    wire        eff_cu_is_intra_nxn = (cu_is_intra_nxn === 1'b1);
    wire [23:0] eff_intra_modes_nxn = ((^cu_intra_modes_nxn   === 1'b0) || (^cu_intra_modes_nxn   === 1'b1)) ? cu_intra_modes_nxn   : 24'd0;
    wire [5:0]  eff_left2_intra     = ((^cu_left2_intra_mode  === 1'b0) || (^cu_left2_intra_mode  === 1'b1)) ? cu_left2_intra_mode  : 6'd1;
    wire [5:0]  eff_above1_intra    = ((^cu_above1_intra_mode === 1'b0) || (^cu_above1_intra_mode === 1'b1)) ? cu_above1_intra_mode : 6'd1;

    wire [5:0]  nxn_m0 = eff_intra_modes_nxn[5:0];
    wire [5:0]  nxn_m1 = eff_intra_modes_nxn[11:6];
    wire [5:0]  nxn_m2 = eff_intra_modes_nxn[17:12];
    wire [5:0]  nxn_m3 = eff_intra_modes_nxn[23:18];

    wire [3:0]  nxn_prev_flags_w;
    wire [7:0]  nxn_mpm_idx_w;
    wire [19:0] nxn_rem_mode_w;

    genvar g_nxn;
    generate
        for (g_nxn = 0; g_nxn < 4; g_nxn = g_nxn + 1) begin : gen_nxn_mpm
            wire [5:0] nk_mode  = (g_nxn == 0) ? nxn_m0 : (g_nxn == 1) ? nxn_m1 : (g_nxn == 2) ? nxn_m2 : nxn_m3;
            wire [5:0] nk_left  = (g_nxn == 0) ? cu_left_intra_mode  : (g_nxn == 1) ? nxn_m0 : (g_nxn == 2) ? eff_left2_intra : nxn_m2;
            wire [5:0] nk_above = (g_nxn == 0) ? cu_above_intra_mode : (g_nxn == 1) ? eff_above1_intra : (g_nxn == 2) ? nxn_m0 : nxn_m1;
            wire [4:0] nk_ang_off = nk_left[4:0] - 5'd2;
            reg  [5:0] nk_c0, nk_c1, nk_c2;
            always @(*) begin
                if (nk_left == nk_above) begin
                    if (nk_left > 6'd1) begin
                        nk_c0 = nk_left;
                        nk_c1 = 6'd2 + {1'b0, (nk_ang_off + 5'd31)};
                        nk_c2 = 6'd2 + {1'b0, (nk_ang_off + 5'd1)};
                    end else begin
                        nk_c0 = 6'd0;
                        nk_c1 = 6'd1;
                        nk_c2 = 6'd26;
                    end
                end else begin
                    nk_c0 = nk_left;
                    nk_c1 = nk_above;
                    if (nk_left != 6'd0 && nk_above != 6'd0)
                        nk_c2 = 6'd0;
                    else if (nk_left != 6'd1 && nk_above != 6'd1)
                        nk_c2 = 6'd1;
                    else
                        nk_c2 = 6'd26;
                end
            end

            assign nxn_prev_flags_w[g_nxn] = (nk_mode == nk_c0) || (nk_mode == nk_c1) || (nk_mode == nk_c2);
            assign nxn_mpm_idx_w[g_nxn*2 +: 2] = (nk_mode == nk_c0) ? 2'd0 : (nk_mode == nk_c1) ? 2'd1 : 2'd2;

            reg [5:0] nk_s0, nk_s1, nk_s2, nk_swap;
            always @(*) begin
                nk_swap = 6'd0;
                nk_s0 = nk_c0;
                nk_s1 = nk_c1;
                nk_s2 = nk_c2;
                if (nk_s0 > nk_s1) begin nk_swap = nk_s0; nk_s0 = nk_s1; nk_s1 = nk_swap; end
                if (nk_s0 > nk_s2) begin nk_swap = nk_s0; nk_s0 = nk_s2; nk_s2 = nk_swap; end
                if (nk_s1 > nk_s2) begin nk_swap = nk_s1; nk_s1 = nk_s2; nk_s2 = nk_swap; end
            end

            wire [5:0] nk_rem_raw = (nk_mode > nk_s2) ? (nk_mode - 6'd3) :
                                    (nk_mode > nk_s1) ? (nk_mode - 6'd2) :
                                    (nk_mode > nk_s0) ? (nk_mode - 6'd1) : nk_mode;
            assign nxn_rem_mode_w[g_nxn*5 +: 5] = nk_rem_raw[4:0];
        end
    endgenerate

    // synthesis translate_off
`ifndef QUIET_SIM
    always @(posedge clk) begin
        if (pred_req) begin
            $display("Time=%0t: [CABAC_ENC_TOP] pred_req fired! cu_intra_mode=%0d, left=%0d, above=%0d, cand0=%0d, cand1=%0d, cand2=%0d, prev_flag=%b, mpm_idx=%0d",
                     $time, cu_intra_mode, cu_left_intra_mode, cu_above_intra_mode, cand0, cand1, cand2, prev_intra_luma_flag, intra_mpm_idx);
        end
    end
`endif
    // synthesis translate_on

    syntax_pred #(.CTX_ID_W(CTX_ID_W), .MVD_W(MVD_W)) u_sp (
        .clk         (clk),
        .rst_n       (rst_n),
        .pred_valid       (pred_req),
        .pred_done        (pred_done),
        .slice_is_b       (slice_is_b),
        .mvd_l1_zero_flag (mvd_l1_zero_flag),
        .cu_depth         (cu_depth),
        .inter_dir        (inter_dir),
        
        // Intra prediction
        .cu_pred_intra    (cu_pred_intra),
        .prev_intra_luma_pred_flag (prev_intra_luma_flag),
        .mpm_idx          (intra_mpm_idx),
        .rem_intra_luma_pred_mode  (intra_rem_mode),
        .intra_chroma_pred_mode    (cu_chroma_pred_mode),
        .is_intra_nxn              (eff_cu_is_intra_nxn),
        .nxn_prev_flags            (nxn_prev_flags_w),
        .nxn_mpm_idx               (nxn_mpm_idx_w),
        .nxn_rem_mode              (nxn_rem_mode_w),
        
        // L0 prediction
        .two_refs(two_refs),
        .ref_idx_l0  (ref_idx_l0),
        .mvp_flag_l0 (mvp_flag_l0),
        .mvd_l0_x    (mvd_l0_x),
        .mvd_l0_y    (mvd_l0_y),
        .ref_idx_l1  (ref_idx_l1),
        .mvp_flag_l1 (mvp_flag_l1),
        .mvd_l1_x    (mvd_l1_x),
        .mvd_l1_y    (mvd_l1_y),
        .pu_emit_merge_flag   (pu_emit_merge_flag),
        .pu_is_merge          (pu_is_merge),
        .pu_merge_idx         (pu_merge_idx),
        .pu_bipred_restricted (pu_bipred_restricted),
        .bin_valid   (sp_bin_valid),
        .bin_value   (sp_bin_value),
        .bin_ctx_id  (sp_ctx_id),
        .bin_is_ep   (sp_is_ep),
        .bin_rdy     (cu_bin_rdy)
    );

    // =========================================================================
    // syntax_coeff
    // =========================================================================
    wire sf_bin_valid, sf_bin_value, sf_is_ep;
    wire [CTX_ID_W-1:0] sf_ctx_id;

    syntax_coeff #(.CTX_ID_W(CTX_ID_W), .COEFF_W(COEFF_W)) u_sc (
        .clk           (clk),
        .rst_n         (rst_n),
        .coeff_valid   (coeff_req),
        .cu_valid      (cu_req),
        .cu_depth      (cu_depth),
        .coeff_done    (coeff_done),
        .comp_id       (coeff_comp),
        .is_intra      (coeff_is_intra),
        .is_merge      (cu_merge),
        .tu_size_log2  (coeff_tu_size_log2),
        .tu_cbf        (coeff_tu_cbf),
        .last_sig_pos  (coeff_last_sig_pos),
        .scan_mode         (coeff_scan_mode),
        .tu_cg_mask_en     (tu_cg_mask_en),
        .tu_cg_nonzero_mask(tu_cg_nonzero_mask),
        .real_cbf_en       (real_cbf_en),
        .cu_cbf_cb         (cu_cbf_cb),
        .cu_cbf_cr         (cu_cbf_cr),
        .sdh_en            (sdh_en),
        .ts_en             (ts_en),
        .tu_ts_flag        (tu_ts_flag),
        .dqp_en            (dqp_en),
        .cu_code_dqp       (cu_code_dqp),
        .cu_dqp_val        (cu_dqp_val),
        .rqt_mode_en       (rqt_mode_en),
        .rqt_emit_root_only(rqt_emit_root_only),
        .rqt_header_only   (rqt_header_only),
        .rqt_tr_depth      (rqt_tr_depth),
        .rqt_emit_split    (rqt_emit_split),
        .rqt_split_val     (rqt_split_val),
        .rqt_emit_cbf_cb   (rqt_emit_cbf_cb),
        .rqt_emit_cbf_cr   (rqt_emit_cbf_cr),
        .rqt_infer_cbf_luma(rqt_infer_cbf_luma),
        .rqt_valid_cbf     (rqt_valid_cbf),
        .coeff_rd_en   (coeff_rd_en),
        .coeff_rd_addr (coeff_rd_addr),
        .coeff_rd_data (coeff_rd_data),
        .bin_valid     (sf_bin_valid),
        .bin_value     (sf_bin_value),
        .bin_ctx_id    (sf_ctx_id),
        .bin_is_ep     (sf_is_ep),
        .bin_rdy       (cu_bin_rdy)
    );

    // =========================================================================
    // syntax_sao
    // =========================================================================
    wire ss_bin_valid, ss_bin_value, ss_is_ep;
    wire [CTX_ID_W-1:0] ss_ctx_id;

    syntax_sao #(.CTX_ID_W(CTX_ID_W)) u_ssao (
        .clk        (clk),
        .rst_n      (rst_n),
        .ctu_x      (ctu_x),
        .ctu_y      (ctu_y),
        .sao_req    (sao_req),
        .sao_done   (sao_done),
        .sao_type      (sao_type),
        .eo_class      (sao_eo_class),
        .eo_offset     (sao_eo_offset),
        .band_pos      (sao_band_pos),
        .bo_offset     (sao_bo_offset),
        .sao_merge_left(sao_merge_left === 1'b1),
        .sao_merge_up  (sao_merge_up   === 1'b1),
        .bin_valid     (ss_bin_valid),
        .bin_value  (ss_bin_value),
        .bin_ctx_id (ss_ctx_id),
        .bin_is_ep  (ss_is_ep),
        .bin_rdy    (be_skid_in_ready)
    );

    // =========================================================================
    // CTU-delayed syntax, with SAO emitted before the corresponding bank.
    wire eff_ctu_sao_delay_en = (ctu_sao_delay_en === 1'b1);
    wire eff_ctu_bin_drain_en = (ctu_bin_drain_en === 1'b1);
    wire cu_bin_valid = sc_bin_valid | sp_bin_valid | sf_bin_valid;
    wire cu_bin_value = sc_bin_valid ? sc_bin_value : sp_bin_valid ? sp_bin_value : sf_bin_value;
    wire [CTX_ID_W-1:0] cu_bin_ctx_id = sc_bin_valid ? sc_ctx_id : sp_bin_valid ? sp_ctx_id : sf_ctx_id;
    wire cu_bin_is_ep = sc_bin_valid ? sc_is_ep : sp_bin_valid ? sp_is_ep : sf_is_ep;
    wire [1:0] drain_tag;
    wire [9:0] drain_data;
    wire record_valid,record_done,record_ready,pcm_take;
    wire extra_record = pcm_valid===1'b1;
    wire normal_phase = pcm_state==0 && !pcm_active && !pcm_restart;
    wire drain_bin_valid=record_valid && !drain_tag[1] && normal_phase;
    wire drain_bin_value = drain_tag==1 ? drain_data[0] : drain_data[8];
    wire drain_is_ep = drain_tag==1;
    wire [7:0] drain_ctx_id = drain_data[7:0];
    assign cu_bin_rdy = eff_ctu_sao_delay_en ? ctu_bin_wr_ready : be_skid_in_ready;
    assign ctu_bin_drain_done = !eff_ctu_sao_delay_en || record_done;

    cabac_record_buffer u_records (
        .clk(clk),.rst_n(rst_n),.clear(slice_init),
        .seal(eff_ctu_sao_delay_en && ctu_fe_done),
        .retire(eff_ctu_sao_delay_en && trm_req && !(subset_trm===1'b1)),
        .drain(eff_ctu_sao_delay_en && eff_ctu_bin_drain_en && !ss_bin_valid),
        .valid(eff_ctu_sao_delay_en && (cu_bin_valid || extra_record)),.in_ready(ctu_bin_wr_ready),
        .tag_in(extra_record ? {1'b1,pcm_raw} : {1'b0,cu_bin_is_ep}),
        .data_in(extra_record ? pcm_payload : cu_bin_is_ep ? {9'd0,cu_bin_value} : {1'b0,cu_bin_value,cu_bin_ctx_id}),
        .ready(record_ready),.out_valid(record_valid),.done(record_done),
        .tag_out(drain_tag),.data_out(drain_data),.overflow(record_overflow)
    );

    // Bin arbitration mux + 2-entry registered skid buffer -> bin_encoder (u_be)
    // Cuts syntax_* / ctu_bin_ram -> u_ctx -> u_rc combinational path for 180 MHz.
    // =========================================================================
    wire                raw_be_bin_valid = eff_ctu_sao_delay_en ? (ss_bin_valid | drain_bin_valid)
                                                                  : (cu_bin_valid | ss_bin_valid);
    wire                raw_be_bin_value = eff_ctu_sao_delay_en ? (ss_bin_valid ? ss_bin_value : drain_bin_value)
                                                                  : (cu_bin_valid ? cu_bin_value : ss_bin_value);
    wire [CTX_ID_W-1:0] raw_be_ctx_id    = eff_ctu_sao_delay_en ? (ss_bin_valid ? ss_ctx_id : drain_ctx_id)
                                                                  : (cu_bin_valid ? cu_bin_ctx_id : ss_ctx_id);
    wire                raw_be_is_ep     = eff_ctu_sao_delay_en ? (ss_bin_valid ? ss_is_ep : drain_is_ep)
                                                                  : (cu_bin_valid ? cu_bin_is_ep : ss_is_ep);

    reg [9:0] be_skid_mem [0:1];
    reg       be_skid_wr_ptr;
    reg       be_skid_rd_ptr;
    reg [1:0] be_skid_count;
    reg       trm_pending;
    reg       trm_pending_val;

    assign be_skid_in_ready = (be_skid_count < 2'd2);
    wire   be_skid_push     = raw_be_bin_valid && be_skid_in_ready;
    wire   be_skid_pop      = (be_skid_count != 2'd0) && be_bin_rdy;

    assign be_bin_valid = (be_skid_count != 2'd0);
    assign be_is_ep     = be_skid_mem[be_skid_rd_ptr][9];
    assign be_bin_value = be_skid_mem[be_skid_rd_ptr][8];
    assign be_ctx_id    = be_skid_mem[be_skid_rd_ptr][7:0];

    wire trm_can_fire_now = (be_skid_count == 2'd0) && rc_bin_ready;
    // A PCM flag is a terminating bin even when its value is zero.
    // Finish here is internal. Only the segment finish can close the NAL.
    assign record_ready = !drain_tag[1] ? (normal_phase && be_skid_in_ready) :
        drain_tag==2 ? (normal_phase && trm_can_fire_now && !trm_pending) : pcm_take;
    assign pcm_trm = record_valid && drain_tag==2 && record_ready;
    assign pcm_finish = pcm_state==1 && !rc_coder_busy;
    always @(posedge clk) begin
        if(!rst_n || slice_init) begin
            pcm_state<=0; pcm_depth<=0; bin_count<=0;
        end else begin
            if(eff_trm_valid || be_skid_pop) bin_count<=bin_count+1;
            if(pcm_trm && drain_data[0]) begin
                pcm_state<=1;
                pcm_depth<=drain_data[2:1];
            end else if(pcm_finish) pcm_state<=2;
            else if(rc_finished && pcm_state==2) pcm_state<=0;
        end
    end
    pcm_output u_pcm(.clk(clk),.rst_n(rst_n),.depth(pcm_depth),
        .start(rc_finished && pcm_state==2),.valid(record_valid && drain_tag==3),
        .pel(drain_data),.take(pcm_take),.active(pcm_active),.ready(byte_ready),
        .byte_valid(pcm_byte_valid),.byte_out(pcm_byte),.restart(pcm_restart));
    assign eff_trm_valid  = pcm_trm || (trm_pending && trm_can_fire_now) || (trm_req && !trm_pending && trm_can_fire_now);
    assign eff_trm_val    = pcm_trm ? drain_data[0] : trm_pending ? trm_pending_val : trm_bin_val;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            be_skid_mem[0]  <= 10'd0;
            be_skid_mem[1]  <= 10'd0;
            be_skid_wr_ptr  <= 1'b0;
            be_skid_rd_ptr  <= 1'b0;
            be_skid_count   <= 2'd0;
            trm_pending     <= 1'b0;
            trm_pending_val <= 1'b0;
        end else if (slice_init) begin
            be_skid_wr_ptr  <= 1'b0;
            be_skid_rd_ptr  <= 1'b0;
            be_skid_count   <= 2'd0;
            trm_pending     <= 1'b0;
            trm_pending_val <= 1'b0;
        end else begin
            if (be_skid_push) begin
                be_skid_mem[be_skid_wr_ptr] <= {raw_be_is_ep, raw_be_bin_value, raw_be_ctx_id};
                be_skid_wr_ptr <= ~be_skid_wr_ptr;
            end
            if (be_skid_pop) begin
                be_skid_rd_ptr <= ~be_skid_rd_ptr;
            end
            case ({be_skid_push, be_skid_pop})
                2'b10:   be_skid_count <= be_skid_count + 2'd1;
                2'b01:   be_skid_count <= be_skid_count - 2'd1;
                default: be_skid_count <= be_skid_count;
            endcase

            if (trm_pending && trm_can_fire_now) begin
                trm_pending <= 1'b0;
            end else if (trm_req && !trm_pending && !trm_can_fire_now) begin
                trm_pending     <= 1'b1;
                trm_pending_val <= trm_bin_val;
            end
        end
    end

    ctu_read_budget u_budget(
        .clk(clk),.rst_n(rst_n),.init(slice_init),
        .end_ctu(eff_trm_valid && !pcm_trm),.read_step(read_step),.error(ctu_limit_error));

    // Mux bin value and context into range_coder
    assign rc_muxed_bin_value = eff_trm_valid ? eff_trm_val : rc_bin_value;

    // =========================================================================
    // Busy signal (includes be_skid_count & trm_pending so trm_req waits cleanly)
    // =========================================================================
    assign enc_busy = (eff_ctu_sao_delay_en ? (drain_bin_valid | ss_bin_valid) : (cu_bin_valid | ss_bin_valid))
                    | (be_skid_count != 2'd0)
                    | trm_pending
                    | ctx_init_busy | rc_coder_busy | (pcm_state!=0) | pcm_active | pcm_restart;

    // =========================================================================
    // Simulation
    // =========================================================================
    // synthesis translate_off
    always @(posedge clk) begin
        // Warn if multiple mutually-exclusive bin sources assert simultaneously
        if (eff_ctu_sao_delay_en) begin
            if (({sc_bin_valid, sp_bin_valid, sf_bin_valid} != 3'b001) &&
                ({sc_bin_valid, sp_bin_valid, sf_bin_valid} != 3'b010) &&
                ({sc_bin_valid, sp_bin_valid, sf_bin_valid} != 3'b100) &&
                ({sc_bin_valid, sp_bin_valid, sf_bin_valid} != 3'b000))
                $display("WARN [cabac_enc_top] multiple FE bin sources active: %b at t=%0t",
                         {sc_bin_valid, sp_bin_valid, sf_bin_valid}, $time);
        end else begin
            if ({sc_bin_valid, sp_bin_valid, sf_bin_valid, ss_bin_valid} != 4'b0001 &&
                {sc_bin_valid, sp_bin_valid, sf_bin_valid, ss_bin_valid} != 4'b0010 &&
                {sc_bin_valid, sp_bin_valid, sf_bin_valid, ss_bin_valid} != 4'b0100 &&
                {sc_bin_valid, sp_bin_valid, sf_bin_valid, ss_bin_valid} != 4'b1000 &&
                {sc_bin_valid, sp_bin_valid, sf_bin_valid, ss_bin_valid} != 4'b0000)
                $display("WARN [cabac_enc_top] multiple bin sources active: %b at t=%0t",
                         {sc_bin_valid, sp_bin_valid, sf_bin_valid, ss_bin_valid}, $time);
        end
        if (record_overflow) $fatal(1,"Delayed CTU record capacity exceeded");
        if (flush_done)
            $display("INFO [cabac_enc_top] flush done — slice bitstream complete");
            
        // if (be_bin_valid && be_bin_rdy) begin
        //     $display("CABAC_BIN_ENC: value=%b is_ep=%b ctx=%0d at t=%0t", be_bin_value, be_is_ep, be_ctx_id, $time);
        // end
        // if (rc_bin_valid && rc_bin_ready) begin
        //     $display("CABAC_RANGE_CODER: in_val=%b pstate=%0d valmps=%b at t=%0t", rc_muxed_bin_value, rc_pstate, rc_valmps, $time);
        // end
    end
    // synthesis translate_on

endmodule
// One CTU per bank. REG carries {bin,context}, EP packs up to twelve
// consecutive bits (oldest in bit zero), TRM a value, PCM a 10-bit pel.
// The pending word can be extended without consuming another RAM address.
module cabac_record_buffer (
    input wire clk,rst_n,clear,seal,retire,drain,
    input wire valid,ready,
    input wire [1:0] tag_in,
    input wire [9:0] data_in,
    output wire in_ready,out_valid,done,
    output wire [1:0] tag_out,
    output wire [9:0] data_out,
    output reg overflow
);
    localparam EP=2'd1;
    (* ram_style="block" *) reg [17:0] bank0[0:65535],bank1[0:65535];
    reg [17:0] q0,q1,pending;
    reg pending_valid,wb,rb,prefetch,closing;
    reg [1:0] full;
    reg [16:0] wp,rp,length[0:1];
    reg [3:0] bit_idx;
    wire extend_ep=pending_valid && pending[17:16]==EP && tag_in==EP && pending[15:12]<11;
    wire room=!wp[16] && (wp!=65535 || !pending_valid || extend_ep);
    assign in_ready=!full[wb] && !closing && room;
    wire accept=valid && in_ready;
    wire commit=pending_valid && ((!accept && seal) || closing || (accept && !extend_ep));
    wire [17:0] word_out=rb?q1:q0;
    assign tag_out=word_out[17:16];
    assign data_out=tag_out==EP ? {9'b0,word_out[bit_idx]} : word_out[9:0];
    assign out_valid=drain && prefetch && full[rb] && rp<length[rb];
    wire next_word=out_valid && ready && (tag_out!=EP || bit_idx==word_out[15:12]);
    wire [16:0] addr=rp+next_word;
    assign done=drain && full[rb] && rp==length[rb];

    always @(posedge clk) begin
        if(commit && !wb) bank0[wp[15:0]]<=pending;
        if(commit && wb)  bank1[wp[15:0]]<=pending;
        q0<=bank0[addr[15:0]];
        q1<=bank1[addr[15:0]];
    end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            wb<=0; rb<=0; wp<=0; rp<=0; full<=0; prefetch<=0;
            bit_idx<=0; pending_valid<=0; closing<=0; overflow<=0;
        end else if(clear) begin
            wb<=0; rb<=0; wp<=0; rp<=0; full<=0; prefetch<=0;
            bit_idx<=0; pending_valid<=0; closing<=0; overflow<=0;
        end else begin
            if(valid && !room && !full[wb] && !closing) overflow<=1;
            if(accept) begin
                pending_valid<=1;
                if(extend_ep) begin
                    pending[15:12]<=pending[15:12]+1'b1;
                    pending[pending[15:12]+1'b1]<=data_in[0];
                end else pending<={tag_in,4'd0,2'b0,data_in};
            end
            // Seal coincident with a final input needs one more write cycle.
            closing<=seal && accept;
            if((seal && !accept) || closing) begin
                pending_valid<=0;
                length[wb]<=wp+commit;
                full[wb]<=1;
                wb<=~wb;
                wp<=0;
            end else if(commit) wp<=wp+1'b1;
            if(retire) begin
                full[rb]<=0;
                rb<=~rb; rp<=0; prefetch<=0; bit_idx<=0;
            end else begin
                prefetch<=full[rb];
                rp<=addr;
                if(next_word) bit_idx<=0;
                else if(out_valid && ready) bit_idx<=bit_idx+1'b1;
            end
        end
    end
endmodule

// The PCM payload is byte aligned for 4:2:0 Main10 at all three CU sizes.
// Hold the oldest byte while stalled. No context store access during PCM.
module pcm_output(
    input wire clk,rst_n,start,valid,ready,
    input wire [1:0] depth,
    input wire [9:0] pel,
    output wire take,active,byte_valid,
    output wire [7:0] byte_out,
    output reg restart
);
    reg [10:0] remaining;
    reg [17:0] reservoir;
    reg [4:0] bits;
    assign active=remaining!=0 || bits!=0;
    assign take=remaining!=0 && bits<8;
    assign byte_valid=bits>=8;
    assign byte_out=reservoir[17:10];
    always @(posedge clk) begin
        restart<=0;
        if(!rst_n || start) begin
            remaining<=!rst_n ? 0 : depth==1 ? 1536 : depth==2 ? 384 : 96;
            bits<=0;
            reservoir<=0;
        end else if(take && valid) begin
            reservoir<=reservoir | ({pel,8'b0} >> bits);
            remaining<=remaining-1'b1;
            bits<=bits+10;
        end else if(byte_valid && ready) begin
            bits<=bits-8;
            reservoir<=reservoir<<8;
            restart<=remaining==0 && bits==8;
        end
    end
endmodule

// H.265 A.3.3, 64x64 Main10 4:2:0. Count read_bits(1) for renormalization
// and bypass only. Neither raw PCM samples nor the end-of-CTU flag count.
module ctu_read_budget(
    input wire clk,rst_n,init,end_ctu,
    input wire [2:0] read_step,
    output reg error
);
    localparam MAX_READS=5*6144*10/3;
    reg [16:0] reads;
    reg ended;
    always @(posedge clk) begin
        if(!rst_n || init) begin
            reads<=0; ended<=0; error<=0;
        end else begin
            // read_step is registered inside range_coder.
            ended<=end_ctu;
            if (ended) reads<=0;
            else reads<=reads+read_step;
            if(reads>MAX_READS) error<=1;
        end
    end
endmodule
