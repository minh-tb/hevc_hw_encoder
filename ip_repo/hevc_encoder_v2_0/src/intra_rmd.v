`include "parameter_pkg.vh"

module intra_rmd #(parameter PIXEL_WIDTH = 10) (
    input wire [1:0] depth_code,
    input  wire         clk,
    input  wire         rst_n,

    input  wire         start,
    input  wire [5:0]   pu_x,
    input  wire [5:0]   pu_y,
    input  wire [2:0]   pu_size_log2,

    // Original memory read interface
    output reg  [11:0]  orig_rd_addr,
    output wire         rmd_active,

    // Original memory read data (1 cycle latency)
    input  wire [PIXEL_WIDTH-1:0] orig_rd_data,

    // Chroma original memory read interface (1 pixel/cycle, synchronous BRAM read)
    output reg  [9:0]               orig_c_rd_addr,
    input  wire [PIXEL_WIDTH-1:0]  orig_u_rd_data,
    input  wire [PIXEL_WIDTH-1:0]  orig_v_rd_data,

    // Reference memory load
    input  wire         ref_valid,
    input  wire [PIXEL_WIDTH-1:0] ref_sample,
    input  wire [7:0]   ref_idx,
    input  wire         ref_last,

    // Sequential chroma reference load (1 pixel/cycle during S_LOAD_REF)
    input  wire [PIXEL_WIDTH-1:0]  ref_sample_u,
    input  wire [PIXEL_WIDTH-1:0]  ref_sample_v,

    // G-12 MPM rate-aware 35-mode RMD inputs (X/Z-safe for legacy TBs)
    input  wire [5:0]   mpm_cand0,
    input  wire [5:0]   mpm_cand1,
    input  wire [5:0]   mpm_cand2,
    input  wire [17:0]  lambda_motion_q8,
    input  wire         cfg_full_35_en,
    input  wire         skip_chroma,

    // Outputs to mode_decision
    output reg          rmd_done,
    output reg  [5:0]   best_mode,
    output reg  [31:0]  best_cost,

    // Chroma Intra RDO outputs (ITU-T H.265 Clause 8.4.3 Table 8-2)
    output reg  [2:0]   best_chroma_pred_mode,
    output reg  [5:0]   best_chroma_dir
);
    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;
    wire [PIXEL_WIDTH-1:0] max_pel = (1 << sample_depth) - 1'b1;
    wire [7:0] strong_threshold = 8'd1 << (sample_depth-5);


    // X/Z-safe configuration conditioning
    wire        eff_full_35_en  = (cfg_full_35_en === 1'b1);
    wire        eff_skip_chroma = (skip_chroma === 1'b1);
    wire        mpm0_known     = (^mpm_cand0 === 1'b0) || (^mpm_cand0 === 1'b1);
    wire        mpm1_known     = (^mpm_cand1 === 1'b0) || (^mpm_cand1 === 1'b1);
    wire        mpm2_known     = (^mpm_cand2 === 1'b0) || (^mpm_cand2 === 1'b1);
    wire        lam_known      = (^lambda_motion_q8 === 1'b0) || (^lambda_motion_q8 === 1'b1);
    wire [5:0]  eff_mpm0       = mpm0_known ? mpm_cand0 : 6'd0;
    wire [5:0]  eff_mpm1       = mpm1_known ? mpm_cand1 : 6'd1;
    wire [5:0]  eff_mpm2       = mpm2_known ? mpm_cand2 : 6'd26;
    wire [17:0] eff_lambda_q8  = lam_known  ? lambda_motion_q8 : 18'd0;

    // Latched configuration inputs at start (180 MHz cross-module timing cut)
    reg [5:0]  lat_mpm0, lat_mpm1, lat_mpm2;
    reg [17:0] lat_lambda_q8;
    reg        lat_full_35_en;
    reg        lat_skip_chroma;

    localparam [3:0]
        S_IDLE           = 4'd0,
        S_LOAD_REF       = 4'd1,
        S_POST_REF       = 4'd2,
        S_ANG_EXT        = 4'd3,
        S_EVAL           = 4'd4,
        S_HADAMARD       = 4'd5,
        S_CHROMA_ANG_EXT = 4'd6,
        S_CHROMA_DM      = 4'd7,
        S_DONE           = 4'd8,
        S_PASS_PICK      = 4'd9,
        S_PASS_P3        = 4'd10,
        S_PASS_LOAD      = 4'd11;

    reg [3:0] state, next_state;

    // Reference arrays (max 129 samples for N=32)
    reg [PIXEL_WIDTH-1:0] ref_buf     [0:128];
    reg [PIXEL_WIDTH-1:0] ref_buf_flt [0:128];
    // Chroma reference arrays (max 65 samples for N_C=16)
    reg [PIXEL_WIDTH-1:0] ref_buf_u   [0:64];
    reg [PIXEL_WIDTH-1:0] ref_buf_v   [0:64];

    // 4 dual-read Distributed LUTRAMs for extended angular reference (0..96 per lane)
    // Port A handles S_ANG_EXT/S_CHROMA_ANG_EXT writes & idx0 reads; Port B handles idx1 reads.
    reg [PIXEL_WIDTH-1:0] lane_ext_0 [0:127];
    reg [PIXEL_WIDTH-1:0] lane_ext_1 [0:127];
    reg [PIXEL_WIDTH-1:0] lane_ext_2 [0:127];
    reg [PIXEL_WIDTH-1:0] lane_ext_3 [0:127];

`ifndef SYNTHESIS
    integer rmd_init_i;
    initial begin
        for (rmd_init_i = 0; rmd_init_i <= 128; rmd_init_i = rmd_init_i + 1) begin
            ref_buf[rmd_init_i]     = (1 << (PIXEL_WIDTH-1));
            ref_buf_flt[rmd_init_i] = (1 << (PIXEL_WIDTH-1));
        end
        for (rmd_init_i = 0; rmd_init_i <= 64; rmd_init_i = rmd_init_i + 1) begin
            ref_buf_u[rmd_init_i] = (1 << (PIXEL_WIDTH-1));
            ref_buf_v[rmd_init_i] = (1 << (PIXEL_WIDTH-1));
        end
        for (rmd_init_i = 0; rmd_init_i < 128; rmd_init_i = rmd_init_i + 1) begin
            lane_ext_0[rmd_init_i] = (1 << (PIXEL_WIDTH-1));
            lane_ext_1[rmd_init_i] = (1 << (PIXEL_WIDTH-1));
            lane_ext_2[rmd_init_i] = (1 << (PIXEL_WIDTH-1));
            lane_ext_3[rmd_init_i] = (1 << (PIXEL_WIDTH-1));
        end
    end
`endif

    // Block geometry
    reg  [2:0] lat_pu_size_log2;
    wire [7:0] N   = 8'd1 << lat_pu_size_log2;
    wire [7:0] N_C = N >> 1;
    wire [7:0] N2  = N << 1;

    reg        req_active;
    reg [5:0]  lat_pu_x, lat_pu_y;

    // Multi-pass hierarchical search state (Pass 0=Base, 1/2=Coarse, 3/4=Fine+MPMs)
    reg [2:0]  pass_id;
    reg [5:0]  lane_mode [0:3];
    reg [3:0]  lane_en;
    reg [34:0] tested_full_mask;
    reg [34:0] tested_coarse_mask;
    reg [5:0]  best_coarse_mode;
    reg [31:0] best_coarse_cost;
    reg [5:0]  rem_q [0:3];
    reg [2:0]  rem_q_cnt;
    reg        dm_custom_valid;
    reg [31:0] sad_c_dm_r;
    reg [31:0] rd_cost_r [0:3];
    reg [5:0]  p3_cands_r [0:7];
    reg [3:0]  p3_cnt_r;
    reg [2:0]  p3_scan_idx;
    reg [34:0] p3_seen_mask;
    reg [20:0] neg_acc [0:3];

    wire       is_ang_pass        = (pass_id != 3'd0);
    wire       is_subsampled_pass = lat_full_35_en && (lat_pu_size_log2 == 3'd5) &&
                                    ((pass_id == 3'd1) || (pass_id == 3'd2));

    // Tile / sub-pixel scanner
    reg  [1:0] sub_x, sub_y;
    reg  [2:0] tile_x, tile_y;
    wire [3:0] tile_max_w  = N[5:2] - 4'd1;
    wire [2:0] tile_max    = tile_max_w[2:0];
    wire [2:0] eff_tile_max = is_subsampled_pass ? 3'd3 : tile_max;
    wire [6:0] total_tiles = (lat_pu_size_log2 == 3'd2) ? 7'd1 :
                             (lat_pu_size_log2 == 3'd3) ? 7'd4 :
                             (lat_pu_size_log2 == 3'd4) ? 7'd16 : 7'd64;
    wire [6:0] eff_total_tiles = is_subsampled_pass ? 7'd16 : total_tiles;

    wire [5:0] cx = is_subsampled_pass ? {tile_x[1:0], sub_x, 1'b0} : {1'b0, tile_x, sub_x};
    wire [5:0] cy = is_subsampled_pass ? {tile_y[1:0], sub_y, 1'b0} : {1'b0, tile_y, sub_y};

    // Chroma DM coordinate scanner (0..N_C-1) + q4 pipeline (180 MHz timing closure)
    reg  [4:0] dm_cx, dm_cy;
    reg  [4:0] dm_cx_q1, dm_cy_q1;
    reg        dm_eval_q1, dm_eval_q2, dm_eval_q3, dm_eval_q4;
    reg [PIXEL_WIDTH-1:0] dm_orig_u_q3, dm_orig_v_q3;
    reg [PIXEL_WIDTH-1:0] dm_orig_u_q4, dm_orig_v_q4;
    reg [PIXEL_WIDTH-1:0] dm_pred_u_q4, dm_pred_v_q4;

    // 3-Stage S_EVAL pipeline registers (q0 -> q1 -> q2 -> q3 -> diff_buf)
    reg [5:0]  cx_q1, cy_q1, cx_q2, cy_q2;
    reg [1:0]  sx_q1, sy_q1, sx_q2, sy_q2, sx_q3, sy_q3;
    reg        eval_q1, eval_q2, eval_q3;
    reg        eval_c_q1, eval_c_q2, eval_c_q3;
    reg [PIXEL_WIDTH-1:0] orig_q3;

    // Corner reference samples captured during S_LOAD_REF
    reg [PIXEL_WIDTH-1:0] refT_N_r,   refL_N_r;
    reg [PIXEL_WIDTH-1:0] refT_N_u_r, refL_N_u_r;
    reg [PIXEL_WIDTH-1:0] refT_N_v_r, refL_N_v_r;

    // On-the-fly [1,2,1]/4 reference filter state during S_LOAD_REF & S_POST_REF
    reg                    ref_prev1_valid, ref_prev2_valid;
    reg [7:0]              ref_prev1_idx;
    reg [PIXEL_WIDTH-1:0] ref_prev1_s, ref_prev2_s;
    reg [6:0]              post_ref_cnt;
    reg                    use_strong_r;
    reg signed [PIXEL_WIDTH:0]      strong_delta_top_r, strong_delta_left_r;

    // Accumulators (reused across all passes)
    reg [31:0] satd_acc [0:3];
    reg [6:0]  tiles_acc;
    reg [31:0] sad_c_planar, sad_c_dc, sad_c_hor, sad_c_ver, sad_c_34;

    // -------------------------------------------------------------------------
    // Angular tables matching rtl/intra/intra_angular.v & ref_sample_filter.v
    // -------------------------------------------------------------------------
    function automatic signed [6:0] pred_angle;
        input [5:0] mode;
        case (mode)
            6'd2:  pred_angle =  7'sd32; 6'd3:  pred_angle =  7'sd26;
            6'd4:  pred_angle =  7'sd21; 6'd5:  pred_angle =  7'sd17;
            6'd6:  pred_angle =  7'sd13; 6'd7:  pred_angle =   7'sd9;
            6'd8:  pred_angle =   7'sd5; 6'd9:  pred_angle =   7'sd2;
            6'd10: pred_angle =   7'sd0; 6'd11: pred_angle =  -7'sd2;
            6'd12: pred_angle =  -7'sd5; 6'd13: pred_angle =  -7'sd9;
            6'd14: pred_angle = -7'sd13; 6'd15: pred_angle = -7'sd17;
            6'd16: pred_angle = -7'sd21; 6'd17: pred_angle = -7'sd26;
            6'd18: pred_angle = -7'sd32; 6'd19: pred_angle = -7'sd26;
            6'd20: pred_angle = -7'sd21; 6'd21: pred_angle = -7'sd17;
            6'd22: pred_angle = -7'sd13; 6'd23: pred_angle =  -7'sd9;
            6'd24: pred_angle =  -7'sd5; 6'd25: pred_angle =  -7'sd2;
            6'd26: pred_angle =   7'sd0; 6'd27: pred_angle =   7'sd2;
            6'd28: pred_angle =   7'sd5; 6'd29: pred_angle =   7'sd9;
            6'd30: pred_angle =  7'sd13; 6'd31: pred_angle =  7'sd17;
            6'd32: pred_angle =  7'sd21; 6'd33: pred_angle =  7'sd26;
            6'd34: pred_angle =  7'sd32;
            default: pred_angle = 7'sd0;
        endcase
    endfunction

    function automatic [12:0] inv_angle_fn;
        input [5:0] mode;
        case (mode)
            6'd11: inv_angle_fn = 13'd4096; 6'd12: inv_angle_fn = 13'd1638;
            6'd13: inv_angle_fn = 13'd910;  6'd14: inv_angle_fn = 13'd630;
            6'd15: inv_angle_fn = 13'd482;  6'd16: inv_angle_fn = 13'd390;
            6'd17: inv_angle_fn = 13'd315;  6'd18: inv_angle_fn = 13'd256;
            6'd19: inv_angle_fn = 13'd315;  6'd20: inv_angle_fn = 13'd390;
            6'd21: inv_angle_fn = 13'd482;  6'd22: inv_angle_fn = 13'd630;
            6'd23: inv_angle_fn = 13'd910;  6'd24: inv_angle_fn = 13'd1638;
            6'd25: inv_angle_fn = 13'd4096;
            default: inv_angle_fn = 13'd0;
        endcase
    endfunction

    // ITU-T H.265 Table 8-3 reference filtering enable
    function automatic uses_flt_fn;
        input [2:0] sz_log2;
        input [5:0] mode;
        reg [5:0] dv, dh, md, thresh;
        begin
            if (mode == 6'd1 || sz_log2 <= 3'd2) begin
                uses_flt_fn = 1'b0;
            end else if (mode == 6'd0) begin
                uses_flt_fn = 1'b1;
            end else begin
                thresh = (sz_log2 == 3'd3) ? 6'd7 :
                         (sz_log2 == 3'd4) ? 6'd1 : 6'd0;
                dv = (mode >= 6'd26) ? (mode - 6'd26) : (6'd26 - mode);
                dh = (mode >= 6'd10) ? (mode - 6'd10) : (6'd10 - mode);
                md = (dv < dh) ? dv : dh;
                uses_flt_fn = (md > thresh);
            end
        end
    endfunction

    // MPM-aware Lagrangian rate penalty (bits in {2,3,6} -> exact shift-add, 0 multipliers)
    function automatic [31:0] calc_mode_rd_cost;
        input [31:0] satd_val;
        input [5:0]  mode;
        input [5:0]  m0;
        input [5:0]  m1;
        input [5:0]  m2;
        input [17:0] lam_q8;
        input        sub2x2;
        reg [31:0] pen, satd_10;
        begin
            // The mode lambda and the inter comparison use 10-bit units.
            satd_10 = sample_depth == 8 ? satd_val << 2 :
                      sample_depth == 12 ? (satd_val+2) >> 2 : satd_val;
            if (mode == m0)
                pen = {13'd0, lam_q8, 1'b0};                           // lam * 2
            else if (mode == m1 || mode == m2)
                pen = {13'd0, lam_q8, 1'b0} + {14'd0, lam_q8};        // lam * 3
            else
                pen = {12'd0, lam_q8, 2'b00} + {13'd0, lam_q8, 1'b0}; // lam * 6
            calc_mode_rd_cost = satd_10 + (sub2x2 ? (pen >> 10) : (pen >> 8));
        end
    endfunction

    // -------------------------------------------------------------------------
    // DC Prediction (Average of N top + N left unfiltered reference samples)
    // -------------------------------------------------------------------------
    reg [PIXEL_WIDTH+5:0] dc_sum;
    reg [PIXEL_WIDTH+5:0] dc_sum_u, dc_sum_v;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dc_sum   <= 16'd0;
            dc_sum_u <= 16'd0;
            dc_sum_v <= 16'd0;
        end else if (state == S_LOAD_REF && ref_valid) begin
            if (ref_idx >= 8'd1 && ref_idx <= N[7:0])
                dc_sum <= dc_sum + ref_sample;
            if (ref_idx >= (N << 1) + 8'd1 && ref_idx <= (N << 1) + N[7:0])
                dc_sum <= dc_sum + ref_sample;
            if (ref_idx >= 8'd1 && ref_idx <= N_C) begin
                dc_sum_u <= dc_sum_u + ref_sample_u;
                dc_sum_v <= dc_sum_v + ref_sample_v;
            end
            if (ref_idx >= N + 8'd1 && ref_idx <= N + N_C) begin
                dc_sum_u <= dc_sum_u + ref_sample_u;
                dc_sum_v <= dc_sum_v + ref_sample_v;
            end
        end else if (state == S_IDLE) begin
            dc_sum   <= 16'd0;
            dc_sum_u <= 16'd0;
            dc_sum_v <= 16'd0;
        end
    end

    wire [PIXEL_WIDTH+5:0] dc_val   = (dc_sum + {8'd0, N}) >> (lat_pu_size_log2 + 3'd1);
    wire [PIXEL_WIDTH-1:0] pred_dc = dc_val[PIXEL_WIDTH-1:0];

    wire [PIXEL_WIDTH+5:0] dc_val_u = (dc_sum_u + {8'd0, N_C}) >> lat_pu_size_log2;
    wire [PIXEL_WIDTH+5:0] dc_val_v = (dc_sum_v + {8'd0, N_C}) >> lat_pu_size_log2;
    wire [PIXEL_WIDTH-1:0] pred_dc_u = dc_val_u[PIXEL_WIDTH-1:0];
    wire [PIXEL_WIDTH-1:0] pred_dc_v = dc_val_v[PIXEL_WIDTH-1:0];

    // -------------------------------------------------------------------------
    // Stage q1 -> q2: Base Mode Lookups + Planar Partial Sums + Angular Coord
    // -------------------------------------------------------------------------
    wire [7:0] idx_left_q1   = N2 + 8'd1 + {2'd0, cy_q1};
    wire [7:0] idx_top_q1    = 8'd1 + {2'd0, cx_q1};
    wire [7:0] idx_left_c_q1 = N + 8'd1 + {3'd0, cy_q1[4:0]};
    wire [7:0] idx_top_c_q1  = 8'd1 + {3'd0, cx_q1[4:0]};
    wire [6:0] idx_34_q1     = {2'd0, cx_q1[4:0]} + {2'd0, cy_q1[4:0]} + 7'd2;

    wire use_flt_planar_q1 = lat_full_35_en && (lat_pu_size_log2 >= 3'd3);
    wire [PIXEL_WIDTH-1:0] refL_y_raw_q1 = ref_buf[idx_left_q1];
    wire [PIXEL_WIDTH-1:0] refT_x_raw_q1 = ref_buf[idx_top_q1];
    wire [PIXEL_WIDTH-1:0] refL_y_p_q1   = use_flt_planar_q1 ? ref_buf_flt[idx_left_q1] : refL_y_raw_q1;
    wire [PIXEL_WIDTH-1:0] refT_x_p_q1   = use_flt_planar_q1 ? ref_buf_flt[idx_top_q1]  : refT_x_raw_q1;
    wire [PIXEL_WIDTH-1:0] refT_N_p_q1   = use_flt_planar_q1 ? ref_buf_flt[8'd1 + N]    : refT_N_r;
    wire [PIXEL_WIDTH-1:0] refL_N_p_q1   = use_flt_planar_q1 ? ref_buf_flt[N2 + 8'd1 + N] : refL_N_r;

    // Pure Hor(10) / Ver(26) boundary smoothing (N < 32, lat_full_35_en == 1)
    wire signed [PIXEL_WIDTH+1:0] hor_edge_diff_q1 = $signed({1'b0, refT_x_raw_q1}) - $signed({1'b0, ref_buf[0]});
    wire signed [PIXEL_WIDTH+1:0] hor_edge_val_q1  = $signed({1'b0, refL_y_raw_q1}) + (hor_edge_diff_q1 >>> 1);
    wire [PIXEL_WIDTH-1:0] hor_edge_clip_q1 = (hor_edge_val_q1 < 0) ? 10'd0 :
                                               (hor_edge_val_q1 > max_pel) ? max_pel : hor_edge_val_q1[PIXEL_WIDTH-1:0];
    wire [PIXEL_WIDTH-1:0] pred_hor_eff_q1  = (lat_full_35_en && (lat_pu_size_log2 < 3'd5) && (cy_q1 == 6'd0))
                                               ? hor_edge_clip_q1 : refL_y_raw_q1;

    wire signed [PIXEL_WIDTH+1:0] ver_edge_diff_q1 = $signed({1'b0, refL_y_raw_q1}) - $signed({1'b0, ref_buf[0]});
    wire signed [PIXEL_WIDTH+1:0] ver_edge_val_q1  = $signed({1'b0, refT_x_raw_q1}) + (ver_edge_diff_q1 >>> 1);
    wire [PIXEL_WIDTH-1:0] ver_edge_clip_q1 = (ver_edge_val_q1 < 0) ? 10'd0 :
                                               (ver_edge_val_q1 > max_pel) ? max_pel : ver_edge_val_q1[PIXEL_WIDTH-1:0];
    wire [PIXEL_WIDTH-1:0] pred_ver_eff_q1  = (lat_full_35_en && (lat_pu_size_log2 < 3'd5) && (cx_q1 == 6'd0))
                                               ? ver_edge_clip_q1 : refT_x_raw_q1;

    wire [PIXEL_WIDTH-1:0] pred_hor_u_q1 = ref_buf_u[idx_left_c_q1[6:0]];
    wire [PIXEL_WIDTH-1:0] pred_ver_u_q1 = ref_buf_u[idx_top_c_q1[6:0]];
    wire [PIXEL_WIDTH-1:0] pred_34_u_q1  = ref_buf_u[idx_34_q1];
    wire [PIXEL_WIDTH-1:0] pred_hor_v_q1 = ref_buf_v[idx_left_c_q1[6:0]];
    wire [PIXEL_WIDTH-1:0] pred_ver_v_q1 = ref_buf_v[idx_top_c_q1[6:0]];
    wire [PIXEL_WIDTH-1:0] pred_34_v_q1  = ref_buf_v[idx_34_q1];

    wire [5:0] wt_L   = N[5:0] - 6'd1 - cx_q1;
    wire [5:0] wt_R   = cx_q1 + 6'd1;
    wire [5:0] wt_T   = N[5:0] - 6'd1 - cy_q1;
    wire [5:0] wt_B   = cy_q1 + 6'd1;

    wire [5:0] wt_L_c = N_C[5:0] - 6'd1 - {1'b0, cx_q1[4:0]};
    wire [5:0] wt_R_c = {1'b0, cx_q1[4:0]} + 6'd1;
    wire [5:0] wt_T_c = N_C[5:0] - 6'd1 - {1'b0, cy_q1[4:0]};
    wire [5:0] wt_B_c = {1'b0, cy_q1[4:0]} + 6'd1;

    wire [16:0] wL_q1   = {11'd0, wt_L}   * {7'd0, refL_y_p_q1};
    wire [16:0] wR_q1   = {11'd0, wt_R}   * {7'd0, refT_N_p_q1};
    wire [16:0] wT_q1   = {11'd0, wt_T}   * {7'd0, refT_x_p_q1};
    wire [16:0] wB_q1   = {11'd0, wt_B}   * {7'd0, refL_N_p_q1};

    wire [16:0] wL_u_q1 = {11'd0, wt_L_c} * {7'd0, pred_hor_u_q1};
    wire [16:0] wR_u_q1 = {11'd0, wt_R_c} * {7'd0, refT_N_u_r};
    wire [16:0] wT_u_q1 = {11'd0, wt_T_c} * {7'd0, pred_ver_u_q1};
    wire [16:0] wB_u_q1 = {11'd0, wt_B_c} * {7'd0, refL_N_u_r};

    wire [16:0] wL_v_q1 = {11'd0, wt_L_c} * {7'd0, pred_hor_v_q1};
    wire [16:0] wR_v_q1 = {11'd0, wt_R_c} * {7'd0, refT_N_v_r};
    wire [16:0] wT_v_q1 = {11'd0, wt_T_c} * {7'd0, pred_ver_v_q1};
    wire [16:0] wB_v_q1 = {11'd0, wt_B_c} * {7'd0, refL_N_v_r};

    // Stage q2 registered predictor terms (base & chroma)
    reg [16:0]              planar_h_q2, planar_v_q2;
    reg [PIXEL_WIDTH-1:0]  pred_hor_q2, pred_ver_q2;
    reg [16:0]              planar_hu_q2, planar_vu_q2;
    reg [16:0]              planar_hv_q2, planar_vv_q2;
    reg [PIXEL_WIDTH-1:0]  pred_hor_u_q2, pred_ver_u_q2, pred_34_u_q2;
    reg [PIXEL_WIDTH-1:0]  pred_hor_v_q2, pred_ver_v_q2, pred_34_v_q2;

    wire [PIXEL_WIDTH-1:0] pred_hor_u = pred_hor_u_q2;
    wire [PIXEL_WIDTH-1:0] pred_ver_u = pred_ver_u_q2;
    wire [PIXEL_WIDTH-1:0] pred_34_u  = pred_34_u_q2;
    wire [PIXEL_WIDTH-1:0] pred_hor_v = pred_hor_v_q2;
    wire [PIXEL_WIDTH-1:0] pred_ver_v = pred_ver_v_q2;
    wire [PIXEL_WIDTH-1:0] pred_34_v  = pred_34_v_q2;

    // Preserve exact 18-bit planar_sum / planar_sum_u / planar_sum_v names for white-box audit
    wire [17:0] planar_sum        = {1'b0, planar_h_q2} + {1'b0, planar_v_q2} + {10'd0, N};
    wire [17:0] raw_pred_planar   = planar_sum >> (lat_pu_size_log2 + 3'd1);
    wire [PIXEL_WIDTH-1:0] pred_planar_q2 = (raw_pred_planar > max_pel) ? max_pel : raw_pred_planar[PIXEL_WIDTH-1:0];

    wire [17:0] planar_sum_u      = {1'b0, planar_hu_q2} + {1'b0, planar_vu_q2} + {10'd0, N_C};
    wire [17:0] raw_pred_planar_u = planar_sum_u >> lat_pu_size_log2;
    wire [PIXEL_WIDTH-1:0] pred_planar_u = (raw_pred_planar_u > max_pel) ? max_pel : raw_pred_planar_u[PIXEL_WIDTH-1:0];

    wire [17:0] planar_sum_v      = {1'b0, planar_hv_q2} + {1'b0, planar_vv_q2} + {10'd0, N_C};
    wire [17:0] raw_pred_planar_v = planar_sum_v >> lat_pu_size_log2;
    wire [PIXEL_WIDTH-1:0] pred_planar_v = (raw_pred_planar_v > max_pel) ? max_pel : raw_pred_planar_v[PIXEL_WIDTH-1:0];

    // Stage q3 registered base predictions
    reg [PIXEL_WIDTH-1:0] pred_base_q3 [0:3];

    // -------------------------------------------------------------------------
    // 4-Lane Angular Extension (S_ANG_EXT / S_CHROMA_ANG_EXT) & 3-Stage Angular Pipeline
    // -------------------------------------------------------------------------
    reg signed [6:0]  lane_angle_r     [0:3];
    reg [12:0]        lane_inv_angle_r [0:3];
    reg               lane_is_vert_r   [0:3];
    reg               lane_uses_flt_r  [0:3];
    reg               lane_is_pure_r   [0:3];

    reg               ext_phase;      // 0: positive refMain (0..2N), 1: negative side extension (0..N-1)
    reg [6:0]         ext_cnt;
    reg [6:0]         ext_wr_addr;
    reg               ext_wr_en;
    reg [PIXEL_WIDTH-1:0] ext_wr_data [0:3];
    reg               ext_neg_needed;

    wire [6:0] ext_N_cur  = (state == S_CHROMA_ANG_EXT) ? {1'b0, N_C[5:0]} : {1'b0, N[5:0]};
    wire [6:0] ext_2N_cur = {ext_N_cur[5:0], 1'b0};

    // Registered accumulator replacement for DSP multipliers during ext_phase == 1 (1..N_cur)
    wire [12:0] neg_raw_0 = neg_acc[0][20:8];
    wire [12:0] neg_raw_1 = neg_acc[1][20:8];
    wire [12:0] neg_raw_2 = neg_acc[2][20:8];
    wire [12:0] neg_raw_3 = neg_acc[3][20:8];

    wire [6:0] neg_sidx_0 = (neg_raw_0 > {6'd0, ext_2N_cur}) ? ext_2N_cur : neg_raw_0[6:0];
    wire [6:0] neg_sidx_1 = (neg_raw_1 > {6'd0, ext_2N_cur}) ? ext_2N_cur : neg_raw_1[6:0];
    wire [6:0] neg_sidx_2 = (neg_raw_2 > {6'd0, ext_2N_cur}) ? ext_2N_cur : neg_raw_2[6:0];
    wire [6:0] neg_sidx_3 = (neg_raw_3 > {6'd0, ext_2N_cur}) ? ext_2N_cur : neg_raw_3[6:0];

    function automatic [7:0] map_ref_phys;
        input        want_top;
        input [6:0]  m_idx;
        input [7:0]  n2_val;
        begin
            if (m_idx == 7'd0)
                map_ref_phys = 8'd0;
            else if (want_top)
                map_ref_phys = {1'b0, m_idx};
            else
                map_ref_phys = n2_val + {1'b0, m_idx};
        end
    endfunction

    // Shared 129:1 reads in S_ANG_EXT (pos phase reads 0..2N; neg phase reads side_idx[0..3])
    wire [7:0] pos_top_idx  = map_ref_phys(1'b1, ext_cnt, {1'b0, ext_2N_cur});
    wire [7:0] pos_left_idx = map_ref_phys(1'b0, ext_cnt, {1'b0, ext_2N_cur});

    // Stage q1 -> q2 angular address calculation for all 4 lanes (+ Chroma DM on lane 0)
    wire [5:0] q1_coord_x = (state == S_CHROMA_DM) ? {1'b0, dm_cx_q1} : cx_q1;
    wire [5:0] q1_coord_y = (state == S_CHROMA_DM) ? {1'b0, dm_cy_q1} : cy_q1;
    wire [6:0] max_ext_addr = (state == S_CHROMA_DM) ? (7'd32 + {1'b0, N_C[5:0], 1'b0})
                                                     : (7'd32 + {N[5:0], 1'b0});

    reg [6:0] ang_idx0_q2 [0:3];
    reg [6:0] ang_idx1_q2 [0:3];
    reg [4:0] ang_frac_q2 [0:3];
    reg [4:0] ang_frac_q3 [0:3];
    reg [PIXEL_WIDTH-1:0] ang_s0_q3 [0:3];
    reg [PIXEL_WIDTH-1:0] ang_s1_q3 [0:3];

    integer li;
    reg [5:0]          drv_c, sel_c;
    reg signed [13:0]  dpos_c;
    reg signed [8:0]   idel_c;
    reg signed [9:0]   bidx_c, bidx1_c;
    reg [6:0]          clamped_idx0 [0:3];
    reg [6:0]          clamped_idx1 [0:3];
    reg [4:0]          calc_frac    [0:3];

    always @(*) begin
        for (li = 0; li < 4; li = li + 1) begin
            drv_c   = lane_is_vert_r[li] ? q1_coord_y : q1_coord_x;
            sel_c   = lane_is_vert_r[li] ? q1_coord_x : q1_coord_y;
            dpos_c  = $signed({1'b0, drv_c + 6'd1}) * lane_angle_r[li];
            idel_c  = dpos_c >>> 5;
            calc_frac[li] = dpos_c[4:0];
            bidx_c  = 10'sd33 + $signed({4'b0, sel_c}) + $signed({{1{idel_c[8]}}, idel_c});
            bidx1_c = bidx_c + 10'sd1;
            if (bidx_c < 10'sd0)
                clamped_idx0[li] = 7'd0;
            else if (bidx_c > $signed({3'b0, max_ext_addr}))
                clamped_idx0[li] = max_ext_addr;
            else
                clamped_idx0[li] = bidx_c[6:0];

            if (bidx1_c < 10'sd0)
                clamped_idx1[li] = 7'd0;
            else if (bidx1_c > $signed({3'b0, max_ext_addr}))
                clamped_idx1[li] = max_ext_addr;
            else
                clamped_idx1[li] = bidx1_c[6:0];
        end
    end

    // Distributed LUTRAM single write / dual synchronous read per lane
    wire [6:0] ram_addr_a0 = ext_wr_en ? ext_wr_addr : ang_idx0_q2[0];
    wire [6:0] ram_addr_a1 = ext_wr_en ? ext_wr_addr : (dm_eval_q2 ? ang_idx0_q2[0] : ang_idx0_q2[1]);
    wire [6:0] ram_addr_a2 = ext_wr_en ? ext_wr_addr : ang_idx0_q2[2];
    wire [6:0] ram_addr_a3 = ext_wr_en ? ext_wr_addr : ang_idx0_q2[3];
    wire [6:0] ram_addr_b1 = dm_eval_q2 ? ang_idx1_q2[0] : ang_idx1_q2[1];

    always @(posedge clk) begin
        if (ext_wr_en) begin
            lane_ext_0[ram_addr_a0] <= ext_wr_data[0];
            lane_ext_1[ram_addr_a1] <= ext_wr_data[1];
            lane_ext_2[ram_addr_a2] <= ext_wr_data[2];
            lane_ext_3[ram_addr_a3] <= ext_wr_data[3];
        end
        ang_s0_q3[0] <= lane_ext_0[ram_addr_a0];
        ang_s1_q3[0] <= lane_ext_0[ang_idx1_q2[0]];
        ang_s0_q3[1] <= lane_ext_1[ram_addr_a1];
        ang_s1_q3[1] <= lane_ext_1[ram_addr_b1];
        ang_s0_q3[2] <= lane_ext_2[ram_addr_a2];
        ang_s1_q3[2] <= lane_ext_2[ang_idx1_q2[2]];
        ang_s0_q3[3] <= lane_ext_3[ram_addr_a3];
        ang_s1_q3[3] <= lane_ext_3[ang_idx1_q2[3]];
    end

    // Stage q3: Fractional interpolation & residual differences for all 4 lanes
    wire [PIXEL_WIDTH+4:0] ang_sum_0 = {5'b0, (6'd32 - {1'b0, ang_frac_q3[0]})} * {5'b0, ang_s0_q3[0]} +
                            {5'b0, {1'b0, ang_frac_q3[0]}}           * {5'b0, ang_s1_q3[0]} + 15'd16;
    wire [PIXEL_WIDTH+4:0] ang_sum_1 = {5'b0, (6'd32 - {1'b0, ang_frac_q3[1]})} * {5'b0, ang_s0_q3[1]} +
                            {5'b0, {1'b0, ang_frac_q3[1]}}           * {5'b0, ang_s1_q3[1]} + 15'd16;
    wire [PIXEL_WIDTH+4:0] ang_sum_2 = {5'b0, (6'd32 - {1'b0, ang_frac_q3[2]})} * {5'b0, ang_s0_q3[2]} +
                            {5'b0, {1'b0, ang_frac_q3[2]}}           * {5'b0, ang_s1_q3[2]} + 15'd16;
    wire [PIXEL_WIDTH+4:0] ang_sum_3 = {5'b0, (6'd32 - {1'b0, ang_frac_q3[3]})} * {5'b0, ang_s0_q3[3]} +
                            {5'b0, {1'b0, ang_frac_q3[3]}}           * {5'b0, ang_s1_q3[3]} + 15'd16;

    wire [PIXEL_WIDTH-1:0] ang_pred_0 = (ang_frac_q3[0] == 5'd0) ? ang_s0_q3[0] : ang_sum_0[PIXEL_WIDTH+4:5];
    wire [PIXEL_WIDTH-1:0] ang_pred_1 = (ang_frac_q3[1] == 5'd0) ? ang_s0_q3[1] : ang_sum_1[PIXEL_WIDTH+4:5];
    wire [PIXEL_WIDTH-1:0] ang_pred_2 = (ang_frac_q3[2] == 5'd0) ? ang_s0_q3[2] : ang_sum_2[PIXEL_WIDTH+4:5];
    wire [PIXEL_WIDTH-1:0] ang_pred_3 = (ang_frac_q3[3] == 5'd0) ? ang_s0_q3[3] : ang_sum_3[PIXEL_WIDTH+4:5];

    // Chroma DM also reuses ang_pred_0 (Cb) and ang_pred_1 (Cr, since lane_frac[1] tracks same coord or use frac[0]!)
    wire [PIXEL_WIDTH+4:0] dm_v_sum = {5'b0, (6'd32 - {1'b0, ang_frac_q3[0]})} * {5'b0, ang_s0_q3[1]} +
                           {5'b0, {1'b0, ang_frac_q3[0]}}           * {5'b0, ang_s1_q3[1]} + 15'd16;
    wire [PIXEL_WIDTH-1:0] dm_pred_u = ang_pred_0;
    wire [PIXEL_WIDTH-1:0] dm_pred_v = (ang_frac_q3[0] == 5'd0) ? ang_s0_q3[1] : dm_v_sum[PIXEL_WIDTH+4:5];

    wire [PIXEL_WIDTH-1:0] dm_ad_u = (dm_orig_u_q4 > dm_pred_u_q4) ? (dm_orig_u_q4 - dm_pred_u_q4) : (dm_pred_u_q4 - dm_orig_u_q4);
    wire [PIXEL_WIDTH-1:0] dm_ad_v = (dm_orig_v_q4 > dm_pred_v_q4) ? (dm_orig_v_q4 - dm_pred_v_q4) : (dm_pred_v_q4 - dm_orig_v_q4);

    wire [PIXEL_WIDTH-1:0] lane_pred_0 = is_ang_pass ? ang_pred_0 : pred_base_q3[0];
    wire [PIXEL_WIDTH-1:0] lane_pred_1 = is_ang_pass ? ang_pred_1 : pred_base_q3[1];
    wire [PIXEL_WIDTH-1:0] lane_pred_2 = is_ang_pass ? ang_pred_2 : pred_base_q3[2];
    wire [PIXEL_WIDTH-1:0] lane_pred_3 = is_ang_pass ? ang_pred_3 : pred_base_q3[3];

    // Double-buffered 4x4 residual tile banks feeding 4 shared hadamard_satd_4x4 units
    reg signed [PIXEL_WIDTH:0] diff_buf_0 [0:31];
    reg signed [PIXEL_WIDTH:0] diff_buf_1 [0:31];
    reg signed [PIXEL_WIDTH:0] diff_buf_2 [0:31];
    reg signed [PIXEL_WIDTH:0] diff_buf_3 [0:31];
    reg               wr_bank, rd_bank;

    wire signed [PIXEL_WIDTH:0] diff_0 = $signed({1'b0, orig_q3}) - $signed({1'b0, lane_pred_0});
    wire signed [PIXEL_WIDTH:0] diff_1 = $signed({1'b0, orig_q3}) - $signed({1'b0, lane_pred_1});
    wire signed [PIXEL_WIDTH:0] diff_2 = $signed({1'b0, orig_q3}) - $signed({1'b0, lane_pred_2});
    wire signed [PIXEL_WIDTH:0] diff_3 = $signed({1'b0, orig_q3}) - $signed({1'b0, lane_pred_3});

    reg had_start;
    wire had_done_p, had_done_d, had_done_h, had_done_v;
    wire [PIXEL_WIDTH+5:0] satd_0, satd_1, satd_2, satd_3;

    hadamard_satd_4x4 #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_had_p (
        .clk(clk), .rst_n(rst_n), .start(had_start),
        .diff_0(diff_buf_0[{rd_bank, 4'd0}]),   .diff_1(diff_buf_0[{rd_bank, 4'd1}]),
        .diff_2(diff_buf_0[{rd_bank, 4'd2}]),   .diff_3(diff_buf_0[{rd_bank, 4'd3}]),
        .diff_4(diff_buf_0[{rd_bank, 4'd4}]),   .diff_5(diff_buf_0[{rd_bank, 4'd5}]),
        .diff_6(diff_buf_0[{rd_bank, 4'd6}]),   .diff_7(diff_buf_0[{rd_bank, 4'd7}]),
        .diff_8(diff_buf_0[{rd_bank, 4'd8}]),   .diff_9(diff_buf_0[{rd_bank, 4'd9}]),
        .diff_10(diff_buf_0[{rd_bank, 4'd10}]), .diff_11(diff_buf_0[{rd_bank, 4'd11}]),
        .diff_12(diff_buf_0[{rd_bank, 4'd12}]), .diff_13(diff_buf_0[{rd_bank, 4'd13}]),
        .diff_14(diff_buf_0[{rd_bank, 4'd14}]), .diff_15(diff_buf_0[{rd_bank, 4'd15}]),
        .done(had_done_p), .satd_out(satd_0)
    );

    hadamard_satd_4x4 #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_had_d (
        .clk(clk), .rst_n(rst_n), .start(had_start),
        .diff_0(diff_buf_1[{rd_bank, 4'd0}]),   .diff_1(diff_buf_1[{rd_bank, 4'd1}]),
        .diff_2(diff_buf_1[{rd_bank, 4'd2}]),   .diff_3(diff_buf_1[{rd_bank, 4'd3}]),
        .diff_4(diff_buf_1[{rd_bank, 4'd4}]),   .diff_5(diff_buf_1[{rd_bank, 4'd5}]),
        .diff_6(diff_buf_1[{rd_bank, 4'd6}]),   .diff_7(diff_buf_1[{rd_bank, 4'd7}]),
        .diff_8(diff_buf_1[{rd_bank, 4'd8}]),   .diff_9(diff_buf_1[{rd_bank, 4'd9}]),
        .diff_10(diff_buf_1[{rd_bank, 4'd10}]), .diff_11(diff_buf_1[{rd_bank, 4'd11}]),
        .diff_12(diff_buf_1[{rd_bank, 4'd12}]), .diff_13(diff_buf_1[{rd_bank, 4'd13}]),
        .diff_14(diff_buf_1[{rd_bank, 4'd14}]), .diff_15(diff_buf_1[{rd_bank, 4'd15}]),
        .done(had_done_d), .satd_out(satd_1)
    );

    hadamard_satd_4x4 #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_had_h (
        .clk(clk), .rst_n(rst_n), .start(had_start),
        .diff_0(diff_buf_2[{rd_bank, 4'd0}]),   .diff_1(diff_buf_2[{rd_bank, 4'd1}]),
        .diff_2(diff_buf_2[{rd_bank, 4'd2}]),   .diff_3(diff_buf_2[{rd_bank, 4'd3}]),
        .diff_4(diff_buf_2[{rd_bank, 4'd4}]),   .diff_5(diff_buf_2[{rd_bank, 4'd5}]),
        .diff_6(diff_buf_2[{rd_bank, 4'd6}]),   .diff_7(diff_buf_2[{rd_bank, 4'd7}]),
        .diff_8(diff_buf_2[{rd_bank, 4'd8}]),   .diff_9(diff_buf_2[{rd_bank, 4'd9}]),
        .diff_10(diff_buf_2[{rd_bank, 4'd10}]), .diff_11(diff_buf_2[{rd_bank, 4'd11}]),
        .diff_12(diff_buf_2[{rd_bank, 4'd12}]), .diff_13(diff_buf_2[{rd_bank, 4'd13}]),
        .diff_14(diff_buf_2[{rd_bank, 4'd14}]), .diff_15(diff_buf_2[{rd_bank, 4'd15}]),
        .done(had_done_h), .satd_out(satd_2)
    );

    hadamard_satd_4x4 #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_had_v (
        .clk(clk), .rst_n(rst_n), .start(had_start),
        .diff_0(diff_buf_3[{rd_bank, 4'd0}]),   .diff_1(diff_buf_3[{rd_bank, 4'd1}]),
        .diff_2(diff_buf_3[{rd_bank, 4'd2}]),   .diff_3(diff_buf_3[{rd_bank, 4'd3}]),
        .diff_4(diff_buf_3[{rd_bank, 4'd4}]),   .diff_5(diff_buf_3[{rd_bank, 4'd5}]),
        .diff_6(diff_buf_3[{rd_bank, 4'd6}]),   .diff_7(diff_buf_3[{rd_bank, 4'd7}]),
        .diff_8(diff_buf_3[{rd_bank, 4'd8}]),   .diff_9(diff_buf_3[{rd_bank, 4'd9}]),
        .diff_10(diff_buf_3[{rd_bank, 4'd10}]), .diff_11(diff_buf_3[{rd_bank, 4'd11}]),
        .diff_12(diff_buf_3[{rd_bank, 4'd12}]), .diff_13(diff_buf_3[{rd_bank, 4'd13}]),
        .diff_14(diff_buf_3[{rd_bank, 4'd14}]), .diff_15(diff_buf_3[{rd_bank, 4'd15}]),
        .done(had_done_v), .satd_out(satd_3)
    );

    // -------------------------------------------------------------------------
    // Chroma Absolute Differences (10-bit unsigned, Stage q2 -> q3 in Pass 0)
    // -------------------------------------------------------------------------
    wire [PIXEL_WIDTH-1:0] ad_u_planar = (orig_u_rd_data > pred_planar_u) ? (orig_u_rd_data - pred_planar_u) : (pred_planar_u - orig_u_rd_data);
    wire [PIXEL_WIDTH-1:0] ad_u_dc     = (orig_u_rd_data > pred_dc_u)     ? (orig_u_rd_data - pred_dc_u)     : (pred_dc_u - orig_u_rd_data);
    wire [PIXEL_WIDTH-1:0] ad_u_hor    = (orig_u_rd_data > pred_hor_u)    ? (orig_u_rd_data - pred_hor_u)    : (pred_hor_u - orig_u_rd_data);
    wire [PIXEL_WIDTH-1:0] ad_u_ver    = (orig_u_rd_data > pred_ver_u)    ? (orig_u_rd_data - pred_ver_u)    : (pred_ver_u - orig_u_rd_data);
    wire [PIXEL_WIDTH-1:0] ad_u_34     = (orig_u_rd_data > pred_34_u)     ? (orig_u_rd_data - pred_34_u)     : (pred_34_u - orig_u_rd_data);

    wire [PIXEL_WIDTH-1:0] ad_v_planar = (orig_v_rd_data > pred_planar_v) ? (orig_v_rd_data - pred_planar_v) : (pred_planar_v - orig_v_rd_data);
    wire [PIXEL_WIDTH-1:0] ad_v_dc     = (orig_v_rd_data > pred_dc_v)     ? (orig_v_rd_data - pred_dc_v)     : (pred_dc_v - orig_v_rd_data);
    wire [PIXEL_WIDTH-1:0] ad_v_hor    = (orig_v_rd_data > pred_hor_v)    ? (orig_v_rd_data - pred_hor_v)    : (pred_hor_v - orig_v_rd_data);
    wire [PIXEL_WIDTH-1:0] ad_v_ver    = (orig_v_rd_data > pred_ver_v)    ? (orig_v_rd_data - pred_ver_v)    : (pred_ver_v - orig_v_rd_data);
    wire [PIXEL_WIDTH-1:0] ad_v_34     = (orig_v_rd_data > pred_34_v)     ? (orig_v_rd_data - pred_34_v)     : (pred_34_v - orig_v_rd_data);

    reg [PIXEL_WIDTH-1:0] ad_u_planar_q3, ad_u_dc_q3, ad_u_hor_q3, ad_u_ver_q3, ad_u_34_q3;
    reg [PIXEL_WIDTH-1:0] ad_v_planar_q3, ad_v_dc_q3, ad_v_hor_q3, ad_v_ver_q3, ad_v_34_q3;

    assign rmd_active = (state == S_EVAL) || (state == S_CHROMA_DM);

    // Winning Luma Mode derivation for Table 8-2 Chroma RDO
    wire [5:0] win_luma_mode = best_mode;
    wire       win_is_base5  = (win_luma_mode == 6'd0)  || (win_luma_mode == 6'd1)  ||
                               (win_luma_mode == 6'd10) || (win_luma_mode == 6'd26) ||
                               (win_luma_mode == 6'd34);

    wire [5:0] dir_cand0 = (win_luma_mode == `INTRA_PLANAR) ? 6'd34 : `INTRA_PLANAR;
    wire [5:0] dir_cand1 = (win_luma_mode == 6'd26)         ? 6'd34 : 6'd26;
    wire [5:0] dir_cand2 = (win_luma_mode == 6'd10)         ? 6'd34 : 6'd10;
    wire [5:0] dir_cand3 = (win_luma_mode == `INTRA_DC)     ? 6'd34 : `INTRA_DC;
    wire [5:0] dir_cand4 = win_luma_mode;

    wire [31:0] chroma_rate_lambda = sample_depth == 8 ? 2 : sample_depth == 12 ? 32 : 8;
    wire [31:0] sad_cand0 = (dir_cand0 == `INTRA_PLANAR) ? sad_c_planar :
                            (dir_cand0 == `INTRA_DC)     ? sad_c_dc :
                            (dir_cand0 == 6'd10)         ? sad_c_hor :
                            (dir_cand0 == 6'd26)         ? sad_c_ver : sad_c_34;
    wire [31:0] sad_cand1 = (dir_cand1 == `INTRA_PLANAR) ? sad_c_planar :
                            (dir_cand1 == `INTRA_DC)     ? sad_c_dc :
                            (dir_cand1 == 6'd10)         ? sad_c_hor :
                            (dir_cand1 == 6'd26)         ? sad_c_ver : sad_c_34;
    wire [31:0] sad_cand2 = (dir_cand2 == `INTRA_PLANAR) ? sad_c_planar :
                            (dir_cand2 == `INTRA_DC)     ? sad_c_dc :
                            (dir_cand2 == 6'd10)         ? sad_c_hor :
                            (dir_cand2 == 6'd26)         ? sad_c_ver : sad_c_34;
    wire [31:0] sad_cand3 = (dir_cand3 == `INTRA_PLANAR) ? sad_c_planar :
                            (dir_cand3 == `INTRA_DC)     ? sad_c_dc :
                            (dir_cand3 == 6'd10)         ? sad_c_hor :
                            (dir_cand3 == 6'd26)         ? sad_c_ver : sad_c_34;
    wire [31:0] sad_cand4 = dm_custom_valid               ? sad_c_dm_r :
                            (dir_cand4 == `INTRA_PLANAR)  ? sad_c_planar :
                            (dir_cand4 == `INTRA_DC)      ? sad_c_dc :
                            (dir_cand4 == 6'd10)          ? sad_c_hor :
                            (dir_cand4 == 6'd26)          ? sad_c_ver : sad_c_34;

    wire [31:0] cost_cand0 = sad_cand0 + chroma_rate_lambda;
    wire [31:0] cost_cand1 = sad_cand1 + chroma_rate_lambda;
    wire [31:0] cost_cand2 = sad_cand2 + chroma_rate_lambda;
    wire [31:0] cost_cand3 = sad_cand3 + chroma_rate_lambda;
    wire [31:0] cost_cand4 = sad_cand4;

    // Helper: pick first untested MPM candidate for Pass 2 slot 3
    wire [5:0] p2_slot3_mpm =
        (!tested_coarse_mask[lat_mpm0] && lat_mpm0 != 6'd22 && lat_mpm0 != 6'd30 && lat_mpm0 != 6'd34) ? lat_mpm0 :
        (!tested_coarse_mask[lat_mpm1] && lat_mpm1 != 6'd22 && lat_mpm1 != 6'd30 && lat_mpm1 != 6'd34) ? lat_mpm1 :
        (!tested_coarse_mask[lat_mpm2] && lat_mpm2 != 6'd22 && lat_mpm2 != 6'd30 && lat_mpm2 != 6'd34) ? lat_mpm2 :
        6'd3;

    // Task to configure angular lane parameters when entering S_ANG_EXT
    task automatic load_lane_modes;
        input [5:0] m0, m1, m2, m3;
        input [3:0] en_mask;
        integer ti;
        reg [5:0] ms [0:3];
        begin
            ms[0] = m0; ms[1] = m1; ms[2] = m2; ms[3] = m3;
            lane_en <= en_mask;
            ext_neg_needed <= (en_mask[0] && (pred_angle(m0) < 7'sd0)) ||
                              (en_mask[1] && (pred_angle(m1) < 7'sd0)) ||
                              (en_mask[2] && (pred_angle(m2) < 7'sd0)) ||
                              (en_mask[3] && (pred_angle(m3) < 7'sd0));
            for (ti = 0; ti < 4; ti = ti + 1) begin
                lane_mode[ti]       <= ms[ti];
                lane_angle_r[ti]    <= pred_angle(ms[ti]);
                lane_inv_angle_r[ti]<= inv_angle_fn(ms[ti]);
                lane_is_vert_r[ti]  <= (ms[ti] >= 6'd18);
                lane_uses_flt_r[ti] <= uses_flt_fn(lat_pu_size_log2, ms[ti]);
                lane_is_pure_r[ti]  <= (pred_angle(ms[ti]) == 7'sd0);
            end
        end
    endtask

    // Reset SATD & S_EVAL counters cleanly for next pass
    task automatic reset_eval_pass;
        begin
            req_active  <= 1'b1;
            sub_x <= 2'd0; sub_y <= 2'd0;
            tile_x <= 3'd0; tile_y <= 3'd0;
            cx_q1 <= 6'd0; cy_q1 <= 6'd0;
            cx_q2 <= 6'd0; cy_q2 <= 6'd0;
            sx_q1 <= 2'd0; sy_q1 <= 2'd0;
            sx_q2 <= 2'd0; sy_q2 <= 2'd0;
            sx_q3 <= 2'd0; sy_q3 <= 2'd0;
            eval_q1 <= 1'b0; eval_q2 <= 1'b0; eval_q3 <= 1'b0;
            eval_c_q1 <= 1'b0; eval_c_q2 <= 1'b0; eval_c_q3 <= 1'b0;
            satd_acc[0] <= 32'd0; satd_acc[1] <= 32'd0;
            satd_acc[2] <= 32'd0; satd_acc[3] <= 32'd0;
            tiles_acc <= 7'd0;
            wr_bank <= 1'b0; rd_bank <= 1'b0;
            had_start <= 1'b0;
        end
    endtask

    // -------------------------------------------------------------------------
    // Score comparison helpers at S_HADAMARD end (pipelined via rd_cost_r -> S_PASS_PICK -> S_PASS_P3 -> S_PASS_LOAD)
    // -------------------------------------------------------------------------
    wire [17:0] active_lam_q8 = lat_full_35_en ? lat_lambda_q8 : 18'd0;
    wire [31:0] rd_cost_0 = calc_mode_rd_cost(satd_acc[0], lane_mode[0], lat_mpm0, lat_mpm1, lat_mpm2, active_lam_q8, is_subsampled_pass);
    wire [31:0] rd_cost_1 = calc_mode_rd_cost(satd_acc[1], lane_mode[1], lat_mpm0, lat_mpm1, lat_mpm2, active_lam_q8, is_subsampled_pass);
    wire [31:0] rd_cost_2 = calc_mode_rd_cost(satd_acc[2], lane_mode[2], lat_mpm0, lat_mpm1, lat_mpm2, active_lam_q8, is_subsampled_pass);
    wire [31:0] rd_cost_3 = calc_mode_rd_cost(satd_acc[3], lane_mode[3], lat_mpm0, lat_mpm1, lat_mpm2, active_lam_q8, is_subsampled_pass);

    wire [31:0] eff_rd_0 = lane_en[0] ? rd_cost_0 : 32'hFFFFFFFF;
    wire [31:0] eff_rd_1 = lane_en[1] ? rd_cost_1 : 32'hFFFFFFFF;
    wire [31:0] eff_rd_2 = lane_en[2] ? rd_cost_2 : 32'hFFFFFFFF;
    wire [31:0] eff_rd_3 = lane_en[3] ? rd_cost_3 : 32'hFFFFFFFF;

    reg [5:0]  pass_win_mode;
    reg [31:0] pass_win_cost;
    always @(*) begin
        if (rd_cost_r[0] <= rd_cost_r[1] && rd_cost_r[0] <= rd_cost_r[2] && rd_cost_r[0] <= rd_cost_r[3]) begin
            pass_win_mode = lane_mode[0]; pass_win_cost = rd_cost_r[0];
        end else if (rd_cost_r[1] <= rd_cost_r[2] && rd_cost_r[1] <= rd_cost_r[3]) begin
            pass_win_mode = lane_mode[1]; pass_win_cost = rd_cost_r[1];
        end else if (rd_cost_r[2] <= rd_cost_r[3]) begin
            pass_win_mode = lane_mode[2]; pass_win_cost = rd_cost_r[2];
        end else begin
            pass_win_mode = lane_mode[3]; pass_win_cost = rd_cost_r[3];
        end
    end

    // Strong smoothing checks for 32x32 in S_POST_REF
    wire [PIXEL_WIDTH+2:0] strong_top_chk = $signed({3'b0, ref_buf[64]}) + $signed({3'b0, ref_buf[0]}) - $signed({2'b0, ref_buf[32], 1'b0});
    wire [PIXEL_WIDTH+1:0] abs_st_top = ($signed(strong_top_chk) < 0) ? -strong_top_chk[PIXEL_WIDTH+1:0] : strong_top_chk[PIXEL_WIDTH+1:0];
    wire [PIXEL_WIDTH+2:0] strong_left_chk = $signed({3'b0, ref_buf[128]}) + $signed({3'b0, ref_buf[0]}) - $signed({2'b0, ref_buf[96], 1'b0});
    wire [PIXEL_WIDTH+1:0] abs_st_left = ($signed(strong_left_chk) < 0) ? -strong_left_chk[PIXEL_WIDTH+1:0] : strong_left_chk[PIXEL_WIDTH+1:0];
    wire        strong_cond_32 = (lat_pu_size_log2 == 3'd5) && (abs_st_top < strong_threshold) && (abs_st_left < strong_threshold);

    // Sequential candidate selector for S_PASS_P3 (replaces combinational fi/fj scan loop)
    reg [5:0] p3_cand_m;
    always @(*) begin
        case (p3_scan_idx)
            3'd0:    p3_cand_m = best_coarse_mode;
            3'd1:    p3_cand_m = (best_coarse_mode >= 6'd3)  ? (best_coarse_mode - 6'd1) : 6'd0;
            3'd2:    p3_cand_m = (best_coarse_mode <= 6'd33) ? (best_coarse_mode + 6'd1) : 6'd0;
            3'd3:    p3_cand_m = (best_coarse_mode >= 6'd4)  ? (best_coarse_mode - 6'd2) : 6'd0;
            3'd4:    p3_cand_m = (best_coarse_mode <= 6'd32) ? (best_coarse_mode + 6'd2) : 6'd0;
            3'd5:    p3_cand_m = lat_mpm0;
            3'd6:    p3_cand_m = lat_mpm1;
            default: p3_cand_m = lat_mpm2;
        endcase
    end

    wire       win_needs_dm = !lat_skip_chroma && (best_mode != 6'd0) && (best_mode != 6'd1) &&
                              (best_mode != 6'd10) && (best_mode != 6'd26) &&
                              (best_mode != 6'd34);
    wire       do_dm_launch = win_needs_dm && (
                                  ((pass_id == 3'd2) && (p3_cnt_r == 4'd0)) ||
                                  ((pass_id == 3'd3) && (rem_q_cnt == 3'd0)) ||
                                  (pass_id >= 3'd4)
                              );
    wire [3:0] p3_rem_w     = p3_cnt_r - 4'd4;

    // -------------------------------------------------------------------------
    // Main FSM
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            rmd_done <= 1'b0;
            req_active <= 1'b0;
            lat_pu_size_log2 <= 3'd2;
            lat_mpm0 <= 6'd0; lat_mpm1 <= 6'd1; lat_mpm2 <= 6'd26;
            lat_lambda_q8 <= 18'd0;
            lat_full_35_en <= 1'b0;
            lat_skip_chroma <= 1'b0;
            pass_id <= 3'd0;
            lane_en <= 4'b1111;
            lane_mode[0] <= 6'd0; lane_mode[1] <= 6'd1; lane_mode[2] <= 6'd10; lane_mode[3] <= 6'd26;
            tested_full_mask <= 35'd0;
            tested_coarse_mask <= 35'd0;
            best_coarse_mode <= 6'd2;
            best_coarse_cost <= 32'hFFFFFFFF;
            rem_q_cnt <= 3'd0;
            rem_q[0] <= 6'd0; rem_q[1] <= 6'd0; rem_q[2] <= 6'd0; rem_q[3] <= 6'd0;
            dm_custom_valid <= 1'b0;
            sad_c_dm_r <= 32'd0;
            p3_cnt_r <= 4'd0; p3_scan_idx <= 3'd0; p3_seen_mask <= 35'd0;
            for (li = 0; li < 8; li = li + 1) p3_cands_r[li] <= 6'd0;
            for (li = 0; li < 4; li = li + 1) begin
                rd_cost_r[li] <= 32'hFFFFFFFF;
                neg_acc[li]   <= 21'd0;
            end
            cx_q1 <= 6'd0; cy_q1 <= 6'd0; cx_q2 <= 6'd0; cy_q2 <= 6'd0;
            sx_q1 <= 2'd0; sy_q1 <= 2'd0; sx_q2 <= 2'd0; sy_q2 <= 2'd0; sx_q3 <= 2'd0; sy_q3 <= 2'd0;
            eval_q1 <= 1'b0; eval_q2 <= 1'b0; eval_q3 <= 1'b0;
            eval_c_q1 <= 1'b0; eval_c_q2 <= 1'b0; eval_c_q3 <= 1'b0;
            orig_q3 <= 10'd0;
            dm_cx <= 5'd0; dm_cy <= 5'd0; dm_cx_q1 <= 5'd0; dm_cy_q1 <= 5'd0;
            dm_eval_q1 <= 1'b0; dm_eval_q2 <= 1'b0; dm_eval_q3 <= 1'b0; dm_eval_q4 <= 1'b0;
            dm_orig_u_q3 <= 10'd0; dm_orig_v_q3 <= 10'd0;
            dm_orig_u_q4 <= 10'd0; dm_orig_v_q4 <= 10'd0;
            dm_pred_u_q4 <= (1 << (PIXEL_WIDTH-1)); dm_pred_v_q4 <= (1 << (PIXEL_WIDTH-1));
            refT_N_r <= (1 << (PIXEL_WIDTH-1)); refL_N_r <= (1 << (PIXEL_WIDTH-1));
            refT_N_u_r <= (1 << (PIXEL_WIDTH-1)); refL_N_u_r <= (1 << (PIXEL_WIDTH-1));
            refT_N_v_r <= (1 << (PIXEL_WIDTH-1)); refL_N_v_r <= (1 << (PIXEL_WIDTH-1));
            ref_prev1_valid <= 1'b0; ref_prev2_valid <= 1'b0;
            ref_prev1_idx <= 8'd0; ref_prev1_s <= (1 << (PIXEL_WIDTH-1)); ref_prev2_s <= (1 << (PIXEL_WIDTH-1));
            post_ref_cnt <= 7'd0;
            use_strong_r <= 1'b0;
            strong_delta_top_r <= 11'sd0; strong_delta_left_r <= 11'sd0;
            ext_phase <= 1'b0; ext_cnt <= 7'd0; ext_wr_addr <= 7'd0; ext_wr_en <= 1'b0;
            ext_neg_needed <= 1'b0;
            for (li = 0; li < 4; li = li + 1) begin
                lane_angle_r[li]     <= 7'sd0;
                lane_inv_angle_r[li] <= 13'd0;
                lane_is_vert_r[li]   <= 1'b0;
                lane_uses_flt_r[li]  <= 1'b0;
                lane_is_pure_r[li]   <= 1'b0;
                ext_wr_data[li]      <= (1 << (PIXEL_WIDTH-1));
                satd_acc[li]         <= 32'd0;
                ang_idx0_q2[li]      <= 7'd32;
                ang_idx1_q2[li]      <= 7'd32;
                ang_frac_q2[li]      <= 5'd0;
                ang_frac_q3[li]      <= 5'd0;
                pred_base_q3[li]     <= (1 << (PIXEL_WIDTH-1));
            end
            planar_h_q2 <= 17'd0; planar_v_q2 <= 17'd0;
            pred_hor_q2 <= (1 << (PIXEL_WIDTH-1)); pred_ver_q2 <= (1 << (PIXEL_WIDTH-1));
            planar_hu_q2 <= 17'd0; planar_vu_q2 <= 17'd0;
            planar_hv_q2 <= 17'd0; planar_vv_q2 <= 17'd0;
            pred_hor_u_q2 <= (1 << (PIXEL_WIDTH-1)); pred_ver_u_q2 <= (1 << (PIXEL_WIDTH-1)); pred_34_u_q2 <= (1 << (PIXEL_WIDTH-1));
            pred_hor_v_q2 <= (1 << (PIXEL_WIDTH-1)); pred_ver_v_q2 <= (1 << (PIXEL_WIDTH-1)); pred_34_v_q2 <= (1 << (PIXEL_WIDTH-1));
            ad_u_planar_q3 <= 10'd0; ad_u_dc_q3 <= 10'd0; ad_u_hor_q3 <= 10'd0; ad_u_ver_q3 <= 10'd0; ad_u_34_q3 <= 10'd0;
            ad_v_planar_q3 <= 10'd0; ad_v_dc_q3 <= 10'd0; ad_v_hor_q3 <= 10'd0; ad_v_ver_q3 <= 10'd0; ad_v_34_q3 <= 10'd0;
            sad_c_planar <= 32'd0; sad_c_dc <= 32'd0; sad_c_hor <= 32'd0; sad_c_ver <= 32'd0; sad_c_34 <= 32'd0;
            orig_c_rd_addr <= 10'd0;
            best_mode <= 6'd0; best_cost <= 32'd0;
            best_chroma_pred_mode <= 3'd4; best_chroma_dir <= 6'd0;
            lat_pu_x <= 6'd0; lat_pu_y <= 6'd0;
            orig_rd_addr <= 12'd0;
            sub_x <= 2'd0; sub_y <= 2'd0;
            tile_x <= 3'd0; tile_y <= 3'd0;
            tiles_acc <= 7'd0;
            wr_bank <= 1'b0; rd_bank <= 1'b0;
            had_start <= 1'b0;
        end else begin
            state <= next_state;
            ext_wr_en <= 1'b0;

            case (state)
                S_IDLE: begin
                    rmd_done <= 1'b0;
                    had_start <= 1'b0;
                    if (start) begin
                        if (pu_size_log2 > 3'd5) begin
                            rmd_done <= 1'b1;
                            best_cost <= 32'hFFFFFFFF;
                            best_mode <= 6'd0;
                            best_chroma_pred_mode <= 3'd4;
                            best_chroma_dir <= 6'd0;
                        end else begin
                            lat_pu_size_log2 <= pu_size_log2;
                            lat_pu_x <= pu_x;
                            lat_pu_y <= pu_y;
                            lat_mpm0 <= eff_mpm0;
                            lat_mpm1 <= eff_mpm1;
                            lat_mpm2 <= eff_mpm2;
                            lat_lambda_q8 <= eff_lambda_q8;
                            lat_full_35_en <= eff_full_35_en;
                            lat_skip_chroma <= eff_skip_chroma;
                            pass_id <= 3'd0;
                            lane_mode[0] <= 6'd0; lane_mode[1] <= 6'd1;
                            lane_mode[2] <= 6'd10; lane_mode[3] <= 6'd26;
                            lane_en <= 4'b1111;
                            tested_full_mask <= 35'd0;
                            tested_coarse_mask <= 35'd0;
                            best_coarse_mode <= 6'd2;
                            best_coarse_cost <= 32'hFFFFFFFF;
                            best_cost <= 32'hFFFFFFFF;
                            best_mode <= 6'd0;
                            rem_q_cnt <= 3'd0;
                            dm_custom_valid <= 1'b0;
                            sad_c_dm_r <= 32'd0;
                            ref_prev1_valid <= 1'b0;
                            ref_prev2_valid <= 1'b0;
                            post_ref_cnt <= 7'd0;
                            use_strong_r <= 1'b0;
                            refT_N_r <= (1 << (PIXEL_WIDTH-1)); refL_N_r <= (1 << (PIXEL_WIDTH-1));
                            refT_N_u_r <= (1 << (PIXEL_WIDTH-1)); refL_N_u_r <= (1 << (PIXEL_WIDTH-1));
                            refT_N_v_r <= (1 << (PIXEL_WIDTH-1)); refL_N_v_r <= (1 << (PIXEL_WIDTH-1));
                            sad_c_planar <= 32'd0; sad_c_dc <= 32'd0;
                            sad_c_hor <= 32'd0; sad_c_ver <= 32'd0; sad_c_34 <= 32'd0;
                            best_chroma_pred_mode <= 3'd4;
                            best_chroma_dir <= 6'd0;
                            reset_eval_pass();
                        end
                    end
                end

                S_LOAD_REF: begin
                    if (ref_valid) begin
                        ref_buf[ref_idx] <= ref_sample;
                        // Unfiltered boundaries at idx == 2N or 4N
                        if (ref_idx == N2 || ref_idx == (N << 2))
                            ref_buf_flt[ref_idx] <= ref_sample;
                        // On-the-fly 3-tap [1,2,1]/4 for interior samples (i = 1..2N-1, 2N+2..4N-1)
                        if (ref_prev2_valid &&
                            (ref_prev1_idx != 8'd0) &&
                            (ref_prev1_idx != N2) &&
                            (ref_prev1_idx != (N2 + 8'd1)) &&
                            (ref_prev1_idx != (N << 2))) begin
                            ref_buf_flt[ref_prev1_idx] <=
                                ({2'b0, ref_prev2_s} + {1'b0, ref_prev1_s, 1'b0} + {2'b0, ref_sample} + 12'd2) >> 2;
                        end
                        ref_prev2_valid <= ref_prev1_valid;
                        ref_prev2_s     <= ref_prev1_s;
                        ref_prev1_valid <= 1'b1;
                        ref_prev1_idx   <= ref_idx;
                        ref_prev1_s     <= ref_sample;

                        if (ref_idx == (8'd1 + N))
                            refT_N_r <= ref_sample;
                        if (ref_idx == (N2 + 8'd1 + N))
                            refL_N_r <= ref_sample;
                        if (ref_idx <= N2) begin
                            ref_buf_u[ref_idx[6:0]] <= ref_sample_u;
                            ref_buf_v[ref_idx[6:0]] <= ref_sample_v;
                        end
                        if (ref_idx == (8'd1 + N_C)) begin
                            refT_N_u_r <= ref_sample_u;
                            refT_N_v_r <= ref_sample_v;
                        end
                        if (ref_idx == (N + 8'd1 + N_C)) begin
                            refL_N_u_r <= ref_sample_u;
                            refL_N_v_r <= ref_sample_v;
                        end

                        if (ref_last && lat_full_35_en && (lat_pu_size_log2 >= 3'd3)) begin
                            post_ref_cnt <= 7'd0;
                        end
                    end
                end

                S_POST_REF: begin
                    if (post_ref_cnt == 7'd0) begin
                        // Fix up corner ref[0] and first left ref[2N+1], and check 32x32 strong smoothing
                        ref_buf_flt[0]        <= ({2'b0, ref_buf[1]} + {1'b0, ref_buf[0], 1'b0} + {2'b0, ref_buf[N2 + 8'd1]} + 12'd2) >> 2;
                        ref_buf_flt[N2 + 8'd1]<= ({2'b0, ref_buf[0]} + {1'b0, ref_buf[N2 + 8'd1], 1'b0} + {2'b0, ref_buf[N2 + 8'd2]} + 12'd2) >> 2;
                        use_strong_r          <= strong_cond_32;
                        strong_delta_top_r    <= $signed({1'b0, ref_buf[64]})  - $signed({1'b0, ref_buf[0]});
                        strong_delta_left_r   <= $signed({1'b0, ref_buf[128]}) - $signed({1'b0, ref_buf[0]});
                        post_ref_cnt          <= 7'd1;
                    end else if (use_strong_r && post_ref_cnt <= 7'd64) begin
                        // 32x32 Strong Intra Smoothing bilinear overwrite on ref_buf_flt (corner ref[0] stays raw ref_buf[0])
                        if (post_ref_cnt == 7'd1)
                            ref_buf_flt[0] <= ref_buf[0];
                        begin : blk_strong_wr
                            reg signed [PIXEL_WIDTH+7:0] bt, bl;
                            bt = $signed({7'b0, ref_buf[0]}) +
                                 ((strong_delta_top_r  * $signed({1'b0, post_ref_cnt}) + 18'sd32) >>> 6);
                            bl = $signed({7'b0, ref_buf[0]}) +
                                 ((strong_delta_left_r * $signed({1'b0, post_ref_cnt}) + 18'sd32) >>> 6);
                            ref_buf_flt[post_ref_cnt]          <= bt[PIXEL_WIDTH-1:0];
                            ref_buf_flt[8'd64 + post_ref_cnt]  <= bl[PIXEL_WIDTH-1:0];
                        end
                        post_ref_cnt <= post_ref_cnt + 7'd1;
                    end
                end

                S_ANG_EXT: begin
                    if (ext_phase == 1'b0) begin
                        // Positive main reference: write 32 + 0 .. 32 + 2N into lane_ext_0..3
                        ext_wr_en   <= 1'b1;
                        ext_wr_addr <= 7'd32 + ext_cnt;
                        for (li = 0; li < 4; li = li + 1) begin
                            if (lane_is_vert_r[li])
                                ext_wr_data[li] <= lane_uses_flt_r[li] ? ref_buf_flt[pos_top_idx]  : ref_buf[pos_top_idx];
                            else
                                ext_wr_data[li] <= lane_uses_flt_r[li] ? ref_buf_flt[pos_left_idx] : ref_buf[pos_left_idx];
                        end
                        if (ext_cnt == ext_2N_cur) begin
                            ext_cnt <= 7'd0;
                            if (ext_neg_needed) begin
                                ext_phase <= 1'b1;
                                for (li = 0; li < 4; li = li + 1)
                                    neg_acc[li] <= {8'd0, lane_inv_angle_r[li]} + 21'd128;
                            end
                        end else begin
                            ext_cnt <= ext_cnt + 7'd1;
                        end
                    end else begin
                        // Negative side extension: write 31 - ext_cnt for ext_cnt = 0 .. N-1
                        ext_wr_en   <= 1'b1;
                        ext_wr_addr <= 7'd31 - ext_cnt;
                        begin : blk_neg_wr
                            reg [7:0] ns0, ns1, ns2, ns3;
                            ns0 = map_ref_phys(!lane_is_vert_r[0], neg_sidx_0, {1'b0, ext_2N_cur});
                            ns1 = map_ref_phys(!lane_is_vert_r[1], neg_sidx_1, {1'b0, ext_2N_cur});
                            ns2 = map_ref_phys(!lane_is_vert_r[2], neg_sidx_2, {1'b0, ext_2N_cur});
                            ns3 = map_ref_phys(!lane_is_vert_r[3], neg_sidx_3, {1'b0, ext_2N_cur});
                            ext_wr_data[0] <= lane_uses_flt_r[0] ? ref_buf_flt[ns0] : ref_buf[ns0];
                            ext_wr_data[1] <= lane_uses_flt_r[1] ? ref_buf_flt[ns1] : ref_buf[ns1];
                            ext_wr_data[2] <= lane_uses_flt_r[2] ? ref_buf_flt[ns2] : ref_buf[ns2];
                            ext_wr_data[3] <= lane_uses_flt_r[3] ? ref_buf_flt[ns3] : ref_buf[ns3];
                        end
                        if (ext_cnt == (ext_N_cur - 7'd1)) begin
                            ext_cnt   <= 7'd0;
                            ext_phase <= 1'b0;
                        end else begin
                            ext_cnt <= ext_cnt + 7'd1;
                            for (li = 0; li < 4; li = li + 1)
                                neg_acc[li] <= neg_acc[li] + {8'd0, lane_inv_angle_r[li]};
                        end
                    end
                end

                S_EVAL: begin
                    had_start <= 1'b0;
                    // Stage q0 -> q1
                    if (req_active) begin
                        orig_rd_addr <= { (lat_pu_y + cy), (lat_pu_x + cx) };
                        if (!is_ang_pass)
                            orig_c_rd_addr <= { (lat_pu_y[5:1] + cy[4:0]), (lat_pu_x[5:1] + cx[4:0]) };
                        cx_q1 <= cx; cy_q1 <= cy;
                        sx_q1 <= sub_x; sy_q1 <= sub_y;
                        eval_q1 <= 1'b1;
                        eval_c_q1 <= (!is_ang_pass) && ({2'b00, cy} < N_C && {2'b00, cx} < N_C);

                        if (sub_x == 2'd3) begin
                            sub_x <= 2'd0;
                            if (sub_y == 2'd3) begin
                                sub_y <= 2'd0;
                                if (tile_x == eff_tile_max) begin
                                    tile_x <= 3'd0;
                                    if (tile_y == eff_tile_max) begin
                                        tile_y <= 3'd0;
                                        req_active <= 1'b0;
                                    end else begin
                                        tile_y <= tile_y + 3'd1;
                                    end
                                end else begin
                                    tile_x <= tile_x + 3'd1;
                                end
                            end else begin
                                sub_y <= sub_y + 2'd1;
                            end
                        end else begin
                            sub_x <= sub_x + 2'd1;
                        end
                    end else begin
                        eval_q1   <= 1'b0;
                        eval_c_q1 <= 1'b0;
                    end

                    // Stage q1 -> q2
                    cx_q2 <= cx_q1; cy_q2 <= cy_q1;
                    sx_q2 <= sx_q1; sy_q2 <= sy_q1;
                    eval_q2 <= eval_q1;
                    eval_c_q2 <= eval_c_q1;
                    if (eval_q1) begin
                        if (!is_ang_pass) begin
                            planar_h_q2 <= wL_q1 + wR_q1;
                            planar_v_q2 <= wT_q1 + wB_q1;
                            pred_hor_q2 <= pred_hor_eff_q1;
                            pred_ver_q2 <= pred_ver_eff_q1;
                        end else begin
                            for (li = 0; li < 4; li = li + 1) begin
                                ang_idx0_q2[li] <= clamped_idx0[li];
                                ang_idx1_q2[li] <= clamped_idx1[li];
                                ang_frac_q2[li] <= calc_frac[li];
                            end
                        end
                    end
                    if (eval_c_q1) begin
                        planar_hu_q2  <= wL_u_q1 + wR_u_q1;
                        planar_vu_q2  <= wT_u_q1 + wB_u_q1;
                        planar_hv_q2  <= wL_v_q1 + wR_v_q1;
                        planar_vv_q2  <= wT_v_q1 + wB_v_q1;
                        pred_hor_u_q2 <= pred_hor_u_q1;
                        pred_ver_u_q2 <= pred_ver_u_q1;
                        pred_34_u_q2  <= pred_34_u_q1;
                        pred_hor_v_q2 <= pred_hor_v_q1;
                        pred_ver_v_q2 <= pred_ver_v_q1;
                        pred_34_v_q2  <= pred_34_v_q1;
                    end

                    // Stage q2 -> q3 (captures synchronous orig_rd_data & LUTRAM reads)
                    eval_q3 <= eval_q2;
                    sx_q3 <= sx_q2; sy_q3 <= sy_q2;
                    if (eval_q2) begin
                        orig_q3 <= orig_rd_data;
                        if (!is_ang_pass) begin
                            pred_base_q3[0] <= pred_planar_q2;
                            pred_base_q3[1] <= pred_dc;
                            pred_base_q3[2] <= pred_hor_q2;
                            pred_base_q3[3] <= pred_ver_q2;
                        end else begin
                            for (li = 0; li < 4; li = li + 1)
                                ang_frac_q3[li] <= ang_frac_q2[li];
                        end
                    end

                    eval_c_q3 <= eval_c_q2;
                    if (eval_c_q2) begin
                        ad_u_planar_q3 <= ad_u_planar;
                        ad_u_dc_q3     <= ad_u_dc;
                        ad_u_hor_q3    <= ad_u_hor;
                        ad_u_ver_q3    <= ad_u_ver;
                        ad_u_34_q3     <= ad_u_34;
                        ad_v_planar_q3 <= ad_v_planar;
                        ad_v_dc_q3     <= ad_v_dc;
                        ad_v_hor_q3    <= ad_v_hor;
                        ad_v_ver_q3    <= ad_v_ver;
                        ad_v_34_q3     <= ad_v_34;
                    end

                    if (eval_c_q3) begin
                        sad_c_planar <= sad_c_planar + {22'd0, ad_u_planar_q3} + {22'd0, ad_v_planar_q3};
                        sad_c_dc     <= sad_c_dc     + {22'd0, ad_u_dc_q3}     + {22'd0, ad_v_dc_q3};
                        sad_c_hor    <= sad_c_hor    + {22'd0, ad_u_hor_q3}    + {22'd0, ad_v_hor_q3};
                        sad_c_ver    <= sad_c_ver    + {22'd0, ad_u_ver_q3}    + {22'd0, ad_v_ver_q3};
                        sad_c_34     <= sad_c_34     + {22'd0, ad_u_34_q3}     + {22'd0, ad_v_34_q3};
                    end

                    // Stage q3: write 4x4 residual buffers & trigger Hadamard
                    if (eval_q3) begin
                        diff_buf_0[{wr_bank, sy_q3, sx_q3}] <= diff_0;
                        diff_buf_1[{wr_bank, sy_q3, sx_q3}] <= diff_1;
                        diff_buf_2[{wr_bank, sy_q3, sx_q3}] <= diff_2;
                        diff_buf_3[{wr_bank, sy_q3, sx_q3}] <= diff_3;
                        if (sx_q3 == 2'd3 && sy_q3 == 2'd3) begin
                            had_start <= 1'b1;
                            rd_bank   <= wr_bank;
                            wr_bank   <= ~wr_bank;
                        end
                    end

                    if (had_done_p) begin
                        satd_acc[0] <= satd_acc[0] + satd_0;
                        satd_acc[1] <= satd_acc[1] + satd_1;
                        satd_acc[2] <= satd_acc[2] + satd_2;
                        satd_acc[3] <= satd_acc[3] + satd_3;
                        tiles_acc   <= tiles_acc + 7'd1;
                    end
                end

                S_HADAMARD: begin
                    had_start <= 1'b0;
                    if (had_done_p) begin
                        satd_acc[0] <= satd_acc[0] + satd_0;
                        satd_acc[1] <= satd_acc[1] + satd_1;
                        satd_acc[2] <= satd_acc[2] + satd_2;
                        satd_acc[3] <= satd_acc[3] + satd_3;
                        tiles_acc   <= tiles_acc + 7'd1;
                    end else if (tiles_acc == eff_total_tiles) begin
                        rd_cost_r[0] <= eff_rd_0;
                        rd_cost_r[1] <= eff_rd_1;
                        rd_cost_r[2] <= eff_rd_2;
                        rd_cost_r[3] <= eff_rd_3;
                    end
                end

                S_PASS_PICK: begin
                    if (!is_subsampled_pass) begin
                        if (lane_en[0]) tested_full_mask[lane_mode[0]] <= 1'b1;
                        if (lane_en[1]) tested_full_mask[lane_mode[1]] <= 1'b1;
                        if (lane_en[2]) tested_full_mask[lane_mode[2]] <= 1'b1;
                        if (lane_en[3]) tested_full_mask[lane_mode[3]] <= 1'b1;
                        if (pass_win_cost < best_cost) begin
                            best_cost <= pass_win_cost;
                            best_mode <= pass_win_mode;
                        end
                    end
                    if (pass_id == 3'd1) begin
                        best_coarse_mode <= pass_win_mode;
                        best_coarse_cost <= pass_win_cost;
                    end else if (pass_id == 3'd2) begin
                        if (pass_win_cost < best_coarse_cost) begin
                            best_coarse_mode <= pass_win_mode;
                            best_coarse_cost <= pass_win_cost;
                        end
                        p3_scan_idx <= 3'd0;
                        p3_cnt_r    <= 4'd0;
                        p3_seen_mask <= tested_full_mask |
                            ((lat_pu_size_log2 != 3'd5) ? (
                                (lane_en[0] ? (35'd1 << lane_mode[0]) : 35'd0) |
                                (lane_en[1] ? (35'd1 << lane_mode[1]) : 35'd0) |
                                (lane_en[2] ? (35'd1 << lane_mode[2]) : 35'd0) |
                                (lane_en[3] ? (35'd1 << lane_mode[3]) : 35'd0)
                            ) : 35'd0);
                    end
                end

                S_PASS_P3: begin
                    if ((p3_cand_m >= 6'd2) && (p3_cand_m <= 6'd34) &&
                        !p3_seen_mask[p3_cand_m] && (p3_cnt_r < 4'd8)) begin
                        p3_cands_r[p3_cnt_r[2:0]] <= p3_cand_m;
                        p3_seen_mask[p3_cand_m]   <= 1'b1;
                        p3_cnt_r                  <= p3_cnt_r + 4'd1;
                    end
                    p3_scan_idx <= p3_scan_idx + 3'd1;
                end

                S_PASS_LOAD: begin
                    if (pass_id == 3'd0) begin
                        tested_coarse_mask[6'd0]  <= 1'b1;
                        tested_coarse_mask[6'd1]  <= 1'b1;
                        tested_coarse_mask[6'd10] <= 1'b1;
                        tested_coarse_mask[6'd26] <= 1'b1;
                        if (lat_full_35_en) begin
                            pass_id <= 3'd1;
                            load_lane_modes(6'd2, 6'd6, 6'd14, 6'd18, 4'b1111);
                            ext_phase <= 1'b0; ext_cnt <= 7'd0;
                            reset_eval_pass();
                        end
                    end else if (pass_id == 3'd1) begin
                        tested_coarse_mask[6'd2]  <= 1'b1;
                        tested_coarse_mask[6'd6]  <= 1'b1;
                        tested_coarse_mask[6'd14] <= 1'b1;
                        tested_coarse_mask[6'd18] <= 1'b1;
                        pass_id <= 3'd2;
                        load_lane_modes(6'd22, 6'd30, 6'd34, p2_slot3_mpm, 4'b1111);
                        ext_phase <= 1'b0; ext_cnt <= 7'd0;
                        reset_eval_pass();
                    end else if (pass_id == 3'd2) begin
                        if (p3_cnt_r > 4'd0) begin
                            pass_id <= 3'd3;
                            load_lane_modes(
                                (p3_cnt_r > 4'd0) ? p3_cands_r[0] : 6'd2,
                                (p3_cnt_r > 4'd1) ? p3_cands_r[1] : 6'd2,
                                (p3_cnt_r > 4'd2) ? p3_cands_r[2] : 6'd2,
                                (p3_cnt_r > 4'd3) ? p3_cands_r[3] : 6'd2,
                                { (p3_cnt_r > 4'd3), (p3_cnt_r > 4'd2), (p3_cnt_r > 4'd1), (p3_cnt_r > 4'd0) }
                            );
                            if (p3_cnt_r > 4'd4) begin
                                rem_q[0] <= p3_cands_r[4];
                                rem_q[1] <= p3_cands_r[5];
                                rem_q[2] <= p3_cands_r[6];
                                rem_q[3] <= p3_cands_r[7];
                                rem_q_cnt <= p3_rem_w[2:0];
                            end else begin
                                rem_q_cnt <= 3'd0;
                            end
                            ext_phase <= 1'b0; ext_cnt <= 7'd0;
                            reset_eval_pass();
                        end
                    end else if (pass_id == 3'd3) begin
                        if (rem_q_cnt > 3'd0) begin
                            pass_id <= 3'd4;
                            load_lane_modes(
                                rem_q[0],
                                (rem_q_cnt > 3'd1) ? rem_q[1] : 6'd2,
                                (rem_q_cnt > 3'd2) ? rem_q[2] : 6'd2,
                                (rem_q_cnt > 3'd3) ? rem_q[3] : 6'd2,
                                { (rem_q_cnt > 3'd3), (rem_q_cnt > 3'd2), (rem_q_cnt > 3'd1), 1'b1 }
                            );
                            rem_q_cnt <= 3'd0;
                            ext_phase <= 1'b0; ext_cnt <= 7'd0;
                            reset_eval_pass();
                        end
                    end

                    if (do_dm_launch) begin
                        load_lane_modes(best_mode, best_mode, 6'd2, 6'd2, 4'b0011);
                        lane_uses_flt_r[0] <= 1'b0;
                        lane_uses_flt_r[1] <= 1'b0;
                        ext_phase <= 1'b0; ext_cnt <= 7'd0;
                        dm_cx <= 5'd0; dm_cy <= 5'd0;
                        req_active <= 1'b1;
                        dm_eval_q1 <= 1'b0; dm_eval_q2 <= 1'b0; dm_eval_q3 <= 1'b0; dm_eval_q4 <= 1'b0;
                        sad_c_dm_r <= 32'd0;
                    end
                end

                S_CHROMA_ANG_EXT: begin
                    // Lane 0 fills U from ref_buf_u; Lane 1 fills V from ref_buf_v
                    if (ext_phase == 1'b0) begin
                        ext_wr_en   <= 1'b1;
                        ext_wr_addr <= 7'd32 + ext_cnt;
                        begin : blk_cmn_pos
                            reg [7:0] pidx;
                            pidx = map_ref_phys(lane_is_vert_r[0], ext_cnt, {1'b0, ext_2N_cur});
                            ext_wr_data[0] <= ref_buf_u[pidx[6:0]];
                            ext_wr_data[1] <= ref_buf_v[pidx[6:0]];
                        end
                        if (ext_cnt == ext_2N_cur) begin
                            ext_cnt <= 7'd0;
                            if (ext_neg_needed) begin
                                ext_phase  <= 1'b1;
                                neg_acc[0] <= {8'd0, lane_inv_angle_r[0]} + 21'd128;
                            end
                        end else begin
                            ext_cnt <= ext_cnt + 7'd1;
                        end
                    end else begin
                        ext_wr_en   <= 1'b1;
                        ext_wr_addr <= 7'd31 - ext_cnt;
                        begin : blk_cmn_neg
                            reg [7:0] ns;
                            ns = map_ref_phys(!lane_is_vert_r[0], neg_sidx_0, {1'b0, ext_2N_cur});
                            ext_wr_data[0] <= ref_buf_u[ns[6:0]];
                            ext_wr_data[1] <= ref_buf_v[ns[6:0]];
                        end
                        if (ext_cnt == (ext_N_cur - 7'd1)) begin
                            ext_cnt   <= 7'd0;
                            ext_phase <= 1'b0;
                        end else begin
                            ext_cnt    <= ext_cnt + 7'd1;
                            neg_acc[0] <= neg_acc[0] + {8'd0, lane_inv_angle_r[0]};
                        end
                    end
                end

                S_CHROMA_DM: begin
                    // q0 -> q1
                    if (req_active) begin
                        orig_c_rd_addr <= { (lat_pu_y[5:1] + dm_cy), (lat_pu_x[5:1] + dm_cx) };
                        dm_cx_q1 <= dm_cx;
                        dm_cy_q1 <= dm_cy;
                        dm_eval_q1 <= 1'b1;
                        if ({3'd0, dm_cx} == (N_C - 8'd1)) begin
                            dm_cx <= 5'd0;
                            if ({3'd0, dm_cy} == (N_C - 8'd1)) begin
                                dm_cy <= 5'd0;
                                req_active <= 1'b0;
                            end else begin
                                dm_cy <= dm_cy + 5'd1;
                            end
                        end else begin
                            dm_cx <= dm_cx + 5'd1;
                        end
                    end else begin
                        dm_eval_q1 <= 1'b0;
                    end

                    // q1 -> q2
                    dm_eval_q2 <= dm_eval_q1;
                    if (dm_eval_q1) begin
                        ang_idx0_q2[0] <= clamped_idx0[0];
                        ang_idx1_q2[0] <= clamped_idx1[0];
                        ang_frac_q2[0] <= calc_frac[0];
                    end

                    // q2 -> q3
                    dm_eval_q3 <= dm_eval_q2;
                    if (dm_eval_q2) begin
                        dm_orig_u_q3   <= orig_u_rd_data;
                        dm_orig_v_q3   <= orig_v_rd_data;
                        ang_frac_q3[0] <= ang_frac_q2[0];
                    end

                    // q3 -> q4 (breaks DSP -> abs -> SAD accumulator path for 180 MHz)
                    dm_eval_q4 <= dm_eval_q3;
                    if (dm_eval_q3) begin
                        dm_orig_u_q4 <= dm_orig_u_q3;
                        dm_orig_v_q4 <= dm_orig_v_q3;
                        dm_pred_u_q4 <= dm_pred_u;
                        dm_pred_v_q4 <= dm_pred_v;
                    end

                    // q4: accumulate U + V SAD for DM mode
                    if (dm_eval_q4) begin
                        sad_c_dm_r <= sad_c_dm_r + {22'd0, dm_ad_u} + {22'd0, dm_ad_v};
                    end
                    dm_custom_valid <= 1'b1;
                end

                S_DONE: begin
                    rmd_done <= 1'b1;
                    if (cost_cand4 <= cost_cand0 && cost_cand4 <= cost_cand1 && cost_cand4 <= cost_cand2 && cost_cand4 <= cost_cand3) begin
                        best_chroma_pred_mode <= 3'd4;
                        best_chroma_dir       <= dir_cand4;
                    end else if (cost_cand0 <= cost_cand1 && cost_cand0 <= cost_cand2 && cost_cand0 <= cost_cand3) begin
                        best_chroma_pred_mode <= 3'd0;
                        best_chroma_dir       <= dir_cand0;
                    end else if (cost_cand1 <= cost_cand2 && cost_cand1 <= cost_cand3) begin
                        best_chroma_pred_mode <= 3'd1;
                        best_chroma_dir       <= dir_cand1;
                    end else if (cost_cand2 <= cost_cand3) begin
                        best_chroma_pred_mode <= 3'd2;
                        best_chroma_dir       <= dir_cand2;
                    end else begin
                        best_chroma_pred_mode <= 3'd3;
                        best_chroma_dir       <= dir_cand3;
                    end
                end
            endcase
        end
    end

    always @(*) begin
        next_state = state;
        case (state)
            S_IDLE:     if (start && pu_size_log2 <= 3'd5) next_state = S_LOAD_REF;
            S_LOAD_REF: if (ref_valid && ref_last)
                            next_state = (lat_full_35_en && (lat_pu_size_log2 >= 3'd3)) ? S_POST_REF : S_EVAL;
            S_POST_REF: if ((post_ref_cnt == 7'd0 && !strong_cond_32) || (post_ref_cnt == 7'd64 && use_strong_r))
                            next_state = S_EVAL;
            S_ANG_EXT:  if ((ext_phase == 1'b0 && ext_cnt == ext_2N_cur && !ext_neg_needed) ||
                            (ext_phase == 1'b1 && ext_cnt == (ext_N_cur - 7'd1)))
                            next_state = S_EVAL;
            S_EVAL:     if (!req_active && !eval_q1 && !eval_q2 && !eval_q3 && !eval_c_q3) next_state = S_HADAMARD;
            S_HADAMARD: if (!had_done_p && (tiles_acc == eff_total_tiles)) next_state = S_PASS_PICK;
            S_PASS_PICK: next_state = (pass_id == 3'd2) ? S_PASS_P3 : S_PASS_LOAD;
            S_PASS_P3:   if (p3_scan_idx == 3'd7) next_state = S_PASS_LOAD;
            S_PASS_LOAD: begin
                if (pass_id == 3'd0)
                    next_state = lat_full_35_en ? S_ANG_EXT : S_DONE;
                else if (pass_id == 3'd1)
                    next_state = S_ANG_EXT;
                else if (pass_id == 3'd2)
                    next_state = (p3_cnt_r > 4'd0) ? S_ANG_EXT : (win_needs_dm ? S_CHROMA_ANG_EXT : S_DONE);
                else if (pass_id == 3'd3)
                    next_state = (rem_q_cnt > 3'd0) ? S_ANG_EXT : (win_needs_dm ? S_CHROMA_ANG_EXT : S_DONE);
                else
                    next_state = win_needs_dm ? S_CHROMA_ANG_EXT : S_DONE;
            end
            S_CHROMA_ANG_EXT: if ((ext_phase == 1'b0 && ext_cnt == ext_2N_cur && !ext_neg_needed) ||
                                  (ext_phase == 1'b1 && ext_cnt == (ext_N_cur - 7'd1)))
                                  next_state = S_CHROMA_DM;
            S_CHROMA_DM: if (!req_active && !dm_eval_q1 && !dm_eval_q2 && !dm_eval_q3 && !dm_eval_q4) next_state = S_DONE;
            S_DONE:     next_state = S_IDLE;
            default:    next_state = S_IDLE;
        endcase
    end

endmodule
