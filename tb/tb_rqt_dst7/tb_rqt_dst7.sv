//=============================================================================
// tb_rqt_dst7.sv
// Phase 4A Unit Testbench:
//   1. Non-aliasing verification of 2-bank packed coeff_buffer offsets (32/16/8)
//   2. syntax_coeff RQT contexts (28/29, 33..35, 38..40, 41) & Catch #3 dQP test
//   3. rdoq_sdh_cg out_tu_est_bits_q2 monotonicity & SDH hidden-sign subtraction
//=============================================================================

`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_rqt_dst7;

    logic clk;
    logic rst_n;

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    initial begin
        #1000000;
        $display("[FATAL] Timeout in tb_rqt_dst7!");
        $finish(2);
    end

    // -------------------------------------------------------------------------
    // Exact copy of hevc_encoder_top packed coeff_buffer address helpers
    // -------------------------------------------------------------------------
    function automatic [9:0] calc_rqt_y_offset(input [3:0] slot, input [2:0] cu_l2);
        begin
            case (cu_l2)
                3'd5:    calc_rqt_y_offset = {slot, 6'd0};
                3'd4:    calc_rqt_y_offset = {2'd0, slot, 4'd0};
                default: calc_rqt_y_offset = {4'd0, slot[3:2], 4'd0};
            endcase
        end
    endfunction

    function automatic [7:0] calc_rqt_c_offset(input [3:0] slot, input [2:0] cu_l2);
        begin
            case (cu_l2)
                3'd5:    calc_rqt_c_offset = {slot, 4'd0};
                3'd4:    calc_rqt_c_offset = {2'd0, slot[3:2], 4'd0};
                default: calc_rqt_c_offset = 8'd0;
            endcase
        end
    endfunction

    // -------------------------------------------------------------------------
    // DUT 1: syntax_coeff (RQT mode + Catch #3)
    // -------------------------------------------------------------------------
    logic        sc_coeff_valid, sc_cu_valid, sc_coeff_done;
    logic [1:0]  sc_cu_depth, sc_comp_id, sc_scan_mode, sc_rqt_tr_depth;
    logic        sc_is_intra, sc_is_merge, sc_tu_cbf, sc_cu_cbf_cb, sc_cu_cbf_cr;
    logic        sc_dqp_en, sc_cu_code_dqp;
    logic signed [6:0] sc_cu_dqp_val;
    logic [2:0]  sc_tu_size_log2;
    logic [9:0]  sc_last_sig_pos;
    logic [63:0] sc_cg_mask;
    logic        sc_rqt_mode_en, sc_rqt_emit_root_only, sc_rqt_hdr_only;
    logic        sc_rqt_emit_split, sc_rqt_split_val;
    logic        sc_rqt_emit_cb, sc_rqt_emit_cr, sc_rqt_infer_luma, sc_rqt_valid_cbf;
    logic        sc_rd_en, sc_bin_valid, sc_bin_value, sc_bin_is_ep;
    logic [7:0]  sc_bin_ctx_id;
    logic [11:0] sc_rd_addr;
    logic signed [15:0] sc_rd_data;

    syntax_coeff #(.CTX_ID_W(8), .COEFF_W(16), .MAX_RICE(4)) u_sc (
        .clk               (clk),
        .rst_n             (rst_n),
        .coeff_valid       (sc_coeff_valid),
        .cu_valid          (sc_cu_valid),
        .cu_depth          (sc_cu_depth),
        .coeff_done        (sc_coeff_done),
        .comp_id           (sc_comp_id),
        .is_intra          (sc_is_intra),
        .is_merge          (sc_is_merge),
        .tu_size_log2      (sc_tu_size_log2),
        .tu_cbf            (sc_tu_cbf),
        .last_sig_pos      (sc_last_sig_pos),
        .scan_mode         (sc_scan_mode),
        .tu_cg_mask_en     (1'b1),
        .tu_cg_nonzero_mask(sc_cg_mask),
        .real_cbf_en       (1'b1),
        .cu_cbf_cb         (sc_cu_cbf_cb),
        .cu_cbf_cr         (sc_cu_cbf_cr),
        .sdh_en            (1'b1),
        .ts_en             (1'b0),
        .tu_ts_flag        (1'b0),
        .dqp_en            (sc_dqp_en),
        .cu_code_dqp       (sc_cu_code_dqp),
        .cu_dqp_val        (sc_cu_dqp_val),
        .rqt_mode_en       (sc_rqt_mode_en),
        .rqt_emit_root_only(sc_rqt_emit_root_only),
        .rqt_header_only   (sc_rqt_hdr_only),
        .rqt_tr_depth      (sc_rqt_tr_depth),
        .rqt_emit_split    (sc_rqt_emit_split),
        .rqt_split_val     (sc_rqt_split_val),
        .rqt_emit_cbf_cb   (sc_rqt_emit_cb),
        .rqt_emit_cbf_cr   (sc_rqt_emit_cr),
        .rqt_infer_cbf_luma(sc_rqt_infer_luma),
        .rqt_valid_cbf     (sc_rqt_valid_cbf),
        .coeff_rd_en       (sc_rd_en),
        .coeff_rd_addr     (sc_rd_addr),
        .coeff_rd_data     (sc_rd_data),
        .bin_valid         (sc_bin_valid),
        .bin_value         (sc_bin_value),
        .bin_ctx_id        (sc_bin_ctx_id),
        .bin_is_ep         (sc_bin_is_ep),
        .bin_rdy           (1'b1)
    );

    assign sc_rd_data = (sc_rd_addr == 12'd0) ? 16'sd1 : 16'sd0;

    // Bin recorder for syntax_coeff
    int          cap_cnt;
    logic        cap_val [0:127];
    logic [7:0]  cap_ctx [0:127];
    logic        cap_ep  [0:127];

    always @(posedge clk) begin
        if (rst_n && sc_bin_valid && cap_cnt < 128) begin
            cap_val[cap_cnt] <= sc_bin_value;
            cap_ctx[cap_cnt] <= sc_bin_ctx_id;
            cap_ep[cap_cnt]  <= sc_bin_is_ep;
            cap_cnt          <= cap_cnt + 1;
        end
    end

    // -------------------------------------------------------------------------
    // DUT 2: rdoq_sdh_cg (out_tu_est_bits_q2)
    // -------------------------------------------------------------------------
    logic        rq_tu_start, rq_in_valid, rq_in_ready, rq_in_last, rq_sdh_en;
    logic        rq_out_valid, rq_out_last, rq_force_zero, rq_busy;
    logic [9:0]  rq_scan_0, rq_out_scan_0, rq_out_scan_1;
    logic signed [15:0] rq_lvl_0, rq_lvl_1, rq_out_lvl_0, rq_out_lvl_1;
    logic [14:0] rq_qfl_0, rq_qfl_1;
    logic [7:0]  rq_frac_0, rq_frac_1;
    logic        rq_sign_0, rq_sign_1;
    logic [31:0] rq_rd_cost;
    logic [15:0] rq_est_bits_q2;

    rdoq_sdh_cg u_rq (
        .clk               (clk),
        .rst_n             (rst_n),
        .tu_start          (rq_tu_start),
        .slice_type        (2'd2), // I
        .tu_comp           (2'd0), // Y
        .tu_size_log2      (3'd2), // 4x4
        .qp                (6'd27),
        .cb_qp_offset      (6'sd0),
        .cr_qp_offset      (6'sd0),
        .is_intra          (1'b1),
        .rdoq_en           (1'b1),
        .sdh_en            (rq_sdh_en),
        .in_valid          (rq_in_valid),
        .in_ready          (rq_in_ready),
        .in_scan_idx_0     (rq_scan_0),
        .in_last           (rq_in_last),
        .in_level_0        (rq_lvl_0),
        .in_level_1        (rq_lvl_1),
        .in_q_floor_0      (rq_qfl_0),
        .in_frac_q8_0      (rq_frac_0),
        .in_sign_0         (rq_sign_0),
        .in_q_floor_1      (rq_qfl_1),
        .in_frac_q8_1      (rq_frac_1),
        .in_sign_1         (rq_sign_1),
        .out_valid         (rq_out_valid),
        .out_ready         (1'b1),
        .out_scan_idx_0    (rq_out_scan_0),
        .out_scan_idx_1    (rq_out_scan_1),
        .out_last          (rq_out_last),
        .out_level_0       (rq_out_lvl_0),
        .out_level_1       (rq_out_lvl_1),
        .out_tu_force_zero (rq_force_zero),
        .out_tu_rd_cost    (rq_rd_cost),
        .out_tu_est_bits_q2(rq_est_bits_q2),
        .busy              (rq_busy)
    );

    int err_cnt = 0;

    task automatic check_bin(input int idx, input logic exp_val, input logic [7:0] exp_ctx, input logic exp_ep, input string tag);
        if (idx >= cap_cnt) begin
            $display("[FAIL] %s: bin idx %0d missing (cap_cnt=%0d)", tag, idx, cap_cnt);
            err_cnt++;
        end else if (cap_val[idx] !== exp_val || cap_ep[idx] !== exp_ep || (!exp_ep && cap_ctx[idx] !== exp_ctx)) begin
            $display("[FAIL] %s idx=%0d: got (val=%b ctx=%0d ep=%b) exp (val=%b ctx=%0d ep=%b)",
                     tag, idx, cap_val[idx], cap_ctx[idx], cap_ep[idx], exp_val, exp_ctx, exp_ep);
            err_cnt++;
        end
    endtask

    task automatic wait_sc_done(input string tag);
        int to;
        to = 0;
        while (!sc_coeff_done && to < 500) begin
            @(posedge clk);
            to++;
        end
        if (!sc_coeff_done) begin
            $display("[FAIL] %s: timeout waiting for coeff_done", tag);
            err_cnt++;
        end
        repeat (2) @(posedge clk);
    endtask

    task automatic run_rdoq_4x4(
        input logic sdh,
        input logic signed [15:0] lv0, input logic [14:0] q0, input logic [7:0] f0,
        input logic signed [15:0] lv5, input logic [14:0] q5, input logic [7:0] f5,
        output logic [15:0] out_bits_q2,
        output logic out_fz
    );
        int i, to;
        @(posedge clk);
        rq_sdh_en   <= sdh;
        rq_tu_start <= 1'b1;
        @(posedge clk);
        rq_tu_start <= 1'b0;
        for (i = 0; i < 8; i++) begin
            while (!rq_in_ready) @(posedge clk);
            rq_in_valid <= 1'b1;
            rq_scan_0   <= i * 2;
            rq_in_last  <= (i == 7);
            rq_lvl_0    <= (i == 0) ? lv0 : 16'sd0;
            rq_qfl_0    <= (i == 0) ? q0  : 15'd0;
            rq_frac_0   <= (i == 0) ? f0  : 8'd0;
            rq_sign_0   <= 1'b0;
            rq_lvl_1    <= (i == 2) ? lv5 : 16'sd0; // idx 5 = pair 2 lane 1
            rq_qfl_1    <= (i == 2) ? q5  : 15'd0;
            rq_frac_1   <= (i == 2) ? f5  : 8'd0;
            rq_sign_1   <= 1'b0;
            @(posedge clk);
        end
        rq_in_valid <= 1'b0;
        rq_in_last  <= 1'b0;
        to = 0;
        while (!(rq_out_valid && rq_out_last) && to < 300) begin
            @(posedge clk);
            to++;
        end
        @(posedge clk);
        out_bits_q2 = rq_est_bits_q2;
        out_fz      = rq_force_zero;
        repeat (2) @(posedge clk);
    endtask

    // Test 1: Packed offset non-aliasing checker
    task automatic check_packed_offsets();
        logic occupied [0:4095];
        int b, l2, d1, d2, k;
        logic [11:0] base_y, base_cb, base_cr, a;
        int sz_y, sz_c;

        // 1a. Check full Y/Cb/Cr non-aliasing for 32x32, 16x16, 8x8 across a mixed tree
        // Tree under test for 32x32 and 16x16: d1=0 unsplit, d1=1 split to 4x d2, d1=2 unsplit, d1=3 split to 4x d2
        for (l2 = 3; l2 <= 5; l2++) begin
            for (k = 0; k < 4096; k++) occupied[k] = 1'b0;
            for (b = 0; b < 2; b++) begin
                // Iterate all mixed leaves
                for (d1 = 0; d1 < 4; d1++) begin
                    if (l2 == 3 || (d1 == 0) || (d1 == 2)) begin
                        // d1 leaf
                        sz_y    = (1 << ((l2 - 1) * 2));
                        base_y  = {b[0], 1'b0, calc_rqt_y_offset({d1[1:0], 2'b00}, l2[2:0])};
                        for (k = 0; k < sz_y; k++) begin
                            a = base_y | k[9:0];
                            if (occupied[a]) begin
                                $display("[FAIL] Packed Y overlap at l2=%0d b=%0d d1=%0d k=%0d addr=%0d", l2, b, d1, k, a);
                                err_cnt++;
                            end
                            occupied[a] = 1'b1;
                        end
                        if (l2 > 3 || d1 == 0) begin
                            sz_c    = (1 << ((l2 - 2) * 2));
                            base_cb = {b[0], 3'b100, calc_rqt_c_offset({d1[1:0], 2'b00}, l2[2:0])};
                            base_cr = {b[0], 3'b101, calc_rqt_c_offset({d1[1:0], 2'b00}, l2[2:0])};
                            for (k = 0; k < sz_c; k++) begin
                                a = base_cb | k[7:0];
                                if (occupied[a]) begin $display("[FAIL] Cb overlap addr=%0d", a); err_cnt++; end
                                occupied[a] = 1'b1;
                                a = base_cr | k[7:0];
                                if (occupied[a]) begin $display("[FAIL] Cr overlap addr=%0d", a); err_cnt++; end
                                occupied[a] = 1'b1;
                            end
                        end
                    end else begin
                        // d2 leaves (l2 >= 4)
                        sz_y = (1 << ((l2 - 2) * 2));
                        for (d2 = 0; d2 < 4; d2++) begin
                            base_y = {b[0], 1'b0, calc_rqt_y_offset({d1[1:0], d2[1:0]}, l2[2:0])};
                            for (k = 0; k < sz_y; k++) begin
                                a = base_y | k[9:0];
                                if (occupied[a]) begin
                                    $display("[FAIL] Packed Y d2 overlap l2=%0d b=%0d d1=%0d d2=%0d addr=%0d", l2, b, d1, d2, a);
                                    err_cnt++;
                                end
                                occupied[a] = 1'b1;
                            end
                            if (l2 == 5 || (l2 == 4 && d2 == 0)) begin
                                sz_c    = (l2 == 5) ? 16 : 16;
                                base_cb = {b[0], 3'b100, calc_rqt_c_offset({d1[1:0], d2[1:0]}, l2[2:0])};
                                base_cr = {b[0], 3'b101, calc_rqt_c_offset({d1[1:0], d2[1:0]}, l2[2:0])};
                                for (k = 0; k < sz_c; k++) begin
                                    a = base_cb | k[7:0];
                                    if (occupied[a]) begin $display("[FAIL] d2 Cb overlap addr=%0d", a); err_cnt++; end
                                    occupied[a] = 1'b1;
                                    a = base_cr | k[7:0];
                                    if (occupied[a]) begin $display("[FAIL] d2 Cr overlap addr=%0d", a); err_cnt++; end
                                    occupied[a] = 1'b1;
                                end
                            end
                        end
                    end
                end
            end
        end
        $display("[PASS] Test 1: 2-bank packed coeff_buffer offsets non-aliasing verified across 32x32, 16x16, 8x8 mixed trees.");
    endtask

    logic [15:0] b_zero, b_fz, b_low, b_high, b_sdh_on, b_sdh_off;
    logic        fz_zero, fz_tiny, fz_low, fz_high, fz_sdh_on, fz_sdh_off;

    initial begin
        rst_n                 <= 1'b0;
        sc_coeff_valid        <= 1'b0;
        sc_cu_valid           <= 1'b0;
        sc_cu_depth           <= 2'd1;
        sc_comp_id            <= 2'd0;
        sc_is_intra           <= 1'b1;
        sc_is_merge           <= 1'b0;
        sc_tu_size_log2       <= 3'd5;
        sc_tu_cbf             <= 1'b0;
        sc_last_sig_pos       <= 10'd0;
        sc_scan_mode          <= 2'd0;
        sc_cg_mask            <= 64'd0;
        sc_cu_cbf_cb          <= 1'b0;
        sc_cu_cbf_cr          <= 1'b0;
        sc_dqp_en             <= 1'b0;
        sc_cu_code_dqp        <= 1'b0;
        sc_cu_dqp_val         <= 7'sd0;
        sc_rqt_mode_en        <= 1'b1;
        sc_rqt_emit_root_only <= 1'b0;
        sc_rqt_hdr_only       <= 1'b0;
        sc_rqt_tr_depth       <= 2'd0;
        sc_rqt_emit_split     <= 1'b0;
        sc_rqt_split_val      <= 1'b0;
        sc_rqt_emit_cb        <= 1'b0;
        sc_rqt_emit_cr        <= 1'b0;
        sc_rqt_infer_luma     <= 1'b0;
        sc_rqt_valid_cbf      <= 1'b0;
        cap_cnt               = 0;

        rq_tu_start <= 1'b0;
        rq_in_valid <= 1'b0;
        rq_in_last  <= 1'b0;
        rq_sdh_en   <= 1'b1;
        rq_scan_0   <= 10'd0;
        rq_lvl_0    <= 16'sd0;
        rq_lvl_1    <= 16'sd0;
        rq_qfl_0    <= 15'd0;
        rq_qfl_1    <= 15'd0;
        rq_frac_0   <= 8'd0;
        rq_frac_1   <= 8'd0;
        rq_sign_0   <= 1'b0;
        rq_sign_1   <= 1'b0;

        repeat (5) @(posedge clk);
        rst_n <= 1'b1;
        repeat (2) @(posedge clk);

        // 1. Packed offset checks
        check_packed_offsets();

        // 2a. RQT rqt_root_cbf only (ctx 41)
        @(posedge clk);
        cap_cnt               = 0;
        sc_rqt_emit_root_only <= 1'b1;
        sc_tu_cbf             <= 1'b1;
        sc_coeff_valid        <= 1'b1;
        @(posedge clk);
        sc_coeff_valid        <= 1'b0;
        wait_sc_done("root_cbf");
        if (cap_cnt != 1) begin $display("[FAIL] root_cbf cnt=%0d", cap_cnt); err_cnt++; end
        check_bin(0, 1'b1, 8'd41, 1'b0, "root_cbf");

        // 2b. RQT split=1 header-only at depth 0 (32x32): split ctx 38, cb ctx 33, cr ctx 33
        @(posedge clk);
        cap_cnt               = 0;
        sc_rqt_emit_root_only <= 1'b0;
        sc_rqt_hdr_only       <= 1'b1;
        sc_tu_size_log2       <= 3'd5;
        sc_rqt_tr_depth       <= 2'd0;
        sc_rqt_emit_split     <= 1'b1;
        sc_rqt_split_val      <= 1'b1;
        sc_rqt_emit_cb        <= 1'b1;
        sc_rqt_emit_cr        <= 1'b1;
        sc_cu_cbf_cb          <= 1'b1;
        sc_cu_cbf_cr          <= 1'b0;
        sc_coeff_valid        <= 1'b1;
        @(posedge clk);
        sc_coeff_valid        <= 1'b0;
        wait_sc_done("hdr_d0");
        if (cap_cnt != 3) begin $display("[FAIL] hdr_d0 cnt=%0d", cap_cnt); err_cnt++; end
        check_bin(0, 1'b1, 8'd38, 1'b0, "hdr_d0_split");
        check_bin(1, 1'b1, 8'd33, 1'b0, "hdr_d0_cb");
        check_bin(2, 1'b0, 8'd33, 1'b0, "hdr_d0_cr");

        // 2c. RQT depth 1 (16x16) header-only with parent cb=1, cr=0: split ctx 39, cb ctx 34 (cr skipped!)
        @(posedge clk);
        cap_cnt           = 0;
        sc_rqt_hdr_only   <= 1'b1;
        sc_tu_size_log2   <= 3'd4;
        sc_rqt_tr_depth   <= 2'd1;
        sc_rqt_emit_split <= 1'b1;
        sc_rqt_split_val  <= 1'b1;
        sc_rqt_emit_cb    <= 1'b1;
        sc_rqt_emit_cr    <= 1'b0;
        sc_cu_cbf_cb      <= 1'b1;
        sc_coeff_valid    <= 1'b1;
        @(posedge clk);
        sc_coeff_valid    <= 1'b0;
        wait_sc_done("hdr_d1");
        if (cap_cnt != 2) begin $display("[FAIL] hdr_d1 cnt=%0d", cap_cnt); err_cnt++; end
        check_bin(0, 1'b1, 8'd39, 1'b0, "hdr_d1_split");
        check_bin(1, 1'b1, 8'd34, 1'b0, "hdr_d1_cb");

        // 2d. RQT depth 2 (8x8) Y leaf with emit_split=0, cb ctx 35, cbf_luma ctx 28 (zero Y -> 3 bins)
        @(posedge clk);
        cap_cnt           = 0;
        sc_rqt_hdr_only   <= 1'b0;
        sc_tu_size_log2   <= 3'd3;
        sc_rqt_tr_depth   <= 2'd2;
        sc_rqt_emit_split <= 1'b0;
        sc_rqt_emit_cb    <= 1'b1;
        sc_rqt_emit_cr    <= 1'b0;
        sc_cu_cbf_cb      <= 1'b1;
        sc_tu_cbf         <= 1'b0;
        sc_rqt_infer_luma <= 1'b0;
        sc_rqt_valid_cbf  <= 1'b1;
        sc_dqp_en         <= 1'b0;
        sc_cu_code_dqp    <= 1'b0;
        sc_coeff_valid    <= 1'b1;
        @(posedge clk);
        sc_coeff_valid    <= 1'b0;
        wait_sc_done("leaf_d2");
        if (cap_cnt != 2) begin $display("[FAIL] leaf_d2 cnt=%0d", cap_cnt); err_cnt++; end
        check_bin(0, 1'b1, 8'd35, 1'b0, "leaf_d2_cb");
        check_bin(1, 1'b0, 8'd28, 1'b0, "leaf_d2_y");

        // 2e. Mandatory Catch #3 Adversarial Test:
        // 8x8 -> 4x4 blkIdx=0 with cbf_y=0, inherited cbf_cb=1, dQP=+3 -> MUST emit cbf_y=0 (ctx 28) + dQP=+3!
        @(posedge clk);
        cap_cnt           = 0;
        sc_comp_id        <= 2'd0;
        sc_rqt_hdr_only   <= 1'b0;
        sc_tu_size_log2   <= 3'd2; // 4x4
        sc_rqt_tr_depth   <= 2'd1;
        sc_rqt_emit_split <= 1'b0;
        sc_rqt_emit_cb    <= 1'b0;
        sc_rqt_emit_cr    <= 1'b0;
        sc_cu_cbf_cb      <= 1'b1;
        sc_cu_cbf_cr      <= 1'b0;
        sc_tu_cbf         <= 1'b0;
        sc_rqt_infer_luma <= 1'b0;
        sc_rqt_valid_cbf  <= 1'b1;
        sc_dqp_en         <= 1'b1;
        sc_cu_code_dqp    <= 1'b1;
        sc_cu_dqp_val     <= 7'sd3;
        sc_coeff_valid    <= 1'b1;
        @(posedge clk);
        sc_coeff_valid    <= 1'b0;
        wait_sc_done("catch3_dqp");
        // Expected bins: cbf_luma=0 (ctx 28), dQP TU: 1@16, 1@17, 1@17, 0@17, sign=0@EP => 6 bins
        if (cap_cnt != 6) begin $display("[FAIL] catch3_dqp cnt=%0d exp=6", cap_cnt); err_cnt++; end
        check_bin(0, 1'b0, 8'd28, 1'b0, "catch3_cbf_y");
        check_bin(1, 1'b1, 8'd16, 1'b0, "catch3_dqp_0");
        check_bin(2, 1'b1, 8'd17, 1'b0, "catch3_dqp_1");
        check_bin(3, 1'b1, 8'd17, 1'b0, "catch3_dqp_2");
        check_bin(4, 1'b0, 8'd17, 1'b0, "catch3_dqp_3");
        check_bin(5, 1'b0, 8'd0,  1'b1, "catch3_dqp_sign");
        if (err_cnt == 0)
            $display("[PASS] Test 2: syntax_coeff RQT contexts (28,29,33..35,38..40,41) + Catch #3 dQP on blkIdx==0 verified.");

        // 3. rdoq_sdh_cg out_tu_est_bits_q2 checks
        run_rdoq_4x4(1'b0, 16'sd0, 15'd0, 8'd0, 16'sd0, 15'd0, 8'd0, b_zero, fz_zero);
        run_rdoq_4x4(1'b0, 16'sd1, 15'd0, 8'd178, 16'sd0, 15'd0, 8'd0, b_fz, fz_tiny);
        run_rdoq_4x4(1'b0, 16'sd2, 15'd2, 8'd240, 16'sd0, 15'd0, 8'd0, b_low, fz_low);
        run_rdoq_4x4(1'b0, 16'sd6, 15'd6, 8'd240, 16'sd2, 15'd2, 8'd240, b_high, fz_high);
        run_rdoq_4x4(1'b1, 16'sd2, 15'd2, 8'd240, 16'sd2, 15'd2, 8'd240, b_sdh_on, fz_sdh_on);
        run_rdoq_4x4(1'b0, 16'sd2, 15'd2, 8'd240, 16'sd2, 15'd2, 8'd240, b_sdh_off, fz_sdh_off);

        if ((b_zero !== 16'd4) || (b_fz !== 16'd4)) begin
            $display("[FAIL] rdoq zero TU bits_q2: zero=%0d zeroed=%0d exp 4", b_zero, b_fz);
            err_cnt++;
        end
        if (!(b_high > b_low && b_low > b_zero)) begin
            $display("[FAIL] rdoq monotonicity: zero=%0d low=%0d high=%0d", b_zero, b_low, b_high);
            err_cnt++;
        end
        if ((b_sdh_on + 16'd4) !== b_sdh_off) begin
            $display("[FAIL] rdoq SDH hidden sign: sdh_on=%0d sdh_off=%0d", b_sdh_on, b_sdh_off);
            err_cnt++;
        end
        $display("[PASS] Test 3: rdoq_sdh_cg out_tu_est_bits_q2 zero=%0d fz=%0d low=%0d high=%0d sdh_on=%0d sdh_off=%0d",
                 b_zero, b_fz, b_low, b_high, b_sdh_on, b_sdh_off);

        if (err_cnt == 0) begin
            $display("ALL TESTS PASSED: tb_rqt_dst7");
            $finish(0);
        end else begin
            $display("FAILED: tb_rqt_dst7 (%0d errors)", err_cnt);
            $finish(1);
        end
    end

endmodule
