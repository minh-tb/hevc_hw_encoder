`timescale 1ns/1ps
`include "parameter_pkg.vh"

//=============================================================================
// fme_search.v
// Multi-Tile Fractional Motion Estimation (HPEL + QPEL) w/ Catch #2 Area
// Normalization, Exp-Golomb MVD Rate, and Four-Lane Luma Interpolation
//
// Motion search coverage
//   - Size modes (X/Z-safe for legacy 4x4 TBs):
//       * 4x4 / legacy : 1 tile  (0,0),                   area shift << 0
//       * 8x8          : 4 tiles (0,0),(4,0),(0,4),(4,4), area shift << 0
//       * 16x16        : 4 tiles (0,0),(8,0),(0,8),(8,8), area shift << 2 (Catch #2)
//       * 32x32        : 4 tiles (0,0),(16,0),(0,16),(16,16), area shift << 4 (Catch #2)
//   - Evaluates pt=8 (exact {tz_best_mv, 0} via integer bypass of u_filter)
//     in HPEL pass for apples-to-apples 4-tile integer vs subpel comparison
//   - Sequential S_PICK_BEST shares a single MVD rate evaluator after all tiles
//=============================================================================

module fme_search #(
    parameter PIXEL_WIDTH  = `PIXEL_WIDTH,
    parameter CU_COORD_W   = 6,
    parameter MV_W         = `MV_TOTAL_BITS - `MV_FRAC_BITS, // 10
    parameter BEST_SAD_W   = 12,                             // Override in inter_pred_top
    parameter COST_W       = 20,                             // 20 default; override 22 for 64x64
    parameter MV_TOTAL_BITS= `MV_TOTAL_BITS,                 // 12
    parameter SHARED_FIR = (PIXEL_WIDTH == 12)
)(
    input wire weighted,
    input wire [15:0] tap_current,tap0,
    input  wire                         clk,
    input  wire [1:0] depth_code,
    input  wire                         rst_n,

    // Control
    input  wire                         fme_start,
    output reg                          fme_done,

    // CU info
    input  wire [CU_COORD_W-1:0]        cu_x,
    input  wire [CU_COORD_W-1:0]        cu_y,
    input  wire [PIXEL_WIDTH*16-1:0]    cu_orig_flat,

    // From TZ Search (Integer precision)
    input  wire signed [MV_W-1:0]       tz_best_mv_x,
    input  wire signed [MV_W-1:0]       tz_best_mv_y,
    input  wire [BEST_SAD_W-1:0]        tz_best_sad,

    // To/From ref_frame_buffer / ref_search_cache (Fetching 12x12 window)
    output reg                          ref_req_valid,
    output reg  signed [11:0]           ref_req_x,
    output reg  signed [11:0]           ref_req_y,
    input  wire                         ref_req_ready,
    input  wire                         ref_resp_valid,
    input  wire [PIXEL_WIDTH*144-1:0]   ref_resp_y_flat,

    // Output Quarter-Pel MV & distortion
    output reg  signed [MV_TOTAL_BITS-1:0] fme_mv_x,
    output reg  signed [MV_TOTAL_BITS-1:0] fme_mv_y,
    output reg  [BEST_SAD_W-1:0]           fme_sad,

    // optional ports (X/Z-safe)
    input  wire [2:0]                      cu_size_log2,
    input  wire signed [MV_TOTAL_BITS-1:0] mvp_x_qp,
    input  wire signed [MV_TOTAL_BITS-1:0] mvp_y_qp,
    input  wire [17:0]                     lambda_motion_q8,
    output wire [3:0]                      orig_tile_idx,
    input  wire [PIXEL_WIDTH*16-1:0]       orig_tile_data,
    // Mode 0: HPEL+QPEL FME | 1: Eval MV & save pred_l0_tiles | 2: Eval BI blend | 3: Eval Uni MV
    input  wire [1:0]                      eval_mode_in,
    input  wire                            bi_refine_en,
    input  wire signed [MV_TOTAL_BITS-1:0] eval_mv_x_qp,
    input  wire signed [MV_TOTAL_BITS-1:0] eval_mv_y_qp,

    // rectangular PU geometry (X/Z-safe for square CUs)
    input  wire                            pu_rect_en,
    input  wire [2:0]                      pu_grid_w,
    input  wire [2:0]                      pu_grid_h,
    input  wire                            pu_stride_8
);


    // COST_W parameterized above (20 default; 22 for 64x64 Inter)

    // =========================================================================
    // FSM States
    // =========================================================================
    localparam [3:0]
        S_IDLE      = 4'd0,
        S_REQ       = 4'd1,
        S_WAIT_REF  = 4'd2,
        S_FEED      = 4'd3,
        S_FEED_WAIT = 4'd4,
        S_SAD_WAIT  = 4'd5,
        S_PICK_BEST = 4'd6,
        S_PICK_DONE = 4'd7;

    reg [3:0] state;

    // =========================================================================
    // Latched Configuration & Tile Geometry
    // =========================================================================
    reg [CU_COORD_W-1:0]           cu_x_r, cu_y_r;
    reg [PIXEL_WIDTH*16-1:0]       orig_r;
    reg [PIXEL_WIDTH*16-1:0]       orig_tile_r;
    reg [PIXEL_WIDTH*144-1:0]      ref_12x12;
    reg signed [MV_W-1:0]          base_mv_x, base_mv_y;
    reg [COST_W-1:0]               tz_best_sad_r;
    reg signed [MV_TOTAL_BITS-1:0] mvp_x_qp_r, mvp_y_qp_r;
    reg [17:0]                     lambda_motion_r;
    reg [2:0]                      size_mode_r;
    reg [1:0]                      mode_r;
    reg                            bi_ref_r;
    reg                            single_pass_r;
    reg                            rect_en_r, stride_8_r;
    reg [2:0]                      grid_w_r, grid_h_r;
    reg [4:0]                      rect_tiles_r;

`ifdef SYNTHESIS
    wire       in_rect_en  = pu_rect_en;
    wire [2:0] in_grid_w   = pu_grid_w;
    wire [2:0] in_grid_h   = pu_grid_h;
    wire       in_stride_8 = pu_stride_8;
`else
    wire       in_rect_en  = (pu_rect_en === 1'b1);
    wire [2:0] in_grid_w   = ((^pu_grid_w === 1'b0) || (^pu_grid_w === 1'b1)) ? pu_grid_w : 3'd4;
    wire [2:0] in_grid_h   = ((^pu_grid_h === 1'b0) || (^pu_grid_h === 1'b1)) ? pu_grid_h : 3'd4;
    wire       in_stride_8 = (pu_stride_8 === 1'b1);
`endif

    function automatic [4:0] calc_grid_tiles;
        input [2:0] w, h;
        begin
            case ({w, h})
                {3'd4, 3'd1}, {3'd1, 3'd4}: calc_grid_tiles = 5'd4;
                {3'd4, 3'd2}, {3'd2, 3'd4}: calc_grid_tiles = 5'd8;
                {3'd4, 3'd3}, {3'd3, 3'd4}: calc_grid_tiles = 5'd12;
                {3'd4, 3'd4}:               calc_grid_tiles = 5'd16;
                {3'd2, 3'd2}:               calc_grid_tiles = 5'd4;
                {3'd2, 3'd1}, {3'd1, 3'd2}: calc_grid_tiles = 5'd2;
                default:                    calc_grid_tiles = 5'd16;
            endcase
        end
    endfunction

    function automatic [1:0] fme_rect_gx;
        input [2:0] gw, gh;
        input [1:0] tidx;
        begin
            case (gw)
                3'd1:    fme_rect_gx = 2'd0;
                3'd2:    fme_rect_gx = {1'b0, tidx[0]};
                3'd3:    fme_rect_gx = tidx[0] ? 2'd2 : 2'd0;
                default: fme_rect_gx = (gh == 3'd1) ? tidx[1:0] :
                                       (gh == 3'd4) ? (tidx[0] ? 2'd2 : 2'd0) :
                                                      (tidx[0] ? 2'd3 : 2'd0);
            endcase
        end
    endfunction

    function automatic [1:0] fme_rect_gy;
        input [2:0] gw, gh;
        input [1:0] tidx;
        begin
            case (gh)
                3'd1:    fme_rect_gy = 2'd0;
                3'd2:    fme_rect_gy = (gw == 3'd1) ? {1'b0, tidx[0]} : {1'b0, tidx[1]};
                3'd3:    fme_rect_gy = tidx[1] ? 2'd2 : 2'd0;
                default: fme_rect_gy = (gw == 3'd1) ? tidx[1:0] :
                                       (gw == 3'd4) ? (tidx[1] ? 2'd2 : 2'd0) :
                                                      (tidx[1] ? 2'd3 : 2'd0);
            endcase
        end
    endfunction

    function automatic [3:0] fme_rect_orig_idx;
        input [2:0] gw, gh;
        input [1:0] tidx;
        reg   [1:0] gx, gy;
        begin
            gx = fme_rect_gx(gw, gh, tidx);
            gy = fme_rect_gy(gw, gh, tidx);
            case (gw)
                3'd1:    fme_rect_orig_idx = {2'b00, gy};
                3'd2:    fme_rect_orig_idx = {1'b0, gy, gx[0]};
                3'd3:    fme_rect_orig_idx = ({1'b0, gy, 1'b0} + {2'b00, gy}) + {2'b00, gx};
                default: fme_rect_orig_idx = {gy, gx};
            endcase
        end
    endfunction

    (* ram_style = "distributed" *) reg [PIXEL_WIDTH*16-1:0] pred_l0_tiles [0:3];

    reg                            is_qpel;
    reg [1:0]                      tile_idx;
    reg [3:0]                      pt_cnt;
    reg [3:0]                      cur_pt;
    reg [1:0]                      cur_sel;
    reg [3:0]                      pick_idx;

    reg signed [MV_TOTAL_BITS-1:0] cur_best_mv_x;
    reg signed [MV_TOTAL_BITS-1:0] cur_best_mv_y;
    reg signed [MV_TOTAL_BITS-1:0] win_mv_x, win_mv_y;
    reg [COST_W-1:0]               best_cost;
    reg [COST_W-1:0]               best_sad_scaled_r;
    reg [13:0]                     cand_sad [0:8]; // Max 4 * 4092 = 16368

    // 2-stage pipeline for initial base TZ rate cost (cuts 20-level fme_mvp -> best_cost path)
    reg [6:0]                      tz_mvd_bits_r;
    reg [27:0]                     tz_rate_prod_r;
    reg                            tz_cost_stage1_r;
    reg                            tz_cost_stage2_r;

    // 3-stage S_PICK_BEST pipeline registers (180 MHz timing closure)
    reg                            pick_issue_en;
    reg                            p1_valid, p1_is_pt8, p1_is_last;
    reg signed [MV_TOTAL_BITS-1:0] p1_mv_x, p1_mv_y;
    reg [6:0]                      p1_mvd_bits;
    reg [COST_W-1:0]               p1_sad_scaled;
    reg                            p2_valid, p2_is_pt8, p2_is_last;
    reg signed [MV_TOTAL_BITS-1:0] p2_mv_x, p2_mv_y;
    reg [COST_W-1:0]               p2_sad_scaled;
    reg [COST_W-1:0]               p2_rate_cost;

    wire [1:0] num_tiles_m1   = ((size_mode_r == 3'd0) && !rect_en_r) ? 2'd0 :
                                (rect_en_r && (rect_tiles_r == 5'd2)) ? 2'd1 : 2'd3;
    wire [3:0] max_pt_idx     = (mode_r != 2'd0) ? 4'd8 :
                                (!is_qpel && ((size_mode_r != 3'd0) || rect_en_r)) ? 4'd8 : 4'd7;
    wire [2:0] fme_area_shift = (size_mode_r == 3'd2) ? 3'd2 :
                                (size_mode_r == 3'd3) ? 3'd4 :
                                (size_mode_r == 3'd4) ? 3'd6 : 3'd0;

    wire [1:0] cur_rect_gx = fme_rect_gx(grid_w_r, grid_h_r, tile_idx);
    wire [1:0] cur_rect_gy = fme_rect_gy(grid_w_r, grid_h_r, tile_idx);
    wire [5:0] cur_tile_off_x = rect_en_r ? (stride_8_r ? {1'b0, cur_rect_gx, 3'b000} : {2'b00, cur_rect_gx, 2'b00}) :
        ((size_mode_r == 3'd1) ? {3'b000, tile_idx[0], 2'b00} :
         (size_mode_r == 3'd2) ? {2'b00,  tile_idx[0], 3'b000} :
         (size_mode_r == 3'd3) ? {1'b0,   tile_idx[0], 4'b0000} :
         (size_mode_r == 3'd4) ? {        tile_idx[0], 5'b00000} : 6'd0);

    wire [5:0] cur_tile_off_y = rect_en_r ? (stride_8_r ? {1'b0, cur_rect_gy, 3'b000} : {2'b00, cur_rect_gy, 2'b00}) :
        ((size_mode_r == 3'd1) ? {3'b000, tile_idx[1], 2'b00} :
         (size_mode_r == 3'd2) ? {2'b00,  tile_idx[1], 3'b000} :
         (size_mode_r == 3'd3) ? {1'b0,   tile_idx[1], 4'b0000} :
         (size_mode_r == 3'd4) ? {        tile_idx[1], 5'b00000} : 6'd0);

    assign orig_tile_idx = rect_en_r ? fme_rect_orig_idx(grid_w_r, grid_h_r, tile_idx) :
                           (size_mode_r == 3'd1) ? {2'b00, tile_idx} :
                           (size_mode_r >= 3'd2) ? {tile_idx[1], 1'b0, tile_idx[0], 1'b0} :
                                                   4'd0;

    wire [PIXEL_WIDTH*16-1:0] orig_tile_safe = (^orig_tile_data === 1'bx) ? orig_r : orig_tile_data;

    // =========================================================================
    // Candidate MV offset helper & Exp-Golomb MVD cost
    // =========================================================================
    function automatic [5:0] calc_mvd_bits_13;
        input signed [12:0] val;
        reg [12:0] abs_val;
        reg [12:0] suffix;
        begin
            abs_val = val[12] ? (~val + 13'd1) : val;
            if (abs_val == 13'd0) begin
                calc_mvd_bits_13 = 6'd1;
            end else if (abs_val == 13'd1) begin
                calc_mvd_bits_13 = 6'd3;
            end else begin
                suffix = abs_val - 13'd2;
                if (suffix < 13'd2)       calc_mvd_bits_13 = 6'd6;
                else if (suffix < 13'd6)  calc_mvd_bits_13 = 6'd8;
                else if (suffix < 13'd14) calc_mvd_bits_13 = 6'd10;
                else if (suffix < 13'd30) calc_mvd_bits_13 = 6'd12;
                else if (suffix < 13'd62) calc_mvd_bits_13 = 6'd14;
                else                      calc_mvd_bits_13 = 6'd18;
            end
        end
    endfunction

    function automatic signed [MV_TOTAL_BITS-1:0] cand_mv_offset;
        input [3:0] p;
        input       qpel_mode;
        input       is_y;
        begin
            if (p == 4'd8) begin
                cand_mv_offset = {MV_TOTAL_BITS{1'b0}};
            end else if (!is_y) begin
                if (p == 4'd0 || p == 4'd4 || p == 4'd7)      cand_mv_offset = qpel_mode ?  12'sd1 :  12'sd2;
                else if (p == 4'd2 || p == 4'd5 || p == 4'd6) cand_mv_offset = qpel_mode ? -12'sd1 : -12'sd2;
                else                                          cand_mv_offset = 12'sd0;
            end else begin
                if (p == 4'd1 || p == 4'd4 || p == 4'd5)      cand_mv_offset = qpel_mode ?  12'sd1 :  12'sd2;
                else if (p == 4'd3 || p == 4'd6 || p == 4'd7) cand_mv_offset = qpel_mode ? -12'sd1 : -12'sd2;
                else                                          cand_mv_offset = 12'sd0;
            end
        end
    endfunction

    wire signed [MV_TOTAL_BITS-1:0] target_mv_x = cur_best_mv_x + cand_mv_offset(pt_cnt, is_qpel, 1'b0);
    wire signed [MV_TOTAL_BITS-1:0] target_mv_y = cur_best_mv_y + cand_mv_offset(pt_cnt, is_qpel, 1'b1);

    wire [1:0] t_frac_x = target_mv_x[1:0];
    wire [1:0] t_frac_y = target_mv_y[1:0];

    wire signed [MV_W-1:0] t_int_x = target_mv_x >>> 2;
    wire signed [MV_W-1:0] t_int_y = target_mv_y >>> 2;

    wire off_x = (t_int_x == base_mv_x);
    wire off_y = (t_int_y == base_mv_y);

    wire [1:0] t_sel = (t_frac_x != 0 && t_frac_y != 0) ? 2'd2 :
                       (t_frac_x == 0 && t_frac_y != 0) ? 2'd1 : 2'd0;

    // =========================================================================
    // Window Multiplexer (11x11 from 12x12)
    // =========================================================================
    (* keep = "true" *) wire [PIXEL_WIDTH*121-1:0] ext_11x11;
    genvar gr, gc;
    generate
        for (gr = 0; gr < 11; gr = gr + 1) begin : gen_ext_r
            for (gc = 0; gc < 11; gc = gc + 1) begin : gen_ext_c
                wire [PIXEL_WIDTH-1:0] px00 = ref_12x12[PIXEL_WIDTH*( gr   *12 +  gc   ) +: PIXEL_WIDTH];
                wire [PIXEL_WIDTH-1:0] px01 = ref_12x12[PIXEL_WIDTH*( gr   *12 + (gc+1)) +: PIXEL_WIDTH];
                wire [PIXEL_WIDTH-1:0] px10 = ref_12x12[PIXEL_WIDTH*((gr+1)*12 +  gc   ) +: PIXEL_WIDTH];
                wire [PIXEL_WIDTH-1:0] px11 = ref_12x12[PIXEL_WIDTH*((gr+1)*12 + (gc+1)) +: PIXEL_WIDTH];
                assign ext_11x11[PIXEL_WIDTH*(gr*11 + gc) +: PIXEL_WIDTH] =
                    off_y ? (off_x ? px11 : px10) : (off_x ? px01 : px00);
            end
        end
    endgenerate

    // =========================================================================
    // Four-lane luma interpolation and candidate issue
    // =========================================================================
    wire filter_valid_out;
    // The shared filter is idle when it returns a result. Start the next
    // point on that edge while the previous cost enters the SAD pipeline.
    wire next_point = SHARED_FIR && state == S_FEED_WAIT &&
                      filter_valid_out && cur_pt < max_pt_idx;
    wire filter_issue = state == S_FEED || next_point;
    reg [3:0] score_pt;
    // Preserve Main10 motion decisions. The original folded search scored
    // weighted candidates using the offset alone. Final MC always uses the
    // interpolated samples. The other depths also use those samples for FME.
    wire offset_only = (PIXEL_WIDTH == 10) || (depth_code == 2'd1);
    wire [255:0] filtered14;
    wire [255:0] raw14 = offset_only ? 256'd0 : filtered14;
    reg [255:0] l0_raw[0:3];
    // The list and physical reference slots are fixed for one search.
    // Resolve the two weights at issue, before the blend DSP and SAD.
    reg [15:0] wp_tap_a, wp_tap_b;
    reg wp_enable;
    always @(posedge clk) if (state==S_IDLE && fme_start) begin
        wp_tap_a <= eval_mode_in==2'd2 ? tap0 : tap_current;
        wp_tap_b <= tap_current;
        wp_enable <= weighted === 1'b1;
    end
    wire [16*PIXEL_WIDTH-1:0] weighted_sad;
    wire bi_mode=mode_r==2;
    wire [PIXEL_WIDTH*16-1:0] filter_selected, pred_l0_tile_cur;
    wire [255:0] pred_l0_raw;
    generate if (SHARED_FIR) begin : selected_phase
        fme_luma_filter u_filter (
            .clk(clk), .rst_n(rst_n), .depth_code(depth_code),
            .valid_in(filter_issue), .frac_x(t_frac_x), .frac_y(t_frac_y),
            .ref_ext_flat(ext_11x11), .valid_out(filter_valid_out),
            .pixels(filter_selected), .interm(filtered14)
        );

        // A BI evaluation follows a completed L0 search. Read its tile in
        // parallel with interpolation, before the weighting multipliers.
        reg [PIXEL_WIDTH*16-1:0] l0_pixels;
        reg [255:0] l0_interm;
        always @(posedge clk) if (state == S_FEED) begin
            l0_pixels <= pred_l0_tiles[tile_idx];
            l0_interm <= l0_raw[tile_idx];
        end
        assign pred_l0_tile_cur = l0_pixels;
        assign pred_l0_raw = l0_interm;
    end else begin : all_phases
        wire [255:0] h14,v14,hv14;
        wire [PIXEL_WIDTH*16-1:0] h_out, v_out, hv_out;

        hpel_filter_luma #(
            .PIXEL_WIDTH (PIXEL_WIDTH),
            .BLK_SIZE    (4),
            .FOLD_MODE   (1)
        ) u_filter (
            .depth_code(depth_code),
            .clk          (clk),
            .rst_n        (rst_n),
            .valid_in     (state == S_FEED),
            .frac_x       (t_frac_x),
            .frac_y       (t_frac_y),
            .ref_ext_flat (ext_11x11),
            .valid_out    (filter_valid_out),
            .h_out_flat   (h_out),
            .v_out_flat   (v_out),
            .hv_out_flat  (hv_out),
            .h_interm_flat(h14),.v_interm_flat(v14),.hv_interm_flat(hv14)
        );
        assign filter_selected = cur_sel == 2 ? hv_out : cur_sel == 1 ? v_out : h_out;
        assign filtered14 = cur_sel == 2 ? hv14 : cur_sel == 1 ? v14 : h14;
        assign pred_l0_tile_cur = pred_l0_tiles[tile_idx];
        assign pred_l0_raw = l0_raw[tile_idx];
    end endgenerate

    // Single 4x4 SAD unit with optional L0/L1 blend.
    wire [PIXEL_WIDTH*16-1:0] bi_avg_selected;
    genvar gp;
    generate
        for (gp = 0; gp < 16; gp = gp + 1) begin : gen_bi_blend
            wp_blend #(.PIXEL_WIDTH(PIXEL_WIDTH)) unit_wp(.depth_code(depth_code),
                .pred0(bi_mode ? pred_l0_raw[16*gp +: 16] : raw14[16*gp +: 16]),
                .pred1(raw14[16*gp +: 16]),.tap0(wp_tap_a),.tap1(wp_tap_b),
                .bi(bi_mode),.pixel(weighted_sad[PIXEL_WIDTH*gp +: PIXEL_WIDTH]));
            wire [PIXEL_WIDTH:0] sum_p = {1'b0, pred_l0_tile_cur[gp*PIXEL_WIDTH +: PIXEL_WIDTH]} +
                                         {1'b0, filter_selected [gp*PIXEL_WIDTH +: PIXEL_WIDTH]} +
                                         {{PIXEL_WIDTH{1'b0}}, 1'b1};
            assign bi_avg_selected[gp*PIXEL_WIDTH +: PIXEL_WIDTH] = sum_p[PIXEL_WIDTH:1];
        end
    endgenerate
    wire [PIXEL_WIDTH*16-1:0] sad_ref_in = wp_enable ? weighted_sad : (mode_r == 2'd2) ? bi_avg_selected : filter_selected;

    // Split the weighted prediction and the SAD absolute difference.
    // orig_tile_r is held through S_SAD_WAIT until the result is consumed.
    wire [PIXEL_WIDTH*16-1:0] sad_pixels;
    wire sad_issue;
    generate if (SHARED_FIR) begin : register_sad
        reg [PIXEL_WIDTH*16-1:0] prediction;
        reg valid;
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) valid <= 1'b0;
            else valid <= filter_valid_out;
        end
        always @(posedge clk) if (filter_valid_out) prediction <= sad_ref_in;
        assign sad_pixels = prediction;
        assign sad_issue = valid;
    end else begin : direct_sad
        assign sad_pixels = sad_ref_in;
        assign sad_issue = filter_valid_out;
    end endgenerate

    wire        sad_valid_out;
    wire [11:0] tile_sad_val;

    sad_4x4 #(
        .PIXEL_WIDTH(PIXEL_WIDTH)
    ) u_sad (
        .depth_code(depth_code),
        .clk       (clk),
        .rst_n     (rst_n),
        .valid_in  (sad_issue),
        .orig_flat (orig_tile_r),
        .ref_flat  (sad_pixels),
        .valid_out (sad_valid_out),
        .sad_out   (tile_sad_val)
    );

    // =========================================================================
    // Pipelined Candidate Picker (Stage 0 MVD bits -> Stage 1 DSP mul -> Stage 2 Compare)
    // =========================================================================
    wire signed [MV_TOTAL_BITS-1:0] pick_mv_x_s0 = cur_best_mv_x + cand_mv_offset(pick_idx, is_qpel, 1'b0);
    wire signed [MV_TOTAL_BITS-1:0] pick_mv_y_s0 = cur_best_mv_y + cand_mv_offset(pick_idx, is_qpel, 1'b1);
    wire signed [12:0] pick_mvd_x_13 = $signed({pick_mv_x_s0[MV_TOTAL_BITS-1], pick_mv_x_s0}) -
                                       $signed({mvp_x_qp_r[MV_TOTAL_BITS-1], mvp_x_qp_r});
    wire signed [12:0] pick_mvd_y_13 = $signed({pick_mv_y_s0[MV_TOTAL_BITS-1], pick_mv_y_s0}) -
                                       $signed({mvp_y_qp_r[MV_TOTAL_BITS-1], mvp_y_qp_r});
    wire [6:0]  pick_mvd_bits_s0     = {1'b0, calc_mvd_bits_13(pick_mvd_x_13)} +
                                       {1'b0, calc_mvd_bits_13(pick_mvd_y_13)};
    // Catch #2: normalize evaluated tile SAD up to full-PU/CU area BEFORE adding MVD rate
    wire [23:0] pick_sad_stride_24 = stride_8_r ? {8'd0, cand_sad[pick_idx], 2'b00} : {10'd0, cand_sad[pick_idx]};
    wire [23:0] pick_sad_rect_24   = ((rect_tiles_r == 5'd2) || (rect_tiles_r == 5'd4)) ? pick_sad_stride_24 :
                                     (rect_tiles_r == 5'd8)  ? {pick_sad_stride_24[22:0], 1'b0} :
                                     (rect_tiles_r == 5'd12) ? ({pick_sad_stride_24[22:0], 1'b0} + pick_sad_stride_24) :
                                                               {pick_sad_stride_24[21:0], 2'b00};
    wire [23:0] pick_sad_sq_24     = {10'd0, cand_sad[pick_idx]} << fme_area_shift;
    wire [COST_W-1:0] pick_sad_scaled_s0 = rect_en_r ? pick_sad_rect_24[COST_W-1:0] : pick_sad_sq_24[COST_W-1:0];

    wire [27:0]       p2_rate_prod_w  = {10'd0, lambda_motion_r} * {21'd0, p1_mvd_bits};
    wire [27:0]       p2_rate_cost_28 = {8'd0, p2_rate_prod_w[27:8]};
    wire [27:0]       tz_rate_cost_28 = {8'd0, tz_rate_prod_r[27:8]};
    wire [23:0]       tz_best_sad_24  = {{(24-BEST_SAD_W){1'b0}}, tz_best_sad};
    wire [COST_W-1:0] p2_cost         = p2_sad_scaled + p2_rate_cost;
    wire              p2_improves     = p2_is_pt8 ? (p2_cost <= best_cost) : (p2_cost < best_cost);

    // Initial base TZ rate cost bits (pipelined across S_REQ so S_IDLE->best_cost adds 0 extra latency cycles)
    wire signed [12:0] tz_mvd_x_13   = $signed({tz_best_mv_x[MV_W-1], tz_best_mv_x, 2'b00}) -
                                       $signed({mvp_x_qp[MV_TOTAL_BITS-1], mvp_x_qp});
    wire signed [12:0] tz_mvd_y_13   = $signed({tz_best_mv_y[MV_W-1], tz_best_mv_y, 2'b00}) -
                                       $signed({mvp_y_qp[MV_TOTAL_BITS-1], mvp_y_qp});
    wire [6:0]  tz_mvd_bits          = ((^mvp_x_qp === 1'bx) || (^mvp_y_qp === 1'bx) || (^lambda_motion_q8 === 1'bx)) ? 7'd2 :
                                       ({1'b0, calc_mvd_bits_13(tz_mvd_x_13)} + {1'b0, calc_mvd_bits_13(tz_mvd_y_13)});

    wire eff_ref_req_ready = (ref_req_ready !== 1'b0);

    // =========================================================================
    // Main FSM
    // =========================================================================
    integer c;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state             <= S_IDLE;
            fme_done          <= 1'b0;
            ref_req_valid     <= 1'b0;
            ref_req_x         <= 12'sd0;
            ref_req_y         <= 12'sd0;
            cu_x_r            <= {CU_COORD_W{1'b0}};
            cu_y_r            <= {CU_COORD_W{1'b0}};
            orig_r            <= {(PIXEL_WIDTH*16){1'b0}};
            orig_tile_r       <= {(PIXEL_WIDTH*16){1'b0}};
            ref_12x12         <= {(PIXEL_WIDTH*144){1'b0}};
            base_mv_x         <= {MV_W{1'b0}};
            base_mv_y         <= {MV_W{1'b0}};
            tz_best_sad_r     <= {COST_W{1'b0}};
            mvp_x_qp_r        <= {MV_TOTAL_BITS{1'b0}};
            mvp_y_qp_r        <= {MV_TOTAL_BITS{1'b0}};
            lambda_motion_r   <= 18'd0;
            size_mode_r       <= 3'd0;
            mode_r            <= 2'd0;
            bi_ref_r          <= 1'b0;
            single_pass_r     <= 1'b0;
            rect_en_r         <= 1'b0;
            stride_8_r        <= 1'b0;
            grid_w_r          <= 3'd4;
            grid_h_r          <= 3'd4;
            rect_tiles_r      <= 5'd16;
            is_qpel           <= 1'b0;
            tile_idx          <= 2'd0;
            pt_cnt            <= 4'd0;
            cur_pt            <= 4'd0;
            score_pt          <= 4'd0;
            cur_sel           <= 2'd0;
            pick_idx          <= 4'd0;
            cur_best_mv_x     <= {MV_TOTAL_BITS{1'b0}};
            cur_best_mv_y     <= {MV_TOTAL_BITS{1'b0}};
            win_mv_x          <= {MV_TOTAL_BITS{1'b0}};
            win_mv_y          <= {MV_TOTAL_BITS{1'b0}};
            best_cost         <= {COST_W{1'b1}};
            best_sad_scaled_r <= {COST_W{1'b0}};
            fme_mv_x          <= {MV_TOTAL_BITS{1'b0}};
            fme_mv_y          <= {MV_TOTAL_BITS{1'b0}};
            fme_sad           <= {BEST_SAD_W{1'b0}};
            pick_issue_en     <= 1'b0;
            p1_valid          <= 1'b0;
            p1_is_pt8         <= 1'b0;
            p1_is_last        <= 1'b0;
            p1_mv_x           <= {MV_TOTAL_BITS{1'b0}};
            p1_mv_y           <= {MV_TOTAL_BITS{1'b0}};
            p1_mvd_bits       <= 7'd0;
            p1_sad_scaled     <= {COST_W{1'b0}};
            p2_valid          <= 1'b0;
            p2_is_pt8         <= 1'b0;
            p2_is_last        <= 1'b0;
            p2_mv_x           <= {MV_TOTAL_BITS{1'b0}};
            p2_mv_y           <= {MV_TOTAL_BITS{1'b0}};
            p2_sad_scaled     <= {COST_W{1'b0}};
            p2_rate_cost      <= {COST_W{1'b0}};
            tz_mvd_bits_r     <= 7'd0;
            tz_rate_prod_r    <= 28'd0;
            tz_cost_stage1_r  <= 1'b0;
            tz_cost_stage2_r  <= 1'b0;
            for (c = 0; c < 9; c = c + 1) cand_sad[c] <= 14'd0;
        end else begin
            fme_done <= 1'b0;

            if (tz_cost_stage1_r) begin
                tz_rate_prod_r   <= {10'd0, lambda_motion_r} * {21'd0, tz_mvd_bits_r};
                tz_cost_stage1_r <= 1'b0;
                tz_cost_stage2_r <= 1'b1;
            end else if (tz_cost_stage2_r) begin
                best_cost        <= best_cost + tz_rate_cost_28[COST_W-1:0];
                tz_cost_stage2_r <= 1'b0;
            end

            // The shared FIR takes at least nine cycles. The SAD
            // returns in four, so there is only one outstanding score.
            if (SHARED_FIR && filter_valid_out) score_pt <= cur_pt;
            if (SHARED_FIR && sad_valid_out)
                cand_sad[score_pt] <= cand_sad[score_pt] + {2'b00, tile_sad_val};

            if (filter_valid_out && (mode_r == 2'd1)) begin
                begin
                    pred_l0_tiles[tile_idx] <= filter_selected;
                    l0_raw[tile_idx] <= raw14;
                end
            end

            case (state)
                S_IDLE: begin
                    if (fme_start) begin : fme_start_blk
                        reg [1:0] eff_mode;
                        reg       eff_bi_ref;
                        reg       eff_single;
                        reg signed [MV_W-1:0] init_base_x, init_base_y;

                        eff_mode   = (^eval_mode_in === 1'bx) ? 2'd0 : eval_mode_in;
                        eff_bi_ref = (eff_mode == 2'd2) && (bi_refine_en === 1'b1);
                        eff_single = (eff_mode == 2'd1) || (eff_mode == 2'd3) || ((eff_mode == 2'd2) && !eff_bi_ref);

                        mode_r        <= eff_mode;
                        bi_ref_r      <= eff_bi_ref;
                        single_pass_r <= eff_single;
                        rect_en_r     <= in_rect_en;
                        stride_8_r    <= in_stride_8;
                        grid_w_r      <= in_grid_w;
                        grid_h_r      <= in_grid_h;
                        rect_tiles_r  <= calc_grid_tiles(in_grid_w, in_grid_h);
                        cu_x_r        <= cu_x;
                        cu_y_r        <= cu_y;
                        orig_r        <= cu_orig_flat;

                        if (eff_mode != 2'd0) begin
                            init_base_x = (eval_mv_x_qp >>> 2) + ((eff_bi_ref && (eval_mv_x_qp[1:0] == 2'd3)) ? 10'sd1 : 10'sd0);
                            init_base_y = (eval_mv_y_qp >>> 2) + ((eff_bi_ref && (eval_mv_y_qp[1:0] == 2'd3)) ? 10'sd1 : 10'sd0);
                            base_mv_x         <= init_base_x;
                            base_mv_y         <= init_base_y;
                            tz_best_sad_r     <= {COST_W{1'b0}};
                            cur_best_mv_x     <= eval_mv_x_qp;
                            cur_best_mv_y     <= eval_mv_y_qp;
                            win_mv_x          <= eval_mv_x_qp;
                            win_mv_y          <= eval_mv_y_qp;
                            mvp_x_qp_r        <= (^mvp_x_qp === 1'bx) ? eval_mv_x_qp : mvp_x_qp;
                            mvp_y_qp_r        <= (^mvp_y_qp === 1'bx) ? eval_mv_y_qp : mvp_y_qp;
                        end else begin
                            init_base_x = tz_best_mv_x;
                            init_base_y = tz_best_mv_y;
                            base_mv_x         <= tz_best_mv_x;
                            base_mv_y         <= tz_best_mv_y;
                            tz_best_sad_r     <= tz_best_sad_24[COST_W-1:0];
                            cur_best_mv_x     <= {tz_best_mv_x, 2'b00};
                            cur_best_mv_y     <= {tz_best_mv_y, 2'b00};
                            win_mv_x          <= {tz_best_mv_x, 2'b00};
                            win_mv_y          <= {tz_best_mv_y, 2'b00};
                            mvp_x_qp_r        <= (^mvp_x_qp === 1'bx) ? {tz_best_mv_x, 2'b00} : mvp_x_qp;
                            mvp_y_qp_r        <= (^mvp_y_qp === 1'bx) ? {tz_best_mv_y, 2'b00} : mvp_y_qp;
                        end
                        lambda_motion_r   <= (^lambda_motion_q8 === 1'bx) ? 18'd0 : lambda_motion_q8;

                        if ((^cu_size_log2 === 1'bx) || (cu_size_log2 < 3'd3)) begin
                            size_mode_r <= 3'd0;
                        end else if (cu_size_log2 == 3'd3) begin
                            size_mode_r <= 3'd1;
                        end else if (cu_size_log2 == 3'd4) begin
                            size_mode_r <= 3'd2;
                        end else if (cu_size_log2 == 3'd5) begin
                            size_mode_r <= 3'd3;
                        end else begin
                            size_mode_r <= 3'd4;
                        end

                        for (c = 0; c < 9; c = c + 1) cand_sad[c] <= 14'd0;

                        if ((eff_mode == 2'd0) && (tz_best_sad == {BEST_SAD_W{1'b0}})) begin
                            fme_mv_x         <= {tz_best_mv_x, 2'b00};
                            fme_mv_y         <= {tz_best_mv_y, 2'b00};
                            fme_sad          <= {BEST_SAD_W{1'b0}};
                            fme_done         <= 1'b1;
                            tz_cost_stage1_r <= 1'b0;
                            tz_cost_stage2_r <= 1'b0;
                            state            <= S_IDLE;
                        end else begin
                            best_cost         <= (eff_mode != 2'd0) ? {COST_W{1'b1}} : tz_best_sad_24[COST_W-1:0];
                            tz_mvd_bits_r     <= tz_mvd_bits;
                            tz_cost_stage1_r  <= (eff_mode == 2'd0);
                            tz_cost_stage2_r  <= 1'b0;
                            best_sad_scaled_r <= (eff_mode != 2'd0) ? {COST_W{1'b0}} : tz_best_sad_24[COST_W-1:0];
                            is_qpel           <= (eff_mode == 2'd2) && eff_bi_ref;
                            tile_idx          <= 2'd0;
                            ref_req_x         <= $signed({1'b0, cu_x}) + $signed({{(12-MV_W){init_base_x[MV_W-1]}}, init_base_x}) - 12'sd4;
                            ref_req_y         <= $signed({1'b0, cu_y}) + $signed({{(12-MV_W){init_base_y[MV_W-1]}}, init_base_y}) - 12'sd4;
                            ref_req_valid     <= 1'b1;
                            state             <= S_REQ;
                        end
                    end
                end

                S_REQ: begin
                    if (ref_req_valid && eff_ref_req_ready) begin
                        ref_req_valid <= 1'b0;
                        state         <= S_WAIT_REF;
                    end
                end

                S_WAIT_REF: begin
                    if (ref_resp_valid) begin
                        ref_12x12   <= ref_resp_y_flat;
                        orig_tile_r <= ((size_mode_r == 3'd0) && !rect_en_r) ? orig_r : orig_tile_safe;
                        pt_cnt      <= single_pass_r ? 4'd8 : 4'd0;
                        state       <= S_FEED;
                    end
                end

                S_FEED: begin
                    cur_sel <= t_sel;
                    cur_pt <= pt_cnt;
                    if (SHARED_FIR && pt_cnt < max_pt_idx) pt_cnt <= pt_cnt + 1'b1;
                    state <= S_FEED_WAIT;
                end

                S_FEED_WAIT: begin
                    if (filter_valid_out) begin
                        if (next_point) begin
                            cur_pt <= pt_cnt;
                            if (pt_cnt < max_pt_idx) pt_cnt <= pt_cnt + 1'b1;
                        end else state <= S_SAD_WAIT;
                    end
                end

                S_SAD_WAIT: begin
                    if (sad_valid_out) begin
                        if (!SHARED_FIR)
                            cand_sad[cur_pt] <= cand_sad[cur_pt] + {2'b00, tile_sad_val};
                        if (pt_cnt < max_pt_idx) begin
                            pt_cnt <= pt_cnt + 4'd1;
                            state  <= S_FEED;
                        end else if (tile_idx < num_tiles_m1) begin
                            tile_idx <= tile_idx + 2'd1;
                            begin : next_tile_req
                                reg [1:0] nxt;
                                reg [1:0] nxt_gx, nxt_gy;
                                reg [5:0] nx_off, ny_off;
                                nxt    = tile_idx + 2'd1;
                                nxt_gx = fme_rect_gx(grid_w_r, grid_h_r, nxt);
                                nxt_gy = fme_rect_gy(grid_w_r, grid_h_r, nxt);
                                nx_off = rect_en_r ? (stride_8_r ? {1'b0, nxt_gx, 3'b000} : {2'b00, nxt_gx, 2'b00}) :
                                         ((size_mode_r == 3'd1) ? {3'b000, nxt[0], 2'b00} :
                                          (size_mode_r == 3'd2) ? {2'b00,  nxt[0], 3'b000} :
                                          (size_mode_r == 3'd3) ? {1'b0,   nxt[0], 4'b0000} :
                                          (size_mode_r == 3'd4) ? {        nxt[0], 5'b00000} : 6'd0);
                                ny_off = rect_en_r ? (stride_8_r ? {1'b0, nxt_gy, 3'b000} : {2'b00, nxt_gy, 2'b00}) :
                                         ((size_mode_r == 3'd1) ? {3'b000, nxt[1], 2'b00} :
                                          (size_mode_r == 3'd2) ? {2'b00,  nxt[1], 3'b000} :
                                          (size_mode_r == 3'd3) ? {1'b0,   nxt[1], 4'b0000} :
                                          (size_mode_r == 3'd4) ? {        nxt[1], 5'b00000} : 6'd0);
                                ref_req_x     <= $signed({1'b0, cu_x_r}) + $signed({6'd0, nx_off}) +
                                                 $signed({{(12-MV_W){base_mv_x[MV_W-1]}}, base_mv_x}) - 12'sd4;
                                ref_req_y     <= $signed({1'b0, cu_y_r}) + $signed({6'd0, ny_off}) +
                                                 $signed({{(12-MV_W){base_mv_y[MV_W-1]}}, base_mv_y}) - 12'sd4;
                            end
                            ref_req_valid <= 1'b1;
                            state         <= S_REQ;
                        end else begin
                            pick_idx      <= single_pass_r ? 4'd8 : 4'd0;
                            pick_issue_en <= 1'b1;
                            p1_valid      <= 1'b0;
                            p2_valid      <= 1'b0;
                            if ((!is_qpel && ((size_mode_r != 3'd0) || rect_en_r)) || (mode_r != 2'd0)) begin
                                best_cost <= {COST_W{1'b1}}; // Exact 4-tile apples-to-apples comparison
                            end
                            state <= S_PICK_BEST;
                        end
                    end
                end

                S_PICK_BEST: begin
                    // Stage 0 -> Stage 1 (MV offset + MVD bits + scaled SAD)
                    if (pick_issue_en) begin
                        p1_valid      <= 1'b1;
                        p1_is_pt8     <= (pick_idx == 4'd8);
                        p1_is_last    <= (pick_idx == max_pt_idx);
                        p1_mv_x       <= pick_mv_x_s0;
                        p1_mv_y       <= pick_mv_y_s0;
                        p1_mvd_bits   <= pick_mvd_bits_s0;
                        p1_sad_scaled <= pick_sad_scaled_s0;
                        if (pick_idx < max_pt_idx) begin
                            pick_idx <= pick_idx + 4'd1;
                        end else begin
                            pick_issue_en <= 1'b0;
                        end
                    end else begin
                        p1_valid <= 1'b0;
                    end

                    // Stage 1 -> Stage 2 (DSP multiply registered into p2_rate_cost)
                    p2_valid <= (p2_valid && p2_is_last) ? 1'b0 : p1_valid;
                    if (p1_valid) begin
                        p2_is_pt8     <= p1_is_pt8;
                        p2_is_last    <= p1_is_last;
                        p2_mv_x       <= p1_mv_x;
                        p2_mv_y       <= p1_mv_y;
                        p2_sad_scaled <= p1_sad_scaled;
                        p2_rate_cost  <= p2_rate_cost_28[COST_W-1:0];
                    end

                    // Stage 2 -> Stage 3 (Compare against running best & transition on last)
                    if (p2_valid) begin
                        if (p2_improves) begin
                            best_cost         <= p2_cost;
                            best_sad_scaled_r <= p2_sad_scaled;
                            win_mv_x          <= p2_mv_x;
                            win_mv_y          <= p2_mv_y;
                        end
                        if (p2_is_last) begin
                            state <= S_PICK_DONE;
                        end
                    end
                end

                S_PICK_DONE: begin
                    if ((mode_r == 2'd0) && !is_qpel) begin
                        cur_best_mv_x <= win_mv_x;
                        cur_best_mv_y <= win_mv_y;
                        is_qpel       <= 1'b1;
                        tile_idx      <= 2'd0;
                        for (c = 0; c < 9; c = c + 1) cand_sad[c] <= 14'd0;
                        ref_req_x     <= $signed({1'b0, cu_x_r}) + $signed({{(12-MV_W){base_mv_x[MV_W-1]}}, base_mv_x}) - 12'sd4;
                        ref_req_y     <= $signed({1'b0, cu_y_r}) + $signed({{(12-MV_W){base_mv_y[MV_W-1]}}, base_mv_y}) - 12'sd4;
                        ref_req_valid <= 1'b1;
                        state         <= S_REQ;
                    end else begin
                        fme_mv_x <= win_mv_x;
                        fme_mv_y <= win_mv_y;
                        if ((mode_r == 2'd0) && (win_mv_x == {base_mv_x, 2'b00}) && (win_mv_y == {base_mv_y, 2'b00}) && ((size_mode_r != 3'd0) || rect_en_r)) begin
                            fme_sad <= tz_best_sad_r[BEST_SAD_W-1:0];
                        end else begin
                            fme_sad <= best_sad_scaled_r[BEST_SAD_W-1:0];
                        end
                        fme_done <= 1'b1;
                        state    <= S_IDLE;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
