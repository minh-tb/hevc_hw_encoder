//=============================================================================
// tb_bottom_up_rdo.sv
// Phase 4C Unit Testbench:
//   1. ctu_partitioner: bitmap-guided mixed-depth tree (32x32 + 16x16 + 8x8)
//   2. ctu_partitioner: 176x144 non-64-aligned OOB border CTU (2,2) auto-split
//   3. ctu_partitioner: 64x64 leaf (ctu_split_tree=0) & legacy tree_mode_en=0
//   4. mode_decision: live lambda in S_IDLE, depth-0 64x64 Skip, 1-cycle split bypass
//   5. inter_pred_top: merge_only_en=1 skips TZ/AMVP & fills mrg_cand_sad_flat
//   6. tz_search: pipelined cand_rate_cost_r zero-latency verification
//=============================================================================

`timescale 1ns/1ps
`include "parameter_pkg.vh"

module tb_bottom_up_rdo;

    logic clk;
    logic rst_n;

    initial begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end

    initial begin
        #2000000;
        $display("[FATAL] Timeout in tb_bottom_up_rdo!");
        $finish(2);
    end

    int err_cnt;

    // -------------------------------------------------------------------------
    // DUT 1A: ctu_partitioner (128x128)
    // -------------------------------------------------------------------------
    logic       p1_ctu_valid, p1_ctu_ready, p1_ctu_accepted, p1_ctu_is_last;
    logic [5:0] p1_ctu_x, p1_ctu_y;
    logic       p1_cu_valid, p1_cu_ready, p1_cu_last_in_ctu, p1_cu_last_ctu;
    logic [5:0] p1_cu_x, p1_cu_y;
    logic [6:0] p1_cu_size;
    logic [1:0] p1_cu_depth;
    logic       p1_split_valid, p1_split_flag, p1_split_ready;
    logic       p1_tree_mode_en, p1_cu_tree_split;
    logic [20:0] p1_split_tree;

    ctu_partitioner #(
        .FRAME_WIDTH (128),
        .FRAME_HEIGHT(128)
    ) u_part_128 (
        .clk              (clk),
        .rst_n            (rst_n),
        .ctu_valid        (p1_ctu_valid),
        .ctu_ready        (p1_ctu_ready),
        .ctu_accepted     (p1_ctu_accepted),
        .ctu_is_last      (p1_ctu_is_last),
        .ctu_x            (p1_ctu_x),
        .ctu_y            (p1_ctu_y),
        .cu_valid         (p1_cu_valid),
        .cu_ready         (p1_cu_ready),
        .cu_x             (p1_cu_x),
        .cu_y             (p1_cu_y),
        .cu_size          (p1_cu_size),
        .cu_depth         (p1_cu_depth),
        .cu_is_last_in_ctu(p1_cu_last_in_ctu),
        .cu_is_last_ctu   (p1_cu_last_ctu),
        .split_valid      (p1_split_valid),
        .split_flag       (p1_split_flag),
        .split_ready      (p1_split_ready),
        .tree_mode_en     (p1_tree_mode_en),
        .ctu_split_tree   (p1_split_tree),
        .cu_tree_split    (p1_cu_tree_split)
    );

    // -------------------------------------------------------------------------
    // DUT 1B: ctu_partitioner (176x144 non-64-aligned)
    // -------------------------------------------------------------------------
    logic       p2_ctu_valid, p2_ctu_ready, p2_ctu_accepted, p2_ctu_is_last;
    logic [5:0] p2_ctu_x, p2_ctu_y;
    logic       p2_cu_valid, p2_cu_ready, p2_cu_last_in_ctu, p2_cu_last_ctu;
    logic [5:0] p2_cu_x, p2_cu_y;
    logic [6:0] p2_cu_size;
    logic [1:0] p2_cu_depth;
    logic       p2_split_valid, p2_split_flag, p2_split_ready;
    logic       p2_tree_mode_en, p2_cu_tree_split;
    logic [20:0] p2_split_tree;

    ctu_partitioner #(
        .FRAME_WIDTH (176),
        .FRAME_HEIGHT(144)
    ) u_part_176 (
        .clk              (clk),
        .rst_n            (rst_n),
        .ctu_valid        (p2_ctu_valid),
        .ctu_ready        (p2_ctu_ready),
        .ctu_accepted     (p2_ctu_accepted),
        .ctu_is_last      (p2_ctu_is_last),
        .ctu_x            (p2_ctu_x),
        .ctu_y            (p2_ctu_y),
        .cu_valid         (p2_cu_valid),
        .cu_ready         (p2_cu_ready),
        .cu_x             (p2_cu_x),
        .cu_y             (p2_cu_y),
        .cu_size          (p2_cu_size),
        .cu_depth         (p2_cu_depth),
        .cu_is_last_in_ctu(p2_cu_last_in_ctu),
        .cu_is_last_ctu   (p2_cu_last_ctu),
        .split_valid      (p2_split_valid),
        .split_flag       (p2_split_flag),
        .split_ready      (p2_split_ready),
        .tree_mode_en     (p2_tree_mode_en),
        .ctu_split_tree   (p2_split_tree),
        .cu_tree_split    (p2_cu_tree_split)
    );

    // -------------------------------------------------------------------------
    // DUT 2: mode_decision
    // -------------------------------------------------------------------------
    logic        md_split_valid, md_split_flag, md_split_ready;
    logic        md_pu_valid;
    logic [6:0]  md_pu_size;
    logic [1:0]  md_pu_depth, md_slice_type;
    logic [5:0]  md_qp;
    logic [9:0]  md_poc;
    logic        md_intra_cost_valid;
    logic [31:0] md_intra_rd_cost;
    logic [5:0]  md_intra_best_mode;
    logic        md_inter_cost_valid;
    logic [31:0] md_inter_rd_cost;
    logic        md_eval_intra_start, md_eval_inter_start;
    logic        md_mode_valid;
    logic [31:0] md_best_rd_cost;
    logic        md_best_is_intra, md_best_merge_flag, md_best_skip_flag;
    logic [5:0]  md_best_intra_mode;
    logic signed [11:0] md_best_mv_x, md_best_mv_y;
    logic [2:0]  md_best_merge_idx;
    logic [17:0] md_lambda_motion_q8;
    logic [27:0] md_lambda_mode_q8;
    logic        md_tree_mode_en, md_tree_split_flag, md_cu64_skip_en;
    logic [2:0]  md_cu64_merge_idx;

    mode_decision u_md (
        .clk                 (clk),
        .rst_n               (rst_n),
        .split_valid         (md_split_valid),
        .split_flag          (md_split_flag),
        .split_ready         (md_split_ready),
        .pu_valid            (md_pu_valid),
        .pu_size             (md_pu_size),
        .pu_depth            (md_pu_depth),
        .slice_type          (md_slice_type),
        .qp                  (md_qp),
        .poc                 (md_poc),
        .intra_cost_valid    (md_intra_cost_valid),
        .intra_rd_cost       (md_intra_rd_cost),
        .intra_best_mode     (md_intra_best_mode),
        .mpm_cand0           (6'd0),
        .mpm_cand1           (6'd1),
        .mpm_cand2           (6'd26),
        .inter_cost_valid    (md_inter_cost_valid),
        .inter_rd_cost       (md_inter_rd_cost),
        .inter_best_mv_x     (12'sd0),
        .inter_best_mv_y     (12'sd0),
        .merge_cand_valid    (5'b00011),
        .merge_cand_mv_x_flat(60'd0),
        .merge_cand_mv_y_flat(60'd0),
        .mc_merge_valid      (1'b0),
        .mc_merge_idx_in     (3'd0),
        .mc_merge_sad_in     (32'd0),
        .inter_subpu_active  (1'b0),
        .rate_cost_valid     (1'b0),
        .est_bit_rate        (32'd0),
        .eval_intra_start    (md_eval_intra_start),
        .eval_inter_start    (md_eval_inter_start),
        .mode_valid          (md_mode_valid),
        .best_rd_cost        (md_best_rd_cost),
        .best_is_intra       (md_best_is_intra),
        .best_intra_mode     (md_best_intra_mode),
        .best_inter_mv_x     (md_best_mv_x),
        .best_inter_mv_y     (md_best_mv_y),
        .best_merge_flag     (md_best_merge_flag),
        .best_merge_idx      (md_best_merge_idx),
        .best_skip_flag      (md_best_skip_flag),
        .lambda_motion_q8_out(md_lambda_motion_q8),
        .tree_mode_en        (md_tree_mode_en),
        .tree_split_flag     (md_tree_split_flag),
        .cu64_skip_en_in     (md_cu64_skip_en),
        .cu64_merge_idx_in   (md_cu64_merge_idx),
        .lambda_mode_q8_out  (md_lambda_mode_q8)
    );

    // -------------------------------------------------------------------------
    // DUT 3: inter_pred_top (64x64 frame with simple shifted synthetic ref frame)
    // -------------------------------------------------------------------------
    logic        ip_search_start, ip_search_ready, ip_search_done;
    logic [11:0] ip_cu_x, ip_cu_y;
    logic [2:0]  ip_cu_size_log2;
    logic        ip_merge_only_en, ip_tz_only_en;
    logic [4:0]  ip_merge_valid_s2;
    logic [9:0]  ip_merge_dir_s2;
    logic [59:0] ip_merge_mv0_x, ip_merge_mv0_y, ip_merge_mv1_x, ip_merge_mv1_y;
    logic [19:0] ip_best_amvp_cost, ip_best_merge_cost, ip_best_merge_sad, ip_best_sad;
    logic [1:0]  ip_best_inter_dir;
    logic signed [11:0] ip_best_mv_x, ip_best_mv_y, ip_best_mv_l1_x, ip_best_mv_l1_y;
    logic        ip_best_mvp_l0, ip_best_mvp_l1, ip_best_merge_valid;
    logic [2:0]  ip_best_merge_idx;
    logic [99:0] ip_mrg_cand_sad_flat;
    logic [9:0]  ip_orig_rd_addr;
    logic [39:0] ip_orig_rd_data;
    logic        ip_arvalid, ip_arready, ip_rvalid, ip_rready, ip_rlast;
    logic [32:0] ip_araddr;
    logic [7:0]  ip_arlen;
    logic [2:0]  ip_arsize;
    logic [1:0]  ip_arburst;
    logic [255:0] ip_rdata;

    inter_pred_top #(
        .FRAME_W_Y(64),
        .FRAME_H_Y(64),
        .FRAME_W_C(32),
        .FRAME_H_C(32)
    ) u_inter (
        .clk                  (clk),
        .rst_n                (rst_n),
        .cache_invalidate     (1'b0),
        .ref_slot_in          (3'd0),
        .ref_slot_l1          (3'd0),
        .inter_pred_idc       (2'd0),
        .search_start         (ip_search_start),
        .search_ready         (ip_search_ready),
        .cu_orig_flat         (160'd0),
        .cu_x                 (ip_cu_x),
        .cu_y                 (ip_cu_y),
        .mvp_x                (10'sd0),
        .mvp_y                (10'sd0),
        .search_done          (ip_search_done),
        .best_mv_x            (ip_best_mv_x),
        .best_mv_y            (ip_best_mv_y),
        .best_sad             (ip_best_sad),
        .best_inter_dir       (ip_best_inter_dir),
        .best_mv_l1_x         (ip_best_mv_l1_x),
        .best_mv_l1_y         (ip_best_mv_l1_y),
        .best_mvp_flag_l0     (ip_best_mvp_l0),
        .best_mvp_flag_l1     (ip_best_mvp_l1),
        .cu_size_log2         (ip_cu_size_log2),
        .mvp_x_qp             (12'sd0),
        .mvp_y_qp             (12'sd0),
        .lambda_motion_q8     (18'd1093),
        .rt_fast_mode         (1'b0),
        .orig_me_rd_addr      (ip_orig_rd_addr),
        .orig_me_rd_data      (ip_orig_rd_data),
        .slice_is_b           (1'b0),
        .mvd_l1_zero_flag     (1'b0),
        .amvp_l0_c0_x         (12'sd0), .amvp_l0_c0_y(12'sd0),
        .amvp_l0_c1_x         (12'sd0), .amvp_l0_c1_y(12'sd0),
        .amvp_l1_c0_x         (12'sd0), .amvp_l1_c0_y(12'sd0),
        .amvp_l1_c1_x         (12'sd0), .amvp_l1_c1_y(12'sd0),
        .pu_rect_en           (1'b0),
        .pu_grid_w            (3'd4),
        .pu_grid_h            (3'd4),
        .pu_stride_8          (1'b0),
        .best_amvp_cost       (ip_best_amvp_cost),
        .best_merge_cost      (ip_best_merge_cost),
        .merge_only_en        (ip_merge_only_en),
        .tz_only_en           (ip_tz_only_en),
        .mrg_cand_sad_flat    (ip_mrg_cand_sad_flat),
        .merge_valid_s2_in    (ip_merge_valid_s2),
        .merge_dir_s2_flat    (ip_merge_dir_s2),
        .merge_mv_l0_x_s2_flat(ip_merge_mv0_x),
        .merge_mv_l0_y_s2_flat(ip_merge_mv0_y),
        .merge_mv_l1_x_s2_flat(ip_merge_mv1_x),
        .merge_mv_l1_y_s2_flat(ip_merge_mv1_y),
        .best_merge_valid     (ip_best_merge_valid),
        .best_merge_idx       (ip_best_merge_idx),
        .best_merge_sad       (ip_best_merge_sad),
        .mc_start             (1'b0),
        .mc_ready             (),
        .mc_mv_x              (12'sd0), .mc_mv_y(12'sd0),
        .mc_mv_l1_x           (12'sd0), .mc_mv_l1_y(12'sd0),
        .mc_done              (),
        .mc_pred_y_flat       (),
        .mc_pred_cb_flat      (),
        .mc_pred_cr_flat      (),
        .axi_arvalid          (ip_arvalid),
        .axi_arready          (ip_arready),
        .axi_araddr           (ip_araddr),
        .axi_arlen            (ip_arlen),
        .axi_arsize           (ip_arsize),
        .axi_arburst          (ip_arburst),
        .axi_rvalid           (ip_rvalid),
        .axi_rready           (ip_rready),
        .axi_rdata            (ip_rdata),
        .axi_rlast            (ip_rlast)
    );

    // Reference Luma pattern: R(x,y) = ((x * 7 + y * 13 + 32) & 10'h3FF)
    // Orig Luma pattern (+2, +1 shifted): O(x,y) = R(x+2, y+1) so MV (+2,+1) = (+8,+4) qpel has SAD=0!
    function automatic [9:0] fn_ref_pix(input int x, input int y);
        int cx, cy;
        begin
            cx = (x < 0) ? 0 : (x > 63) ? 63 : x;
            cy = (y < 0) ? 0 : (y > 63) ? 63 : y;
            fn_ref_pix = (cx * 7 + cy * 13 + 32) & 10'h3FF;
        end
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ip_orig_rd_data <= 40'd0;
        end else begin : ip_orig_blk
            int ox0, oy;
            oy  = int'(ip_orig_rd_addr[9:4]);
            ox0 = int'({ip_orig_rd_addr[3:0], 2'b00});
            ip_orig_rd_data <= {
                fn_ref_pix(ox0 + 3 + 2, oy + 1),
                fn_ref_pix(ox0 + 2 + 2, oy + 1),
                fn_ref_pix(ox0 + 1 + 2, oy + 1),
                fn_ref_pix(ox0 + 0 + 2, oy + 1)
            };
        end
    end

    // Behavioural 1-outstanding AXI4 responder for inter_pred_top DPB reads
    typedef enum logic [1:0] { AX_IDLE=2'd0, AX_R=2'd1 } ax_st_t;
    ax_st_t ax_st;
    logic [32:0] ax_addr_r;
    logic [7:0]  ax_beat_r, ax_len_r;
    assign ip_arready = (ax_st == AX_IDLE);

    function automatic [255:0] make_axi_word(input logic [32:0] byte_addr);
        logic [255:0] w;
        int luma_base_idx, p;
        int rx, ry;
        begin
            w = 256'd0;
            // ref_frame_buffer row alignment: align16_x = byte_addr[15:0]... Wait: check byte_addr/2 pixel offset
            // ref_frame_buffer uses slot_off + y * FRAME_W_Y*2 + x_base*2
            luma_base_idx = int'(byte_addr) >> 1;
            for (p = 0; p < 16; p = p + 1) begin
                ry = (luma_base_idx + p) / 64;
                rx = (luma_base_idx + p) % 64;
                w[p*16 +: 10] = fn_ref_pix(rx, ry);
            end
            make_axi_word = w;
        end
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ax_st    <= AX_IDLE;
            ip_rvalid <= 1'b0;
            ip_rlast  <= 1'b0;
            ip_rdata  <= 256'd0;
            ax_addr_r <= 33'd0;
            ax_beat_r <= 8'd0;
            ax_len_r  <= 8'd0;
        end else begin
            case (ax_st)
                AX_IDLE: begin
                    ip_rvalid <= 1'b0;
                    ip_rlast  <= 1'b0;
                    if (ip_arvalid && ip_arready) begin
                        ax_addr_r <= ip_araddr;
                        ax_beat_r <= 8'd0;
                        ax_len_r  <= ip_arlen;
                        ip_rvalid <= 1'b1;
                        ip_rlast  <= (ip_arlen == 8'd0);
                        ip_rdata  <= make_axi_word(ip_araddr);
                        ax_st     <= AX_R;
                    end
                end
                AX_R: begin
                    if (ip_rvalid && ip_rready) begin
                        if (ax_beat_r == ax_len_r) begin
                            ip_rvalid <= 1'b0;
                            ip_rlast  <= 1'b0;
                            ax_st     <= AX_IDLE;
                        end else begin
                            ax_beat_r <= ax_beat_r + 8'd1;
                            ax_addr_r <= ax_addr_r + 33'd32;
                            ip_rdata  <= make_axi_word(ax_addr_r + 33'd32);
                            ip_rlast  <= ((ax_beat_r + 8'd1) == ax_len_r);
                        end
                    end
                end
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // DUT 4: tz_search (pipelined cand_rate_cost_r verification)
    // -------------------------------------------------------------------------
    logic        tz_search_valid, tz_search_ready, tz_ref_req_valid, tz_ref_resp_valid, tz_result_valid;
    logic signed [11:0] tz_ref_req_x, tz_ref_req_y;
    logic [159:0] tz_ref_resp_data, tz_orig_tile_data;
    logic signed [9:0] tz_mvp_x, tz_mvp_y, tz_best_mv_x, tz_best_mv_y;
    logic [19:0] tz_best_sad;
    logic [3:0]  tz_orig_tile_idx;

    tz_search #(
        .PIXEL_WIDTH(10),
        .MV_W       (10),
        .SRCH_RNG   (8),
        .N_STEPS    (6),
        .N_REFINE   (2),
        .BEST_SAD_W (20)
    ) u_tz (
        .clk             (clk),
        .rst_n           (rst_n),
        .search_valid    (tz_search_valid),
        .search_ready    (tz_search_ready),
        .cu_orig_flat    (160'd0),
        .cu_x            (12'd16),
        .cu_y            (12'd16),
        .mvp_x           (tz_mvp_x),
        .mvp_y           (tz_mvp_y),
        .ref_req_valid   (tz_ref_req_valid),
        .ref_req_x       (tz_ref_req_x),
        .ref_req_y       (tz_ref_req_y),
        .ref_req_ready   (1'b1),
        .ref_resp_valid  (tz_ref_resp_valid),
        .ref_resp_data   (tz_ref_resp_data),
        .result_valid    (tz_result_valid),
        .best_mv_x       (tz_best_mv_x),
        .best_mv_y       (tz_best_mv_y),
        .best_sad        (tz_best_sad),
        .cu_size_log2    (3'd3),       // 8x8 -> 4 tiles
        .lambda_motion_q8(18'd8753),   // QP 27
        .mvp_x_qp        (-12'sd12),   // MVP = (-3, +5) integer = (-12, +20) qpel
        .mvp_y_qp        (12'sd20),
        .rt_fast_mode    (1'b1),
        .orig_tile_idx   (tz_orig_tile_idx),
        .orig_tile_data  (tz_orig_tile_data),
        .pu_rect_en      (1'b0),
        .pu_grid_w       (3'd4),
        .pu_grid_h       (3'd4),
        .pu_stride_8     (1'b0)
    );

    // Orig constant = 10'd100. Ref = 10'd100 at MV=(+1,-1), 10'd116 near MV=(-3,+5), else 10'd200.
    // 8x8 at MV=(-3,+5) (MVP): (64*16)>>2 = 256 SAD + 34*2 = 68 rate -> cost = 324.
    // 8x8 at MV=(+1,-1) (mvd_x=16(11b), mvd_y=-24(13b), 24b): 0 SAD + 34*24 = 816 rate -> cost = 816 > 324!
    // So MVP (-3,+5) MUST win cleanly over zero-SAD MV=(+1,-1) via pipelined cand_rate_cost_r!
    assign tz_orig_tile_data = {16{10'd100}};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tz_ref_resp_valid <= 1'b0;
            tz_ref_resp_data  <= 160'd0;
        end else begin
            tz_ref_resp_valid <= tz_ref_req_valid;
            if (tz_ref_req_valid) begin : tz_ref_blk
                int rx, ry;
                logic [9:0] pix;
                rx = int'(tz_ref_req_x);
                ry = int'(tz_ref_req_y);
                if (rx >= 13 && rx <= 17 && ry >= 21 && ry <= 25)
                    pix = 10'd116;
                else if (rx >= 17 && rx <= 21 && ry >= 15 && ry <= 19)
                    pix = 10'd100;
                else
                    pix = 10'd200;
                tz_ref_resp_data <= {16{pix}};
            end
        end
    end

    // -------------------------------------------------------------------------
    // Helpers for partitioner runs
    // -------------------------------------------------------------------------
    typedef struct {
        int x;
        int y;
        int size;
        int depth;
        int last;
    } cu_rec_t;

    cu_rec_t cap_q [$];

    task automatic run_p1_tree(input logic [20:0] tree, input logic tree_en, input logic use_legacy_split);
        int safety;
        begin
            cap_q.delete();
            p1_tree_mode_en = tree_en;
            p1_split_tree   = tree;
            p1_ctu_x        = 6'd0;
            p1_ctu_y        = 6'd0;
            p1_ctu_is_last  = 1'b1;
            p1_cu_ready     = 1'b1;
            wait (p1_ctu_ready == 1'b1);
            @(negedge clk);
            p1_ctu_valid    = 1'b1;
            @(negedge clk);
            p1_ctu_valid    = 1'b0;

            safety = 0;
            while (!p1_ctu_ready && safety < 500) begin
                if (p1_cu_valid) begin
                    @(negedge clk);
                    p1_split_valid = 1'b1;
                    if (!tree_en && use_legacy_split) begin
                        // Legacy test: split d0 (0,0,64) & q0 (0,0,32); keep others leaves
                        if (p1_cu_depth == 2'd0) p1_split_flag = 1'b1;
                        else if (p1_cu_depth == 2'd1 && p1_cu_x == 6'd0 && p1_cu_y == 6'd0) p1_split_flag = 1'b1;
                        else p1_split_flag = 1'b0;
                    end else begin
                        p1_split_flag = tree_en ? p1_cu_tree_split : 1'b0;
                    end
                    @(posedge clk);
                    if (p1_split_ready) begin
                        // Decide leaf on split_ready
                    end
                    wait (p1_split_ready == 1'b1);
                    if (!(tree_en ? p1_cu_tree_split : p1_split_flag) || (p1_cu_depth == 2'd3)) begin
                        cu_rec_t rec;
                        rec.x     = int'(p1_cu_x);
                        rec.y     = int'(p1_cu_y);
                        rec.size  = int'(p1_cu_size);
                        rec.depth = int'(p1_cu_depth);
                        rec.last  = int'(p1_cu_last_in_ctu);
                        cap_q.push_back(rec);
                    end
                    @(negedge clk);
                    p1_split_valid = 1'b0;
                end else begin
                    @(posedge clk);
                end
                safety++;
            end
            if (safety >= 500) begin
                $display("[FAIL] run_p1_tree timeout!");
                err_cnt++;
            end
            @(posedge clk);
        end
    endtask

    task automatic run_p2_oob_tree(input logic [20:0] tree, input logic [5:0] cx, input logic [5:0] cy);
        int safety;
        begin
            cap_q.delete();
            p2_tree_mode_en = 1'b1;
            p2_split_tree   = tree;
            p2_ctu_x        = cx;
            p2_ctu_y        = cy;
            p2_ctu_is_last  = 1'b1;
            p2_cu_ready     = 1'b1;
            wait (p2_ctu_ready == 1'b1);
            @(negedge clk);
            p2_ctu_valid    = 1'b1;
            @(negedge clk);
            p2_ctu_valid    = 1'b0;

            safety = 0;
            while (!p2_ctu_ready && safety < 500) begin
                if (p2_cu_valid) begin
                    @(negedge clk);
                    p2_split_valid = 1'b1;
                    p2_split_flag  = p2_cu_tree_split;
                    wait (p2_split_ready == 1'b1);
                    if (!p2_cu_tree_split || (p2_cu_depth == 2'd3)) begin
                        cu_rec_t rec;
                        rec.x     = int'(p2_cu_x);
                        rec.y     = int'(p2_cu_y);
                        rec.size  = int'(p2_cu_size);
                        rec.depth = int'(p2_cu_depth);
                        rec.last  = int'(p2_cu_last_in_ctu);
                        cap_q.push_back(rec);
                    end
                    @(negedge clk);
                    p2_split_valid = 1'b0;
                end else begin
                    @(posedge clk);
                end
                safety++;
            end
            if (safety >= 500) begin
                $display("[FAIL] run_p2_oob_tree timeout!");
                err_cnt++;
            end
            @(posedge clk);
        end
    endtask

    task automatic check_leaf(input int idx, input int ex, input int ey, input int esize, input int edepth, input int elast);
        if (idx >= cap_q.size()) begin
            $display("[FAIL] Missing expected leaf idx=%0d (%0d,%0d,%0d)", idx, ex, ey, esize);
            err_cnt++;
        end else if (cap_q[idx].x != ex || cap_q[idx].y != ey || cap_q[idx].size != esize ||
                     cap_q[idx].depth != edepth || cap_q[idx].last != elast) begin
            $display("[FAIL] Leaf[%0d] got (%0d,%0d,sz=%0d,d=%0d,last=%0d) expected (%0d,%0d,sz=%0d,d=%0d,last=%0d)",
                     idx, cap_q[idx].x, cap_q[idx].y, cap_q[idx].size, cap_q[idx].depth, cap_q[idx].last,
                     ex, ey, esize, edepth, elast);
            err_cnt++;
        end
    endtask

    // -------------------------------------------------------------------------
    // Main test sequence
    // -------------------------------------------------------------------------
    initial begin
        err_cnt = 0;
        rst_n = 1'b0;
        p1_ctu_valid = 1'b0; p1_ctu_is_last = 1'b0; p1_ctu_x = 0; p1_ctu_y = 0;
        p1_cu_ready = 1'b1; p1_split_valid = 1'b0; p1_split_flag = 1'b0;
        p1_tree_mode_en = 1'b0; p1_split_tree = 21'd0;

        p2_ctu_valid = 1'b0; p2_ctu_is_last = 1'b0; p2_ctu_x = 0; p2_ctu_y = 0;
        p2_cu_ready = 1'b1; p2_split_valid = 1'b0; p2_split_flag = 1'b0;
        p2_tree_mode_en = 1'b0; p2_split_tree = 21'd0;

        md_split_ready = 1'b0; md_pu_valid = 1'b0; md_pu_size = 7'd32; md_pu_depth = 2'd1;
        md_slice_type = 2'd0; md_qp = 6'd27; md_poc = 10'd1;
        md_intra_cost_valid = 1'b0; md_intra_rd_cost = 32'd0; md_intra_best_mode = 6'd0;
        md_inter_cost_valid = 1'b0; md_inter_rd_cost = 32'd0;
        md_tree_mode_en = 1'b0; md_tree_split_flag = 1'b0; md_cu64_skip_en = 1'b0; md_cu64_merge_idx = 3'd0;

        ip_search_start = 1'b0; ip_cu_x = 12'd0; ip_cu_y = 12'd0; ip_cu_size_log2 = 3'd5;
        ip_merge_only_en = 1'b0; ip_tz_only_en = 1'b0; ip_merge_valid_s2 = 5'd0; ip_merge_dir_s2 = 10'd0;
        ip_merge_mv0_x = 60'd0; ip_merge_mv0_y = 60'd0; ip_merge_mv1_x = 60'd0; ip_merge_mv1_y = 60'd0;

        tz_search_valid = 1'b0; tz_mvp_x = -10'sd3; tz_mvp_y = 10'sd5;

        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (3) @(posedge clk);

        // =====================================================================
        // TEST 1: ctu_partitioner bitmap-guided mixed-depth tree
        //   node 0 (64x64)=1;
        //   q0(1)=0 (32x32 leaf at 0,0);
        //   q1(2)=1 -> s0(9)=0 (16x16 @ 32,0), s1(10)=1 (4x 8x8 @ 48,0),
        //              s2(11)=0 (16x16 @ 32,16), s3(12)=0 (16x16 @ 48,16);
        //   q2(3)=0 (32x32 leaf @ 0,32); q3(4)=0 (32x32 leaf @ 32,32)
        // =====================================================================
        begin : t1_blk
            logic [20:0] tree1;
            int e0;
            e0 = err_cnt;
            tree1 = 21'd0;
            tree1[0]  = 1'b1; // split 64x64
            tree1[2]  = 1'b1; // split q1 (32,0)
            tree1[10] = 1'b1; // split s1 (48,0) inside q1
            run_p1_tree(tree1, 1'b1, 1'b0);
            if (cap_q.size() != 10) begin
                $display("[FAIL] Test 1 expected 10 leaves, got %0d", cap_q.size());
                err_cnt++;
            end else begin
                check_leaf(0,  0,  0, 32, 1, 0);
                check_leaf(1, 32,  0, 16, 2, 0);
                check_leaf(2, 48,  0,  8, 3, 0);
                check_leaf(3, 56,  0,  8, 3, 0);
                check_leaf(4, 48,  8,  8, 3, 0);
                check_leaf(5, 56,  8,  8, 3, 0);
                check_leaf(6, 32, 16, 16, 2, 0);
                check_leaf(7, 48, 16, 16, 2, 0);
                check_leaf(8,  0, 32, 32, 1, 0);
                check_leaf(9, 32, 32, 32, 1, 1);
            end
            if (err_cnt == e0) $display("[PASS] Test 1: ctu_partitioner bitmap-guided mixed-depth Z-scan tree");
        end

        // =====================================================================
        // TEST 2: ctu_partitioner 176x144 OOB CTU (2,2) (48x16 active) Clause 7.3.8.4
        //   node 5 (0,0,16)=1 -> 4x 8x8; node 6 (16,0,16)=0; node 9 (32,0,16)=0
        // =====================================================================
        begin : t2_blk
            logic [20:0] tree2;
            int e0;
            e0 = err_cnt;
            tree2 = 21'd0;
            tree2[5] = 1'b1; // Even with tree2[0]=0, tree2[1]=0, tree2[2]=0, OOB auto-splits!
            run_p2_oob_tree(tree2, 6'd2, 6'd2);
            if (cap_q.size() != 6) begin
                $display("[FAIL] Test 2 expected 6 leaves for 48x16 OOB corner CTU, got %0d", cap_q.size());
                err_cnt++;
            end else begin
                check_leaf(0,  0, 0,  8, 3, 0);
                check_leaf(1,  8, 0,  8, 3, 0);
                check_leaf(2,  0, 8,  8, 3, 0);
                check_leaf(3,  8, 8,  8, 3, 0);
                check_leaf(4, 16, 0, 16, 2, 0);
                check_leaf(5, 32, 0, 16, 2, 1);
            end
            if (err_cnt == e0) $display("[PASS] Test 2: ctu_partitioner 176x144 Clause 7.3.8.4 OOB auto-split");
        end

        // =====================================================================
        // TEST 3: ctu_partitioner 64x64 leaf (tree=0) & legacy tree_mode_en=0
        // =====================================================================
        begin : t3_blk
            int e0;
            e0 = err_cnt;
            run_p1_tree(21'd0, 1'b1, 1'b0);
            if (cap_q.size() != 1) begin
                $display("[FAIL] Test 3A expected 1 64x64 leaf, got %0d", cap_q.size());
                err_cnt++;
            end else begin
                check_leaf(0, 0, 0, 64, 0, 1);
            end
            run_p1_tree(21'd0, 1'b0, 1'b1);
            if (cap_q.size() != 7) begin
                $display("[FAIL] Test 3B legacy mode expected 7 leaves (4x16 + 3x32), got %0d", cap_q.size());
                err_cnt++;
            end else begin
                check_leaf(0,  0,  0, 16, 2, 0);
                check_leaf(6, 32, 32, 32, 1, 1);
            end
            if (err_cnt == e0) $display("[PASS] Test 3: 64x64 leaf & legacy tree_mode_en=0 backward compat");
        end

        // =====================================================================
        // TEST 4: mode_decision live lambda, depth-0 64x64 Skip, 1-cycle split bypass
        // =====================================================================
        begin : t4_blk
            int e0, eval_saw_start;
            e0 = err_cnt;
            @(negedge clk); md_qp = 6'd22; #1;
            if (md_lambda_motion_q8 !== 18'd4914 || md_lambda_mode_q8 !== 28'd94130) begin
                $display("[FAIL] Test 4A live lambda QP 22 got mot=%0d mode=%0d", md_lambda_motion_q8, md_lambda_mode_q8);
                err_cnt++;
            end
            @(negedge clk); md_qp = 6'd37; #1;
            if (md_lambda_motion_q8 !== 18'd27793 || md_lambda_mode_q8 !== 28'd3012160) begin
                $display("[FAIL] Test 4B live lambda QP 37 got mot=%0d mode=%0d", md_lambda_motion_q8, md_lambda_mode_q8);
                err_cnt++;
            end

            // 4C: Depth 0 with cu64_skip_en_in=1, cu64_merge_idx_in=3
            md_qp = 6'd27;
            md_pu_size = 7'd64; md_pu_depth = 2'd0;
            md_cu64_skip_en = 1'b1; md_cu64_merge_idx = 3'd3;
            md_tree_mode_en = 1'b1; md_tree_split_flag = 1'b0;
            @(negedge clk); md_pu_valid = 1'b1;
            @(negedge clk); md_pu_valid = 1'b0;
            md_split_ready = 1'b1;
            wait (md_mode_valid == 1'b1);
            if (md_split_flag !== 1'b0 || md_best_skip_flag !== 1'b1 || md_best_merge_flag !== 1'b1 ||
                md_best_merge_idx !== 3'd3 || md_best_is_intra !== 1'b0) begin
                $display("[FAIL] Test 4C 64x64 Skip mismatch split=%b skip=%b mrg=%b idx=%0d intra=%b",
                         md_split_flag, md_best_skip_flag, md_best_merge_flag, md_best_merge_idx, md_best_is_intra);
                err_cnt++;
            end
            @(posedge clk); md_split_ready = 1'b0; @(posedge clk);

            // 4D: Depth 1 with tree_mode_en=1, tree_split_flag=1 -> NO eval_intra/inter_start!
            md_cu64_skip_en = 1'b0;
            md_pu_size = 7'd32; md_pu_depth = 2'd1;
            md_tree_mode_en = 1'b1; md_tree_split_flag = 1'b1;
            eval_saw_start = 0;
            @(negedge clk); md_pu_valid = 1'b1;
            @(negedge clk); md_pu_valid = 1'b0;
            md_split_ready = 1'b1;
            while (!md_mode_valid) begin
                if (md_eval_intra_start || md_eval_inter_start) eval_saw_start = 1;
                @(posedge clk);
            end
            if (eval_saw_start || md_split_flag !== 1'b1) begin
                $display("[FAIL] Test 4D 1-cycle split bypass failed eval_saw=%0d split=%b", eval_saw_start, md_split_flag);
                err_cnt++;
            end
            @(posedge clk); md_split_ready = 1'b0; @(posedge clk);

            // 4E: Depth 1 with tree_mode_en=1, tree_split_flag=0 -> forces leaf even on huge cost!
            md_tree_split_flag = 1'b0;
            md_slice_type = 2'd2; // I-slice for fast intra-only eval
            @(negedge clk); md_pu_valid = 1'b1;
            @(negedge clk); md_pu_valid = 1'b0;
            wait (md_eval_intra_start == 1'b1);
            @(negedge clk); md_intra_cost_valid = 1'b1; md_intra_rd_cost = 32'd500000;
            @(negedge clk); md_intra_cost_valid = 1'b0;
            md_split_ready = 1'b1;
            wait (md_mode_valid == 1'b1);
            if (md_split_flag !== 1'b0) begin
                $display("[FAIL] Test 4E tree_split_flag=0 did not force leaf on high RD cost!");
                err_cnt++;
            end
            @(posedge clk); md_split_ready = 1'b0; @(posedge clk);
            if (err_cnt == e0) $display("[PASS] Test 4: mode_decision live lambda, depth-0 skip & 1-cycle bypass");
        end

        // =====================================================================
        // TEST 5: inter_pred_top merge_only_en=1 skips TZ/AMVP & fills mrg_cand_sad_flat
        // =====================================================================
        begin : t5_blk
            int e0, cyc_mrg;
            e0 = err_cnt;
            ip_cu_x = 12'd0; ip_cu_y = 12'd0; ip_cu_size_log2 = 3'd5; // 32x32
            ip_merge_only_en  = 1'b1;
            ip_merge_valid_s2 = 5'b00111; // 3 candidates
            ip_merge_dir_s2   = 10'd0;    // all L0
            // cand0 = (0,0), cand1 = (+8,+4) qpel -> (+2,+1) integer exact match!, cand2 = (-4,0)
            ip_merge_mv0_x    = {12'sd0, 12'sd0, -12'sd4, 12'sd8, 12'sd0};
            ip_merge_mv0_y    = {12'sd0, 12'sd0,  12'sd0, 12'sd4, 12'sd0};
            wait (ip_search_ready == 1'b1);
            @(negedge clk); ip_search_start = 1'b1;
            @(negedge clk); ip_search_start = 1'b0;
            cyc_mrg = 0;
            while (!ip_search_done && cyc_mrg < 10000) begin
                @(posedge clk);
                cyc_mrg++;
            end
            if (!ip_search_done) begin
                $display("[FAIL] Test 5 inter_pred_top merge_only_en timed out!");
                err_cnt++;
            end else if (!ip_best_merge_valid || ip_best_merge_idx !== 3'd1 ||
                         ip_best_amvp_cost !== 20'hFFFFF ||
                         ip_mrg_cand_sad_flat[20 +: 20] !== 20'd0 ||
                         ip_mrg_cand_sad_flat[0 +: 20] == 20'd0) begin
                $display("[FAIL] Test 5 mismatch: mrg_v=%b idx=%0d amvp_cost=%h sad0=%0d sad1=%0d sad2=%0d",
                         ip_best_merge_valid, ip_best_merge_idx, ip_best_amvp_cost,
                         ip_mrg_cand_sad_flat[0 +: 20], ip_mrg_cand_sad_flat[20 +: 20], ip_mrg_cand_sad_flat[40 +: 20]);
                err_cnt++;
            end else begin
                $display("[PASS] Test 5: inter_pred_top merge_only_en=1 (%0d cyc, sad0=%0d sad1=%0d sad2=%0d)",
                         cyc_mrg, ip_mrg_cand_sad_flat[0 +: 20], ip_mrg_cand_sad_flat[20 +: 20], ip_mrg_cand_sad_flat[40 +: 20]);
            end

            // =================================================================
            // TEST 5b: inter_pred_top tz_only_en=1 skips FME/L1/Bi/Merge
            // =================================================================
            e0 = err_cnt;
            ip_merge_only_en  = 1'b0;
            ip_tz_only_en     = 1'b1;
            ip_merge_valid_s2 = 5'b00111;
            wait (ip_search_ready == 1'b1);
            @(negedge clk); ip_search_start = 1'b1;
            @(negedge clk); ip_search_start = 1'b0;
            cyc_mrg = 0;
            while (!ip_search_done && cyc_mrg < 10000) begin
                @(posedge clk);
                cyc_mrg++;
            end
            if (!ip_search_done) begin
                $display("[FAIL] Test 5b inter_pred_top tz_only_en=1 timed out!");
                err_cnt++;
            end else if (ip_best_mv_x !== 12'sd16 || ip_best_mv_y !== 12'sd0 ||
                         ip_best_sad !== 20'd256 || ip_best_inter_dir !== 2'd0 ||
                         ip_best_merge_valid !== 1'b0 || ip_best_amvp_cost !== 20'd324 ||
                         cyc_mrg >= 2500) begin
                $display("[FAIL] Test 5b mismatch: mv=(%0d,%0d) sad=%0d dir=%0d mrg_v=%b amvp_cost=%0d cyc=%0d",
                         ip_best_mv_x, ip_best_mv_y, ip_best_sad, ip_best_inter_dir,
                         ip_best_merge_valid, ip_best_amvp_cost, cyc_mrg);
                err_cnt++;
            end else begin
                $display("[PASS] Test 5b: inter_pred_top tz_only_en=1 (%0d cyc, mv=(%0d,%0d) sad=%0d cost=%0d)",
                         cyc_mrg, ip_best_mv_x, ip_best_mv_y, ip_best_sad, ip_best_amvp_cost);
            end
            ip_tz_only_en = 1'b0;
        end

        // =====================================================================
        // TEST 6: tz_search pipelined cand_rate_cost_r zero-latency check
        // =====================================================================
        begin : t6_blk
            int e0, cyc_tz;
            e0 = err_cnt;
            wait (tz_search_ready == 1'b1);
            @(negedge clk); tz_search_valid = 1'b1;
            @(negedge clk); tz_search_valid = 1'b0;
            cyc_tz = 0;
            while (!tz_result_valid && cyc_tz < 20000) begin
                @(posedge clk);
                cyc_tz++;
            end
            if (!tz_result_valid) begin
                $display("[FAIL] Test 6 tz_search timed out!");
                err_cnt++;
            end else if (tz_best_mv_x !== -10'sd3 || tz_best_mv_y !== 10'sd5 || tz_best_sad !== 20'd256) begin
                $display("[FAIL] Test 6 tz_search got mv=(%0d,%0d) sad=%0d expected (-3,5) sad=256",
                         tz_best_mv_x, tz_best_mv_y, tz_best_sad);
                err_cnt++;
            end else begin
                $display("[PASS] Test 6: tz_search pipelined cand_rate_cost_r exact MVD rate weighting (%0d cyc)", cyc_tz);
            end
        end

        if (err_cnt == 0) begin
            $display("ALL TESTS PASSED: tb_bottom_up_rdo");
            $finish(0);
        end else begin
            $display("FAILED: tb_bottom_up_rdo err_cnt=%0d", err_cnt);
            $finish(1);
        end
    end

endmodule
