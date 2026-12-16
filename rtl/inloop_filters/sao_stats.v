//=============================================================================
// sao_stats.v
// SAO Statistics Gatherer and RDO Decision
//=============================================================================

`include "parameter_pkg.vh"

module sao_stats #(
    parameter SINGLE_PASS_CAUSAL_SYNC = 0,
    parameter PARALLEL_YCBCR_MODE     = 0,
    parameter FULL_FRAME_EO_EN        = 1,
    parameter PIXEL_WIDTH = 10
)(
    input  wire [63:0]  protect_map,
    input  wire         clk,
    input  wire [1:0] depth_code,
    input wire [1:0] chroma_format,
    input wire monochrome,
    input  wire         rst_n,

    input  wire         start,
    output reg          done,

    // CTU Coordinates and Frame Geometry (X/Z-safe)
    input  wire [5:0]   ctu_x,
    input  wire [5:0]   ctu_y,
    input  wire [5:0]   tile_start_x,tile_start_y,
    input  wire [6:0]   tile_end_x,tile_end_y,
    input  wire [11:0]  frame_width_px,
    input  wire [11:0]  frame_height_px,
    input  wire [5:0]   ctu_qp,

    // SRAM Interfaces
    output reg          rec_rd_valid,
    output reg  [5:0]   rec_rd_x,
    output reg  [5:0]   rec_rd_y,
    output reg  [1:0]   rec_rd_comp,
    input  wire [PIXEL_WIDTH-1:0]   rec_resp_data,

    output reg          org_rd_valid,
    output reg  [5:0]   org_rd_x,
    output reg  [5:0]   org_rd_y,
    output reg  [1:0]   org_rd_comp,
    input  wire [PIXEL_WIDTH-1:0]   org_resp_data,

    // Parallel Chroma SRAM Response Feeds (used when PARALLEL_YCBCR_MODE != 0)
    input  wire [PIXEL_WIDTH-1:0]   rec_cb_resp_data,
    input  wire [PIXEL_WIDTH-1:0]   rec_cr_resp_data,
    input  wire [PIXEL_WIDTH-1:0]   org_u_resp_data,
    input  wire [PIXEL_WIDTH-1:0]   org_v_resp_data,

    // Neighbor CTU SAO Parameters for G-24 Merge Left/Up RDO (X/Z-safe)
    input  wire         left_sao_valid,
    input  wire [5:0]   left_sao_type,
    input  wire [5:0]   left_eo_class,
    input  wire [74:0]  left_eo_offset,
    input  wire [14:0]  left_band_pos,
    input  wire [59:0]  left_bo_offset,
    input  wire         top_sao_valid,
    input  wire [5:0]   top_sao_type,
    input  wire [5:0]   top_eo_class,
    input  wire [74:0]  top_eo_offset,
    input  wire [14:0]  top_band_pos,
    input  wire [59:0]  top_bo_offset,

    // Outputs
    output reg [5:0]    sao_type,
    output reg [5:0]    eo_class,
    output reg [74:0]   eo_offset,
    output reg [14:0]   band_pos,
    output reg [59:0]   bo_offset,
    output reg          sao_merge_left,
    output reg          sao_merge_up
);
    wire mono = (monochrome === 1'b1);
    wire full_x = (chroma_format === 2'd3);
    wire full_y = (chroma_format[1] === 1'b1);
    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;
    // The existing signed five-bit offset records support +/-15. The
    // 8-bit truncated-unary maximum is seven (no terminating zero).
    wire [3:0] max_offset = sample_depth == 8 ? 4'd7 : 4'd15;
    localparam SUM_W = PIXEL_WIDTH + 14; // 4096 signed differences plus guard


    localparam [3:0]
        S_IDLE         = 4'd0,
        S_COMP_INIT    = 4'd1,
        S_SCAN         = 4'd2,
        S_FLUSH        = 4'd3,
        S_OPT_LOAD     = 4'd4,
        S_OPT_DIV      = 4'd5,
        S_OPT_ITER_A   = 4'd6,
        S_OPT_ITER_B   = 4'd7,
        S_OPT_NEXT     = 4'd8,
        S_BO_SWEEP_A   = 4'd9,
        S_BO_SWEEP_B   = 4'd10,
        S_COMP_DECIDE  = 4'd11,
        S_MERGE_EVAL   = 4'd12,
        S_MERGE_DECIDE = 4'd13,
        S_DONE         = 4'd14;

    reg [3:0] state;
    reg [1:0] comp;

    // X/Z-safe geometry & QP conditioning
    wire geom_w_known = (^frame_width_px  === 1'b0) || (^frame_width_px  === 1'b1);
    wire geom_h_known = (^frame_height_px === 1'b0) || (^frame_height_px === 1'b1);
    wire ctu_x_known  = (^ctu_x === 1'b0) || (^ctu_x === 1'b1);
    wire ctu_y_known  = (^ctu_y === 1'b0) || (^ctu_y === 1'b1);
    wire qp_known     = (^ctu_qp === 1'b0) || (^ctu_qp === 1'b1);

    wire has_geometry = geom_w_known && geom_h_known && (frame_width_px != 12'd0) && (frame_height_px != 12'd0);
    wire [11:0] eff_pic_w = has_geometry ? frame_width_px  : 12'd128;
    wire [11:0] eff_pic_h = has_geometry ? frame_height_px : 12'd128;
    wire [5:0]  eff_ctu_x = ctu_x_known ? ctu_x : 6'd0;
    wire [5:0]  eff_ctu_y = ctu_y_known ? ctu_y : 6'd0;
    wire [5:0]  eff_qp    = (qp_known && (ctu_qp <= 6'd51)) ? ctu_qp : 6'd29;

    wire [5:0] pic_w_ctu = eff_pic_w[11:6] + (|eff_pic_w[5:0] ? 6'd1 : 6'd0);
    wire [5:0] pic_h_ctu = eff_pic_h[11:6] + (|eff_pic_h[5:0] ? 6'd1 : 6'd0);
    wire tile_known=(^tile_end_x !== 1'bx) && tile_end_x!=0;
    wire [6:0] end_x=tile_known && tile_end_x<pic_w_ctu ? tile_end_x : {1'b0,pic_w_ctu};
    wire [6:0] end_y=tile_known && tile_end_y<pic_h_ctu ? tile_end_y : {1'b0,pic_h_ctu};
    wire       is_last_col = ({1'b0, eff_ctu_x} + 7'd1 >= end_x);
    wire       is_last_row = ({1'b0, eff_ctu_y} + 7'd1 >= end_y);
    wire       allow_eo    = (SINGLE_PASS_CAUSAL_SYNC == 0) && ((FULL_FRAME_EO_EN != 0) || (is_last_col && is_last_row));

    wire       eff_left_cand = (left_sao_valid === 1'b1) && (eff_ctu_x > (tile_known ? tile_start_x : 6'd0));
    wire       eff_top_cand  = (top_sao_valid  === 1'b1) && (eff_ctu_y > (tile_known ? tile_start_y : 6'd0));
    wire       left_uses_eo  = (left_sao_type[1:0] == 2'd1) || (left_sao_type[3:2] == 2'd1) || (left_sao_type[5:4] == 2'd1);
    wire       top_uses_eo   = (top_sao_type[1:0]  == 2'd1) || (top_sao_type[3:2]  == 2'd1) || (top_sao_type[5:4]  == 2'd1);
    wire       eff_left_en   = eff_left_cand && (allow_eo || !left_uses_eo);
    wire       eff_top_en    = eff_top_cand  && (allow_eo || !top_uses_eo);

    wire [11:0] ctu_x_px = {eff_ctu_x, 6'd0};
    wire [11:0] ctu_y_px = {eff_ctu_y, 6'd0};
    wire [11:0] rem_w_y  = (eff_pic_w > ctu_x_px) ? (eff_pic_w - ctu_x_px) : 12'd0;
    wire [11:0] rem_h_y  = (eff_pic_h > ctu_y_px) ? (eff_pic_h - ctu_y_px) : 12'd0;
    wire [6:0]  ctu_w_y  = (rem_w_y >= 12'd64) ? 7'd64 : rem_w_y[6:0];
    wire [6:0]  ctu_h_y  = (rem_h_y >= 12'd64) ? 7'd64 : rem_h_y[6:0];
    wire [6:0]  ctu_w_c  = {1'b0, ctu_w_y[6:1]};
    wire [6:0]  ctu_h_c  = {1'b0, ctu_h_y[6:1]};

    // Skip un-deblocked border columns/rows for non-last CTUs to maintain single-pass causality
    wire [6:0] active_w_y = is_last_col ? ctu_w_y : ((ctu_w_y > 7'd60) ? 7'd60 : ctu_w_y);
    wire [6:0] active_h_y = is_last_row ? ctu_h_y : ((ctu_h_y > 7'd60) ? 7'd60 : ctu_h_y);
    wire [6:0] active_w_c = full_x ? active_w_y : is_last_col ? ctu_w_c : ((ctu_w_c > 7'd28) ? 7'd28 : ctu_w_c);
    wire [6:0] active_h_c = full_y ? active_h_y : is_last_row ? ctu_h_c : ((ctu_h_c > 7'd30) ? 7'd30 : ctu_h_c);

    reg [6:0] valid_w;
    reg [6:0] valid_h;

    // HM Table 8-10 Chroma QP Mapping (4:2:0)
    function automatic [5:0] get_qpc;
        input [5:0] qp_luma;
        begin
            case (qp_luma)
                6'd30: get_qpc = 6'd29;
                6'd31: get_qpc = 6'd30;
                6'd32: get_qpc = 6'd31;
                6'd33: get_qpc = 6'd32;
                6'd34, 6'd35: get_qpc = 6'd33;
                6'd36, 6'd37: get_qpc = 6'd34;
                6'd38, 6'd39: get_qpc = 6'd35;
                6'd40, 6'd41: get_qpc = 6'd36;
                6'd42, 6'd43: get_qpc = 6'd37;
                6'd44: get_qpc = 6'd38;
                6'd45: get_qpc = 6'd39;
                6'd46: get_qpc = 6'd40;
                6'd47: get_qpc = 6'd41;
                6'd48: get_qpc = 6'd42;
                6'd49: get_qpc = 6'd43;
                6'd50: get_qpc = 6'd44;
                6'd51: get_qpc = 6'd45;
                default: get_qpc = (qp_luma <= 6'd29) ? qp_luma : 6'd45;
            endcase
        end
    endfunction

    // HM 10-bit (FULL_NBIT=1) Q8 SAO Lambda LUT: round(0.57 * 2^(qp/3) * 256)
    function automatic [24:0] get_lambda_q8;
        input [5:0] qp;
        begin
            case (qp)
                6'd0:  get_lambda_q8 = 25'd146;
                6'd1:  get_lambda_q8 = 25'd184;
                6'd2:  get_lambda_q8 = 25'd232;
                6'd3:  get_lambda_q8 = 25'd292;
                6'd4:  get_lambda_q8 = 25'd368;
                6'd5:  get_lambda_q8 = 25'd463;
                6'd6:  get_lambda_q8 = 25'd584;
                6'd7:  get_lambda_q8 = 25'd735;
                6'd8:  get_lambda_q8 = 25'd927;
                6'd9:  get_lambda_q8 = 25'd1167;
                6'd10: get_lambda_q8 = 25'd1471;
                6'd11: get_lambda_q8 = 25'd1853;
                6'd12: get_lambda_q8 = 25'd2335;
                6'd13: get_lambda_q8 = 25'd2942;
                6'd14: get_lambda_q8 = 25'd3706;
                6'd15: get_lambda_q8 = 25'd4669;
                6'd16: get_lambda_q8 = 25'd5883;
                6'd17: get_lambda_q8 = 25'd7412;
                6'd18: get_lambda_q8 = 25'd9339;
                6'd19: get_lambda_q8 = 25'd11766;
                6'd20: get_lambda_q8 = 25'd14825;
                6'd21: get_lambda_q8 = 25'd18678;
                6'd22: get_lambda_q8 = 25'd23533;
                6'd23: get_lambda_q8 = 25'd29649;
                6'd24: get_lambda_q8 = 25'd37356;
                6'd25: get_lambda_q8 = 25'd47065;
                6'd26: get_lambda_q8 = 25'd59298;
                6'd27: get_lambda_q8 = 25'd74711;
                6'd28: get_lambda_q8 = 25'd94130;
                6'd29: get_lambda_q8 = 25'd118596;
                6'd30: get_lambda_q8 = 25'd149422;
                6'd31: get_lambda_q8 = 25'd188260;
                6'd32: get_lambda_q8 = 25'd237193;
                6'd33: get_lambda_q8 = 25'd298844;
                6'd34: get_lambda_q8 = 25'd376520;
                6'd35: get_lambda_q8 = 25'd474386;
                6'd36: get_lambda_q8 = 25'd597688;
                6'd37: get_lambda_q8 = 25'd753040;
                6'd38: get_lambda_q8 = 25'd948771;
                6'd39: get_lambda_q8 = 25'd1195377;
                6'd40: get_lambda_q8 = 25'd1506080;
                6'd41: get_lambda_q8 = 25'd1897542;
                6'd42: get_lambda_q8 = 25'd2390753;
                6'd43: get_lambda_q8 = 25'd3012160;
                6'd44: get_lambda_q8 = 25'd3795084;
                6'd45: get_lambda_q8 = 25'd4781507;
                6'd46: get_lambda_q8 = 25'd6024321;
                6'd47: get_lambda_q8 = 25'd7590169;
                6'd48: get_lambda_q8 = 25'd9563013;
                6'd49: get_lambda_q8 = 25'd12048642;
                6'd50: get_lambda_q8 = 25'd15180337;
                default: get_lambda_q8 = 25'd19126026;
            endcase
        end
    endfunction

    function automatic signed [1:0] cmp_sign;
        input [PIXEL_WIDTH-1:0] a;
        input [PIXEL_WIDTH-1:0] b;
        begin
            if      (a > b) cmp_sign =  2'sd1;
            else if (a < b) cmp_sign = -2'sd1;
            else            cmp_sign =  2'sd0;
        end
    endfunction

    function automatic [2:0] calc_eo_cat;
        input [PIXEL_WIDTH-1:0] p;
        input [PIXEL_WIDTH-1:0] n0;
        input [PIXEL_WIDTH-1:0] n1;
        reg signed [1:0] s0;
        reg signed [1:0] s1;
        reg signed [2:0] sum_s;
        begin
            s0 = cmp_sign(p, n0);
            s1 = cmp_sign(p, n1);
            sum_s = $signed({s0[1], s0}) + $signed({s1[1], s1});
            calc_eo_cat = sum_s[2:0] + 3'd2;
        end
    endfunction

    function automatic [1:0] eo_hi_idx;
        input [2:0] c;
        begin
            eo_hi_idx = (c == 3'd3) ? 2'd2 : 2'd3;
        end
    endfunction

    wire [5:0]  eff_qpc       = get_qpc(eff_qp);
    wire [24:0] lambda_y_q8   = get_lambda_q8(eff_qp);
    wire [24:0] lambda_c_q8   = get_lambda_q8(eff_qpc);
    wire [24:0] lambda_cur_q8 = (comp == 2'd0) ? lambda_y_q8 : lambda_c_q8;

    function automatic [7:0] get_chroma_weight_q4;
        input [5:0] qp_luma;
        input [5:0] qp_chroma;
        reg [5:0] diff_qp;
        begin
            diff_qp = (qp_luma > qp_chroma) ? (qp_luma - qp_chroma) : 6'd0;
            case (diff_qp)
                6'd0: get_chroma_weight_q4 = 8'd16;
                6'd1: get_chroma_weight_q4 = 8'd20;
                6'd2: get_chroma_weight_q4 = 8'd25;
                6'd3: get_chroma_weight_q4 = 8'd32;
                6'd4: get_chroma_weight_q4 = 8'd40;
                6'd5: get_chroma_weight_q4 = 8'd51;
                default: get_chroma_weight_q4 = 8'd64;
            endcase
        end
    endfunction

    wire [7:0] w_c_q4 = get_chroma_weight_q4(eff_qp, eff_qpc);

    // 2-stage BRAM read alignment pipeline (rec_rd_valid -> external reg -> resp_data)
    reg [5:0] scan_x;
    reg [5:0] scan_y;
    reg       rd_req_d1, rd_req_d2;
    reg [5:0] rd_x_d1,   rd_x_d2;
    reg [5:0] rd_y_d1,   rd_y_d2;
    // EO uses the centre of the delayed 3x3 window. Always shift samples
    // including protected taps, only disable the centre's statistics.
    wire [5:0] center_x=rd_x_d2-1'b1,center_y=rd_y_d2-1'b1;
    wire bo_skip_y=protect_map[{rd_y_d2[5:3],rd_x_d2[5:3]}]===1'b1;
    wire bo_skip_c=protect_map[{(full_y ? rd_y_d2[5:3] : rd_y_d2[4:2]),(full_x ? rd_x_d2[5:3] : rd_x_d2[4:2])}]===1'b1;
    wire eo_skip_y=protect_map[{center_y[5:3],center_x[5:3]}]===1'b1;
    wire eo_skip_c=protect_map[{(full_y ? center_y[5:3] : center_y[4:2]),(full_x ? center_x[5:3] : center_x[4:2])}]===1'b1;
    reg [1:0] flush_cnt;

    wire signed [PIXEL_WIDTH:0] pix_diff    = $signed({1'b0, org_resp_data}) - $signed({1'b0, rec_resp_data});
    wire [4:0]         pix_band    = rec_resp_data >> (sample_depth-5);
    wire signed [PIXEL_WIDTH:0] pix_diff_cb = $signed({1'b0, org_u_resp_data}) - $signed({1'b0, rec_cb_resp_data});
    wire [4:0]         pix_band_cb = rec_cb_resp_data >> (sample_depth-5);
    wire signed [PIXEL_WIDTH:0] pix_diff_cr = $signed({1'b0, org_v_resp_data}) - $signed({1'b0, rec_cr_resp_data});
    wire [4:0]         pix_band_cr = rec_cr_resp_data >> (sample_depth-5);

    // Shared 32-band BO statistics (Luma + parallel Chroma)
    reg [12:0]        bo_cnt  [0:31];
    reg signed [SUM_W-1:0] bo_diff [0:31];
    reg [12:0]        bo_cnt_cb  [0:31];
    reg signed [SUM_W-1:0] bo_diff_cb [0:31];
    reg [12:0]        bo_cnt_cr  [0:31];
    reg signed [SUM_W-1:0] bo_diff_cr [0:31];

    // Internal 64-entry line buffers & 3x3 sliding window for last-CTU EO
    reg [PIXEL_WIDTH-1:0]         row_m1_rec  [0:63];
    reg [PIXEL_WIDTH-1:0]         row_m2_rec  [0:63];
    reg signed [PIXEL_WIDTH:0] row_m1_diff [0:63];

    reg [PIXEL_WIDTH-1:0]         w_t_m2, w_t_m1;
    reg [PIXEL_WIDTH-1:0]         w_m_m2, w_m_m1;
    reg [PIXEL_WIDTH-1:0]         w_b_m2, w_b_m1;
    reg signed [PIXEL_WIDTH:0] w_c_diff;

    reg               eo_win_valid_q;
    reg signed [PIXEL_WIDTH:0] eo_win_diff_q;
    reg [2:0]         eo_win_cat_q0, eo_win_cat_q1, eo_win_cat_q2, eo_win_cat_q3;

    // Parallel Chroma line buffers & 3x3 EO windows (when PARALLEL_YCBCR_MODE != 0)
    reg [PIXEL_WIDTH-1:0]         row_m1_rec_cb  [0:63];
    reg [PIXEL_WIDTH-1:0]         row_m2_rec_cb  [0:63];
    reg signed [PIXEL_WIDTH:0] row_m1_diff_cb [0:63];
    reg [PIXEL_WIDTH-1:0]         row_m1_rec_cr  [0:63];
    reg [PIXEL_WIDTH-1:0]         row_m2_rec_cr  [0:63];
    reg signed [PIXEL_WIDTH:0] row_m1_diff_cr [0:63];

    reg [PIXEL_WIDTH-1:0]         w_t_m2_cb, w_t_m1_cb;
    reg [PIXEL_WIDTH-1:0]         w_m_m2_cb, w_m_m1_cb;
    reg [PIXEL_WIDTH-1:0]         w_b_m2_cb, w_b_m1_cb;
    reg signed [PIXEL_WIDTH:0] w_c_diff_cb;
    reg [PIXEL_WIDTH-1:0]         w_t_m2_cr, w_t_m1_cr;
    reg [PIXEL_WIDTH-1:0]         w_m_m2_cr, w_m_m1_cr;
    reg [PIXEL_WIDTH-1:0]         w_b_m2_cr, w_b_m1_cr;
    reg signed [PIXEL_WIDTH:0] w_c_diff_cr;

    reg               eo_win_valid_c_q;
    reg signed [PIXEL_WIDTH:0] eo_win_diff_cb_q, eo_win_diff_cr_q;
    reg [2:0]         eo_win_cat_cb_q0, eo_win_cat_cb_q1, eo_win_cat_cb_q2, eo_win_cat_cb_q3;
    reg [2:0]         eo_win_cat_cr_q0, eo_win_cat_cr_q1, eo_win_cat_cr_q2, eo_win_cat_cr_q3;

    // EO accumulators: [class 0..3][slot 0..3] for categories {0, 1, 3, 4}
    reg [12:0]        eo_cnt  [0:3][0:3];
    reg signed [SUM_W-1:0] eo_diff [0:3][0:3];
    reg [12:0]        eo_cnt_cb  [0:3][0:3];
    reg signed [SUM_W-1:0] eo_diff_cb [0:3][0:3];
    reg [12:0]        eo_cnt_cr  [0:3][0:3];
    reg signed [SUM_W-1:0] eo_diff_cr [0:3][0:3];

    // Divider & estIterOffset shared optimizer registers
    reg        opt_is_eo;
    reg [4:0]  opt_idx;

    reg [12:0] opt_cnt;
    reg [SUM_W-2:0] opt_diff_abs;
    reg        opt_neg;

    reg [SUM_W:0] div_rem;
    reg [13:0] div_den;
    reg [3:0]  div_q;
    reg [2:0]  div_step;

    reg [3:0]         iter_m;
    reg               iter_issue_en;
    reg               iter_pipe_valid;
    reg [3:0]         iter_best_mag;
    reg signed [43:0] iter_best_cost;
    reg [3:0]         pipe_m;
    reg [20:0]        pipe_term1; // cnt (13b) * m^2 (8b)
    reg [SUM_W+3:0]        pipe_term2;
    reg [29:0]        pipe_rate_cost; // rate (5b) * lambda (25b)

    // Per-component derived BO/EO results
    reg signed [4:0]  bo_band_off  [0:31];
    reg signed [43:0] bo_band_cost [0:31];

    reg [4:0]         bo_bp;
    reg [4:0]         sweep_bp_q;
    reg               sweep_issue_en;
    reg               sweep_pipe_valid;
    reg signed [43:0] sweep_pair0;
    reg signed [43:0] sweep_pair1;
    reg [4:0]         best_bo_bp;
    reg signed [43:0] best_bo_cost;
    reg signed [4:0]  best_bo_off0, best_bo_off1, best_bo_off2, best_bo_off3;

    reg signed [4:0]  eo_cls_off   [0:3][0:3];
    reg signed [43:0] eo_cls_cost  [0:3];

    // Saved Cb results for joint Cb+Cr decision
    reg [4:0]         cb_bo_bp;
    reg signed [43:0] cb_bo_cost;
    reg signed [4:0]  cb_bo_off0, cb_bo_off1, cb_bo_off2, cb_bo_off3;
    reg signed [4:0]  cb_eo_off   [0:3][0:3];
    reg signed [43:0] cb_eo_cost  [0:3];

    // Combinational helpers for EO window reads
    wire [PIXEL_WIDTH-1:0]         cur_t_in      = row_m2_rec[rd_x_d2];
    wire [PIXEL_WIDTH-1:0]         cur_m_in      = row_m1_rec[rd_x_d2];
    wire [PIXEL_WIDTH-1:0]         cur_b_in      = rec_resp_data;
    wire signed [PIXEL_WIDTH:0] cur_m_diff_in = row_m1_diff[rd_x_d2];

    wire [PIXEL_WIDTH-1:0]         cur_t_in_cb      = row_m2_rec_cb[rd_x_d2];
    wire [PIXEL_WIDTH-1:0]         cur_m_in_cb      = row_m1_rec_cb[rd_x_d2];
    wire [PIXEL_WIDTH-1:0]         cur_b_in_cb      = rec_cb_resp_data;
    wire signed [PIXEL_WIDTH:0] cur_m_diff_in_cb = row_m1_diff_cb[rd_x_d2];

    wire [PIXEL_WIDTH-1:0]         cur_t_in_cr      = row_m2_rec_cr[rd_x_d2];
    wire [PIXEL_WIDTH-1:0]         cur_m_in_cr      = row_m1_rec_cr[rd_x_d2];
    wire [PIXEL_WIDTH-1:0]         cur_b_in_cr      = rec_cr_resp_data;
    wire signed [PIXEL_WIDTH:0] cur_m_diff_in_cr = row_m1_diff_cr[rd_x_d2];

    wire               chroma_in_bounds = !mono && ({1'b0, rd_x_d2} < active_w_c) && ({1'b0, rd_y_d2} < active_h_c);

    wire [1:0]         load_plane_sel = (PARALLEL_YCBCR_MODE != 0) ? comp : 2'd0;
    wire [12:0]        load_cnt_y   = opt_is_eo ? eo_cnt[opt_idx[3:2]][opt_idx[1:0]]     : bo_cnt[opt_idx];
    wire signed [SUM_W-1:0] load_diff_y  = opt_is_eo ? eo_diff[opt_idx[3:2]][opt_idx[1:0]]    : bo_diff[opt_idx];
    wire [12:0]        load_cnt_cb  = opt_is_eo ? eo_cnt_cb[opt_idx[3:2]][opt_idx[1:0]]  : bo_cnt_cb[opt_idx];
    wire signed [SUM_W-1:0] load_diff_cb = opt_is_eo ? eo_diff_cb[opt_idx[3:2]][opt_idx[1:0]] : bo_diff_cb[opt_idx];
    wire [12:0]        load_cnt_cr  = opt_is_eo ? eo_cnt_cr[opt_idx[3:2]][opt_idx[1:0]]  : bo_cnt_cr[opt_idx];
    wire signed [SUM_W-1:0] load_diff_cr = opt_is_eo ? eo_diff_cr[opt_idx[3:2]][opt_idx[1:0]] : bo_diff_cr[opt_idx];

    wire [12:0]        load_cnt_w  = (load_plane_sel == 2'd0) ? load_cnt_y  :
                                     (load_plane_sel == 2'd1) ? load_cnt_cb : load_cnt_cr;
    wire signed [SUM_W-1:0] load_diff_w = (load_plane_sel == 2'd0) ? load_diff_y  :
                                     (load_plane_sel == 2'd1) ? load_diff_cb : load_diff_cr;
    wire               load_neg_w  = load_diff_w[SUM_W-1];
    wire [SUM_W-1:0]        load_abs_w  = load_neg_w ? -load_diff_w : load_diff_w;
    wire               eo_sign_ok  = (opt_idx[1:0] < 2'd2) ? (!load_neg_w && (load_abs_w != 24'd0))
                                                         : (load_neg_w  && (load_abs_w != 24'd0));
    wire               load_skip   = (load_cnt_w == 13'd0) || (load_abs_w == 24'd0) || (opt_is_eo && !eo_sign_ok);

    wire [SUM_W:0] div_rem_init = {load_abs_w[SUM_W-2:0], 1'b0} + {12'd0, load_cnt_w};
    wire [13:0] div_den_init = {load_cnt_w, 1'b0};
    wire [17:0] div_den_x15  = {div_den, 4'b0} - {4'd0, div_den};
    wire [SUM_W:0] div_sub_term = ({11'd0, div_den} << div_step[1:0]);
    wire        div_sub_ge   = (div_rem >= div_sub_term);
    wire [3:0]  div_q_step   = div_q | (div_sub_ge ? (4'd1 << div_step[1:0]) : 4'd0);

    // 16-entry LUT for m^2 (avoids extra multiplier stage)
    function automatic [7:0] sq_4b;
        input [3:0] m;
        begin
            case (m)
                4'd0:  sq_4b = 8'd0;
                4'd1:  sq_4b = 8'd1;
                4'd2:  sq_4b = 8'd4;
                4'd3:  sq_4b = 8'd9;
                4'd4:  sq_4b = 8'd16;
                4'd5:  sq_4b = 8'd25;
                4'd6:  sq_4b = 8'd36;
                4'd7:  sq_4b = 8'd49;
                4'd8:  sq_4b = 8'd64;
                4'd9:  sq_4b = 8'd81;
                4'd10: sq_4b = 8'd100;
                4'd11: sq_4b = 8'd121;
                4'd12: sq_4b = 8'd144;
                4'd13: sq_4b = 8'd169;
                4'd14: sq_4b = 8'd196;
                default: sq_4b = 8'd225;
            endcase
        end
    endfunction

    wire [4:0]  cur_iter_rate = {1'b0, iter_m} + (opt_is_eo ? 5'd1 : 5'd2)
                                 - ((sample_depth == 8 && iter_m == 7) ? 5'd1 : 5'd0);
    wire signed [34:0] pipe_delta_ssd = $signed({14'd0, pipe_term1}) - $signed({{(31-SUM_W){1'b0}}, pipe_term2});
    wire signed [43:0] pipe_cand_cost = $signed({pipe_delta_ssd[34], pipe_delta_ssd, 8'd0}) + $signed({14'd0, pipe_rate_cost});

    wire [4:0] bp0 = bo_bp;
    wire [4:0] bp1 = bo_bp + 5'd1;
    wire [4:0] bp2 = bo_bp + 5'd2;
    wire [4:0] bp3 = bo_bp + 5'd3;

    wire [4:0] bp0_q = sweep_bp_q;
    wire [4:0] bp1_q = sweep_bp_q + 5'd1;
    wire [4:0] bp2_q = sweep_bp_q + 5'd2;
    wire [4:0] bp3_q = sweep_bp_q + 5'd3;

    wire signed [43:0] cur_bo_tot_cost = sweep_pair0 + sweep_pair1 + $signed({16'd0, lambda_cur_q8, 2'd0}) + $signed({19'd0, lambda_cur_q8}); // +5*lambda

    wire signed [4:0] iter_signed_off = (iter_best_mag == 4'd0) ? 5'sd0 :
                                        (opt_neg ? -$signed({1'b0, iter_best_mag}) : $signed({1'b0, iter_best_mag}));

    wire signed [43:0] signed_lambda_cur = $signed({19'd0, lambda_cur_q8});
    wire signed [43:0] y_cost_off = $signed({19'd0, lambda_y_q8});
    wire signed [43:0] y_cost_bo  = best_bo_cost + $signed({18'd0, lambda_y_q8, 1'b0}); // +2*lambda
    wire signed [43:0] y_cost_eo0 = eo_cls_cost[0] + $signed({17'd0, lambda_y_q8, 2'd0}); // +4*lambda
    wire signed [43:0] y_cost_eo1 = eo_cls_cost[1] + $signed({17'd0, lambda_y_q8, 2'd0});
    wire signed [43:0] y_cost_eo2 = eo_cls_cost[2] + $signed({17'd0, lambda_y_q8, 2'd0});
    wire signed [43:0] y_cost_eo3 = eo_cls_cost[3] + $signed({17'd0, lambda_y_q8, 2'd0});

    wire signed [43:0] c_cost_off = $signed({19'd0, lambda_c_q8});
    wire signed [43:0] c_cost_bo  = cb_bo_cost + best_bo_cost + $signed({18'd0, lambda_c_q8, 1'b0}); // +2*lambda shared type
    wire signed [43:0] c_cost_eo0 = cb_eo_cost[0] + eo_cls_cost[0] + $signed({17'd0, lambda_c_q8, 2'd0});
    wire signed [43:0] c_cost_eo1 = cb_eo_cost[1] + eo_cls_cost[1] + $signed({17'd0, lambda_c_q8, 2'd0});
    wire signed [43:0] c_cost_eo2 = cb_eo_cost[2] + eo_cls_cost[2] + $signed({17'd0, lambda_c_q8, 2'd0});
    wire signed [43:0] c_cost_eo3 = cb_eo_cost[3] + eo_cls_cost[3] + $signed({17'd0, lambda_c_q8, 2'd0});

    // G-24 Merge RDO registers & combinational candidate muxes
    reg               mrg_dir;       // 0=LEFT, 1=TOP
    reg [1:0]         mrg_cat;       // 0..3
    reg [1:0]         mrg_sub;       // 0..2
    reg               mrg_dec_step;  // 0..1 in S_MERGE_DECIDE
    reg signed [4:0]  mrg_off_q;
    reg signed [21:0] mrg_t1_q;
    reg signed [SUM_W+5:0] mrg_t2_q;
    reg signed [34:0] mrg_delta_d_y [0:1];
    reg signed [34:0] mrg_delta_d_c [0:1];
    reg signed [43:0] y_best_new_cost;
    reg signed [43:0] c_best_new_cost;
    reg signed [47:0] mrg_c_new_scaled;
    reg signed [47:0] mrg_c_left_scaled;
    reg signed [47:0] mrg_c_up_scaled;

    wire [5:0]  mrg_cand_type_vec = mrg_dir ? top_sao_type   : left_sao_type;
    wire [5:0]  mrg_cand_ec_vec   = mrg_dir ? top_eo_class   : left_eo_class;
    wire [74:0] mrg_cand_eo_vec   = mrg_dir ? top_eo_offset  : left_eo_offset;
    wire [14:0] mrg_cand_bp_vec   = mrg_dir ? top_band_pos   : left_band_pos;
    wire [59:0] mrg_cand_bo_vec   = mrg_dir ? top_bo_offset  : left_bo_offset;

    wire [1:0]  mrg_cand_type   = (comp == 2'd0) ? mrg_cand_type_vec[1:0] :
                                  (comp == 2'd1) ? mrg_cand_type_vec[3:2] : mrg_cand_type_vec[5:4];
    wire [1:0]  mrg_cand_ec     = (comp == 2'd0) ? mrg_cand_ec_vec[1:0] :
                                  (comp == 2'd1) ? mrg_cand_ec_vec[3:2] : mrg_cand_ec_vec[5:4];
    wire [4:0]  mrg_cand_bp     = (comp == 2'd0) ? mrg_cand_bp_vec[4:0] :
                                  (comp == 2'd1) ? mrg_cand_bp_vec[9:5] : mrg_cand_bp_vec[14:10];
    wire [24:0] mrg_cand_eo_c   = (comp == 2'd0) ? mrg_cand_eo_vec[24:0] :
                                  (comp == 2'd1) ? mrg_cand_eo_vec[49:25] : mrg_cand_eo_vec[74:50];
    wire [19:0] mrg_cand_bo_c   = (comp == 2'd0) ? mrg_cand_bo_vec[19:0] :
                                  (comp == 2'd1) ? mrg_cand_bo_vec[39:20] : mrg_cand_bo_vec[59:40];

    reg signed [4:0] mrg_cand_off;
    always @(*) begin
        if (mrg_cand_type == 2'd1) begin
            case (mrg_cat)
                2'd0: mrg_cand_off = $signed(mrg_cand_eo_c[4:0]);
                2'd1: mrg_cand_off = $signed(mrg_cand_eo_c[9:5]);
                2'd2: mrg_cand_off = $signed(mrg_cand_eo_c[19:15]);
                2'd3: mrg_cand_off = $signed(mrg_cand_eo_c[24:20]);
            endcase
        end else if (mrg_cand_type == 2'd2) begin
            case (mrg_cat)
                2'd0: mrg_cand_off = $signed(mrg_cand_bo_c[4:0]);
                2'd1: mrg_cand_off = $signed(mrg_cand_bo_c[9:5]);
                2'd2: mrg_cand_off = $signed(mrg_cand_bo_c[14:10]);
                2'd3: mrg_cand_off = $signed(mrg_cand_bo_c[19:15]);
            endcase
        end else begin
            mrg_cand_off = 5'sd0;
        end
    end

    wire [4:0] mrg_off_abs5 = mrg_off_q[4] ? -mrg_off_q : mrg_off_q;
    wire [3:0] mrg_off_abs  = (mrg_off_abs5 > 5'd15) ? 4'd15 : mrg_off_abs5[3:0];

    wire signed [47:0] mrg_cost_new_tot =
        $signed({{4{y_best_new_cost[43]}}, y_best_new_cost}) + mrg_c_new_scaled +
        (eff_left_cand ? $signed({23'd0, lambda_y_q8}) : 48'sd0) +
        (eff_top_cand  ? $signed({23'd0, lambda_y_q8}) : 48'sd0);
    wire signed [47:0] mrg_cost_left_tot =
        $signed({{5{mrg_delta_d_y[0][34]}}, mrg_delta_d_y[0], 8'd0}) + mrg_c_left_scaled +
        $signed({23'd0, lambda_y_q8});
    wire signed [47:0] mrg_cost_up_tot =
        $signed({{5{mrg_delta_d_y[1][34]}}, mrg_delta_d_y[1], 8'd0}) + mrg_c_up_scaled +
        (eff_left_cand ? $signed({22'd0, lambda_y_q8, 1'b0}) : $signed({23'd0, lambda_y_q8}));

    integer idx;
    integer eo_k;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= S_IDLE;
            done           <= 1'b0;
            comp           <= 2'd0;
            valid_w        <= 7'd0;
            valid_h        <= 7'd0;
            rec_rd_valid   <= 1'b0;
            rec_rd_x       <= 6'd0;
            rec_rd_y       <= 6'd0;
            rec_rd_comp    <= 2'd0;
            org_rd_valid   <= 1'b0;
            org_rd_x       <= 6'd0;
            org_rd_y       <= 6'd0;
            org_rd_comp    <= 2'd0;
            scan_x         <= 6'd0;
            scan_y         <= 6'd0;
            rd_req_d1      <= 1'b0;
            rd_req_d2      <= 1'b0;
            rd_x_d1        <= 6'd0;
            rd_x_d2        <= 6'd0;
            rd_y_d1        <= 6'd0;
            rd_y_d2        <= 6'd0;
            flush_cnt      <= 2'd0;
            eo_win_valid_q <= 1'b0;
            eo_win_diff_q  <= 11'sd0;
            eo_win_cat_q0  <= 3'd2;
            eo_win_cat_q1  <= 3'd2;
            eo_win_cat_q2  <= 3'd2;
            eo_win_cat_q3  <= 3'd2;
            eo_win_valid_c_q <= 1'b0;
            eo_win_diff_cb_q <= 11'sd0;
            eo_win_diff_cr_q <= 11'sd0;
            eo_win_cat_cb_q0 <= 3'd2; eo_win_cat_cb_q1 <= 3'd2; eo_win_cat_cb_q2 <= 3'd2; eo_win_cat_cb_q3 <= 3'd2;
            eo_win_cat_cr_q0 <= 3'd2; eo_win_cat_cr_q1 <= 3'd2; eo_win_cat_cr_q2 <= 3'd2; eo_win_cat_cr_q3 <= 3'd2;
            w_t_m2 <= 10'd0; w_t_m1 <= 10'd0;
            w_m_m2 <= 10'd0; w_m_m1 <= 10'd0;
            w_b_m2 <= 10'd0; w_b_m1 <= 10'd0;
            w_c_diff <= 11'sd0;
            w_t_m2_cb <= 10'd0; w_t_m1_cb <= 10'd0;
            w_m_m2_cb <= 10'd0; w_m_m1_cb <= 10'd0;
            w_b_m2_cb <= 10'd0; w_b_m1_cb <= 10'd0;
            w_c_diff_cb <= 11'sd0;
            w_t_m2_cr <= 10'd0; w_t_m1_cr <= 10'd0;
            w_m_m2_cr <= 10'd0; w_m_m1_cr <= 10'd0;
            w_b_m2_cr <= 10'd0; w_b_m1_cr <= 10'd0;
            w_c_diff_cr <= 11'sd0;
            opt_is_eo      <= 1'b0;
            opt_idx        <= 5'd0;
            opt_cnt        <= 13'd0;
            opt_diff_abs   <= 23'd0;
            opt_neg        <= 1'b0;
            div_rem        <= 25'd0;
            div_den        <= 14'd0;
            div_q          <= 4'd0;
            div_step       <= 3'd0;
            iter_m         <= 4'd0;
            iter_issue_en  <= 1'b0;
            iter_pipe_valid <= 1'b0;
            iter_best_mag  <= 4'd0;
            iter_best_cost <= 44'sd0;
            pipe_m         <= 4'd0;
            pipe_term1     <= 21'd0;
            pipe_term2     <= 28'd0;
            pipe_rate_cost <= 30'd0;
            bo_bp          <= 5'd0;
            sweep_bp_q     <= 5'd0;
            sweep_issue_en <= 1'b0;
            sweep_pipe_valid <= 1'b0;
            sweep_pair0    <= 44'sd0;
            sweep_pair1    <= 44'sd0;
            best_bo_bp     <= 5'd0;
            best_bo_cost   <= 44'sd0;
            best_bo_off0   <= 5'sd0; best_bo_off1 <= 5'sd0; best_bo_off2 <= 5'sd0; best_bo_off3 <= 5'sd0;
            cb_bo_bp       <= 5'd0;
            cb_bo_cost     <= 44'sd0;
            cb_bo_off0     <= 5'sd0; cb_bo_off1 <= 5'sd0; cb_bo_off2 <= 5'sd0; cb_bo_off3 <= 5'sd0;
            sao_type       <= 6'd0;
            eo_class       <= 6'd0;
            eo_offset      <= 75'd0;
            band_pos       <= 15'd0;
            bo_offset      <= 60'd0;
            sao_merge_left <= 1'b0;
            sao_merge_up   <= 1'b0;
            mrg_dir        <= 1'b0;
            mrg_cat        <= 2'd0;
            mrg_sub        <= 2'd0;
            mrg_dec_step   <= 1'b0;
            mrg_off_q      <= 5'sd0;
            mrg_t1_q       <= 22'sd0;
            mrg_t2_q       <= 30'sd0;
            mrg_delta_d_y[0] <= 35'sd0; mrg_delta_d_y[1] <= 35'sd0;
            mrg_delta_d_c[0] <= 35'sd0; mrg_delta_d_c[1] <= 35'sd0;
            y_best_new_cost   <= 44'sd0;
            c_best_new_cost   <= 44'sd0;
            mrg_c_new_scaled  <= 48'sd0;
            mrg_c_left_scaled <= 48'sd0;
            mrg_c_up_scaled   <= 48'sd0;
            for (idx = 0; idx < 32; idx = idx + 1) begin
                bo_cnt[idx]       <= 13'd0;
                bo_diff[idx]      <= 24'sd0;
                bo_cnt_cb[idx]    <= 13'd0;
                bo_diff_cb[idx]   <= 24'sd0;
                bo_cnt_cr[idx]    <= 13'd0;
                bo_diff_cr[idx]   <= 24'sd0;
                bo_band_off[idx]  <= 5'sd0;
                bo_band_cost[idx] <= 44'sd0;
                row_m1_rec_cb[idx]  <= 10'd0;
                row_m2_rec_cb[idx]  <= 10'd0;
                row_m1_diff_cb[idx] <= 11'sd0;
                row_m1_rec_cr[idx]  <= 10'd0;
                row_m2_rec_cr[idx]  <= 10'd0;
                row_m1_diff_cr[idx] <= 11'sd0;
            end
            for (idx = 0; idx < 64; idx = idx + 1) begin
                row_m1_rec[idx]  <= 10'd0;
                row_m2_rec[idx]  <= 10'd0;
                row_m1_diff[idx] <= 11'sd0;
            end
            for (eo_k = 0; eo_k < 4; eo_k = eo_k + 1) begin
                eo_cls_cost[eo_k] <= 44'sd0;
                cb_eo_cost[eo_k]  <= 44'sd0;
                for (idx = 0; idx < 4; idx = idx + 1) begin
                    eo_cnt[eo_k][idx]      <= 13'd0;
                    eo_diff[eo_k][idx]     <= 24'sd0;
                    eo_cnt_cb[eo_k][idx]   <= 13'd0;
                    eo_diff_cb[eo_k][idx]  <= 24'sd0;
                    eo_cnt_cr[eo_k][idx]   <= 13'd0;
                    eo_diff_cr[eo_k][idx]  <= 24'sd0;
                    eo_cls_off[eo_k][idx]  <= 5'sd0;
                    cb_eo_off[eo_k][idx]   <= 5'sd0;
                end
            end
        end else begin
            // Default pipeline propagation in scan/flush
            rd_req_d2 <= rd_req_d1;
            rd_x_d2   <= rd_x_d1;
            rd_y_d2   <= rd_y_d1;
            eo_win_valid_q   <= 1'b0;
            eo_win_valid_c_q <= 1'b0;

            if (rd_req_d2) begin
                if(!bo_skip_y) bo_cnt[pix_band]  <= bo_cnt[pix_band] + 13'd1;
                if(!bo_skip_y) bo_diff[pix_band] <= bo_diff[pix_band] + $signed({{13{pix_diff[PIXEL_WIDTH]}}, pix_diff});

                if (allow_eo) begin
                    // 3x3 sliding window update for last-CTU EO evaluation
                    w_t_m2 <= w_t_m1;
                    w_t_m1 <= cur_t_in;
                    w_m_m2 <= w_m_m1;
                    w_m_m1 <= cur_m_in;
                    w_b_m2 <= w_b_m1;
                    w_b_m1 <= cur_b_in;
                    w_c_diff <= cur_m_diff_in;

                    row_m2_rec[rd_x_d2]  <= cur_m_in;
                    row_m1_rec[rd_x_d2]  <= cur_b_in;
                    row_m1_diff[rd_x_d2] <= pix_diff;

                    // Center C = (rd_x_d2 - 1, rd_y_d2 - 1) is interior iff x >= 2 and y >= 2
                    if ((rd_x_d2 >= 6'd2) && (rd_y_d2 >= 6'd2)) begin
                        eo_win_valid_q <= !eo_skip_y;
                        eo_win_diff_q  <= w_c_diff;
                        eo_win_cat_q0  <= calc_eo_cat(w_m_m1, w_m_m2, cur_m_in); // 0 deg: L, R
                        eo_win_cat_q1  <= calc_eo_cat(w_m_m1, w_t_m1, w_b_m1);   // 90 deg: T, B
                        eo_win_cat_q2  <= calc_eo_cat(w_m_m1, w_t_m2, cur_b_in); // 135 deg: TL, BR
                        eo_win_cat_q3  <= calc_eo_cat(w_m_m1, cur_t_in, w_b_m2); // 45 deg: TR, BL
                    end
                end

                // Parallel Chroma (Cb + Cr) BO/EO statistics during single Luma scan
                if ((PARALLEL_YCBCR_MODE != 0) && (comp == 2'd0) && chroma_in_bounds) begin
                    if(!bo_skip_c) bo_cnt_cb[pix_band_cb]  <= bo_cnt_cb[pix_band_cb] + 13'd1;
                    if(!bo_skip_c) bo_diff_cb[pix_band_cb] <= bo_diff_cb[pix_band_cb] + $signed({{13{pix_diff_cb[PIXEL_WIDTH]}}, pix_diff_cb});
                    if(!bo_skip_c) bo_cnt_cr[pix_band_cr]  <= bo_cnt_cr[pix_band_cr] + 13'd1;
                    if(!bo_skip_c) bo_diff_cr[pix_band_cr] <= bo_diff_cr[pix_band_cr] + $signed({{13{pix_diff_cr[PIXEL_WIDTH]}}, pix_diff_cr});

                    if (allow_eo) begin
                        w_t_m2_cb   <= w_t_m1_cb;
                        w_t_m1_cb   <= cur_t_in_cb;
                        w_m_m2_cb   <= w_m_m1_cb;
                        w_m_m1_cb   <= cur_m_in_cb;
                        w_b_m2_cb   <= w_b_m1_cb;
                        w_b_m1_cb   <= cur_b_in_cb;
                        w_c_diff_cb <= cur_m_diff_in_cb;
                        row_m2_rec_cb[rd_x_d2]  <= cur_m_in_cb;
                        row_m1_rec_cb[rd_x_d2]  <= cur_b_in_cb;
                        row_m1_diff_cb[rd_x_d2] <= pix_diff_cb;

                        w_t_m2_cr   <= w_t_m1_cr;
                        w_t_m1_cr   <= cur_t_in_cr;
                        w_m_m2_cr   <= w_m_m1_cr;
                        w_m_m1_cr   <= cur_m_in_cr;
                        w_b_m2_cr   <= w_b_m1_cr;
                        w_b_m1_cr   <= cur_b_in_cr;
                        w_c_diff_cr <= cur_m_diff_in_cr;
                        row_m2_rec_cr[rd_x_d2]  <= cur_m_in_cr;
                        row_m1_rec_cr[rd_x_d2]  <= cur_b_in_cr;
                        row_m1_diff_cr[rd_x_d2] <= pix_diff_cr;

                        if ((rd_x_d2 >= 6'd2) && (rd_y_d2 >= 6'd2)) begin
                            eo_win_valid_c_q <= !eo_skip_c;
                            eo_win_diff_cb_q <= w_c_diff_cb;
                            eo_win_cat_cb_q0 <= calc_eo_cat(w_m_m1_cb, w_m_m2_cb, cur_m_in_cb);
                            eo_win_cat_cb_q1 <= calc_eo_cat(w_m_m1_cb, w_t_m1_cb, w_b_m1_cb);
                            eo_win_cat_cb_q2 <= calc_eo_cat(w_m_m1_cb, w_t_m2_cb, cur_b_in_cb);
                            eo_win_cat_cb_q3 <= calc_eo_cat(w_m_m1_cb, cur_t_in_cb, w_b_m2_cb);

                            eo_win_diff_cr_q <= w_c_diff_cr;
                            eo_win_cat_cr_q0 <= calc_eo_cat(w_m_m1_cr, w_m_m2_cr, cur_m_in_cr);
                            eo_win_cat_cr_q1 <= calc_eo_cat(w_m_m1_cr, w_t_m1_cr, w_b_m1_cr);
                            eo_win_cat_cr_q2 <= calc_eo_cat(w_m_m1_cr, w_t_m2_cr, cur_b_in_cr);
                            eo_win_cat_cr_q3 <= calc_eo_cat(w_m_m1_cr, cur_t_in_cr, w_b_m2_cr);
                        end
                    end
                end
            end

            if (eo_win_valid_q) begin
                if (eo_win_cat_q0 != 3'd2) begin
                    if (eo_win_cat_q0 < 3'd2) begin
                        eo_cnt[0][eo_win_cat_q0[1:0]]  <= eo_cnt[0][eo_win_cat_q0[1:0]] + 13'd1;
                        eo_diff[0][eo_win_cat_q0[1:0]] <= eo_diff[0][eo_win_cat_q0[1:0]] + $signed({{13{eo_win_diff_q[PIXEL_WIDTH]}}, eo_win_diff_q});
                    end else begin
                        eo_cnt[0][eo_hi_idx(eo_win_cat_q0)]  <= eo_cnt[0][eo_hi_idx(eo_win_cat_q0)] + 13'd1;
                        eo_diff[0][eo_hi_idx(eo_win_cat_q0)] <= eo_diff[0][eo_hi_idx(eo_win_cat_q0)] + $signed({{13{eo_win_diff_q[PIXEL_WIDTH]}}, eo_win_diff_q});
                    end
                end
                if (eo_win_cat_q1 != 3'd2) begin
                    if (eo_win_cat_q1 < 3'd2) begin
                        eo_cnt[1][eo_win_cat_q1[1:0]]  <= eo_cnt[1][eo_win_cat_q1[1:0]] + 13'd1;
                        eo_diff[1][eo_win_cat_q1[1:0]] <= eo_diff[1][eo_win_cat_q1[1:0]] + $signed({{13{eo_win_diff_q[PIXEL_WIDTH]}}, eo_win_diff_q});
                    end else begin
                        eo_cnt[1][eo_hi_idx(eo_win_cat_q1)]  <= eo_cnt[1][eo_hi_idx(eo_win_cat_q1)] + 13'd1;
                        eo_diff[1][eo_hi_idx(eo_win_cat_q1)] <= eo_diff[1][eo_hi_idx(eo_win_cat_q1)] + $signed({{13{eo_win_diff_q[PIXEL_WIDTH]}}, eo_win_diff_q});
                    end
                end
                if (eo_win_cat_q2 != 3'd2) begin
                    if (eo_win_cat_q2 < 3'd2) begin
                        eo_cnt[2][eo_win_cat_q2[1:0]]  <= eo_cnt[2][eo_win_cat_q2[1:0]] + 13'd1;
                        eo_diff[2][eo_win_cat_q2[1:0]] <= eo_diff[2][eo_win_cat_q2[1:0]] + $signed({{13{eo_win_diff_q[PIXEL_WIDTH]}}, eo_win_diff_q});
                    end else begin
                        eo_cnt[2][eo_hi_idx(eo_win_cat_q2)]  <= eo_cnt[2][eo_hi_idx(eo_win_cat_q2)] + 13'd1;
                        eo_diff[2][eo_hi_idx(eo_win_cat_q2)] <= eo_diff[2][eo_hi_idx(eo_win_cat_q2)] + $signed({{13{eo_win_diff_q[PIXEL_WIDTH]}}, eo_win_diff_q});
                    end
                end
                if (eo_win_cat_q3 != 3'd2) begin
                    if (eo_win_cat_q3 < 3'd2) begin
                        eo_cnt[3][eo_win_cat_q3[1:0]]  <= eo_cnt[3][eo_win_cat_q3[1:0]] + 13'd1;
                        eo_diff[3][eo_win_cat_q3[1:0]] <= eo_diff[3][eo_win_cat_q3[1:0]] + $signed({{13{eo_win_diff_q[PIXEL_WIDTH]}}, eo_win_diff_q});
                    end else begin
                        eo_cnt[3][eo_hi_idx(eo_win_cat_q3)]  <= eo_cnt[3][eo_hi_idx(eo_win_cat_q3)] + 13'd1;
                        eo_diff[3][eo_hi_idx(eo_win_cat_q3)] <= eo_diff[3][eo_hi_idx(eo_win_cat_q3)] + $signed({{13{eo_win_diff_q[PIXEL_WIDTH]}}, eo_win_diff_q});
                    end
                end
            end

            if (eo_win_valid_c_q) begin
                if (eo_win_cat_cb_q0 != 3'd2) begin
                    if (eo_win_cat_cb_q0 < 3'd2) begin
                        eo_cnt_cb[0][eo_win_cat_cb_q0[1:0]]  <= eo_cnt_cb[0][eo_win_cat_cb_q0[1:0]] + 13'd1;
                        eo_diff_cb[0][eo_win_cat_cb_q0[1:0]] <= eo_diff_cb[0][eo_win_cat_cb_q0[1:0]] + $signed({{13{eo_win_diff_cb_q[PIXEL_WIDTH]}}, eo_win_diff_cb_q});
                    end else begin
                        eo_cnt_cb[0][eo_hi_idx(eo_win_cat_cb_q0)]  <= eo_cnt_cb[0][eo_hi_idx(eo_win_cat_cb_q0)] + 13'd1;
                        eo_diff_cb[0][eo_hi_idx(eo_win_cat_cb_q0)] <= eo_diff_cb[0][eo_hi_idx(eo_win_cat_cb_q0)] + $signed({{13{eo_win_diff_cb_q[PIXEL_WIDTH]}}, eo_win_diff_cb_q});
                    end
                end
                if (eo_win_cat_cb_q1 != 3'd2) begin
                    if (eo_win_cat_cb_q1 < 3'd2) begin
                        eo_cnt_cb[1][eo_win_cat_cb_q1[1:0]]  <= eo_cnt_cb[1][eo_win_cat_cb_q1[1:0]] + 13'd1;
                        eo_diff_cb[1][eo_win_cat_cb_q1[1:0]] <= eo_diff_cb[1][eo_win_cat_cb_q1[1:0]] + $signed({{13{eo_win_diff_cb_q[PIXEL_WIDTH]}}, eo_win_diff_cb_q});
                    end else begin
                        eo_cnt_cb[1][eo_hi_idx(eo_win_cat_cb_q1)]  <= eo_cnt_cb[1][eo_hi_idx(eo_win_cat_cb_q1)] + 13'd1;
                        eo_diff_cb[1][eo_hi_idx(eo_win_cat_cb_q1)] <= eo_diff_cb[1][eo_hi_idx(eo_win_cat_cb_q1)] + $signed({{13{eo_win_diff_cb_q[PIXEL_WIDTH]}}, eo_win_diff_cb_q});
                    end
                end
                if (eo_win_cat_cb_q2 != 3'd2) begin
                    if (eo_win_cat_cb_q2 < 3'd2) begin
                        eo_cnt_cb[2][eo_win_cat_cb_q2[1:0]]  <= eo_cnt_cb[2][eo_win_cat_cb_q2[1:0]] + 13'd1;
                        eo_diff_cb[2][eo_win_cat_cb_q2[1:0]] <= eo_diff_cb[2][eo_win_cat_cb_q2[1:0]] + $signed({{13{eo_win_diff_cb_q[PIXEL_WIDTH]}}, eo_win_diff_cb_q});
                    end else begin
                        eo_cnt_cb[2][eo_hi_idx(eo_win_cat_cb_q2)]  <= eo_cnt_cb[2][eo_hi_idx(eo_win_cat_cb_q2)] + 13'd1;
                        eo_diff_cb[2][eo_hi_idx(eo_win_cat_cb_q2)] <= eo_diff_cb[2][eo_hi_idx(eo_win_cat_cb_q2)] + $signed({{13{eo_win_diff_cb_q[PIXEL_WIDTH]}}, eo_win_diff_cb_q});
                    end
                end
                if (eo_win_cat_cb_q3 != 3'd2) begin
                    if (eo_win_cat_cb_q3 < 3'd2) begin
                        eo_cnt_cb[3][eo_win_cat_cb_q3[1:0]]  <= eo_cnt_cb[3][eo_win_cat_cb_q3[1:0]] + 13'd1;
                        eo_diff_cb[3][eo_win_cat_cb_q3[1:0]] <= eo_diff_cb[3][eo_win_cat_cb_q3[1:0]] + $signed({{13{eo_win_diff_cb_q[PIXEL_WIDTH]}}, eo_win_diff_cb_q});
                    end else begin
                        eo_cnt_cb[3][eo_hi_idx(eo_win_cat_cb_q3)]  <= eo_cnt_cb[3][eo_hi_idx(eo_win_cat_cb_q3)] + 13'd1;
                        eo_diff_cb[3][eo_hi_idx(eo_win_cat_cb_q3)] <= eo_diff_cb[3][eo_hi_idx(eo_win_cat_cb_q3)] + $signed({{13{eo_win_diff_cb_q[PIXEL_WIDTH]}}, eo_win_diff_cb_q});
                    end
                end

                if (eo_win_cat_cr_q0 != 3'd2) begin
                    if (eo_win_cat_cr_q0 < 3'd2) begin
                        eo_cnt_cr[0][eo_win_cat_cr_q0[1:0]]  <= eo_cnt_cr[0][eo_win_cat_cr_q0[1:0]] + 13'd1;
                        eo_diff_cr[0][eo_win_cat_cr_q0[1:0]] <= eo_diff_cr[0][eo_win_cat_cr_q0[1:0]] + $signed({{13{eo_win_diff_cr_q[PIXEL_WIDTH]}}, eo_win_diff_cr_q});
                    end else begin
                        eo_cnt_cr[0][eo_hi_idx(eo_win_cat_cr_q0)]  <= eo_cnt_cr[0][eo_hi_idx(eo_win_cat_cr_q0)] + 13'd1;
                        eo_diff_cr[0][eo_hi_idx(eo_win_cat_cr_q0)] <= eo_diff_cr[0][eo_hi_idx(eo_win_cat_cr_q0)] + $signed({{13{eo_win_diff_cr_q[PIXEL_WIDTH]}}, eo_win_diff_cr_q});
                    end
                end
                if (eo_win_cat_cr_q1 != 3'd2) begin
                    if (eo_win_cat_cr_q1 < 3'd2) begin
                        eo_cnt_cr[1][eo_win_cat_cr_q1[1:0]]  <= eo_cnt_cr[1][eo_win_cat_cr_q1[1:0]] + 13'd1;
                        eo_diff_cr[1][eo_win_cat_cr_q1[1:0]] <= eo_diff_cr[1][eo_win_cat_cr_q1[1:0]] + $signed({{13{eo_win_diff_cr_q[PIXEL_WIDTH]}}, eo_win_diff_cr_q});
                    end else begin
                        eo_cnt_cr[1][eo_hi_idx(eo_win_cat_cr_q1)]  <= eo_cnt_cr[1][eo_hi_idx(eo_win_cat_cr_q1)] + 13'd1;
                        eo_diff_cr[1][eo_hi_idx(eo_win_cat_cr_q1)] <= eo_diff_cr[1][eo_hi_idx(eo_win_cat_cr_q1)] + $signed({{13{eo_win_diff_cr_q[PIXEL_WIDTH]}}, eo_win_diff_cr_q});
                    end
                end
                if (eo_win_cat_cr_q2 != 3'd2) begin
                    if (eo_win_cat_cr_q2 < 3'd2) begin
                        eo_cnt_cr[2][eo_win_cat_cr_q2[1:0]]  <= eo_cnt_cr[2][eo_win_cat_cr_q2[1:0]] + 13'd1;
                        eo_diff_cr[2][eo_win_cat_cr_q2[1:0]] <= eo_diff_cr[2][eo_win_cat_cr_q2[1:0]] + $signed({{13{eo_win_diff_cr_q[PIXEL_WIDTH]}}, eo_win_diff_cr_q});
                    end else begin
                        eo_cnt_cr[2][eo_hi_idx(eo_win_cat_cr_q2)]  <= eo_cnt_cr[2][eo_hi_idx(eo_win_cat_cr_q2)] + 13'd1;
                        eo_diff_cr[2][eo_hi_idx(eo_win_cat_cr_q2)] <= eo_diff_cr[2][eo_hi_idx(eo_win_cat_cr_q2)] + $signed({{13{eo_win_diff_cr_q[PIXEL_WIDTH]}}, eo_win_diff_cr_q});
                    end
                end
                if (eo_win_cat_cr_q3 != 3'd2) begin
                    if (eo_win_cat_cr_q3 < 3'd2) begin
                        eo_cnt_cr[3][eo_win_cat_cr_q3[1:0]]  <= eo_cnt_cr[3][eo_win_cat_cr_q3[1:0]] + 13'd1;
                        eo_diff_cr[3][eo_win_cat_cr_q3[1:0]] <= eo_diff_cr[3][eo_win_cat_cr_q3[1:0]] + $signed({{13{eo_win_diff_cr_q[PIXEL_WIDTH]}}, eo_win_diff_cr_q});
                    end else begin
                        eo_cnt_cr[3][eo_hi_idx(eo_win_cat_cr_q3)]  <= eo_cnt_cr[3][eo_hi_idx(eo_win_cat_cr_q3)] + 13'd1;
                        eo_diff_cr[3][eo_hi_idx(eo_win_cat_cr_q3)] <= eo_diff_cr[3][eo_hi_idx(eo_win_cat_cr_q3)] + $signed({{13{eo_win_diff_cr_q[PIXEL_WIDTH]}}, eo_win_diff_cr_q});
                    end
                end
            end

            case (state)
                S_IDLE: begin
                    done         <= 1'b0;
                    rec_rd_valid <= 1'b0;
                    org_rd_valid <= 1'b0;
                    rd_req_d1    <= 1'b0;
                    if (start && !done) begin
                        if (mono) begin
                            c_best_new_cost <= 0;
                            sao_type[5:2] <= 0;
                            eo_class[5:2] <= 0;
                            eo_offset[74:25] <= 0;
                            band_pos[14:5] <= 0;
                            bo_offset[59:20] <= 0;
                        end
                        comp             <= 2'd0;
                        sao_merge_left   <= 1'b0;
                        sao_merge_up     <= 1'b0;
                        mrg_delta_d_y[0] <= 35'sd0;
                        mrg_delta_d_y[1] <= 35'sd0;
                        mrg_delta_d_c[0] <= 35'sd0;
                        mrg_delta_d_c[1] <= 35'sd0;
                        state            <= S_COMP_INIT;
                    end
                end

                S_COMP_INIT: begin
                    scan_x    <= 6'd0;
                    scan_y    <= 6'd0;
                    rd_req_d1 <= 1'b0;
                    rd_req_d2 <= 1'b0;
                    eo_win_valid_q   <= 1'b0;
                    eo_win_valid_c_q <= 1'b0;
                    flush_cnt <= 2'd0;
                    for (idx = 0; idx < 32; idx = idx + 1) begin
                        bo_cnt[idx]     <= 13'd0;
                        bo_diff[idx]    <= 24'sd0;
                        if (PARALLEL_YCBCR_MODE != 0) begin
                            bo_cnt_cb[idx]  <= 13'd0;
                            bo_diff_cb[idx] <= 24'sd0;
                            bo_cnt_cr[idx]  <= 13'd0;
                            bo_diff_cr[idx] <= 24'sd0;
                        end
                    end
                    for (eo_k = 0; eo_k < 4; eo_k = eo_k + 1) begin
                        eo_cls_cost[eo_k] <= 44'sd0;
                        for (idx = 0; idx < 4; idx = idx + 1) begin
                            eo_cnt[eo_k][idx]  <= 13'd0;
                            eo_diff[eo_k][idx] <= 24'sd0;
                            if (PARALLEL_YCBCR_MODE != 0) begin
                                eo_cnt_cb[eo_k][idx]  <= 13'd0;
                                eo_diff_cb[eo_k][idx] <= 24'sd0;
                                eo_cnt_cr[eo_k][idx]  <= 13'd0;
                                eo_diff_cr[eo_k][idx] <= 24'sd0;
                            end
                        end
                    end
                    valid_w <= (comp == 2'd0) ? active_w_y : active_w_c;
                    valid_h <= (comp == 2'd0) ? active_h_y : active_h_c;
                    if (((comp == 2'd0) ? (active_w_y == 7'd0 || active_h_y == 7'd0)
                                        : (active_w_c == 7'd0 || active_h_c == 7'd0))) begin
                        // Degenerate empty CTU slice: jump straight to RDO with zero accumulators
                        opt_is_eo <= 1'b0;
                        opt_idx   <= 5'd0;
                        state     <= S_OPT_LOAD;
                    end else begin
                        state <= S_SCAN;
                    end
                end

                S_SCAN: begin
                    rec_rd_valid <= 1'b1;
                    rec_rd_x     <= scan_x;
                    rec_rd_y     <= scan_y;
                    rec_rd_comp  <= comp;
                    org_rd_valid <= 1'b1;
                    org_rd_x     <= scan_x;
                    org_rd_y     <= scan_y;
                    org_rd_comp  <= comp;

                    rd_req_d1    <= 1'b1;
                    rd_x_d1      <= scan_x;
                    rd_y_d1      <= scan_y;

                    if ({1'b0, scan_x} + 7'd1 >= valid_w) begin
                        scan_x <= 6'd0;
                        if ({1'b0, scan_y} + 7'd1 >= valid_h) begin
                            scan_y    <= 6'd0;
                            flush_cnt <= 2'd0;
                            state     <= S_FLUSH;
                        end else begin
                            scan_y <= scan_y + 6'd1;
                        end
                    end else begin
                        scan_x <= scan_x + 6'd1;
                    end
                end

                S_FLUSH: begin
                    rec_rd_valid <= 1'b0;
                    org_rd_valid <= 1'b0;
                    rd_req_d1    <= 1'b0;
                    if (flush_cnt == 2'd2) begin
                        opt_is_eo <= 1'b0;
                        opt_idx   <= 5'd0;
                        state     <= S_OPT_LOAD;
                    end else begin
                        flush_cnt <= flush_cnt + 2'd1;
                    end
                end

                S_OPT_LOAD: begin
                    if (load_skip) begin
                        iter_best_mag  <= 4'd0;
                        iter_best_cost <= signed_lambda_cur;
                        opt_neg        <= 1'b0;
                        state          <= S_OPT_NEXT;
                    end else begin
                        opt_cnt      <= load_cnt_w;
                        opt_diff_abs <= load_abs_w[SUM_W-2:0];
                        opt_neg      <= load_neg_w;
                        div_rem      <= div_rem_init;
                        div_den      <= div_den_init;
                        div_q        <= 4'd0;
                        div_step     <= 3'd4;
                        iter_best_mag  <= 4'd0;
                        iter_best_cost <= signed_lambda_cur;
                        state          <= S_OPT_DIV;
                    end
                end

                S_OPT_DIV: begin
                    if (div_step == 3'd4) begin
                        if ({1'b0, div_rem} >= {8'd0, div_den_x15}) begin
                            iter_m          <= max_offset;
                            iter_issue_en   <= 1'b1;
                            iter_pipe_valid <= 1'b0;
                            state           <= S_OPT_ITER_A;
                        end else begin
                            div_step <= 3'd3;
                        end
                    end else begin
                        if (div_sub_ge)
                            div_rem <= div_rem - div_sub_term;
                        div_q <= div_q_step;
                        if (div_step == 3'd0) begin
                            if (div_q_step == 4'd0) begin
                                state <= S_OPT_NEXT;
                            end else begin
                                iter_m          <= div_q_step > max_offset ? max_offset : div_q_step;
                                iter_issue_en   <= 1'b1;
                                iter_pipe_valid <= 1'b0;
                                state           <= S_OPT_ITER_A;
                            end
                        end else begin
                            div_step <= div_step - 3'd1;
                        end
                    end
                end

                S_OPT_ITER_A: begin
                    // 1-iteration/cycle pipelined offset search (issue Stage 1 + compare Stage 2)
                    if (iter_issue_en) begin
                        pipe_m          <= iter_m;
                        pipe_term1      <= opt_cnt * sq_4b(iter_m);
                        pipe_term2      <= {opt_diff_abs, 1'b0} * iter_m;
                        pipe_rate_cost  <= cur_iter_rate * lambda_cur_q8;
                        iter_pipe_valid <= 1'b1;
                        if (iter_m > 4'd1)
                            iter_m <= iter_m - 4'd1;
                        else
                            iter_issue_en <= 1'b0;
                    end else begin
                        iter_pipe_valid <= 1'b0;
                    end

                    if (iter_pipe_valid) begin
                        if (pipe_cand_cost < iter_best_cost) begin
                            iter_best_cost <= pipe_cand_cost;
                            iter_best_mag  <= pipe_m;
                        end
                    end

                    if (!iter_issue_en && iter_pipe_valid) begin
                        state <= S_OPT_NEXT;
                    end
                end

                S_OPT_NEXT: begin
                    if (!opt_is_eo) begin
                        bo_band_off[opt_idx]  <= iter_signed_off;
                        bo_band_cost[opt_idx] <= iter_best_cost;
                        if (opt_idx == 5'd31) begin
                            bo_bp            <= 5'd0;
                            sweep_issue_en   <= 1'b1;
                            sweep_pipe_valid <= 1'b0;
                            state            <= S_BO_SWEEP_A;
                        end else begin
                            opt_idx <= opt_idx + 5'd1;
                            state   <= S_OPT_LOAD;
                        end
                    end else begin
                        eo_cls_off[opt_idx[3:2]][opt_idx[1:0]] <= iter_signed_off;
                        eo_cls_cost[opt_idx[3:2]] <= eo_cls_cost[opt_idx[3:2]] + iter_best_cost;
                        if (opt_idx[3:0] == 4'd15) begin
                            state <= S_COMP_DECIDE;
                        end else begin
                            opt_idx <= opt_idx + 5'd1;
                            state   <= S_OPT_LOAD;
                        end
                    end
                end

                S_BO_SWEEP_A: begin
                    // 1-band/cycle pipelined 32-band BO window sweep
                    if (sweep_issue_en) begin
                        sweep_pair0      <= bo_band_cost[bp0] + bo_band_cost[bp1];
                        sweep_pair1      <= bo_band_cost[bp2] + bo_band_cost[bp3];
                        sweep_bp_q       <= bo_bp;
                        sweep_pipe_valid <= 1'b1;
                        if (bo_bp == 5'd31)
                            sweep_issue_en <= 1'b0;
                        else
                            bo_bp <= bo_bp + 5'd1;
                    end else begin
                        sweep_pipe_valid <= 1'b0;
                    end

                    if (sweep_pipe_valid) begin
                        if ((sweep_bp_q == 5'd0) || (cur_bo_tot_cost < best_bo_cost)) begin
                            best_bo_cost <= cur_bo_tot_cost;
                            best_bo_bp   <= sweep_bp_q;
                            best_bo_off0 <= bo_band_off[bp0_q];
                            best_bo_off1 <= bo_band_off[bp1_q];
                            best_bo_off2 <= bo_band_off[bp2_q];
                            best_bo_off3 <= bo_band_off[bp3_q];
                        end
                    end

                    if (!sweep_issue_en && sweep_pipe_valid) begin
                        if (allow_eo) begin
                            opt_is_eo <= 1'b1;
                            opt_idx   <= 5'd0;
                            state     <= S_OPT_LOAD;
                        end else begin
                            state <= S_COMP_DECIDE;
                        end
                    end
                end

                S_COMP_DECIDE: begin
                    if (comp == 2'd0) begin
                        // Independent Y mode decision
                        if (allow_eo && (y_cost_eo0 < y_cost_off) && (y_cost_eo0 <= y_cost_bo) &&
                            (y_cost_eo0 <= y_cost_eo1) && (y_cost_eo0 <= y_cost_eo2) && (y_cost_eo0 <= y_cost_eo3)) begin
                            sao_type[1:0]   <= 2'd1;
                            eo_class[1:0]   <= 2'd0;
                            eo_offset[24:0] <= {eo_cls_off[0][3], eo_cls_off[0][2], 5'sd0, eo_cls_off[0][1], eo_cls_off[0][0]};
                            band_pos[4:0]   <= 5'd0;
                            bo_offset[19:0] <= 20'd0;
                            y_best_new_cost <= y_cost_eo0;
                        end else if (allow_eo && (y_cost_eo1 < y_cost_off) && (y_cost_eo1 <= y_cost_bo) &&
                                     (y_cost_eo1 < y_cost_eo0) && (y_cost_eo1 <= y_cost_eo2) && (y_cost_eo1 <= y_cost_eo3)) begin
                            sao_type[1:0]   <= 2'd1;
                            eo_class[1:0]   <= 2'd1;
                            eo_offset[24:0] <= {eo_cls_off[1][3], eo_cls_off[1][2], 5'sd0, eo_cls_off[1][1], eo_cls_off[1][0]};
                            band_pos[4:0]   <= 5'd0;
                            bo_offset[19:0] <= 20'd0;
                            y_best_new_cost <= y_cost_eo1;
                        end else if (allow_eo && (y_cost_eo2 < y_cost_off) && (y_cost_eo2 <= y_cost_bo) &&
                                     (y_cost_eo2 < y_cost_eo0) && (y_cost_eo2 < y_cost_eo1) && (y_cost_eo2 <= y_cost_eo3)) begin
                            sao_type[1:0]   <= 2'd1;
                            eo_class[1:0]   <= 2'd2;
                            eo_offset[24:0] <= {eo_cls_off[2][3], eo_cls_off[2][2], 5'sd0, eo_cls_off[2][1], eo_cls_off[2][0]};
                            band_pos[4:0]   <= 5'd0;
                            bo_offset[19:0] <= 20'd0;
                            y_best_new_cost <= y_cost_eo2;
                        end else if (allow_eo && (y_cost_eo3 < y_cost_off) && (y_cost_eo3 <= y_cost_bo) &&
                                     (y_cost_eo3 < y_cost_eo0) && (y_cost_eo3 < y_cost_eo1) && (y_cost_eo3 < y_cost_eo2)) begin
                            sao_type[1:0]   <= 2'd1;
                            eo_class[1:0]   <= 2'd3;
                            eo_offset[24:0] <= {eo_cls_off[3][3], eo_cls_off[3][2], 5'sd0, eo_cls_off[3][1], eo_cls_off[3][0]};
                            band_pos[4:0]   <= 5'd0;
                            bo_offset[19:0] <= 20'd0;
                            y_best_new_cost <= y_cost_eo3;
                        end else if (y_cost_bo < y_cost_off) begin
                            sao_type[1:0]   <= 2'd2;
                            eo_class[1:0]   <= 2'd0;
                            eo_offset[24:0] <= 25'd0;
                            band_pos[4:0]   <= best_bo_bp;
                            bo_offset[19:0] <= {best_bo_off3, best_bo_off2, best_bo_off1, best_bo_off0};
                            y_best_new_cost <= y_cost_bo;
                        end else begin
                            sao_type[1:0]   <= 2'd0;
                            eo_class[1:0]   <= 2'd0;
                            eo_offset[24:0] <= 25'd0;
                            band_pos[4:0]   <= 5'd0;
                            bo_offset[19:0] <= 20'd0;
                            y_best_new_cost <= y_cost_off;
                        end

                        if (eff_left_en || eff_top_en) begin
                            mrg_dir <= eff_left_en ? 1'b0 : 1'b1;
                            mrg_cat <= 2'd0;
                            mrg_sub <= 2'd0;
                            state   <= S_MERGE_EVAL;
                        end else if (mono) begin
                            state <= S_DONE;
                        end else begin
                            comp <= 2'd1;
                            if (PARALLEL_YCBCR_MODE != 0) begin
                                for (eo_k = 0; eo_k < 4; eo_k = eo_k + 1)
                                    eo_cls_cost[eo_k] <= 44'sd0;
                                opt_is_eo <= 1'b0;
                                opt_idx   <= 5'd0;
                                state     <= S_OPT_LOAD;
                            end else begin
                                state <= S_COMP_INIT;
                            end
                        end
                    end else if (comp == 2'd1) begin
                        // Save Cb candidates for joint Cb+Cr RDO
                        cb_bo_bp   <= best_bo_bp;
                        cb_bo_cost <= best_bo_cost;
                        cb_bo_off0 <= best_bo_off0;
                        cb_bo_off1 <= best_bo_off1;
                        cb_bo_off2 <= best_bo_off2;
                        cb_bo_off3 <= best_bo_off3;
                        for (eo_k = 0; eo_k < 4; eo_k = eo_k + 1) begin
                            cb_eo_cost[eo_k] <= eo_cls_cost[eo_k];
                            for (idx = 0; idx < 4; idx = idx + 1)
                                cb_eo_off[eo_k][idx] <= eo_cls_off[eo_k][idx];
                        end

                        if (eff_left_en || eff_top_en) begin
                            mrg_dir <= eff_left_en ? 1'b0 : 1'b1;
                            mrg_cat <= 2'd0;
                            mrg_sub <= 2'd0;
                            state   <= S_MERGE_EVAL;
                        end else begin
                            comp <= 2'd2;
                            if (PARALLEL_YCBCR_MODE != 0) begin
                                for (eo_k = 0; eo_k < 4; eo_k = eo_k + 1)
                                    eo_cls_cost[eo_k] <= 44'sd0;
                                opt_is_eo <= 1'b0;
                                opt_idx   <= 5'd0;
                                state     <= S_OPT_LOAD;
                            end else begin
                                state <= S_COMP_INIT;
                            end
                        end
                    end else begin
                        // Joint Cb+Cr mode decision matching syntax_sao.v
                        if (allow_eo && (c_cost_eo0 < c_cost_off) && (c_cost_eo0 <= c_cost_bo) &&
                            (c_cost_eo0 <= c_cost_eo1) && (c_cost_eo0 <= c_cost_eo2) && (c_cost_eo0 <= c_cost_eo3)) begin
                            sao_type[5:2]   <= {2'd1, 2'd1};
                            eo_class[5:2]   <= {2'd0, 2'd0};
                            eo_offset[49:25]<= {cb_eo_off[0][3], cb_eo_off[0][2], 5'sd0, cb_eo_off[0][1], cb_eo_off[0][0]};
                            eo_offset[74:50]<= {eo_cls_off[0][3], eo_cls_off[0][2], 5'sd0, eo_cls_off[0][1], eo_cls_off[0][0]};
                            band_pos[14:5]  <= 10'd0;
                            bo_offset[59:20]<= 40'd0;
                            c_best_new_cost <= c_cost_eo0;
                        end else if (allow_eo && (c_cost_eo1 < c_cost_off) && (c_cost_eo1 <= c_cost_bo) &&
                                     (c_cost_eo1 < c_cost_eo0) && (c_cost_eo1 <= c_cost_eo2) && (c_cost_eo1 <= c_cost_eo3)) begin
                            sao_type[5:2]   <= {2'd1, 2'd1};
                            eo_class[5:2]   <= {2'd1, 2'd1};
                            eo_offset[49:25]<= {cb_eo_off[1][3], cb_eo_off[1][2], 5'sd0, cb_eo_off[1][1], cb_eo_off[1][0]};
                            eo_offset[74:50]<= {eo_cls_off[1][3], eo_cls_off[1][2], 5'sd0, eo_cls_off[1][1], eo_cls_off[1][0]};
                            band_pos[14:5]  <= 10'd0;
                            bo_offset[59:20]<= 40'd0;
                            c_best_new_cost <= c_cost_eo1;
                        end else if (allow_eo && (c_cost_eo2 < c_cost_off) && (c_cost_eo2 <= c_cost_bo) &&
                                     (c_cost_eo2 < c_cost_eo0) && (c_cost_eo2 < c_cost_eo1) && (c_cost_eo2 <= c_cost_eo3)) begin
                            sao_type[5:2]   <= {2'd1, 2'd1};
                            eo_class[5:2]   <= {2'd2, 2'd2};
                            eo_offset[49:25]<= {cb_eo_off[2][3], cb_eo_off[2][2], 5'sd0, cb_eo_off[2][1], cb_eo_off[2][0]};
                            eo_offset[74:50]<= {eo_cls_off[2][3], eo_cls_off[2][2], 5'sd0, eo_cls_off[2][1], eo_cls_off[2][0]};
                            band_pos[14:5]  <= 10'd0;
                            bo_offset[59:20]<= 40'd0;
                            c_best_new_cost <= c_cost_eo2;
                        end else if (allow_eo && (c_cost_eo3 < c_cost_off) && (c_cost_eo3 <= c_cost_bo) &&
                                     (c_cost_eo3 < c_cost_eo0) && (c_cost_eo3 < c_cost_eo1) && (c_cost_eo3 < c_cost_eo2)) begin
                            sao_type[5:2]   <= {2'd1, 2'd1};
                            eo_class[5:2]   <= {2'd3, 2'd3};
                            eo_offset[49:25]<= {cb_eo_off[3][3], cb_eo_off[3][2], 5'sd0, cb_eo_off[3][1], cb_eo_off[3][0]};
                            eo_offset[74:50]<= {eo_cls_off[3][3], eo_cls_off[3][2], 5'sd0, eo_cls_off[3][1], eo_cls_off[3][0]};
                            band_pos[14:5]  <= 10'd0;
                            bo_offset[59:20]<= 40'd0;
                            c_best_new_cost <= c_cost_eo3;
                        end else if (c_cost_bo < c_cost_off) begin
                            sao_type[5:2]   <= {2'd2, 2'd2};
                            eo_class[5:2]   <= 4'd0;
                            eo_offset[74:25]<= 50'd0;
                            band_pos[9:5]   <= cb_bo_bp;
                            band_pos[14:10] <= best_bo_bp;
                            bo_offset[39:20]<= {cb_bo_off3, cb_bo_off2, cb_bo_off1, cb_bo_off0};
                            bo_offset[59:40]<= {best_bo_off3, best_bo_off2, best_bo_off1, best_bo_off0};
                            c_best_new_cost <= c_cost_bo;
                        end else begin
                            sao_type[5:2]   <= 4'd0;
                            eo_class[5:2]   <= 4'd0;
                            eo_offset[74:25]<= 50'd0;
                            band_pos[14:5]  <= 10'd0;
                            bo_offset[59:20]<= 40'd0;
                            c_best_new_cost <= c_cost_off;
                        end

                        if (eff_left_en || eff_top_en) begin
                            mrg_dir <= eff_left_en ? 1'b0 : 1'b1;
                            mrg_cat <= 2'd0;
                            mrg_sub <= 2'd0;
                            state   <= S_MERGE_EVAL;
                        end else begin
                            state <= S_DONE;
                        end
                    end
                end

                S_MERGE_EVAL: begin
                    case (mrg_sub)
                        2'd0: begin
                            if (mrg_cand_type == 2'd0 || mrg_cand_type == 2'd3) begin
                                // OFF component contributes 0 delta-D; advance to next neighbor dir or next comp
                                if (!mrg_dir && eff_top_en) begin
                                    mrg_dir <= 1'b1;
                                    mrg_cat <= 2'd0;
                                end else if (!mono && comp < 2'd2) begin
                                    comp <= comp + 2'd1;
                                    if (PARALLEL_YCBCR_MODE != 0) begin
                                        for (eo_k = 0; eo_k < 4; eo_k = eo_k + 1)
                                            eo_cls_cost[eo_k] <= 44'sd0;
                                        opt_is_eo <= 1'b0;
                                        opt_idx   <= 5'd0;
                                        state     <= S_OPT_LOAD;
                                    end else begin
                                        state <= S_COMP_INIT;
                                    end
                                end else begin
                                    mrg_dec_step <= 1'b0;
                                    state        <= S_MERGE_DECIDE;
                                end
                            end else begin
                                opt_is_eo <= (mrg_cand_type == 2'd1);
                                opt_idx   <= (mrg_cand_type == 2'd1) ? {1'b0, mrg_cand_ec, mrg_cat}
                                                                     : (mrg_cand_bp + {3'd0, mrg_cat});
                                mrg_off_q <= mrg_cand_off;
                                mrg_sub   <= 2'd1;
                            end
                        end

                        2'd1: begin
                            mrg_t1_q <= $signed({1'b0, load_cnt_w * sq_4b(mrg_off_abs)});
                            mrg_t2_q <= $signed({load_diff_w, 1'b0}) * $signed(mrg_off_q);
                            mrg_sub  <= 2'd2;
                        end

                        default: begin
                            if (comp == 2'd0)
                                mrg_delta_d_y[mrg_dir] <= mrg_delta_d_y[mrg_dir] +
                                    $signed({{13{mrg_t1_q[21]}}, mrg_t1_q}) - $signed({{(29-SUM_W){mrg_t2_q[SUM_W+5]}}, mrg_t2_q});
                            else
                                mrg_delta_d_c[mrg_dir] <= mrg_delta_d_c[mrg_dir] +
                                    $signed({{13{mrg_t1_q[21]}}, mrg_t1_q}) - $signed({{(29-SUM_W){mrg_t2_q[SUM_W+5]}}, mrg_t2_q});

                            mrg_sub <= 2'd0;
                            if (mrg_cat < 2'd3) begin
                                mrg_cat <= mrg_cat + 2'd1;
                            end else if (!mrg_dir && eff_top_en) begin
                                mrg_dir <= 1'b1;
                                mrg_cat <= 2'd0;
                            end else if (!mono && comp < 2'd2) begin
                                comp <= comp + 2'd1;
                                if (PARALLEL_YCBCR_MODE != 0) begin
                                    for (eo_k = 0; eo_k < 4; eo_k = eo_k + 1)
                                        eo_cls_cost[eo_k] <= 44'sd0;
                                    opt_is_eo <= 1'b0;
                                    opt_idx   <= 5'd0;
                                    state     <= S_OPT_LOAD;
                                end else begin
                                    state <= S_COMP_INIT;
                                end
                            end else begin
                                mrg_dec_step <= 1'b0;
                                state        <= S_MERGE_DECIDE;
                            end
                        end
                    endcase
                end

                S_MERGE_DECIDE: begin
                    if (!mrg_dec_step) begin
                        mrg_c_new_scaled  <= ($signed({{4{c_best_new_cost[43]}}, c_best_new_cost}) * $signed({1'b0, w_c_q4})) >>> 4;
                        mrg_c_left_scaled <= ($signed({{5{mrg_delta_d_c[0][34]}}, mrg_delta_d_c[0], 8'd0}) * $signed({1'b0, w_c_q4})) >>> 4;
                        mrg_c_up_scaled   <= ($signed({{5{mrg_delta_d_c[1][34]}}, mrg_delta_d_c[1], 8'd0}) * $signed({1'b0, w_c_q4})) >>> 4;
                        mrg_dec_step      <= 1'b1;
                    end else begin
                        if (eff_left_en && (mrg_cost_left_tot < mrg_cost_new_tot) &&
                            (!eff_top_en || (mrg_cost_left_tot <= mrg_cost_up_tot))) begin
                            sao_merge_left <= 1'b1;
                            sao_merge_up   <= 1'b0;
                            sao_type       <= left_sao_type;
                            eo_class       <= left_eo_class;
                            eo_offset      <= left_eo_offset;
                            band_pos       <= left_band_pos;
                            bo_offset      <= left_bo_offset;
                        end else if (eff_top_en && (mrg_cost_up_tot < mrg_cost_new_tot)) begin
                            sao_merge_left <= 1'b0;
                            sao_merge_up   <= 1'b1;
                            sao_type       <= top_sao_type;
                            eo_class       <= top_eo_class;
                            eo_offset      <= top_eo_offset;
                            band_pos       <= top_band_pos;
                            bo_offset      <= top_bo_offset;
                        end else begin
                            sao_merge_left <= 1'b0;
                            sao_merge_up   <= 1'b0;
                        end
                        state <= S_DONE;
                    end
                end

                S_DONE: begin
                    done  <= 1'b1;
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
