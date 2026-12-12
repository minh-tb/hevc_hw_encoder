`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_bs_bipred_offsets;

    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic rst_n = 1'b0;

    // boundary_strength DUT signals
    logic        bs_in_valid = 1'b0;
    logic        bs_in_ready;
    logic        is_vertical = 1'b1;
    logic        is_ctu_boundary = 1'b0;
    logic        p_is_intra = 1'b0, q_is_intra = 1'b0;
    logic [5:0]  p_qp = 6'd26, q_qp = 6'd26;
    logic        p_cbf_luma = 1'b0, p_cbf_chroma = 1'b0;
    logic        q_cbf_luma = 1'b0, q_cbf_chroma = 1'b0;
    logic [3:0]  p_ref_idx_l0 = 3'd0, p_ref_idx_l1 = 4'b1000;
    logic        p_bi_pred = 1'b0;
    logic signed [15:0] p_mvx_l0 = 16'sd0, p_mvy_l0 = 16'sd0, p_mvx_l1 = 16'sd0, p_mvy_l1 = 16'sd0;
    logic [3:0]  q_ref_idx_l0 = 3'd0, q_ref_idx_l1 = 4'b1000;
    logic        q_bi_pred = 1'b0;
    logic signed [15:0] q_mvx_l0 = 16'sd0, q_mvy_l0 = 16'sd0, q_mvx_l1 = 16'sd0, q_mvy_l1 = 16'sd0;
    logic [5:0]  bs_edge_qp;
    logic        bs_out_valid;
    logic        bs_out_ready = 1'b1;
    logic [1:0]  bs_out;
    logic [1:0]  bs_comb;
    logic [5:0]  qp_avg_comb;

    boundary_strength u_bs (
        .clk             (clk),
        .rst_n           (rst_n),
        .in_valid        (bs_in_valid),
        .in_ready        (bs_in_ready),
        .is_vertical     (is_vertical),
        .is_ctu_boundary (is_ctu_boundary),
        .p_is_intra      (p_is_intra),
        .p_qp            (p_qp),
        .p_cbf_luma      (p_cbf_luma),
        .p_cbf_chroma    (p_cbf_chroma),
        .p_ref_idx_l0    (p_ref_idx_l0),
        .p_ref_idx_l1    (p_ref_idx_l1),
        .p_bi_pred       (p_bi_pred),
        .p_mvx_l0        (p_mvx_l0),
        .p_mvy_l0        (p_mvy_l0),
        .p_mvx_l1        (p_mvx_l1),
        .p_mvy_l1        (p_mvy_l1),
        .q_is_intra      (q_is_intra),
        .q_qp            (q_qp),
        .q_cbf_luma      (q_cbf_luma),
        .q_cbf_chroma    (q_cbf_chroma),
        .q_ref_idx_l0    (q_ref_idx_l0),
        .q_ref_idx_l1    (q_ref_idx_l1),
        .q_bi_pred       (q_bi_pred),
        .q_mvx_l0        (q_mvx_l0),
        .q_mvy_l0        (q_mvy_l0),
        .q_mvx_l1        (q_mvx_l1),
        .q_mvy_l1        (q_mvy_l1),
        .edge_qp         (bs_edge_qp),
        .out_valid       (bs_out_valid),
        .out_ready       (bs_out_ready),
        .bs              (bs_out),
        .bs_comb         (bs_comb),
        .qp_avg_comb     (qp_avg_comb)
    );

    // db_filter_luma DUT signals
    logic        lu_in_valid = 1'b0;
    logic        lu_in_ready;
    logic [1:0]  lu_bs = 2'd1;
    logic [5:0]  lu_qp = 6'd26;
    logic signed [3:0] lu_beta_off = 4'sd0;
    logic signed [3:0] lu_tc_off   = 4'sd0;
    logic [`PIXEL_WIDTH-1:0] lu_p0 = 10'd400, lu_p1 = 10'd400, lu_p2 = 10'd400, lu_p3 = 10'd400;
    logic [`PIXEL_WIDTH-1:0] lu_q0 = 10'd430, lu_q1 = 10'd430, lu_q2 = 10'd430, lu_q3 = 10'd430;
    logic        lu_out_valid;
    logic        lu_out_ready = 1'b1;
    logic [`PIXEL_WIDTH-1:0] lu_p0f, lu_p1f, lu_p2f, lu_q0f, lu_q1f, lu_q2f;
    logic        lu_mod_p, lu_mod_q;

    db_filter_luma u_luma (
        .clk              (clk),
        .rst_n            (rst_n),
        .in_valid         (lu_in_valid),
        .in_ready         (lu_in_ready),
        .bs               (lu_bs),
        .edge_qp          (lu_qp),
        .beta_offset_div2 (lu_beta_off),
        .tc_offset_div2   (lu_tc_off),
        .p0(lu_p0), .p1(lu_p1), .p2(lu_p2), .p3(lu_p3),
        .q0(lu_q0), .q1(lu_q1), .q2(lu_q2), .q3(lu_q3),
        .out_valid        (lu_out_valid),
        .out_ready        (lu_out_ready),
        .p0_f(lu_p0f), .p1_f(lu_p1f), .p2_f(lu_p2f),
        .q0_f(lu_q0f), .q1_f(lu_q1f), .q2_f(lu_q2f),
        .modified_p       (lu_mod_p),
        .modified_q       (lu_mod_q)
    );

    // db_filter_chroma DUT signals
    logic        ch_in_valid = 1'b0;
    logic        ch_in_ready;
    logic [1:0]  ch_bs = 2'd2;
    logic [5:0]  ch_qp = 6'd26;
    logic [1:0]  ch_comp = 2'd1;
    logic signed [3:0] ch_tc_off = 4'sd0;
    logic [`PIXEL_WIDTH-1:0] ch_p0 = 10'd400, ch_p1 = 10'd400, ch_q0 = 10'd460, ch_q1 = 10'd460;
    logic        ch_out_valid;
    logic        ch_out_ready = 1'b1;
    logic [`PIXEL_WIDTH-1:0] ch_p0f, ch_q0f, ch_p1p, ch_q1p;
    logic        ch_modified;

    db_filter_chroma u_chroma (
        .clk            (clk),
        .rst_n          (rst_n),
        .in_valid       (ch_in_valid),
        .in_ready       (ch_in_ready),
        .bs             (ch_bs),
        .edge_qp        (ch_qp),
        .comp           (ch_comp),
        .tc_offset_div2 (ch_tc_off),
        .p0(ch_p0), .p1(ch_p1), .q0(ch_q0), .q1(ch_q1),
        .out_valid      (ch_out_valid),
        .out_ready      (ch_out_ready),
        .p0_f(ch_p0f), .q0_f(ch_q0f), .p1_pass(ch_p1p), .q1_pass(ch_q1p),
        .modified       (ch_modified)
    );

    int err_cnt = 0;

    task automatic check_bs(input string name, input logic [1:0] exp_bs);
        @(negedge clk);
        bs_in_valid = 1'b1;
        @(posedge clk);
        #1;
        bs_in_valid = 1'b0;
        if (bs_out !== exp_bs) begin
            $display("FAIL [BS:%s] expected=%0d got=%0d", name, exp_bs, bs_out);
            err_cnt++;
        end else begin
            $display("PASS [BS:%s] bs=%0d", name, bs_out);
        end
    endtask

    task automatic run_luma_blk(
        input string name,
        input logic [5:0] qp_i,
        input logic signed [3:0] b_off,
        input logic signed [3:0] t_off,
        input logic exp_mod
    );
        logic any_mod;
        any_mod = 1'b0;
        lu_qp       = qp_i;
        lu_beta_off = b_off;
        lu_tc_off   = t_off;
        // 4 lines with slight p0/q0 step so filter activates iff beta/tc thresholds > 0
        for (int ln = 0; ln < 4; ln++) begin
            @(negedge clk);
            while (!lu_in_ready) @(negedge clk);
            lu_in_valid = 1'b1;
            lu_p3 = 10'd400; lu_p2 = 10'd400; lu_p1 = 10'd400; lu_p0 = 10'd400;
            lu_q0 = 10'd440; lu_q1 = 10'd440; lu_q2 = 10'd440; lu_q3 = 10'd440;
            @(posedge clk);
        end
        @(negedge clk);
        lu_in_valid = 1'b0;
        repeat (10) begin
            @(posedge clk);
            #1;
            if (lu_out_valid && (lu_mod_p || lu_mod_q)) any_mod = 1'b1;
        end
        if (any_mod !== exp_mod) begin
            $display("FAIL [LUMA:%s] expected modified=%0b got=%0b", name, exp_mod, any_mod);
            err_cnt++;
        end else begin
            $display("PASS [LUMA:%s] modified=%0b", name, any_mod);
        end
    endtask

    task automatic run_chroma_edge(
        input string name,
        input logic [5:0] qp_i,
        input logic signed [3:0] t_off,
        input logic exp_mod
    );
        ch_bs     = 2'd2;
        ch_qp     = qp_i;
        ch_comp   = 2'd1;
        ch_tc_off = t_off;
        ch_p0     = 10'd400; ch_p1 = 10'd400;
        ch_q0     = 10'd460; ch_q1 = 10'd460;
        @(negedge clk);
        while (!ch_in_ready) @(negedge clk);
        ch_in_valid = 1'b1;
        @(posedge clk);
        @(negedge clk);
        ch_in_valid = 1'b0;
        wait (ch_out_valid);
        #1;
        if (ch_modified !== exp_mod) begin
            $display("FAIL [CHROMA:%s] expected modified=%0b got=%0b (p0_f=%0d q0_f=%0d)", name, exp_mod, ch_modified, ch_p0f, ch_q0f);
            err_cnt++;
        end else begin
            $display("PASS [CHROMA:%s] modified=%0b (p0_f=%0d q0_f=%0d)", name, ch_modified, ch_p0f, ch_q0f);
        end
        @(posedge clk);
    endtask

    initial begin
        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // 1. Uni-L0 vs Uni-L0 (sentinel L1=7)
        p_is_intra = 0; q_is_intra = 0; p_cbf_luma = 0; q_cbf_luma = 0;
        p_bi_pred = 0; q_bi_pred = 0;
        p_ref_idx_l0 = 3'd0; p_ref_idx_l1 = 4'b1000; q_ref_idx_l0 = 3'd0; q_ref_idx_l1 = 4'b1000;
        p_mvx_l0 = 16'sd8; p_mvy_l0 = 16'sd0; q_mvx_l0 = 16'sd10; q_mvy_l0 = 16'sd0;
        check_bs("uni_l0_same_mv_lt4", 2'd0);
        q_mvx_l0 = 16'sd12;
        check_bs("uni_l0_mv_ge4", 2'd1);

        // 2. Uni-L1 vs Uni-L1 (sentinel L0=7)
        p_ref_idx_l0 = 4'b1000; p_ref_idx_l1 = 3'd1; q_ref_idx_l0 = 4'b1000; q_ref_idx_l1 = 3'd1;
        p_mvx_l0 = 16'sd0; q_mvx_l0 = 16'sd0;
        p_mvx_l1 = 16'sd4; p_mvy_l1 = 16'sd0; q_mvx_l1 = 16'sd6; q_mvy_l1 = 16'sd0;
        check_bs("uni_l1_same_mv_lt4", 2'd0);
        q_mvx_l1 = 16'sd16;
        check_bs("uni_l1_mv_ge4", 2'd1);

        // 3. Uni-L0 vs Uni-L1 same POC (slot 0 == slot 0)
        p_ref_idx_l0 = 3'd0; p_ref_idx_l1 = 4'b1000; p_mvx_l0 = 16'sd20; p_mvy_l0 = 16'sd0; p_mvx_l1 = 16'sd0; p_mvy_l1 = 16'sd0;
        q_ref_idx_l0 = 4'b1000; q_ref_idx_l1 = 3'd0; q_mvx_l0 = 16'sd0;  q_mvy_l0 = 16'sd0; q_mvx_l1 = 16'sd22; q_mvy_l1 = 16'sd0;
        check_bs("uni_l0_l1_same_poc_lt4", 2'd0);
        q_mvx_l1 = 16'sd25;
        check_bs("uni_l0_l1_same_poc_ge4", 2'd1);

        // 4. Uni-L0 vs Uni-L1 different POC (slot 0 vs slot 1)
        q_ref_idx_l0 = 4'b1000; q_ref_idx_l1 = 3'd1; q_mvx_l1 = 16'sd20;
        check_bs("uni_l0_l1_diff_poc", 2'd1);

        // 5. Uni vs Bi -> bS=1
        p_bi_pred = 0; q_bi_pred = 1; q_ref_idx_l0 = 3'd0; q_ref_idx_l1 = 3'd1;
        check_bs("uni_vs_bi", 2'd1);

        // 6. Bi vs Bi swapped refs matching -> bS=0; mismatch -> bS=1
        p_bi_pred = 1; q_bi_pred = 1;
        p_ref_idx_l0 = 3'd0; p_ref_idx_l1 = 3'd1;
        q_ref_idx_l0 = 3'd1; q_ref_idx_l1 = 3'd0;
        p_mvx_l0 = 16'sd12; p_mvy_l0 = 16'sd4; p_mvx_l1 = -16'sd8; p_mvy_l1 = 16'sd2;
        q_mvx_l1 = 16'sd12; q_mvy_l1 = 16'sd4; q_mvx_l0 = -16'sd8; q_mvy_l0 = 16'sd2;
        check_bs("bi_swapped_match", 2'd0);
        q_mvx_l1 = 16'sd20;
        check_bs("bi_swapped_mismatch", 2'd1);

        // 7. Luma beta/tc offset clamping & threshold control
        // QP=24 with beta_off=-6 -> beta_idx=12 (<16 -> beta=0, no filter)
        run_luma_blk("neg_beta_disables", 6'd24, -4'sd6, 4'sd0, 1'b0);
        // QP=24 with beta_off=+6, tc_off=+6 -> beta_idx=36, tc_idx=36 -> active filter
        run_luma_blk("pos_offset_enables", 6'd24, 4'sd6, 4'sd6, 1'b1);
        // Clamping check: QP=2 with beta=-6, tc=-6 -> idx 0 (safe, no X/wrap)
        run_luma_blk("min_clamp_qp2", 6'd2, -4'sd6, -4'sd6, 1'b0);
        // Clamping check: QP=51, bs=1 with beta=+6, tc=+6 -> idx 51/53 (active, safe)
        run_luma_blk("max_clamp_qp51", 6'd51, 4'sd6, 4'sd6, 1'b1);

        // 8. Chroma tc offset clamping & threshold control (BS=2, QP=26 -> QpC=26)
        // tc_off=-6 -> idx = 26+2-12 = 16 (<18 -> tc=0 -> modified=0)
        run_chroma_edge("neg_tc_disables", 6'd26, -4'sd6, 1'b0);
        // tc_off=+6 -> idx = 26+2+12 = 40 -> tc>0 -> modified=1
        run_chroma_edge("pos_tc_enables", 6'd26, 4'sd6, 1'b1);
        // min clamp QP=0, tc=-6 -> idx 0 -> modified=0
        run_chroma_edge("min_clamp_qp0", 6'd0, -4'sd6, 1'b0);
        // max clamp QP=51 (QpC=45), tc=+6 -> idx 53 -> modified=1
        run_chroma_edge("max_clamp_qp51", 6'd51, 4'sd6, 1'b1);

        if (err_cnt == 0) begin
            $display("=== tb_bs_bipred_offsets: ALL TESTS PASSED (0 errors) ===");
        end else begin
            $display("=== tb_bs_bipred_offsets: FAILED (%0d errors) ===", err_cnt);
        end
        $finish;
    end

endmodule
