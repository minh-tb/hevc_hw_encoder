`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_phase2_inter_rdo;

    localparam PIXEL_WIDTH = `PIXEL_WIDTH;
    localparam MV_W        = `MV_TOTAL_BITS - `MV_FRAC_BITS;
    localparam MV_QP_W     = `MV_TOTAL_BITS;
    localparam FRAME_W     = 64;
    localparam FRAME_H     = 64;
    localparam LUMA_WORDS  = (FRAME_W * FRAME_H) / 2;       // 2048
    localparam CHR_WORDS   = ((FRAME_W/2) * (FRAME_H/2)) / 2; // 512
    localparam SLOT_WORDS  = LUMA_WORDS + 2 * CHR_WORDS;    // 3072 (32b words)
    localparam TOTAL_BEATS = (SLOT_WORDS * 2) / 8;          // 768 beats (2 slots, 8 words/beat)

    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic rst_n = 1'b0;

    // -------------------------------------------------------------------------
    // Stage-2 mvp_predictor DUT instance (verifies Combined Bi-Pred Merge)
    // -------------------------------------------------------------------------
    logic                    mvp_valid_in = 1'b0;
    logic [3:0]              mvp_tgt_ref0 = 4'd0;
    logic [3:0]              mvp_tgt_ref1 = 4'd0;
    logic                    mvp_slice_b  = 1'b1;
    logic                    mvp_same_poc = 1'b0;
    logic [4:0]              nbr_inter    = 5'b00101; // A1 (idx 0) & B1 (idx 2)
    logic [4:0]              nbr_pred_l0  = 5'b00001; // A1 = L0
    logic [4:0]              nbr_pred_l1  = 5'b00100; // B1 = L1
    logic [MV_QP_W*5-1:0]    nbr_mv0_x    = {MV_QP_W*5{1'b0}};
    logic [MV_QP_W*5-1:0]    nbr_mv0_y    = {MV_QP_W*5{1'b0}};
    logic [MV_QP_W*5-1:0]    nbr_mv1_x    = {MV_QP_W*5{1'b0}};
    logic [MV_QP_W*5-1:0]    nbr_mv1_y    = {MV_QP_W*5{1'b0}};
    logic [19:0]             nbr_ref0     = 20'd0;
    logic [19:0]             nbr_ref1     = 20'd0;
    logic                    mvp_s1_valid, mvp_s2_valid;
    logic [MV_QP_W*2-1:0]    amvp_l0_x, amvp_l0_y, amvp_l1_x, amvp_l1_y;
    logic [4:0]              mrg_s1_v, mrg_s2_v;
    logic [MV_QP_W*5-1:0]    mrg_s1_mvx, mrg_s1_mvy, mrg_l0_x, mrg_l0_y, mrg_l1_x, mrg_l1_y;
    logic [19:0]             mrg_s1_ref, mrg_ref0, mrg_ref1;
    logic [9:0]              mrg_dir;

    mvp_predictor #(.MV_W(MV_QP_W), .RIF_W(4), .N_MERGE(5), .N_NBR(5)) u_mvp (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .valid_in              (mvp_valid_in),
        .target_ref_idx        (mvp_tgt_ref0),
        .nbr_inter             (nbr_inter),
        .nbr_mv_x_flat         (nbr_mv0_x),
        .nbr_mv_y_flat         (nbr_mv0_y),
        .nbr_ref_flat          (nbr_ref0),
        .valid_out             (mvp_s1_valid),
        .amvp_mv_x_flat        (amvp_l0_x),
        .amvp_mv_y_flat        (amvp_l0_y),
        .merge_valid           (mrg_s1_v),
        .merge_mv_x_flat       (mrg_s1_mvx),
        .merge_mv_y_flat       (mrg_s1_mvy),
        .merge_ref_flat        (mrg_s1_ref),
        .slice_is_b            (mvp_slice_b),
        .target_ref_idx_l1     (mvp_tgt_ref1),
        .same_ref_poc_l0_l1    (mvp_same_poc),
        .nbr_pred_l0           (nbr_pred_l0),
        .nbr_pred_l1           (nbr_pred_l1),
        .nbr_mv_l1_x_flat      (nbr_mv1_x),
        .nbr_mv_l1_y_flat      (nbr_mv1_y),
        .nbr_ref_l1_flat       (nbr_ref1),
        .amvp_mv_l1_x_flat     (amvp_l1_x),
        .amvp_mv_l1_y_flat     (amvp_l1_y),
        .merge_valid_out       (mvp_s2_valid),
        .merge_valid_s2        (mrg_s2_v),
        .merge_dir_s2_flat     (mrg_dir),
        .merge_mv_l0_x_s2_flat (mrg_l0_x),
        .merge_mv_l0_y_s2_flat (mrg_l0_y),
        .merge_mv_l1_x_s2_flat (mrg_l1_x),
        .merge_mv_l1_y_s2_flat (mrg_l1_y),
        .merge_ref_l0_s2_flat  (mrg_ref0),
        .merge_ref_l1_s2_flat  (mrg_ref1)
    );

    // -------------------------------------------------------------------------
    // inter_pred_top DUT instance
    // -------------------------------------------------------------------------
    logic                    cache_invalidate = 1'b0;
    logic [2:0]              ref_slot_in = 3'd0;
    logic [2:0]              ref_slot_l1 = 3'd1;
    logic [1:0]              inter_pred_idc = 2'd2;
    logic                    search_start = 1'b0;
    logic                    search_ready;
    logic [`FRAME_DIM_WIDTH-1:0] cu_x = 'd16;
    logic [`FRAME_DIM_WIDTH-1:0] cu_y = 'd16;
    logic signed [MV_W-1:0]  mvp_x = 10'sd0, mvp_y = 10'sd0;
    logic                    search_done;
    logic signed [MV_QP_W-1:0] best_mv_x, best_mv_y, best_mv_l1_x, best_mv_l1_y;
    logic [21:0]             best_sad;
    logic [1:0]              best_inter_dir;
    logic                    best_mvp_flag_l0, best_mvp_flag_l1;

    logic [2:0]              cu_size_log2 = 3'd4; // 16x16 default
    logic signed [MV_QP_W-1:0] mvp_x_qp = 12'sd0, mvp_y_qp = 12'sd0;
    logic [17:0]             lambda_motion_q8 = 18'd1024;
    logic                    rt_fast_mode = 1'b0;
    logic [9:0]              orig_me_rd_addr;
    logic [PIXEL_WIDTH*4-1:0] orig_me_rd_data;
    logic                    slice_is_b = 1'b1;
    logic                    mvd_l1_zero_flag = 1'b0;
    logic signed [MV_QP_W-1:0] amvp_l0_c0_x = 12'sd0, amvp_l0_c0_y = 12'sd0;
    logic signed [MV_QP_W-1:0] amvp_l0_c1_x = 12'sd0, amvp_l0_c1_y = 12'sd0;
    logic signed [MV_QP_W-1:0] amvp_l1_c0_x = 12'sd0, amvp_l1_c0_y = 12'sd0;
    logic signed [MV_QP_W-1:0] amvp_l1_c1_x = 12'sd0, amvp_l1_c1_y = 12'sd0;

    logic [4:0]              ip_mrg_valid = 5'd0;
    logic [9:0]              ip_mrg_dir   = 10'd0;
    logic [MV_QP_W*5-1:0]    ip_mrg_mv0_x = {MV_QP_W*5{1'b0}};
    logic [MV_QP_W*5-1:0]    ip_mrg_mv0_y = {MV_QP_W*5{1'b0}};
    logic [MV_QP_W*5-1:0]    ip_mrg_mv1_x = {MV_QP_W*5{1'b0}};
    logic [MV_QP_W*5-1:0]    ip_mrg_mv1_y = {MV_QP_W*5{1'b0}};
    logic                    best_merge_valid;
    logic [2:0]              best_merge_idx;
    logic [21:0]             best_merge_sad;

    logic        axi_arvalid, axi_arready = 1'b1, axi_rvalid = 1'b0, axi_rready, axi_rlast = 1'b0;
    logic [32:0] axi_araddr;
    logic [7:0]  axi_arlen;
    logic [2:0]  axi_arsize;
    logic [1:0]  axi_arburst;
    logic [255:0] axi_rdata = 256'd0;

    inter_pred_top #(
        .FRAME_W_Y(FRAME_W), .FRAME_H_Y(FRAME_H),
        .FRAME_W_C(FRAME_W/2), .FRAME_H_C(FRAME_H/2),
        .COST_W   (22)
    ) dut (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .cache_invalidate      (cache_invalidate),
        .ref_slot_in           (ref_slot_in),
        .ref_slot_l1           (ref_slot_l1),
        .inter_pred_idc        (inter_pred_idc),
        .search_start          (search_start),
        .search_ready          (search_ready),
        .cu_orig_flat          (160'd0),
        .cu_x                  (cu_x),
        .cu_y                  (cu_y),
        .mvp_x                 (mvp_x),
        .mvp_y                 (mvp_y),
        .search_done           (search_done),
        .best_mv_x             (best_mv_x),
        .best_mv_y             (best_mv_y),
        .best_sad              (best_sad),
        .best_inter_dir        (best_inter_dir),
        .best_mv_l1_x          (best_mv_l1_x),
        .best_mv_l1_y          (best_mv_l1_y),
        .best_mvp_flag_l0      (best_mvp_flag_l0),
        .best_mvp_flag_l1      (best_mvp_flag_l1),
        .cu_size_log2          (cu_size_log2),
        .mvp_x_qp              (mvp_x_qp),
        .mvp_y_qp              (mvp_y_qp),
        .lambda_motion_q8      (lambda_motion_q8),
        .rt_fast_mode          (rt_fast_mode),
        .orig_me_rd_addr       (orig_me_rd_addr),
        .orig_me_rd_data       (orig_me_rd_data),
        .slice_is_b            (slice_is_b),
        .mvd_l1_zero_flag      (mvd_l1_zero_flag),
        .amvp_l0_c0_x          (amvp_l0_c0_x),
        .amvp_l0_c0_y          (amvp_l0_c0_y),
        .amvp_l0_c1_x          (amvp_l0_c1_x),
        .amvp_l0_c1_y          (amvp_l0_c1_y),
        .amvp_l1_c0_x          (amvp_l1_c0_x),
        .amvp_l1_c0_y          (amvp_l1_c0_y),
        .amvp_l1_c1_x          (amvp_l1_c1_x),
        .amvp_l1_c1_y          (amvp_l1_c1_y),
        .merge_valid_s2_in     (ip_mrg_valid),
        .merge_dir_s2_flat     (ip_mrg_dir),
        .merge_mv_l0_x_s2_flat (ip_mrg_mv0_x),
        .merge_mv_l0_y_s2_flat (ip_mrg_mv0_y),
        .merge_mv_l1_x_s2_flat (ip_mrg_mv1_x),
        .merge_mv_l1_y_s2_flat (ip_mrg_mv1_y),
        .best_merge_valid      (best_merge_valid),
        .best_merge_idx        (best_merge_idx),
        .best_merge_sad        (best_merge_sad),
        .mc_start              (1'b0),
        .mc_ready              (),
        .mc_mv_x               (12'sd0),
        .mc_mv_y               (12'sd0),
        .mc_mv_l1_x            (12'sd0),
        .mc_mv_l1_y            (12'sd0),
        .mc_done               (),
        .mc_pred_y_flat        (),
        .mc_pred_cb_flat       (),
        .mc_pred_cr_flat       (),
        .axi_arvalid           (axi_arvalid),
        .axi_arready           (axi_arready),
        .axi_araddr            (axi_araddr),
        .axi_arlen             (axi_arlen),
        .axi_arsize            (axi_arsize),
        .axi_arburst           (axi_arburst),
        .axi_rvalid            (axi_rvalid),
        .axi_rready            (axi_rready),
        .axi_rdata             (axi_rdata),
        .axi_rlast             (axi_rlast)
    );

    // -------------------------------------------------------------------------
    // Orig 64x64 CTU Memory & Dual-Slot AXI Reference Frame Memory Model
    // -------------------------------------------------------------------------
    logic [9:0] orig_ctu [0:63][0:63];
    always_ff @(posedge clk) begin
        logic [5:0] ox, oy;
        oy = orig_me_rd_addr[9:4];
        ox = {orig_me_rd_addr[3:0], 2'b00};
        orig_me_rd_data <= {orig_ctu[oy][ox+3], orig_ctu[oy][ox+2], orig_ctu[oy][ox+1], orig_ctu[oy][ox]};
    end

    logic [9:0] ref_luma [0:1][0:63][0:63];

    function automatic [255:0] build_beat(input logic [32:0] byte_addr);
        int beat_idx, slot, rem_w, base_px, py, px;
        logic [255:0] b;
        logic [31:0] w0;
        b = 256'd0;
        beat_idx = int'(byte_addr[31:5]);
        slot     = (beat_idx * 8) / SLOT_WORDS;
        rem_w    = (beat_idx * 8) - slot * SLOT_WORDS;
        if (slot <= 1 && rem_w < LUMA_WORDS) begin
            for (int w = 0; w < 8; w++) begin
                base_px = (rem_w + w) * 2;
                py = base_px / FRAME_W;
                px = base_px % FRAME_W;
                w0 = 32'd0;
                w0[9:0]   = ref_luma[slot][py][px];
                w0[25:16] = ref_luma[slot][py][px+1];
                b[w*32 +: 32] = w0;
            end
        end else begin
            for (int w = 0; w < 8; w++) b[w*32 +: 32] = {6'd0, 10'd512, 6'd0, 10'd512};
        end
        return b;
    endfunction

    logic        r_busy = 1'b0;
    logic [32:0] r_addr = 33'd0;
    logic [7:0]  r_left = 8'd0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            axi_arready <= 1'b1;
            axi_rvalid  <= 1'b0;
            axi_rlast   <= 1'b0;
            axi_rdata   <= 256'd0;
            r_busy      <= 1'b0;
            r_addr      <= 33'd0;
            r_left      <= 8'd0;
        end else begin
            if (!r_busy && axi_arvalid && axi_arready) begin
                r_busy      <= 1'b1;
                r_addr      <= axi_araddr;
                r_left      <= axi_arlen;
                axi_arready <= 1'b0;
                axi_rvalid  <= 1'b1;
                axi_rlast   <= (axi_arlen == 8'd0);
                axi_rdata   <= build_beat(axi_araddr);
            end else if (r_busy && axi_rvalid && axi_rready) begin
                if (r_left == 8'd0) begin
                    axi_rvalid  <= 1'b0;
                    axi_rlast   <= 1'b0;
                    r_busy      <= 1'b0;
                    axi_arready <= 1'b1;
                end else begin
                    r_addr    <= r_addr + 33'd32;
                    r_left    <= r_left - 8'd1;
                    axi_rlast <= (r_left == 8'd1);
                    axi_rdata <= build_beat(r_addr + 33'd32);
                end
            end
        end
    end

    function automatic [9:0] pat_a(input int x, input int y);
        return 10'((x * 13 + y * 29 + 120) % 700 + 80);
    endfunction

    function automatic [9:0] pat_b(input int x, input int y);
        return 10'((680 - ((x * 17 + y * 11) % 600)) + 100);
    endfunction

    task automatic init_ref_patterns();
        for (int y = 0; y < 64; y++) begin
            for (int x = 0; x < 64; x++) begin
                ref_luma[0][y][x] = pat_a(x, y);
                ref_luma[1][y][x] = pat_b(x, y);
                orig_ctu[y][x]    = 10'd512;
            end
        end
    endtask

    task automatic flush_cache();
        @(negedge clk);
        cache_invalidate = 1'b1;
        @(posedge clk);
        @(negedge clk);
        cache_invalidate = 1'b0;
    endtask

    task automatic run_search(input int max_cyc = 30000);
        int cyc = 0;
        @(negedge clk);
        search_start = 1'b1;
        @(posedge clk);
        @(negedge clk);
        search_start = 1'b0;
        while (!search_done && cyc < max_cyc) begin
            @(posedge clk);
            cyc++;
        end
        if (!search_done) begin
            $display("FATAL [tb_phase2_inter_rdo] Timeout waiting for search_done!");
            $finish;
        end
    endtask

    int err_cnt = 0;

    initial begin
        init_ref_patterns();
        rst_n = 1'b0;
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (3) @(posedge clk);

        // =====================================================================
        // TEST 1: Stage-2 Combined Bi-Pred Merge in mvp_predictor
        // =====================================================================
        nbr_mv0_x[0*MV_QP_W +: MV_QP_W] = 12'sd8;   // A1 L0 mvx = +8 (+2 int)
        nbr_mv0_y[0*MV_QP_W +: MV_QP_W] = 12'sd4;   // A1 L0 mvy = +4 (+1 int)
        nbr_mv1_x[2*MV_QP_W +: MV_QP_W] = -12'sd8;  // B1 L1 mvx = -8 (-2 int)
        nbr_mv1_y[2*MV_QP_W +: MV_QP_W] = 12'sd0;
        @(negedge clk);
        mvp_valid_in = 1'b1;
        @(posedge clk);
        @(negedge clk);
        mvp_valid_in = 1'b0;
        wait (mvp_s2_valid);
        #1;
        if (!mrg_s2_v[2] || (mrg_dir[2*2 +: 2] != 2'd2) ||
            ($signed(mrg_l0_x[2*MV_QP_W +: MV_QP_W]) != 12'sd8) ||
            ($signed(mrg_l0_y[2*MV_QP_W +: MV_QP_W]) != 12'sd4) ||
            ($signed(mrg_l1_x[2*MV_QP_W +: MV_QP_W]) != -12'sd8) ||
            ($signed(mrg_l1_y[2*MV_QP_W +: MV_QP_W]) != 12'sd0)) begin
            $display("FAIL [T1 mvp_s2_comb] v=%b dir=%0d mv0=(%0d,%0d) mv1=(%0d,%0d)",
                     mrg_s2_v, mrg_dir[2*2 +: 2],
                     $signed(mrg_l0_x[2*MV_QP_W +: MV_QP_W]), $signed(mrg_l0_y[2*MV_QP_W +: MV_QP_W]),
                     $signed(mrg_l1_x[2*MV_QP_W +: MV_QP_W]), $signed(mrg_l1_y[2*MV_QP_W +: MV_QP_W]));
            err_cnt++;
        end else begin
            $display("PASS [T1 mvp_s2_comb] Combined Bi-Pred Merge idx=2 derived cleanly");
        end
        @(posedge clk);

        // =====================================================================
        // TEST 2: Dual-List L1 Uni-Pred selection on 16x16 B-slice CU
        // orig matches slot 1 (pat_b) shifted by (-8, 0) qpel = (-2, 0) int
        // =====================================================================
        flush_cache();
        for (int y = 0; y < 16; y++)
            for (int x = 0; x < 16; x++)
                orig_ctu[16+y][16+x] = pat_b(16+x-2, 16+y);

        cu_x = 'd16; cu_y = 'd16; cu_size_log2 = 3'd4;
        slice_is_b = 1'b1; mvd_l1_zero_flag = 1'b0;
        ref_slot_in = 3'd0; ref_slot_l1 = 3'd1;
        amvp_l0_c0_x = 12'sd0;  amvp_l0_c0_y = 12'sd0;
        amvp_l1_c0_x = -12'sd8; amvp_l1_c0_y = 12'sd0;
        ip_mrg_valid = 5'd0;
        run_search();
        if (best_inter_dir !== 2'd1 || best_mv_l1_x !== -12'sd8 || best_mv_l1_y !== 12'sd0 || best_sad !== 22'd0) begin
            $display("FAIL [T2 L1_uni] dir=%0d mv1=(%0d,%0d) sad=%0d", best_inter_dir, best_mv_l1_x, best_mv_l1_y, best_sad);
            err_cnt++;
        end else begin
            $display("PASS [T2 L1_uni] Pred_L1 won with exact MV=(-8,0) SAD=0");
        end

        // =====================================================================
        // TEST 3: True BI Blend + Combined Merge RDO + Catch #2 on 16x16 B-slice
        // orig = (slot0(+8,+4) + slot1(-8,0) + 1) >> 1
        // =====================================================================
        flush_cache();
        for (int y = 0; y < 16; y++)
            for (int x = 0; x < 16; x++)
                orig_ctu[16+y][16+x] = (pat_a(16+x+2, 16+y+1) + pat_b(16+x-2, 16+y) + 1) >> 1;

        amvp_l0_c0_x = 12'sd8;  amvp_l0_c0_y = 12'sd4;
        amvp_l1_c0_x = -12'sd8; amvp_l1_c0_y = 12'sd0;
        mvd_l1_zero_flag = 1'b1; // Exercise mvd_l1_zero BI constrained to amvp_l1_c0
        ip_mrg_valid = mrg_s2_v;
        ip_mrg_dir   = mrg_dir;
        ip_mrg_mv0_x = mrg_l0_x; ip_mrg_mv0_y = mrg_l0_y;
        ip_mrg_mv1_x = mrg_l1_x; ip_mrg_mv1_y = mrg_l1_y;
        run_search();
        if (best_inter_dir !== 2'd2 || best_sad > 22'd16 || !best_merge_valid || best_merge_idx !== 3'd2 || best_merge_sad > 22'd16) begin
            $display("FAIL [T3 BI+Merge] dir=%0d sad=%0d mrg_v=%b mrg_idx=%0d mrg_sad=%0d",
                     best_inter_dir, best_sad, best_merge_valid, best_merge_idx, best_merge_sad);
            err_cnt++;
        end else begin
            $display("PASS [T3 BI+Merge] Pred_BI & Combined Merge idx=%0d won (sad=%0d, mrg_sad=%0d)",
                     best_merge_idx, best_sad, best_merge_sad);
        end

        // =====================================================================
        // TEST 4: Catch #2 Area Scaling Check on 32x32 (<< 4 vs 4-tile sum)
        // Set orig = slot0 + 4 on 32x32 with zero MV -> 4 tiles * (4*16>>2=16) << 4 = 1024
        // =====================================================================
        flush_cache();
        for (int y = 0; y < 32; y++)
            for (int x = 0; x < 32; x++)
                orig_ctu[y][x] = (ref_luma[0][y][x] + 10'd4 > 10'd1023) ? 10'd1023 : (ref_luma[0][y][x] + 10'd4);

        cu_x = 'd0; cu_y = 'd0; cu_size_log2 = 3'd5; // 32x32
        slice_is_b = 1'b0; mvd_l1_zero_flag = 1'b0;
        ref_slot_in = 3'd0;
        amvp_l0_c0_x = 12'sd0; amvp_l0_c0_y = 12'sd0;
        // Feed 1 valid zero-MV Merge candidate at idx 0
        ip_mrg_valid = 5'b00001;
        ip_mrg_dir   = 10'd0;
        ip_mrg_mv0_x = {MV_QP_W*5{1'b0}};
        ip_mrg_mv0_y = {MV_QP_W*5{1'b0}};
        ip_mrg_mv1_x = {MV_QP_W*5{1'b0}};
        ip_mrg_mv1_y = {MV_QP_W*5{1'b0}};
        run_search();
        if (best_sad !== 22'd1024 || !best_merge_valid || best_merge_sad !== 22'd1024 || best_merge_idx !== 3'd0) begin
            $display("FAIL [T4 Catch2_32x32] expected sad=1024, got best_sad=%0d mrg_v=%b mrg_idx=%0d mrg_sad=%0d",
                     best_sad, best_merge_valid, best_merge_idx, best_merge_sad);
            err_cnt++;
        end else begin
            $display("PASS [T4 Catch2_32x32] Normalized 32x32 AMVP SAD=%0d, Merge SAD=%0d (exact 16x area scaling)",
                     best_sad, best_merge_sad);
        end

        // =====================================================================
        // TEST 5: IEEE-1800 Sensitivity Regression (equal_motion MV change with
        // constant nbr_inter / nbr_pred_l0 masks: A1, B1, B2 all valid L0)
        // =====================================================================
        @(negedge clk);
        mvp_slice_b  = 1'b1;
        mvp_same_poc = 1'b1;
        nbr_inter    = 5'b10101; // A1(0), B1(2), B2(4) valid
        nbr_pred_l0  = 5'b10101;
        nbr_pred_l1  = 5'b00000;
        nbr_mv0_x    = {MV_QP_W*5{1'b0}};
        nbr_mv0_y    = {MV_QP_W*5{1'b0}};
        nbr_mv1_x    = {MV_QP_W*5{1'b0}};
        nbr_mv1_y    = {MV_QP_W*5{1'b0}};
        // Cycle 1: A1=(0,0), B1=(-48,-3), B2=(-45,14) -> all 3 kept
        nbr_mv0_x[0*MV_QP_W +: MV_QP_W] =  12'sd0;   nbr_mv0_y[0*MV_QP_W +: MV_QP_W] =  12'sd0;
        nbr_mv0_x[2*MV_QP_W +: MV_QP_W] = -12'sd48;  nbr_mv0_y[2*MV_QP_W +: MV_QP_W] = -12'sd3;
        nbr_mv0_x[4*MV_QP_W +: MV_QP_W] = -12'sd45;  nbr_mv0_y[4*MV_QP_W +: MV_QP_W] =  12'sd14;
        mvp_valid_in = 1'b1;
        @(posedge clk);
        // Cycle 2: Keep nbr_inter/nbr_pred_l0 UNCHANGED; only update A1=(-48,-3) == B1
        @(negedge clk);
        nbr_mv0_x[0*MV_QP_W +: MV_QP_W] = -12'sd48;  nbr_mv0_y[0*MV_QP_W +: MV_QP_W] = -12'sd3;
        mvp_valid_in = 1'b1;
        @(posedge clk);
        @(negedge clk);
        mvp_valid_in = 1'b0;
        @(posedge clk); // Stage 2 output for Cycle 2 now registered
        #1;
        if (!mvp_s2_valid || (mrg_s2_v[2:0] !== 3'b111) ||
            ($signed(mrg_l0_x[0*MV_QP_W +: MV_QP_W]) !== -12'sd48) ||
            ($signed(mrg_l0_y[0*MV_QP_W +: MV_QP_W]) !== -12'sd3)  ||
            ($signed(mrg_l0_x[1*MV_QP_W +: MV_QP_W]) !== -12'sd45) ||
            ($signed(mrg_l0_y[1*MV_QP_W +: MV_QP_W]) !==  12'sd14) ||
            ($signed(mrg_l0_x[2*MV_QP_W +: MV_QP_W]) !==  12'sd0)  ||
            ($signed(mrg_l0_y[2*MV_QP_W +: MV_QP_W]) !==  12'sd0)  ||
            (mrg_dir[2*2 +: 2] !== 2'd2)) begin
            $display("FAIL [T5 same_avail_mv_change] v=%b s2_v=%b idx0=(%0d,%0d) idx1=(%0d,%0d) idx2=(%0d,%0d) dir2=%0d",
                     mvp_s2_valid, mrg_s2_v,
                     $signed(mrg_l0_x[0*MV_QP_W +: MV_QP_W]), $signed(mrg_l0_y[0*MV_QP_W +: MV_QP_W]),
                     $signed(mrg_l0_x[1*MV_QP_W +: MV_QP_W]), $signed(mrg_l0_y[1*MV_QP_W +: MV_QP_W]),
                     $signed(mrg_l0_x[2*MV_QP_W +: MV_QP_W]), $signed(mrg_l0_y[2*MV_QP_W +: MV_QP_W]),
                     mrg_dir[2*2 +: 2]);
            err_cnt++;
        end else begin
            $display("PASS [T5 same_avail_mv_change] B1 pruned cleanly when A1 MV changed to match B1");
        end

        // =====================================================================
        // TEST 6 (Phase 4D.2): Full 64x64 Inter ME (16-tile TZ + 4-tile FME + Merge)
        // Set orig = slot0 +/- 4 (checkerboard residual) on 64x64 -> exact SAD = 4096 at MV=(0,0)
        // =====================================================================
        flush_cache();
        for (int y = 0; y < 64; y++)
            for (int x = 0; x < 64; x++)
                orig_ctu[y][x] = ((x[0] ^ y[0]) != 1'b0) ? (ref_luma[0][y][x] - 10'd4)
                                                         : (ref_luma[0][y][x] + 10'd4);

        cu_x = 'd0; cu_y = 'd0; cu_size_log2 = 3'd6; // 64x64
        slice_is_b = 1'b0; mvd_l1_zero_flag = 1'b0;
        ref_slot_in = 3'd0;
        amvp_l0_c0_x = 12'sd0; amvp_l0_c0_y = 12'sd0;
        lambda_motion_q8 = 18'd32768; // Penalize sub-pel MVD so zero-MV area scaling (4096) wins cleanly
        ip_mrg_valid = 5'b00001;
        ip_mrg_dir   = 10'd0;
        ip_mrg_mv0_x = {MV_QP_W*5{1'b0}};
        ip_mrg_mv0_y = {MV_QP_W*5{1'b0}};
        ip_mrg_mv1_x = {MV_QP_W*5{1'b0}};
        ip_mrg_mv1_y = {MV_QP_W*5{1'b0}};
        run_search(80000);
        lambda_motion_q8 = 18'd1024;
        if (best_sad !== 22'd4096 || !best_merge_valid || best_merge_sad !== 22'd4096 || best_merge_idx !== 3'd0 ||
            best_mv_x !== 12'sd0 || best_mv_y !== 12'sd0) begin
            $display("FAIL [T6 64x64_ME] expected sad=4096 mv=(0,0), got sad=%0d mrg_v=%b mrg_idx=%0d mrg_sad=%0d mv=(%0d,%0d)",
                     best_sad, best_merge_valid, best_merge_idx, best_merge_sad, best_mv_x, best_mv_y);
            err_cnt++;
        end else begin
            $display("PASS [T6 64x64_ME] 64x64 AMVP SAD=%0d, Merge SAD=%0d, MV=(%0d,%0d) verified",
                     best_sad, best_merge_sad, best_mv_x, best_mv_y);
        end

        if (err_cnt == 0) begin
            $display("=== tb_phase2_inter_rdo: ALL TESTS PASSED (0 errors) ===");
        end else begin
            $display("=== tb_phase2_inter_rdo: FAILED (%0d errors) ===", err_cnt);
        end
        $finish;
    end

endmodule
