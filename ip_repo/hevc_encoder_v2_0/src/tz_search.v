//=============================================================================
// tz_search.v
// Full-CU Tiled TZ (Test Zone) Integer-Pel Motion Estimation w/ MVD Rate &
// Monotonic Early Partial-SAD Abort
//
// Mapped from HM source:
//   TLibEncoder/TEncSearch.cpp :: TEncSearch::xTZSearch()
//   TLibEncoder/TEncSearch.cpp :: xTZ8PointSquareSearch()
//   TLibEncoder/TEncSearch.cpp :: xTZ8PointDiamondSearch()
//
// Motion search coverage
//   - Multi-tile 4x4 CU coverage:
//       * Legacy/4x4 (cu_size_log2 < 3 or X): 1 tile  (0,0), area shift << 0
//       * 8x8  (cu_size_log2 == 3):           4 tiles stride-4,  area shift << 0
//       * 16x16(cu_size_log2 == 4):          16 tiles stride-4,  area shift << 0
//       * 32x32(cu_size_log2 >= 5):          16 tiles stride-8,  area shift << 2 (Catch #2)
//   - Exp-Golomb MVD rate cost initialized per candidate before tile loop
//   - Monotonic early partial-SAD abort: stops issuing tiles once
//     (cand_rate_cost + sum(scaled tile SAD)) >= best_cost
//   - Backwards compatible with standalone 4x4 tb_tz_search (BEST_SAD_W=12 default)
//=============================================================================

`include "parameter_pkg.vh"

module tz_search #(
    parameter PIXEL_WIDTH  = `PIXEL_WIDTH,                // 10
    parameter MV_W         = `MV_TOTAL_BITS - `MV_FRAC_BITS, // 10 (±512 integer MV)
    parameter CU_COORD_W   = `FRAME_DIM_WIDTH,            // 12 (frame coordinate bits)
    parameter SRCH_RNG     = `ME_SEARCH_RANGE,            // integer-pel search range
    parameter N_STEPS      = 6,                           // step levels: 32,16,8,4,2,1
    parameter N_REFINE     = 4,                           // diamond refinement rounds

    // Derived
    parameter SAD_W        = 12,                          // sad_4x4 output width
    parameter COST_W       = 20,                          // Internal cost/SAD accumulator width
    parameter BEST_SAD_W   = SAD_W                        // 12 default; override in inter_pred_top
)(
    input wire weighted,
    input wire [15:0] tap_current,
    input  wire                        clk,
    input  wire [1:0] depth_code,
    input  wire                        rst_n,

    // Search request handshake
    input  wire                        search_valid,
    output reg                         search_ready,

    // Legacy single-4x4 original pixels (used when cu_size_log2 < 3 or X/Z)
    input  wire [PIXEL_WIDTH*16-1:0]   cu_orig_flat,

    // CU position in current frame
    input  wire [CU_COORD_W-1:0]       cu_x,
    input  wire [CU_COORD_W-1:0]       cu_y,

    // Motion Vector Predictor (integer-pel, signed)
    input  wire signed [MV_W-1:0]      mvp_x,
    input  wire signed [MV_W-1:0]      mvp_y,

    // Reference block fetch port — to ref_frame_buffer / ref_search_cache
    output reg                         ref_req_valid,
    output reg  signed [11:0]          ref_req_x,
    output reg  signed [11:0]          ref_req_y,
    input  wire                        ref_req_ready,
    input  wire                        ref_resp_valid,
    input  wire [PIXEL_WIDTH*16-1:0]   ref_resp_data,

    // Search result
    output reg                         result_valid,
    output reg  signed [MV_W-1:0]      best_mv_x,
    output reg  signed [MV_W-1:0]      best_mv_y,
    output wire [BEST_SAD_W-1:0]       best_sad,

    // optional ports (X/Z-safe for legacy TBs)
    input  wire [2:0]                  cu_size_log2,     // 3=8x8, 4=16x16, 5=32x32
    input  wire [17:0]                 lambda_motion_q8, // Q8.8 sqrt(lambda_mode)
    input  wire signed [MV_W+1:0]      mvp_x_qp,         // Exact quarter-pel MVP
    input  wire signed [MV_W+1:0]      mvp_y_qp,
    input  wire                        rt_fast_mode,     // CSR 0x28[5]
    output wire [3:0]                  orig_tile_idx,    // Combinational index to shared orig LUTRAM
    input  wire [PIXEL_WIDTH*16-1:0]   orig_tile_data,   // 160-bit 4x4 orig pixels for orig_tile_idx

    // rectangular PU geometry (X/Z-safe for square CUs)
    input  wire                        pu_rect_en,
    input  wire [2:0]                  pu_grid_w,
    input  wire [2:0]                  pu_grid_h,
    input  wire                        pu_stride_8,
    input  wire                        fast_prepass_en
);
    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;
    wire [2:0] headroom = 14 - sample_depth;


    // COST_W parameterized above (20 default; 22 for 64x64 Inter)

    // =========================================================================
    // FSM state encoding
    // =========================================================================
    localparam [2:0]
        S_IDLE      = 3'd0,
        S_INIT      = 3'd1,
        S_CAND_INIT = 3'd2,
        S_CAND_RUN  = 3'd3,
        S_CAND_NEXT = 3'd4,
        S_DONE      = 3'd5;

    localparam [1:0]
        SEARCH_CENTER = 2'd0,
        SEARCH_SQUARE = 2'd1,
        SEARCH_REFINE = 2'd2;

    reg [2:0] state;
    reg [1:0] search_stage;

    // =========================================================================
    // 8-point square / diamond offset LUT and descending step sizes
    // =========================================================================
    wire signed [1:0] dx_lut [0:7];
    wire signed [1:0] dy_lut [0:7];

    assign dx_lut[0] = -2'sd1; assign dy_lut[0] = -2'sd1;
    assign dx_lut[1] =  2'sd0; assign dy_lut[1] = -2'sd1;
    assign dx_lut[2] =  2'sd1; assign dy_lut[2] = -2'sd1;
    assign dx_lut[3] = -2'sd1; assign dy_lut[3] =  2'sd0;
    assign dx_lut[4] =  2'sd1; assign dy_lut[4] =  2'sd0;
    assign dx_lut[5] = -2'sd1; assign dy_lut[5] =  2'sd1;
    assign dx_lut[6] =  2'sd0; assign dy_lut[6] =  2'sd1;
    assign dx_lut[7] =  2'sd1; assign dy_lut[7] =  2'sd1;

    wire [2:0] step_log2_lut [0:N_STEPS-1];
    assign step_log2_lut[0] = 3'd5; // step=32
    assign step_log2_lut[1] = 3'd4; // step=16
    assign step_log2_lut[2] = 3'd3; // step=8
    assign step_log2_lut[3] = 3'd2; // step=4
    assign step_log2_lut[4] = 3'd1; // step=2
    assign step_log2_lut[5] = 3'd0; // step=1

    // =========================================================================
    // MVD Exp-Golomb bit length function (matches rate_estimator.v)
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

    // =========================================================================
    // Tile offset decoder from tile index & size_mode_r
    // =========================================================================
    function automatic [5:0] get_tile_off_x;
        input [2:0] smode;
        input [3:0] tidx;
        begin
            case (smode)
                3'd1:    get_tile_off_x = {3'b000, tidx[0],   2'b00}; // 8x8: 0,4
                3'd2:    get_tile_off_x = {2'b00,  tidx[1:0], 2'b00}; // 16x16: 0,4,8,12
                3'd3:    get_tile_off_x = {1'b0,   tidx[1:0], 3'b000}; // 32x32: 0,8,16,24
                3'd4:    get_tile_off_x = {        tidx[1:0], 4'b0000}; // 64x64: 0,16,32,48
                default: get_tile_off_x = 6'd0;
            endcase
        end
    endfunction

    function automatic [5:0] get_tile_off_y;
        input [2:0] smode;
        input [3:0] tidx;
        begin
            case (smode)
                3'd1:    get_tile_off_y = {3'b000, tidx[1],   2'b00}; // 8x8: 0,4
                3'd2:    get_tile_off_y = {2'b00,  tidx[3:2], 2'b00}; // 16x16: 0,4,8,12
                3'd3:    get_tile_off_y = {1'b0,   tidx[3:2], 3'b000}; // 32x32: 0,8,16,24
                3'd4:    get_tile_off_y = {        tidx[3:2], 4'b0000}; // 64x64: 0,16,32,48
                default: get_tile_off_y = 6'd0;
            endcase
        end
    endfunction

    // =========================================================================
    // Rectangular PU geometry helpers
    // =========================================================================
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

    function automatic [1:0] rect_tidx_gx;
        input [2:0] gw;
        input [3:0] tidx;
        reg   [3:0] diff;
        begin
            case (gw)
                3'd1: rect_tidx_gx = 2'd0;
                3'd2: rect_tidx_gx = {1'b0, tidx[0]};
                3'd3: begin
                    if (tidx < 4'd3)      diff = tidx;
                    else if (tidx < 4'd6) diff = tidx - 4'd3;
                    else if (tidx < 4'd9) diff = tidx - 4'd6;
                    else                  diff = tidx - 4'd9;
                    rect_tidx_gx = diff[1:0];
                end
                default: rect_tidx_gx = tidx[1:0];
            endcase
        end
    endfunction

    function automatic [1:0] rect_tidx_gy;
        input [2:0] gw;
        input [3:0] tidx;
        begin
            case (gw)
                3'd1: rect_tidx_gy = tidx[1:0];
                3'd2: rect_tidx_gy = tidx[2:1];
                3'd3: rect_tidx_gy = (tidx < 4'd3) ? 2'd0 :
                                     (tidx < 4'd6) ? 2'd1 :
                                     (tidx < 4'd9) ? 2'd2 : 2'd3;
                default: rect_tidx_gy = tidx[3:2];
            endcase
        end
    endfunction

    // =========================================================================
    // Latched search inputs and config
    // =========================================================================
    reg [PIXEL_WIDTH*16-1:0]  orig_r;
    reg [CU_COORD_W-1:0]      cu_x_r, cu_y_r;
    reg signed [MV_W-1:0]     mvp_x_r, mvp_y_r;
    reg signed [MV_W+1:0]     mvp_x_qp_r, mvp_y_qp_r;
    reg [2:0]                 size_mode_r;      // 0=1tile, 1=8x8(4), 2=16x16(16), 3=32x32(16<<2), 4=64x64(16<<4)
    reg [17:0]                lambda_motion_r;
    reg                       rt_fast_mode_r;
    reg                       fast_prepass_r;
    reg                       rect_en_r, stride_8_r;
    reg [2:0]                 grid_w_r, grid_h_r;
    reg [4:0]                 rect_num_tiles_r;

`ifdef SYNTHESIS
    wire       in_rect_en  = pu_rect_en;
    wire [2:0] in_grid_w   = pu_grid_w;
    wire [2:0] in_grid_h   = pu_grid_h;
    wire       in_stride_8 = pu_stride_8;
    wire       in_fast_prepass = fast_prepass_en;
`else
    wire       in_rect_en  = (pu_rect_en === 1'b1);
    wire [2:0] in_grid_w   = ((^pu_grid_w === 1'b0) || (^pu_grid_w === 1'b1)) ? pu_grid_w : 3'd4;
    wire [2:0] in_grid_h   = ((^pu_grid_h === 1'b0) || (^pu_grid_h === 1'b1)) ? pu_grid_h : 3'd4;
    wire       in_stride_8 = (pu_stride_8 === 1'b1);
    wire       in_fast_prepass = (fast_prepass_en === 1'b1);
`endif

    wire [4:0] num_tiles = rect_en_r ? rect_num_tiles_r :
                           (size_mode_r == 3'd0) ? 5'd1 :
                           (size_mode_r == 3'd1) ? 5'd4 : 5'd16;
    wire [2:0] max_refine_round = rt_fast_mode_r ? 3'd1 : (N_REFINE - 1);

    // Search schedule state
    reg signed [MV_W-1:0]     center_x, center_y;
    reg [2:0]                 step_idx;
    reg [3:0]                 pt_idx;
    reg [2:0]                 refine_round;

    // Best tracking (internal 20-bit; output truncated/matched to BEST_SAD_W)
    reg [COST_W-1:0]          best_cost;
    reg [COST_W-1:0]          best_sad_full;
    assign best_sad = best_sad_full[BEST_SAD_W-1:0];

    // Current candidate MV & accumulator state
    reg signed [MV_W-1:0]     cand_mv_x, cand_mv_y;
    reg                       is_center_cand;
    reg [COST_W-1:0]          acc_cost;
    reg [COST_W-1:0]          acc_sad;
    reg [6:0]                 cand_mvd_bits_r;
    reg                       cand_rate_init_pend;
    reg [4:0]                 tile_req_idx;
    reg [4:0]                 tile_done_cnt;
    reg                       cand_abort;
    reg                       cand_done_ok;

    // Overlapped ref request tracking queue (up to 4 in-flight tiles)
    reg [3:0]                 ref_tile_held;
    reg [3:0]                 pending_tile_q [0:3];
    reg [1:0]                 q_wr_ptr, q_rd_ptr;
    reg [2:0]                 pending_cnt;
    reg [3:0]                 sad_pipe_v;

    // SAD unit interface
    reg                       sad_valid_in;
    reg [PIXEL_WIDTH*16-1:0]  sad_orig_flat;
    reg [PIXEL_WIDTH*16-1:0]  sad_ref_flat;
    wire                      sad_valid_out;
    wire [SAD_W-1:0]          sad_out;

    wire [16*PIXEL_WIDTH-1:0] integer_weighted;
    genvar wpi;
    generate for (wpi=0;wpi<16;wpi=wpi+1) begin : wp_integer
        wp_blend #(.PIXEL_WIDTH(PIXEL_WIDTH)) unit_wp(.depth_code(depth_code),
                .pred0(({{(16-PIXEL_WIDTH){1'b0}},sad_ref_flat[PIXEL_WIDTH*wpi +: PIXEL_WIDTH]} << headroom)),.pred1(16'd0),
            .tap0(tap_current),.tap1(16'd0),.bi(1'b0),.pixel(integer_weighted[PIXEL_WIDTH*wpi +: PIXEL_WIDTH]));
    end endgenerate

    sad_4x4 #(
        .PIXEL_WIDTH (PIXEL_WIDTH),
        .PIPELINED   (1)
    ) u_sad (
        .depth_code(depth_code),
        .clk       (clk),
        .rst_n     (rst_n),
        .valid_in  (sad_valid_in),
        .orig_flat (sad_orig_flat),
        .ref_flat  (weighted===1'b1 ? integer_weighted : sad_ref_flat),
        .valid_out (sad_valid_out),
        .sad_out   (sad_out)
    );

    assign orig_tile_idx = pending_tile_q[q_rd_ptr];

    // =========================================================================
    // Candidate MV generation & bounds check (for S_CAND_NEXT / S_CAND_RUN)
    // =========================================================================
    wire [2:0] cur_step_log2 = (search_stage == SEARCH_REFINE) ? 3'd0 : step_log2_lut[step_idx];
    wire signed [MV_W-1:0] step_val = ({{(MV_W-1){1'b0}}, 1'b1} << cur_step_log2);

    wire signed [MV_W-1:0] dx_scaled =
        (dx_lut[pt_idx[2:0]] == -2'sd1) ? -step_val :
        (dx_lut[pt_idx[2:0]] ==  2'sd1) ?  step_val : {MV_W{1'b0}};
    wire signed [MV_W-1:0] dy_scaled =
        (dy_lut[pt_idx[2:0]] == -2'sd1) ? -step_val :
        (dy_lut[pt_idx[2:0]] ==  2'sd1) ?  step_val : {MV_W{1'b0}};

    wire signed [MV_W:0] mvp_x_ext  = mvp_x_r;
    wire signed [MV_W:0] mvp_y_ext  = mvp_y_r;
    wire signed [MV_W:0] next_x_ext = $signed({center_x[MV_W-1], center_x}) + $signed({dx_scaled[MV_W-1], dx_scaled});
    wire signed [MV_W:0] next_y_ext = $signed({center_y[MV_W-1], center_y}) + $signed({dy_scaled[MV_W-1], dy_scaled});
    wire signed [MV_W-1:0] next_cand_x = next_x_ext[MV_W-1:0];
    wire signed [MV_W-1:0] next_cand_y = next_y_ext[MV_W-1:0];

    wire cand_in_range =
        (next_x_ext >= (mvp_x_ext - $signed(SRCH_RNG))) &&
        (next_x_ext <= (mvp_x_ext + $signed(SRCH_RNG))) &&
        (next_y_ext >= (mvp_y_ext - $signed(SRCH_RNG))) &&
        (next_y_ext <= (mvp_y_ext + $signed(SRCH_RNG))) &&
        (next_x_ext >= -11'sd480) && (next_x_ext <= 11'sd480) &&
        (next_y_ext >= -11'sd480) && (next_y_ext <= 11'sd480);

    // MVD rate cost for current candidate MV (evaluated cleanly during S_CAND_INIT)
    wire signed [12:0] cand_mv_x_qp_ext = {{(13-(MV_W+2)){cand_mv_x[MV_W-1]}}, cand_mv_x, 2'b00};
    wire signed [12:0] cand_mv_y_qp_ext = {{(13-(MV_W+2)){cand_mv_y[MV_W-1]}}, cand_mv_y, 2'b00};
    wire signed [12:0] mvp_x_qp_ext     = {{(13-(MV_W+2)){mvp_x_qp_r[MV_W+1]}}, mvp_x_qp_r};
    wire signed [12:0] mvp_y_qp_ext     = {{(13-(MV_W+2)){mvp_y_qp_r[MV_W+1]}}, mvp_y_qp_r};
    wire signed [12:0] mvd_x_diff_c     = cand_mv_x_qp_ext - mvp_x_qp_ext;
    wire signed [12:0] mvd_y_diff_c     = cand_mv_y_qp_ext - mvp_y_qp_ext;
    wire [6:0] cand_mvd_bits            = {1'b0, calc_mvd_bits_13(mvd_x_diff_c)} +
                                          {1'b0, calc_mvd_bits_13(mvd_y_diff_c)};
    wire [27:0] cand_rate_prod_r        = {10'd0, lambda_motion_r} * {21'd0, cand_mvd_bits_r};
    wire [27:0] cand_rate_cost_28       = {8'd0, cand_rate_prod_r[27:8]};
    wire [COST_W-1:0] cand_rate_cost_r  = cand_rate_cost_28[COST_W-1:0];

    // S_CAND_RUN pipeline signals
    wire eff_ref_req_ready = (ref_req_ready !== 1'b0);
    wire req_accepted      = ref_req_valid && eff_ref_req_ready;
    wire resp_fire         = ref_resp_valid;
    wire [2:0] pending_next = pending_cnt + (req_accepted ? 3'd1 : 3'd0) - (resp_fire ? 3'd1 : 3'd0);

    // Catch #2: normalize stride-8 tiles (1/4 area) or 64x64 stride-16 tiles (1/16 area) before cost compare
    wire [23:0] tile_sad_scaled_24 = rect_en_r
        ? (stride_8_r ? {10'd0, sad_out, 2'b00} : {12'd0, sad_out})
        : ((size_mode_r == 3'd4) ? {8'd0,  sad_out, 4'b0000} :
           (size_mode_r == 3'd3) ? {10'd0, sad_out, 2'b00}   : {12'd0, sad_out});
    wire [COST_W-1:0] tile_sad_scaled = tile_sad_scaled_24[COST_W-1:0];
    wire [COST_W-1:0] acc_sad_next    = acc_sad  + tile_sad_scaled;
    wire [COST_W-1:0] acc_cost_next   = acc_cost + tile_sad_scaled;
    wire              sad_fire        = sad_valid_out && sad_pipe_v[3];
    wire              abort_now       = sad_fire && !cand_abort && !cand_done_ok && !is_center_cand && (acc_cost_next >= best_cost);
    wire [4:0]        tile_done_next  = tile_done_cnt + ((sad_fire && !cand_abort && !cand_done_ok) ? 5'd1 : 5'd0);
    wire              finishing_now   = sad_fire && !cand_abort && !cand_done_ok && !abort_now && (tile_done_next == num_tiles);
    wire              cand_improves   = finishing_now && (is_center_cand || (acc_cost_next < best_cost));
    wire signed [MV_W-1:0] eff_best_mv_x = cand_improves ? cand_mv_x : best_mv_x;
    wire signed [MV_W-1:0] eff_best_mv_y = cand_improves ? cand_mv_y : best_mv_y;

    wire [PIXEL_WIDTH*16-1:0] orig_tile_safe = (^orig_tile_data === 1'bx) ? orig_r : orig_tile_data;

    // Next-tile ref request coordinates
    wire [1:0] req_rect_gx = rect_tidx_gx(grid_w_r, tile_req_idx[3:0]);
    wire [1:0] req_rect_gy = rect_tidx_gy(grid_w_r, tile_req_idx[3:0]);
    wire [5:0] req_tile_off_x = rect_en_r ? (stride_8_r ? {1'b0, req_rect_gx, 3'b000} : {2'b00, req_rect_gx, 2'b00})
                                          : get_tile_off_x(size_mode_r, tile_req_idx[3:0]);
    wire [5:0] req_tile_off_y = rect_en_r ? (stride_8_r ? {1'b0, req_rect_gy, 3'b000} : {2'b00, req_rect_gy, 2'b00})
                                          : get_tile_off_y(size_mode_r, tile_req_idx[3:0]);
    wire signed [12:0] cand_base_x_13 = $signed({1'b0, cu_x_r}) + $signed({{(13-MV_W){cand_mv_x[MV_W-1]}}, cand_mv_x});
    wire signed [12:0] cand_base_y_13 = $signed({1'b0, cu_y_r}) + $signed({{(13-MV_W){cand_mv_y[MV_W-1]}}, cand_mv_y});
    wire signed [12:0] next_req_x_13  = cand_base_x_13 + $signed({7'd0, req_tile_off_x});
    wire signed [12:0] next_req_y_13  = cand_base_y_13 + $signed({7'd0, req_tile_off_y});

    // =========================================================================
    // Main FSM
    // =========================================================================
    integer qi;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= S_IDLE;
            search_stage           <= SEARCH_CENTER;
            search_ready    <= 1'b1;
            result_valid    <= 1'b0;
            ref_req_valid   <= 1'b0;
            ref_req_x       <= 12'sd0;
            ref_req_y       <= 12'sd0;
            orig_r          <= {(PIXEL_WIDTH*16){1'b0}};
            cu_x_r          <= {CU_COORD_W{1'b0}};
            cu_y_r          <= {CU_COORD_W{1'b0}};
            mvp_x_r         <= {MV_W{1'b0}};
            mvp_y_r         <= {MV_W{1'b0}};
            mvp_x_qp_r      <= {(MV_W+2){1'b0}};
            mvp_y_qp_r      <= {(MV_W+2){1'b0}};
            size_mode_r     <= 3'd0;
            lambda_motion_r  <= 18'd0;
            rt_fast_mode_r   <= 1'b0;
            fast_prepass_r   <= 1'b0;
            rect_en_r        <= 1'b0;
            stride_8_r       <= 1'b0;
            grid_w_r         <= 3'd4;
            grid_h_r         <= 3'd4;
            rect_num_tiles_r <= 5'd16;
            center_x        <= {MV_W{1'b0}};
            center_y        <= {MV_W{1'b0}};
            step_idx        <= 3'd0;
            pt_idx          <= 4'd0;
            refine_round    <= 3'd0;
            best_cost       <= {COST_W{1'b1}};
            best_sad_full   <= {COST_W{1'b1}};
            best_mv_x       <= {MV_W{1'b0}};
            best_mv_y       <= {MV_W{1'b0}};
            cand_mv_x       <= {MV_W{1'b0}};
            cand_mv_y       <= {MV_W{1'b0}};
            is_center_cand  <= 1'b0;
            acc_cost        <= {COST_W{1'b0}};
            acc_sad         <= {COST_W{1'b0}};
            cand_mvd_bits_r <= 7'd0;
            cand_rate_init_pend <= 1'b0;
            tile_req_idx    <= 5'd0;
            tile_done_cnt   <= 5'd0;
            cand_abort      <= 1'b0;
            cand_done_ok    <= 1'b0;
            ref_tile_held   <= 4'd0;
            q_wr_ptr        <= 2'd0;
            q_rd_ptr        <= 2'd0;
            pending_cnt     <= 3'd0;
            sad_pipe_v      <= 4'd0;
            sad_valid_in    <= 1'b0;
            sad_orig_flat   <= {(PIXEL_WIDTH*16){1'b0}};
            sad_ref_flat    <= {(PIXEL_WIDTH*16){1'b0}};
            for (qi = 0; qi < 4; qi = qi + 1) pending_tile_q[qi] <= 4'd0;
        end else begin
            // Default pulse clears & SAD valid pipeline shift
            result_valid <= 1'b0;
            sad_valid_in <= 1'b0;
            sad_pipe_v   <= {sad_pipe_v[2:0], 1'b0};

            case (state)

            // -----------------------------------------------------------------
            S_IDLE: begin
                search_ready        <= 1'b1;
                ref_req_valid       <= 1'b0;
                pending_cnt         <= 3'd0;
                sad_pipe_v          <= 4'd0;
                cand_rate_init_pend <= 1'b0;
                if (search_valid) begin
                    search_ready    <= 1'b0;
                    orig_r          <= cu_orig_flat;
                    cu_x_r          <= cu_x;
                    cu_y_r          <= cu_y;
                    mvp_x_r         <= mvp_x;
                    mvp_y_r         <= mvp_y;
                    mvp_x_qp_r      <= (^mvp_x_qp === 1'bx) ? {mvp_x, 2'b00} : mvp_x_qp;
                    mvp_y_qp_r      <= (^mvp_y_qp === 1'bx) ? {mvp_y, 2'b00} : mvp_y_qp;
                    lambda_motion_r  <= (^lambda_motion_q8 === 1'bx) ? 18'd0 : lambda_motion_q8;
                    rt_fast_mode_r   <= (rt_fast_mode === 1'b1);
                    fast_prepass_r   <= in_fast_prepass;
                    rect_en_r        <= in_rect_en;
                    stride_8_r       <= in_stride_8;
                    grid_w_r         <= in_grid_w;
                    grid_h_r         <= in_grid_h;
                    rect_num_tiles_r <= calc_grid_tiles(in_grid_w, in_grid_h);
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
                    state <= S_INIT;
                end
            end

            // -----------------------------------------------------------------
            S_INIT: begin
                search_stage          <= SEARCH_CENTER;
                center_x       <= mvp_x_r;
                center_y       <= mvp_y_r;
                step_idx       <= 3'd0;
                pt_idx         <= 4'd0;
                refine_round   <= 3'd0;
                best_cost      <= {COST_W{1'b1}};
                best_sad_full  <= {COST_W{1'b1}};
                best_mv_x      <= mvp_x_r;
                best_mv_y      <= mvp_y_r;
                cand_mv_x           <= mvp_x_r;
                cand_mv_y           <= mvp_y_r;
                is_center_cand      <= 1'b1;
                cand_rate_init_pend <= 1'b0;
                state               <= S_CAND_INIT;
            end

            // -----------------------------------------------------------------
            S_CAND_INIT: begin
                acc_cost            <= {COST_W{1'b0}};
                acc_sad             <= {COST_W{1'b0}};
                cand_mvd_bits_r     <= cand_mvd_bits;
                cand_rate_init_pend <= 1'b1;
                tile_req_idx        <= 5'd0;
                tile_done_cnt <= 5'd0;
                cand_abort    <= 1'b0;
                cand_done_ok  <= 1'b0;
                ref_req_valid <= 1'b0;
                q_wr_ptr      <= 2'd0;
                q_rd_ptr      <= 2'd0;
                pending_cnt   <= 3'd0;
                sad_pipe_v    <= 4'd0;
                state         <= S_CAND_RUN;
            end

            // -----------------------------------------------------------------
            S_CAND_RUN: begin
                pending_cnt <= pending_next;
                if (cand_rate_init_pend) begin
                    acc_cost            <= cand_rate_cost_r;
                    cand_rate_init_pend <= 1'b0;
                end

                // Track pending request queue
                if (req_accepted) begin
                    pending_tile_q[q_wr_ptr] <= ref_tile_held;
                    q_wr_ptr                 <= q_wr_ptr + 2'd1;
                end

                // Feed sad_4x4 as ref responses arrive (ignored if candidate already aborted/done)
                if (resp_fire) begin
                    q_rd_ptr <= q_rd_ptr + 2'd1;
                    if (!cand_abort && !abort_now && !cand_done_ok) begin
                        sad_ref_flat  <= ref_resp_data;
                        sad_orig_flat <= ((size_mode_r == 3'd0) && !rect_en_r) ? orig_r : orig_tile_safe;
                        sad_valid_in  <= 1'b1;
                        sad_pipe_v[0] <= 1'b1;
                    end
                end

                // Accumulate SAD and check monotonic early abort
                if (sad_fire && !cand_abort && !cand_done_ok) begin
                    acc_sad       <= acc_sad_next;
                    acc_cost      <= acc_cost_next;
                    tile_done_cnt <= tile_done_next;

                    if (abort_now) begin
                        cand_abort <= 1'b1;
                    end else if (finishing_now) begin
                        cand_done_ok <= 1'b1;
                        if (is_center_cand || (acc_cost_next < best_cost)) begin
                            best_cost     <= acc_cost_next;
                            best_sad_full <= acc_sad_next;
                            best_mv_x     <= cand_mv_x;
                            best_mv_y     <= cand_mv_y;
                        end
                    end
                end

                // Issue next tile request or drop when finished/aborted
                if (cand_abort || abort_now || cand_done_ok || finishing_now) begin
                    if (!ref_req_valid || eff_ref_req_ready) begin
                        ref_req_valid <= 1'b0;
                    end
                end else if ((!ref_req_valid || req_accepted) &&
                             (tile_req_idx < num_tiles) && (pending_next < 3'd4)) begin
                    ref_req_valid <= 1'b1;
                    ref_tile_held <= tile_req_idx[3:0];
                    ref_req_x     <= next_req_x_13[11:0];
                    ref_req_y     <= next_req_y_13[11:0];
                    tile_req_idx  <= tile_req_idx + 5'd1;
                end else if (req_accepted) begin
                    ref_req_valid <= 1'b0;
                end

                // Advance once candidate pipeline is completely drained
                if ((cand_abort || abort_now || cand_done_ok || finishing_now) &&
                    (pending_next == 3'd0) && (!ref_req_valid || eff_ref_req_ready)) begin
                    // Stop cleanly if exact zero distortion at MVP (or zero lambda mode)
                    if ((cand_done_ok || finishing_now) && !cand_abort && !abort_now &&
                        ((finishing_now ? acc_sad_next : acc_sad) == {COST_W{1'b0}}) &&
                        (((cand_mv_x == mvp_x_r) && (cand_mv_y == mvp_y_r)) || (lambda_motion_r == 18'd0))) begin
                        ref_req_valid <= 1'b0;
                        sad_pipe_v    <= 4'd0;
                        state         <= S_DONE;
                    end else if (!sad_pipe_v[2] && !sad_pipe_v[1] && !sad_pipe_v[0] && !sad_valid_in) begin
                        ref_req_valid  <= 1'b0;
                        is_center_cand <= 1'b0;
                        if (search_stage == SEARCH_CENTER) begin
                            search_stage    <= SEARCH_SQUARE;
                            step_idx <= fast_prepass_r ? 3'd3 : 3'd0;
                            pt_idx   <= 4'd0;
                            center_x <= eff_best_mv_x;
                            center_y <= eff_best_mv_y;
                            state    <= S_CAND_NEXT;
                        end else if (pt_idx < 4'd7) begin
                            pt_idx <= pt_idx + 4'd1;
                            state  <= S_CAND_NEXT;
                        end else begin
                            center_x <= eff_best_mv_x;
                            center_y <= eff_best_mv_y;
                            pt_idx   <= 4'd0;
                            if (search_stage == SEARCH_REFINE) begin
                                if ((refine_round >= max_refine_round) ||
                                    ((eff_best_mv_x == center_x) && (eff_best_mv_y == center_y))) begin
                                    state <= S_DONE;
                                end else begin
                                    refine_round <= refine_round + 3'd1;
                                    state        <= S_CAND_NEXT;
                                end
                            end else begin
                                if (step_idx == N_STEPS - 1) begin
                                    if (fast_prepass_r || ((eff_best_mv_x == center_x) && (eff_best_mv_y == center_y))) begin
                                        state <= S_DONE;
                                    end else begin
                                        search_stage        <= SEARCH_REFINE;
                                        refine_round <= 3'd0;
                                        state        <= S_CAND_NEXT;
                                    end
                                end else begin
                                    step_idx <= step_idx + 3'd1;
                                    state    <= S_CAND_NEXT;
                                end
                            end
                        end
                    end
                end
            end

            // -----------------------------------------------------------------
            S_CAND_NEXT: begin
                if (cand_in_range) begin
                    cand_mv_x      <= next_cand_x;
                    cand_mv_y      <= next_cand_y;
                    is_center_cand <= 1'b0;
                    state          <= S_CAND_INIT;
                end else if (pt_idx < 4'd7) begin
                    pt_idx <= pt_idx + 4'd1;
                end else begin
                    center_x <= best_mv_x;
                    center_y <= best_mv_y;
                    pt_idx   <= 4'd0;
                    if (search_stage == SEARCH_REFINE) begin
                        if ((refine_round >= max_refine_round) ||
                            ((best_mv_x == center_x) && (best_mv_y == center_y))) begin
                            state <= S_DONE;
                        end else begin
                            refine_round <= refine_round + 3'd1;
                        end
                    end else begin
                        if (step_idx == N_STEPS - 1) begin
                            if ((best_mv_x == center_x) && (best_mv_y == center_y)) begin
                                state <= S_DONE;
                            end else begin
                                search_stage        <= SEARCH_REFINE;
                                refine_round <= 3'd0;
                            end
                        end else begin
                            step_idx <= step_idx + 3'd1;
                        end
                    end
                end
            end

            // -----------------------------------------------------------------
            S_DONE: begin
                // synthesis translate_off
`ifndef QUIET_SIM
                $display("Time=%0t: [tz_search] DONE best_mv=(%0d,%0d) best_sad=%0d",
                         $time, best_mv_x, best_mv_y, best_sad_full);
`endif
                // synthesis translate_on
                result_valid <= 1'b1;
                search_ready <= 1'b1;
                state        <= S_IDLE;
            end

            default: state <= S_IDLE;
            endcase
        end
    end

endmodule
