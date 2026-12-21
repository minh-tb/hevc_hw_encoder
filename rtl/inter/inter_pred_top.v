`timescale 1ns / 1ps
`include "parameter_pkg.vh"

module inter_pred_top #(
    parameter PIXEL_WIDTH  = `PIXEL_WIDTH,
    parameter CU_COORD_W   = `FRAME_DIM_WIDTH,
    parameter MV_W         = `MV_TOTAL_BITS - `MV_FRAC_BITS,
    parameter MV_QP_W      = `MV_TOTAL_BITS,
    parameter AXI_DW       = 256,
    parameter AXI_AW       = 33,
    parameter PX_Y         = PIXEL_WIDTH * 16,
    parameter PX_C         = PIXEL_WIDTH * 4,
    parameter BLK_SIZE     = 4,
    parameter FRAME_W_Y    = 64,
    parameter FRAME_H_Y    = 64,
    parameter FRAME_W_C    = 32,
    parameter FRAME_H_C    = 32,
    parameter COST_W       = 20
)(
    input  wire                        clk,
    input  wire [1:0] depth_code,
    input  wire                        rst_n,
    input  wire                        cache_invalidate,

    // DPB reference slots
    input wire wp_active,
    input wire [63:0] wp_luma,
    input wire two_refs,
    input wire [2:0] slot_alt0,slot_alt1,
    input wire [63:0] alt0,alt1,
    input wire [19:0] merge_ref0,merge_ref1,
    output reg [1:0] best_refs,
    input  wire [2:0]                  ref_slot_in,    // Default / L0 slot
    input  wire [2:0]                  ref_slot_l1,    // L1 slot for B-slices
    input  wire [1:0]                  inter_pred_idc, // 0=Pred_L0, 1=Pred_L1, 2=Pred_BI

    // Search input
    input  wire                        search_start,
    output wire                        search_ready,
    input  wire [PIXEL_WIDTH*16-1:0]   cu_orig_flat,
    input  wire [CU_COORD_W-1:0]       cu_x,
    input  wire [CU_COORD_W-1:0]       cu_y,
    input  wire signed [MV_W-1:0]      mvp_x,
    input  wire signed [MV_W-1:0]      mvp_y,
    
    // Search result (registered at search_done)
    output reg                         search_done,
    output reg  signed [MV_QP_W-1:0]   best_mv_x,
    output reg  signed [MV_QP_W-1:0]   best_mv_y,
    output reg  [COST_W-1:0]           best_sad,
    output reg  [1:0]                  best_inter_dir,   // 0=L0, 1=L1, 2=BI
    output reg  signed [MV_QP_W-1:0]   best_mv_l1_x,
    output reg  signed [MV_QP_W-1:0]   best_mv_l1_y,
    output reg                         best_mvp_flag_l0,
    output reg                         best_mvp_flag_l1,

    // optional ports (X/Z-safe for standalone unit TBs)
    input  wire [2:0]                  cu_size_log2,
    input  wire signed [MV_QP_W-1:0]   mvp_x_qp,
    input  wire signed [MV_QP_W-1:0]   mvp_y_qp,
    input  wire [17:0]                 lambda_motion_q8,
    input  wire                        rt_fast_mode,
    output reg  [9:0]                  orig_me_rd_addr,
    input  wire [PIXEL_WIDTH*4-1:0]    orig_me_rd_data,
    input  wire                        slice_is_b,
    input  wire                        mvd_l1_zero_flag,
    input  wire signed [MV_QP_W-1:0]   amvp_l0_c0_x,
    input  wire signed [MV_QP_W-1:0]   amvp_l0_c0_y,
    input  wire signed [MV_QP_W-1:0]   amvp_l0_c1_x,
    input  wire signed [MV_QP_W-1:0]   amvp_l0_c1_y,
    input  wire signed [MV_QP_W-1:0]   amvp_l1_c0_x,
    input  wire signed [MV_QP_W-1:0]   amvp_l1_c0_y,
    input  wire signed [MV_QP_W-1:0]   amvp_l1_c1_x,
    input  wire signed [MV_QP_W-1:0]   amvp_l1_c1_y,

    // rectangular PU geometry, isBipredRestriction & cost reporting (X/Z-safe)
    input  wire                        pu_rect_en,
    input  wire [2:0]                  pu_grid_w,
    input  wire [2:0]                  pu_grid_h,
    input  wire                        pu_stride_8,
    input  wire                        pu_bipred_restricted,
    input  wire                        two_versions,
    output reg  [COST_W-1:0]           best_amvp_cost,
    output reg  [COST_W-1:0]           best_merge_cost,

    // Bottom-Up RDO & 64x64 Merge-Only Pre-Pass (X/Z-safe)
    input  wire                        merge_only_en,
    input  wire                        tz_only_en,
    output reg  [COST_W*5-1:0]         mrg_cand_sad_flat,

    // True MC Merge/Skip RDO inputs & outputs (X/Z-safe)
    input  wire [4:0]                  merge_valid_s2_in,
    input  wire [9:0]                  merge_dir_s2_flat,
    input  wire [MV_QP_W*5-1:0]        merge_mv_l0_x_s2_flat,
    input  wire [MV_QP_W*5-1:0]        merge_mv_l0_y_s2_flat,
    input  wire [MV_QP_W*5-1:0]        merge_mv_l1_x_s2_flat,
    input  wire [MV_QP_W*5-1:0]        merge_mv_l1_y_s2_flat,
    output reg                         best_merge_valid,
    output reg  [2:0]                  best_merge_idx,
    output reg  [COST_W-1:0]           best_merge_sad,
    
    // MC input
    input  wire                        mc_start,
    output wire                        mc_ready,
    input  wire signed [MV_QP_W-1:0]   mc_mv_x,        // L0 MV
    input  wire signed [MV_QP_W-1:0]   mc_mv_y,
    input  wire signed [MV_QP_W-1:0]   mc_mv_l1_x,     // L1 MV
    input  wire signed [MV_QP_W-1:0]   mc_mv_l1_y,
    
    // MC result
    output wire                        mc_done,
    output reg  [PX_Y-1:0]             mc_pred_y_flat,
    output reg  [PX_C-1:0]             mc_pred_cb_flat,
    output reg  [PX_C-1:0]             mc_pred_cr_flat,

    // AXI Read Channel for ref_frame_buffer
    output wire                        axi_arvalid,
    input  wire                        axi_arready,
    output wire [AXI_AW-1:0]           axi_araddr,
    output wire [7:0]                  axi_arlen,
    output wire [2:0]                  axi_arsize,
    output wire [1:0]                  axi_arburst,
    input  wire                        axi_rvalid,
    output wire                        axi_rready,
    input  wire [AXI_DW-1:0]           axi_rdata,
    input  wire                        axi_rlast,

    // runtime resolution (X/Z/0-safe)
    input  wire [11:0]                 active_frame_w,
    input  wire [11:0]                 active_frame_h,
    input  wire [31:0]                 active_cb_off,
    input  wire [31:0]                 active_cr_off,
    input  wire [31:0]                 active_slot_stride
);


    // =========================================================================
    // Ref Frame Buffer Request Multiplexer
    // =========================================================================
    wire tz_ref_req_valid;
    wire signed [11:0] tz_ref_req_x, tz_ref_req_y;
    
    wire mc_ref_req_valid;
    wire [1:0] mc_ref_req_comp;
    wire [2:0] mc_ref_req_slot;
    wire signed [11:0] mc_ref_req_x, mc_ref_req_y;
    
    wire ref_req_ready;
    wire ref_resp_valid;
    
    wire fme_ref_req_valid;
    wire signed [11:0] fme_ref_req_x, fme_ref_req_y;

    wire mc_ref_req_ready  = ref_req_ready;
    wire fme_ref_req_ready = ref_req_ready && !mc_ref_req_valid;
    wire tz_ref_req_ready  = ref_req_ready && !mc_ref_req_valid && !fme_ref_req_valid;

    wire [1:0] ref_req_comp = mc_ref_req_valid ? mc_ref_req_comp : 2'd0; // tz_search/fme only does Luma (0)
    reg  [2:0] sub_mc_slot;
    reg        search_use_l1_slot_r;
    reg  [2:0] ref_slot_l0_r, ref_slot_l1_r;
    wire [2:0] search_slot_w = search_use_l1_slot_r ? ref_slot_l1_r : ref_slot_l0_r;
    wire [2:0] ref_req_slot  = mc_ref_req_valid ? mc_ref_req_slot : search_slot_w;
    wire signed [11:0] ref_req_x = mc_ref_req_valid ? mc_ref_req_x : (fme_ref_req_valid ? fme_ref_req_x : tz_ref_req_x);
    wire signed [11:0] ref_req_y = mc_ref_req_valid ? mc_ref_req_y : (fme_ref_req_valid ? fme_ref_req_y : tz_ref_req_y);
    wire ref_req_is_4x4   = (!mc_ref_req_valid && !fme_ref_req_valid && tz_ref_req_valid);
    wire ref_req_valid_in = mc_ref_req_valid | fme_ref_req_valid | tz_ref_req_valid;

    wire [144*PIXEL_WIDTH-1:0] ref_resp_y_flat; // 12x12
    wire [25*PIXEL_WIDTH-1:0]  ref_resp_cb_flat, ref_resp_cr_flat;

    // Bypass & AXI signals between ref_search_cache and ref_frame_buffer
    wire               buf_ref_req_valid;
    wire               buf_ref_req_ready;
    wire [1:0]         buf_ref_req_comp;
    wire [2:0]         buf_ref_req_slot;
    wire [11:0]        buf_ref_req_x;
    wire [11:0]        buf_ref_req_y;
    wire               buf_ref_req_is_4x4;
    wire               buf_ref_resp_valid;
    wire [144*PIXEL_WIDTH-1:0]      buf_ref_resp_y_flat;
    wire [25*PIXEL_WIDTH-1:0]       buf_ref_resp_cb_flat;
    wire [25*PIXEL_WIDTH-1:0]       buf_ref_resp_cr_flat;

    wire               cache_axi_active;
    wire               cache_axi_arvalid;
    wire               cache_axi_arready;
    wire [AXI_AW-1:0]  cache_axi_araddr;
    wire [7:0]         cache_axi_arlen;
    wire [2:0]         cache_axi_arsize;
    wire [1:0]         cache_axi_arburst;
    wire               cache_axi_rvalid;
    wire               cache_axi_rready;
    wire [AXI_DW-1:0]  cache_axi_rdata;
    wire               cache_axi_rlast;

    wire               buf_axi_arvalid;
    wire               buf_axi_arready;
    wire [AXI_AW-1:0]  buf_axi_araddr;
    wire [7:0]         buf_axi_arlen;
    wire [2:0]         buf_axi_arsize;
    wire [1:0]         buf_axi_arburst;
    wire               buf_axi_rvalid;
    wire               buf_axi_rready;
    wire [AXI_DW-1:0]  buf_axi_rdata;
    wire               buf_axi_rlast;

    wire [11:0] cu_x_12      = cu_x;
    wire [11:0] cu_y_12      = cu_y;
    wire [11:0] ctu_base_x_w = {cu_x_12[11:6], 6'd0};
    wire [11:0] ctu_base_y_w = {cu_y_12[11:6], 6'd0};

    assign axi_arvalid = cache_axi_active ? cache_axi_arvalid : buf_axi_arvalid;
    assign axi_araddr  = cache_axi_active ? cache_axi_araddr  : buf_axi_araddr;
    assign axi_arlen   = cache_axi_active ? cache_axi_arlen   : buf_axi_arlen;
    assign axi_arsize  = cache_axi_active ? cache_axi_arsize  : buf_axi_arsize;
    assign axi_arburst = cache_axi_active ? cache_axi_arburst : buf_axi_arburst;
    assign axi_rready  = cache_axi_active ? cache_axi_rready  : buf_axi_rready;

    assign cache_axi_arready = cache_axi_active ? axi_arready : 1'b0;
    assign cache_axi_rvalid  = cache_axi_active ? axi_rvalid  : 1'b0;
    assign cache_axi_rdata   = axi_rdata;
    assign cache_axi_rlast   = axi_rlast;

    assign buf_axi_arready   = !cache_axi_active ? axi_arready : 1'b0;
    assign buf_axi_rvalid    = !cache_axi_active ? axi_rvalid  : 1'b0;
    assign buf_axi_rdata     = axi_rdata;
    assign buf_axi_rlast     = axi_rlast;

    // =========================================================================
    // Response Routing State (Client Tracking)
    // =========================================================================
    reg [1:0] active_client; // 0=TZ, 1=FME, 2=MC
    wire tz_done;
    wire tz_ready_int;
    wire fme_done;
    wire signed [MV_W-1:0] tz_best_mv_x;
    wire signed [MV_W-1:0] tz_best_mv_y;
    wire [COST_W-1:0] tz_best_sad;

    // Shared 16 x 160b Distributed LUTRAM holding 4x4 orig tiles for current CU
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH*16-1:0] cu_orig_tile_ram [0:15];
    reg        org_ld_active;
    reg        org_ld_req_d1;
    reg        org_ld_cap_v;
    reg [6:0]  org_ld_req_cnt;
    reg [6:0]  org_ld_cap_cnt;
    reg [6:0]  org_ld_total_r;
    reg [2:0]  org_ld_mode_r;
    reg [5:0]  org_ld_cu_x_r, org_ld_cu_y_r;
    reg [PIXEL_WIDTH*12-1:0] org_tile_pack_buf;
    reg        tz_start_r;
    reg        fme_active_r;
    reg        search_busy_r;

    // Dual-list ME Coordinator + G-17 Merge RDO
    localparam [3:0]
        ME_IDLE        = 4'd0,
        ME_ORG_LOAD    = 4'd1,
        ME_L0_WAIT     = 4'd2,
        ME_L1_WAIT     = 4'd3,
        ME_BI_SAVE_L0  = 4'd4,
        ME_BI_L1_WAIT  = 4'd5,
        ME_COMPARE     = 4'd6,
        ME_MRG_INIT    = 4'd7,
        ME_MRG_EVAL    = 4'd8,
        ME_MRG_BI_WAIT = 4'd9;

    reg [3:0] me_state;

    function automatic [5:0] calc_mvd_bits_13;
        input signed [12:0] val;
        reg [12:0] abs_val;
        reg [12:0] suffix;
        begin
            abs_val = val[12] ? (~val + 13'd1) : val;
            if (abs_val == 13'd0)      calc_mvd_bits_13 = 6'd1;
            else if (abs_val == 13'd1) calc_mvd_bits_13 = 6'd3;
            else begin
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

    function automatic [6:0] calc_mv_pair_bits;
        input signed [MV_QP_W-1:0] mx, my, ax, ay;
        reg signed [12:0] dx, dy;
        begin
            dx = $signed({mx[MV_QP_W-1], mx}) - $signed({ax[MV_QP_W-1], ax});
            dy = $signed({my[MV_QP_W-1], my}) - $signed({ay[MV_QP_W-1], ay});
            calc_mv_pair_bits = {1'b0, calc_mvd_bits_13(dx)} + {1'b0, calc_mvd_bits_13(dy)};
        end
    endfunction

    // Latched search parameters & AMVP candidates
    reg                         me_slice_b_r;
    reg                         me_mvd_l1_zero_r;
    reg                         me_rt_fast_r;
    reg                         me_merge_only_r;
    reg                         me_tz_only_r;
    reg  [2:0]                  me_cu_size_log2_r;
    reg                         me_rect_en_r, me_stride_8_r, me_bipred_res_r;
    reg  [2:0]                  me_grid_w_r, me_grid_h_r;
    reg  [4:0]                  me_num_tiles_r;
    reg  [17:0]                 me_lambda_r;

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

`ifdef SYNTHESIS
    wire       in_rect_en  = pu_rect_en;
    wire [2:0] in_grid_w   = pu_grid_w;
    wire [2:0] in_grid_h   = pu_grid_h;
    wire       in_stride_8 = pu_stride_8;
    wire       in_merge_only = merge_only_en;
    wire       in_tz_only    = tz_only_en;
`else
    wire       in_rect_en  = (pu_rect_en === 1'b1);
    wire [2:0] in_grid_w   = ((^pu_grid_w === 1'b0) || (^pu_grid_w === 1'b1)) ? pu_grid_w : 3'd4;
    wire [2:0] in_grid_h   = ((^pu_grid_h === 1'b0) || (^pu_grid_h === 1'b1)) ? pu_grid_h : 3'd4;
    wire       in_stride_8 = (pu_stride_8 === 1'b1);
    wire       in_merge_only = (merge_only_en === 1'b1);
    wire       in_tz_only    = (tz_only_en === 1'b1);
`endif
    wire       in_bipred_res = (pu_bipred_restricted === 1'b1);
    reg  [CU_COORD_W-1:0]       me_cu_x_r, me_cu_y_r;
    reg  signed [MV_QP_W-1:0]   me_amvp0_c0_x, me_amvp0_c0_y, me_amvp0_c1_x, me_amvp0_c1_y;
    reg  signed [MV_QP_W-1:0]   me_amvp1_c0_x, me_amvp1_c0_y, me_amvp1_c1_x, me_amvp1_c1_y;

    // FME internal outputs
    wire signed [MV_QP_W-1:0]   fme_mv_x_w, fme_mv_y_w;
    wire [COST_W-1:0]           fme_sad_w;

    // Intermediate results per prediction direction
    reg  signed [MV_QP_W-1:0]   l0_mv_x_r, l0_mv_y_r;
    reg  [COST_W-1:0]           l0_sad_r, l0_4tile_sad_r;
    reg                         l0_mvp_flag_r;
    reg  [6:0]                  l0_mvd_bits_r;

    reg  signed [MV_QP_W-1:0]   l1_mv_x_r, l1_mv_y_r;
    reg  [COST_W-1:0]           l1_sad_r;
    reg                         l1_mvp_flag_r;
    reg  [6:0]                  l1_mvd_bits_r;

    reg                         bi_valid_r;
    reg                         bi_cand_idx_r;
    reg  signed [MV_QP_W-1:0]   bi_l1_mv_x_r, bi_l1_mv_y_r;
    reg  [COST_W-1:0]           bi_sad_r;
    reg                         bi_mvp_flag_l1_r;
    reg  [6:0]                  bi_l1_mvd_bits_r;

    // Sub-block controls to u_tz_search & u_fme_search
    reg  signed [MV_W-1:0]      tz_mvp_x_r, tz_mvp_y_r;
    reg  signed [MV_QP_W-1:0]   tz_mvp_x_qp_r, tz_mvp_y_qp_r;
    reg                         fme_start_r;
    reg  [1:0]                  fme_eval_mode_r;
    reg                         fme_bi_refine_r;
    reg  signed [MV_QP_W-1:0]   fme_eval_mv_x_r, fme_eval_mv_y_r;
    reg  signed [MV_QP_W-1:0]   fme_mvp_x_qp_r, fme_mvp_y_qp_r;

    assign search_ready = (me_state == ME_IDLE) && tz_ready_int;

    // Best-MVP selection helpers for FME output
    wire [6:0] l0_b0 = calc_mv_pair_bits(fme_mv_x_w, fme_mv_y_w, me_amvp0_c0_x, me_amvp0_c0_y);
    wire [6:0] l0_b1 = calc_mv_pair_bits(fme_mv_x_w, fme_mv_y_w, me_amvp0_c1_x, me_amvp0_c1_y);
    wire       l0_flag_w = (l0_b1 < l0_b0);
    wire [6:0] l0_bits_w = l0_flag_w ? l0_b1 : l0_b0;

    wire signed [MV_QP_W-1:0] tz_mv_x_qp_w = {tz_best_mv_x, 2'b00};
    wire signed [MV_QP_W-1:0] tz_mv_y_qp_w = {tz_best_mv_y, 2'b00};
    wire [6:0] tz_l0_b0     = calc_mv_pair_bits(tz_mv_x_qp_w, tz_mv_y_qp_w, me_amvp0_c0_x, me_amvp0_c0_y);
    wire [6:0] tz_l0_b1     = calc_mv_pair_bits(tz_mv_x_qp_w, tz_mv_y_qp_w, me_amvp0_c1_x, me_amvp0_c1_y);
    wire       tz_l0_flag_w = (tz_l0_b1 < tz_l0_b0);
    wire [6:0] tz_l0_bits_w = tz_l0_flag_w ? tz_l0_b1 : tz_l0_b0;

    wire [6:0] l1_b0 = calc_mv_pair_bits(fme_mv_x_w, fme_mv_y_w, me_amvp1_c0_x, me_amvp1_c0_y);
    wire [6:0] l1_b1 = calc_mv_pair_bits(fme_mv_x_w, fme_mv_y_w, me_amvp1_c1_x, me_amvp1_c1_y);
    wire       l1_flag_w = (l1_b1 < l1_b0);
    wire [6:0] l1_bits_w = l1_flag_w ? l1_b1 : l1_b0;

    wire multi=two_refs===1'b1;
    wire weighted=wp_active===1'b1;
    wire [15:0] tap0=wp_luma[multi && ref_slot_l0_r==slot_alt0 ? 16 : 0 +: 16];
    wire [15:0] tap1=wp_luma[multi && ref_slot_l1_r==slot_alt1 ? 48 : 32 +: 16];
    wire [15:0] tap_current=search_use_l1_slot_r ? tap1 : tap0;
    reg [1:0] ref_pair;
    wire [1:0] next_pair=ref_pair+1'b1;
    wire more_pairs=multi && (ref_pair < (me_slice_b_r && !me_tz_only_r ? 3 : 1));
    wire signed [MV_QP_W-1:0] next_x0=next_pair[0] ? alt0[31:16] : amvp_l0_c0_x;
    wire signed [MV_QP_W-1:0] next_y0=next_pair[0] ? alt0[15:0] : amvp_l0_c0_y;
    // ME_COMPARE RD costs (Catch #2 full-CU scale + lambda_motion * syntax_bits)
    wire [27:0] rate_l0_prod = {10'd0, me_lambda_r} * {20'd0, ({1'b0, l0_mvd_bits_r} + 8'd3 + multi)};
    wire [27:0] rate_l1_prod = {10'd0, me_lambda_r} * {20'd0, ({1'b0, l1_mvd_bits_r} + 8'd3 + multi)};
    wire [7:0]  bi_bits_w    = {1'b0, l0_mvd_bits_r} + 8'd3 + {multi,1'b0} + (me_mvd_l1_zero_r ? 8'd0 : {1'b0, bi_l1_mvd_bits_r});
    wire [27:0] rate_bi_prod = {10'd0, me_lambda_r} * {20'd0, bi_bits_w};

    wire [27:0]       rate_l0_cost_28   = {8'd0, rate_l0_prod[27:8]};
    wire [27:0]       rate_l1_cost_28   = {8'd0, rate_l1_prod[27:8]};
    wire [27:0]       rate_bi_cost_28   = {8'd0, rate_bi_prod[27:8]};
    wire [COST_W-1:0] cost_l0_cmp       = l0_sad_r       + rate_l0_cost_28[COST_W-1:0];
    wire [COST_W-1:0] cost_l0_4tile_cmp = l0_4tile_sad_r + rate_l0_cost_28[COST_W-1:0];
    wire [COST_W-1:0] cost_l1_cmp       = l1_sad_r       + rate_l1_cost_28[COST_W-1:0];
    wire [COST_W-1:0] cost_bi_cmp       = bi_sad_r       + rate_bi_cost_28[COST_W-1:0];

    reg [2:0]        mrg_idx_r;
    reg [2:0]        mrg_best_idx_r;
    reg [COST_W-1:0] mrg_best_cost_r;
    reg [COST_W-1:0] mrg_best_sad_r;
    reg              mrg_best_valid_r;
    reg [4:0]        me_mrg_valid_r;

    // X/Z-safe Stage-2 merge selection & cost calculation
    wire mrg_in_known = (^merge_valid_s2_in !== 1'bx) && (merge_valid_s2_in != 5'd0);
    wire [2:0] mrg_max_cnt = me_rt_fast_r ? 3'd2 : 3'd5;
    wire [1:0] cur_mrg_dir_raw = merge_dir_s2_flat[mrg_idx_r*2 +: 2];
    wire [1:0] cur_mrg_dir = me_slice_b_r ? cur_mrg_dir_raw : 2'd0;
    wire signed [MV_QP_W-1:0] cur_mrg_mv0_x = merge_mv_l0_x_s2_flat[mrg_idx_r*MV_QP_W +: MV_QP_W];
    wire signed [MV_QP_W-1:0] cur_mrg_mv0_y = merge_mv_l0_y_s2_flat[mrg_idx_r*MV_QP_W +: MV_QP_W];
    wire signed [MV_QP_W-1:0] cur_mrg_mv1_x = merge_mv_l1_x_s2_flat[mrg_idx_r*MV_QP_W +: MV_QP_W];
    wire signed [MV_QP_W-1:0] cur_mrg_mv1_y = merge_mv_l1_y_s2_flat[mrg_idx_r*MV_QP_W +: MV_QP_W];
    wire [2:0] merge_slot0=multi && merge_ref0[4*mrg_idx_r] ? slot_alt0 : ref_slot_in;
    wire [2:0] merge_slot1=multi && merge_ref1[4*mrg_idx_r] ? slot_alt1 : ref_slot_l1;
    // 8.5.3.2.1. With two fractional vectors and different motion, an
    // 8x8 CU cannot use the bi cost. L0 competes separately. Check each
    // L1 predictor before ranking it, also when mvd_l1_zero is in use.
    wire bi_drop_l1;
    bipred_restriction #(.MV_W(MV_QP_W)) u_bi_rule (
        .two_versions(two_versions === 1'b1),.block_8x8(me_cu_size_log2_r==3 && !me_rect_en_r),
        .same_picture(ref_slot_l0_r==ref_slot_l1_r),
        .x0(l0_mv_x_r),.y0(l0_mv_y_r),.x1(fme_mv_x_w),.y1(fme_mv_y_w),.drop_l1(bi_drop_l1)
    );
    wire prefer_bi=!me_tz_only_r && me_slice_b_r && !me_bipred_res_r && bi_valid_r &&
                   cost_bi_cmp<cost_l0_4tile_cmp && cost_bi_cmp<cost_l1_cmp;
    wire prefer_l1=!me_tz_only_r && me_slice_b_r && cost_l1_cmp<cost_l0_cmp;
    wire [COST_W-1:0] pair_cost=prefer_bi ? cost_bi_cmp : prefer_l1 ? cost_l1_cmp : cost_l0_cmp;
    wire cur_mrg_bi_same = !weighted && (cur_mrg_dir == 2'd2) && (merge_slot0 == merge_slot1) &&
                           (cur_mrg_mv0_x == cur_mrg_mv1_x) && (cur_mrg_mv0_y == cur_mrg_mv1_y);
    wire [3:0]        cur_mrg_bits      = (mrg_idx_r == 3'd4) ? 4'd5 : ({1'b0, mrg_idx_r} + 4'd2);
    wire [27:0]       cur_mrg_rate_prod = {10'd0, me_lambda_r} * {24'd0, cur_mrg_bits};
    wire [27:0]       cur_mrg_rate_28   = {8'd0, cur_mrg_rate_prod[27:8]};
    wire [COST_W:0]   cur_mrg_cost_sum  = {1'b0, fme_sad_w} + {1'b0, cur_mrg_rate_28[COST_W-1:0]};
    wire [COST_W-1:0] cur_mrg_cost_max1 = {{(COST_W-1){1'b1}}, 1'b0};
    wire [COST_W-1:0] cur_mrg_cost_w    = (cur_mrg_cost_sum[COST_W] || (cur_mrg_cost_sum[COST_W-1:0] == {COST_W{1'b1}}))
                                        ? cur_mrg_cost_max1 : cur_mrg_cost_sum[COST_W-1:0];

    // Cross-list zero-MVD L0->L1 reuse check
    wire [6:0] reuse_l1_b0 = calc_mv_pair_bits(fme_mv_x_w, fme_mv_y_w, me_amvp1_c0_x, me_amvp1_c0_y);
    wire [6:0] reuse_l1_b1 = calc_mv_pair_bits(fme_mv_x_w, fme_mv_y_w, me_amvp1_c1_x, me_amvp1_c1_y);
    wire       reuse_l1_flag = (reuse_l1_b1 < reuse_l1_b0);
    wire [6:0] reuse_l1_bits = reuse_l1_flag ? reuse_l1_b1 : reuse_l1_b0;

    wire [3:0] org_req_tile = org_ld_req_cnt[5:2];
    wire [1:0] org_req_row  = org_ld_req_cnt[1:0];
    wire [1:0] org_rect_gx  = rect_tidx_gx(me_grid_w_r, org_req_tile);
    wire [1:0] org_rect_gy  = rect_tidx_gy(me_grid_w_r, org_req_tile);
    wire [5:0] org_req_tx = me_rect_en_r
        ? (me_stride_8_r ? {1'b0, org_rect_gx, 3'b000} : {2'b00, org_rect_gx, 2'b00})
        : ((org_ld_mode_r == 3'd1) ? {3'b000, org_req_tile[0],   2'b00} :
           (org_ld_mode_r == 3'd2) ? {2'b00,  org_req_tile[1:0], 2'b00} :
           (org_ld_mode_r == 3'd3) ? {1'b0,   org_req_tile[1:0], 3'b000} :
                                     {        org_req_tile[1:0], 4'b0000});
    wire [5:0] org_req_ty = me_rect_en_r
        ? (me_stride_8_r ? {1'b0, org_rect_gy, 3'b000} : {2'b00, org_rect_gy, 2'b00})
        : ((org_ld_mode_r == 3'd1) ? {3'b000, org_req_tile[1],   2'b00} :
           (org_ld_mode_r == 3'd2) ? {2'b00,  org_req_tile[3:2], 2'b00} :
           (org_ld_mode_r == 3'd3) ? {1'b0,   org_req_tile[3:2], 3'b000} :
                                     {        org_req_tile[3:2], 4'b0000});
    wire [5:0] org_req_x_abs = org_ld_cu_x_r + org_req_tx;
    wire [5:0] org_req_y_abs = org_ld_cu_y_r + org_req_ty + {4'd0, org_req_row};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            me_state             <= ME_IDLE;
            org_ld_active        <= 1'b0;
            org_ld_req_d1        <= 1'b0;
            org_ld_cap_v         <= 1'b0;
            org_ld_req_cnt       <= 7'd0;
            org_ld_cap_cnt       <= 7'd0;
            org_ld_total_r       <= 7'd0;
            org_ld_mode_r        <= 3'd0;
            org_ld_cu_x_r        <= 6'd0;
            org_ld_cu_y_r        <= 6'd0;
            orig_me_rd_addr      <= 10'd0;
            org_tile_pack_buf    <= {(PIXEL_WIDTH*12){1'b0}};
            tz_start_r           <= 1'b0;
            fme_start_r          <= 1'b0;
            fme_active_r         <= 1'b0;
            search_use_l1_slot_r <= 1'b0;
            ref_slot_l0_r        <= 3'd0;
            ref_slot_l1_r        <= 3'd0;
            me_slice_b_r         <= 1'b0;
            me_mvd_l1_zero_r     <= 1'b0;
            me_rt_fast_r         <= 1'b0;
            me_merge_only_r      <= 1'b0;
            me_tz_only_r         <= 1'b0;
            me_cu_size_log2_r    <= 3'd0;
            me_rect_en_r         <= 1'b0;
            me_stride_8_r        <= 1'b0;
            me_bipred_res_r      <= 1'b0;
            me_grid_w_r          <= 3'd4;
            me_grid_h_r          <= 3'd4;
            me_num_tiles_r       <= 5'd16;
            me_lambda_r          <= 18'd0;
            me_cu_x_r            <= {CU_COORD_W{1'b0}};
            me_cu_y_r            <= {CU_COORD_W{1'b0}};
            me_amvp0_c0_x        <= {MV_QP_W{1'b0}}; me_amvp0_c0_y <= {MV_QP_W{1'b0}};
            me_amvp0_c1_x        <= {MV_QP_W{1'b0}}; me_amvp0_c1_y <= {MV_QP_W{1'b0}};
            me_amvp1_c0_x        <= {MV_QP_W{1'b0}}; me_amvp1_c0_y <= {MV_QP_W{1'b0}};
            me_amvp1_c1_x        <= {MV_QP_W{1'b0}}; me_amvp1_c1_y <= {MV_QP_W{1'b0}};
            tz_mvp_x_r           <= {MV_W{1'b0}};    tz_mvp_y_r    <= {MV_W{1'b0}};
            tz_mvp_x_qp_r        <= {MV_QP_W{1'b0}}; tz_mvp_y_qp_r <= {MV_QP_W{1'b0}};
            fme_eval_mode_r      <= 2'd0;
            fme_bi_refine_r      <= 1'b0;
            fme_eval_mv_x_r      <= {MV_QP_W{1'b0}}; fme_eval_mv_y_r <= {MV_QP_W{1'b0}};
            fme_mvp_x_qp_r       <= {MV_QP_W{1'b0}}; fme_mvp_y_qp_r  <= {MV_QP_W{1'b0}};
            l0_mv_x_r            <= {MV_QP_W{1'b0}}; l0_mv_y_r       <= {MV_QP_W{1'b0}};
            l0_sad_r             <= {COST_W{1'b0}};  l0_4tile_sad_r  <= {COST_W{1'b0}};
            l0_mvp_flag_r        <= 1'b0;            l0_mvd_bits_r   <= 7'd0;
            l1_mv_x_r            <= {MV_QP_W{1'b0}}; l1_mv_y_r       <= {MV_QP_W{1'b0}};
            l1_sad_r             <= {COST_W{1'b0}};
            l1_mvp_flag_r        <= 1'b0;            l1_mvd_bits_r   <= 7'd0;
            bi_valid_r           <= 1'b0;            bi_cand_idx_r   <= 1'b0;
            bi_l1_mv_x_r         <= {MV_QP_W{1'b0}}; bi_l1_mv_y_r    <= {MV_QP_W{1'b0}};
            bi_sad_r             <= {COST_W{1'b0}};
            bi_mvp_flag_l1_r     <= 1'b0;            bi_l1_mvd_bits_r <= 7'd0;
            search_done          <= 1'b0;
            best_mv_x            <= {MV_QP_W{1'b0}}; best_mv_y       <= {MV_QP_W{1'b0}};
            best_sad             <= {COST_W{1'b0}};
            best_inter_dir       <= 2'd0;
            best_mv_l1_x         <= {MV_QP_W{1'b0}}; best_mv_l1_y    <= {MV_QP_W{1'b0}};
            best_mvp_flag_l0     <= 1'b0;            best_mvp_flag_l1 <= 1'b0;
            best_merge_valid     <= 1'b0;
            best_merge_idx       <= 3'd0;
            best_merge_sad       <= {COST_W{1'b1}};
            best_amvp_cost       <= {COST_W{1'b1}};
            best_merge_cost      <= {COST_W{1'b1}};
            mrg_cand_sad_flat    <= {5{{COST_W{1'b1}}}};
            mrg_idx_r            <= 3'd0;
            mrg_best_idx_r       <= 3'd0;
            mrg_best_cost_r      <= {COST_W{1'b1}};
            mrg_best_sad_r       <= {COST_W{1'b1}};
            mrg_best_valid_r     <= 1'b0;
            me_mrg_valid_r       <= 5'd0;
        end else begin
            tz_start_r   <= 1'b0;
            fme_start_r  <= 1'b0;
            search_done  <= 1'b0;
            org_ld_cap_v <= org_ld_req_d1;

            case (me_state)
                ME_IDLE: begin
                    fme_active_r         <= 1'b0;
                    search_use_l1_slot_r <= 1'b0;
                    if (search_start) begin : me_start_blk
                        reg signed [MV_QP_W-1:0] a0_x0, a0_y0, a0_x1, a0_y1;
                        reg signed [MV_QP_W-1:0] a1_x0, a1_y0, a1_x1, a1_y1;
                        reg signed [MV_QP_W-1:0] m_x0, m_y0;
                        m_x0  = (^mvp_x_qp === 1'bx) ? {mvp_x, 2'b00} : mvp_x_qp;
                        m_y0  = (^mvp_y_qp === 1'bx) ? {mvp_y, 2'b00} : mvp_y_qp;
                        a0_x0 = (^amvp_l0_c0_x === 1'bx) ? m_x0 : amvp_l0_c0_x;
                        a0_y0 = (^amvp_l0_c0_y === 1'bx) ? m_y0 : amvp_l0_c0_y;
                        a0_x1 = (^amvp_l0_c1_x === 1'bx) ? {MV_QP_W{1'b0}} : amvp_l0_c1_x;
                        a0_y1 = (^amvp_l0_c1_y === 1'bx) ? {MV_QP_W{1'b0}} : amvp_l0_c1_y;
                        a1_x0 = (^amvp_l1_c0_x === 1'bx) ? m_x0 : amvp_l1_c0_x;
                        a1_y0 = (^amvp_l1_c0_y === 1'bx) ? m_y0 : amvp_l1_c0_y;
                        a1_x1 = (^amvp_l1_c1_x === 1'bx) ? {MV_QP_W{1'b0}} : amvp_l1_c1_x;
                        a1_y1 = (^amvp_l1_c1_y === 1'bx) ? {MV_QP_W{1'b0}} : amvp_l1_c1_y;

                        me_slice_b_r      <= (slice_is_b === 1'b1);
                        me_mvd_l1_zero_r  <= (mvd_l1_zero_flag === 1'b1);
                        me_rt_fast_r      <= (rt_fast_mode === 1'b1);
                        me_merge_only_r   <= in_merge_only;
                        me_tz_only_r      <= in_tz_only;
                        me_cu_size_log2_r <= (^cu_size_log2 === 1'bx) ? 3'd0 : cu_size_log2;
                        me_rect_en_r      <= in_rect_en;
                        me_stride_8_r     <= in_stride_8;
                        me_bipred_res_r   <= in_bipred_res;
                        me_grid_w_r       <= in_grid_w;
                        me_grid_h_r       <= in_grid_h;
                        me_num_tiles_r    <= calc_grid_tiles(in_grid_w, in_grid_h);
                        me_lambda_r       <= (^lambda_motion_q8 === 1'bx) ? 18'd0 : lambda_motion_q8;
                        me_cu_x_r         <= cu_x;
                        me_cu_y_r         <= cu_y;
                        ref_pair <= 0;
                        best_refs <= 0;
                        ref_slot_l0_r     <= ref_slot_in;
                        ref_slot_l1_r     <= (^ref_slot_l1 === 1'bx) ? ref_slot_in : ref_slot_l1;
                        me_amvp0_c0_x     <= a0_x0; me_amvp0_c0_y <= a0_y0;
                        me_amvp0_c1_x     <= a0_x1; me_amvp0_c1_y <= a0_y1;
                        me_amvp1_c0_x     <= a1_x0; me_amvp1_c0_y <= a1_y0;
                        me_amvp1_c1_x     <= a1_x1; me_amvp1_c1_y <= a1_y1;
                        bi_valid_r        <= 1'b0;

                        tz_mvp_x_r        <= $signed(a0_x0 >>> 2);
                        tz_mvp_y_r        <= $signed(a0_y0 >>> 2);
                        tz_mvp_x_qp_r     <= a0_x0;
                        tz_mvp_y_qp_r     <= a0_y0;

                        if ((^cu_size_log2 === 1'bx) || (cu_size_log2 < 3'd3)) begin
                            org_ld_active <= 1'b0;
                            org_ld_req_d1 <= 1'b0;
                            tz_start_r    <= 1'b1;
                            me_state      <= ME_L0_WAIT;
                        end else begin
                            org_ld_mode_r   <= (cu_size_log2 == 3'd3) ? 3'd1 :
                                               (cu_size_log2 == 3'd4) ? 3'd2 :
                                               (cu_size_log2 == 3'd5) ? 3'd3 : 3'd4;
                            org_ld_total_r  <= in_rect_en
                                ? {calc_grid_tiles(in_grid_w, in_grid_h), 2'b00}
                                : ((cu_size_log2 == 3'd3) ? 7'd16 : 7'd64);
                            org_ld_cu_x_r   <= cu_x[5:0];
                            org_ld_cu_y_r   <= cu_y[5:0];
                            orig_me_rd_addr <= {cu_y[5:0], cu_x[5:2]};
                            org_ld_active   <= 1'b1;
                            org_ld_req_d1   <= 1'b1;
                            org_ld_req_cnt  <= 7'd1;
                            org_ld_cap_cnt  <= 7'd0;
                            me_state        <= ME_ORG_LOAD;
                        end
                    end
                end

                ME_ORG_LOAD: begin
                    if (org_ld_active) begin
                        if (org_ld_req_cnt < org_ld_total_r) begin
                            orig_me_rd_addr <= {org_req_y_abs, org_req_x_abs[5:2]};
                            org_ld_req_cnt  <= org_ld_req_cnt + 7'd1;
                            org_ld_req_d1   <= 1'b1;
                        end else begin
                            org_ld_req_d1 <= 1'b0;
                        end

                        if (org_ld_cap_v) begin
                            case (org_ld_cap_cnt[1:0])
                                2'd0: org_tile_pack_buf[0*PIXEL_WIDTH*4 +: PIXEL_WIDTH*4] <= orig_me_rd_data;
                                2'd1: org_tile_pack_buf[1*PIXEL_WIDTH*4 +: PIXEL_WIDTH*4] <= orig_me_rd_data;
                                2'd2: org_tile_pack_buf[2*PIXEL_WIDTH*4 +: PIXEL_WIDTH*4] <= orig_me_rd_data;
                                2'd3: cu_orig_tile_ram[org_ld_cap_cnt[5:2]] <= {orig_me_rd_data, org_tile_pack_buf};
                            endcase
                            if (org_ld_cap_cnt + 7'd1 == org_ld_total_r) begin
                                org_ld_active <= 1'b0;
                                if (me_merge_only_r) begin
                                    best_amvp_cost   <= {COST_W{1'b1}};
                                    best_sad         <= {COST_W{1'b1}};
                                    best_inter_dir   <= 2'd0;
                                    best_mv_x        <= {MV_QP_W{1'b0}};
                                    best_mv_y        <= {MV_QP_W{1'b0}};
                                    best_mv_l1_x     <= {MV_QP_W{1'b0}};
                                    best_mv_l1_y     <= {MV_QP_W{1'b0}};
                                    best_mvp_flag_l0 <= 1'b0;
                                    best_mvp_flag_l1 <= 1'b0;
                                    if (mrg_in_known && (me_cu_size_log2_r >= 3'd3)) begin
                                        me_state <= ME_MRG_INIT;
                                    end else begin
                                        best_merge_valid <= 1'b0;
                                        best_merge_idx   <= 3'd0;
                                        best_merge_sad   <= {COST_W{1'b1}};
                                        best_merge_cost  <= {COST_W{1'b1}};
                                        search_done      <= 1'b1;
                                        me_state         <= ME_IDLE;
                                    end
                                end else begin
                                    tz_start_r    <= 1'b1;
                                    me_state      <= ME_L0_WAIT;
                                end
                            end else begin
                                org_ld_cap_cnt <= org_ld_cap_cnt + 7'd1;
                            end
                        end
                    end
                end

                ME_L0_WAIT: begin
                    if (tz_done) begin
                        if (me_tz_only_r) begin
                            fme_active_r   <= 1'b0;
                            l0_mv_x_r      <= tz_mv_x_qp_w;
                            l0_mv_y_r      <= tz_mv_y_qp_w;
                            l0_sad_r       <= tz_best_sad;
                            l0_4tile_sad_r <= tz_best_sad;
                            l0_mvp_flag_r  <= tz_l0_flag_w;
                            l0_mvd_bits_r  <= tz_l0_bits_w;
                            bi_valid_r     <= 1'b0;
                            me_state       <= ME_COMPARE;
                        end else begin
                            fme_active_r    <= 1'b1;
                            fme_eval_mode_r <= 2'd0;
                            fme_bi_refine_r <= 1'b0;
                            fme_mvp_x_qp_r  <= me_amvp0_c0_x;
                            fme_mvp_y_qp_r  <= me_amvp0_c0_y;
                            fme_start_r     <= 1'b1;
                        end
                    end else if (fme_done) begin
                        fme_active_r  <= 1'b0;
                        l0_mv_x_r     <= fme_mv_x_w;
                        l0_mv_y_r     <= fme_mv_y_w;
                        l0_sad_r      <= fme_sad_w;
                        l0_4tile_sad_r <= fme_sad_w;
                        l0_mvp_flag_r <= l0_flag_w;
                        l0_mvd_bits_r <= l0_bits_w;

                        if (!me_slice_b_r) begin
                            me_state <= ME_COMPARE;
                        end else if (!weighted && ref_slot_l1_r == ref_slot_l0_r) begin
                            // L1 == L0 reference picture: reuse L0 MV/SAD in 0 extra ME cycles
                            l1_mv_x_r     <= fme_mv_x_w;
                            l1_mv_y_r     <= fme_mv_y_w;
                            l1_sad_r      <= fme_sad_w;
                            l1_mvp_flag_r <= reuse_l1_flag;
                            l1_mvd_bits_r <= reuse_l1_bits;
                            if (!me_bipred_res_r && me_mvd_l1_zero_r &&
                                ((me_amvp1_c0_x != fme_mv_x_w) || (me_amvp1_c0_y != fme_mv_y_w) ||
                                 (me_amvp1_c1_x != fme_mv_x_w) || (me_amvp1_c1_y != fme_mv_y_w))) begin
                                fme_active_r    <= 1'b1;
                                fme_eval_mode_r <= 2'd1; // Save L0 pred tiles & exact 4-tile L0 SAD
                                fme_bi_refine_r <= 1'b0;
                                fme_eval_mv_x_r <= fme_mv_x_w;
                                fme_eval_mv_y_r <= fme_mv_y_w;
                                fme_mvp_x_qp_r  <= l0_flag_w ? me_amvp0_c1_x : me_amvp0_c0_x;
                                fme_mvp_y_qp_r  <= l0_flag_w ? me_amvp0_c1_y : me_amvp0_c0_y;
                                fme_start_r     <= 1'b1;
                                me_state        <= ME_BI_SAVE_L0;
                            end else begin
                                me_state <= ME_COMPARE;
                            end
                        end else begin
                            // True dual-reference L1 TZ+FME search
                            search_use_l1_slot_r <= 1'b1;
                            tz_mvp_x_r           <= $signed(me_amvp1_c0_x >>> 2);
                            tz_mvp_y_r           <= $signed(me_amvp1_c0_y >>> 2);
                            tz_mvp_x_qp_r        <= me_amvp1_c0_x;
                            tz_mvp_y_qp_r        <= me_amvp1_c0_y;
                            tz_start_r           <= 1'b1;
                            me_state             <= ME_L1_WAIT;
                        end
                    end
                end

                ME_L1_WAIT: begin
                    if (tz_done) begin
                        fme_active_r    <= 1'b1;
                        fme_eval_mode_r <= 2'd0;
                        fme_bi_refine_r <= 1'b0;
                        fme_mvp_x_qp_r  <= me_amvp1_c0_x;
                        fme_mvp_y_qp_r  <= me_amvp1_c0_y;
                        fme_start_r     <= 1'b1;
                    end else if (fme_done) begin
                        search_use_l1_slot_r <= 1'b0;
                        l1_mv_x_r            <= fme_mv_x_w;
                        l1_mv_y_r            <= fme_mv_y_w;
                        l1_sad_r             <= fme_sad_w;
                        l1_mvp_flag_r        <= l1_flag_w;
                        l1_mvd_bits_r        <= l1_bits_w;

                        if (me_bipred_res_r) begin
                            fme_active_r <= 1'b0;
                            me_state     <= ME_COMPARE;
                        end else begin
                            // Save L0 prediction tiles before BI blend search
                            fme_active_r    <= 1'b1;
                            fme_eval_mode_r <= 2'd1;
                            fme_bi_refine_r <= 1'b0;
                            fme_eval_mv_x_r <= l0_mv_x_r;
                            fme_eval_mv_y_r <= l0_mv_y_r;
                            fme_mvp_x_qp_r  <= l0_mvp_flag_r ? me_amvp0_c1_x : me_amvp0_c0_x;
                            fme_mvp_y_qp_r  <= l0_mvp_flag_r ? me_amvp0_c1_y : me_amvp0_c0_y;
                            fme_start_r     <= 1'b1;
                            me_state        <= ME_BI_SAVE_L0;
                        end
                    end
                end

                ME_BI_SAVE_L0: begin
                    if (fme_done) begin
                        l0_4tile_sad_r       <= fme_sad_w;
                        search_use_l1_slot_r <= 1'b1;
                        fme_active_r         <= 1'b1;
                        fme_eval_mode_r      <= 2'd2;
                        bi_cand_idx_r        <= 1'b0;
                        if (me_mvd_l1_zero_r) begin
                            fme_bi_refine_r <= 1'b0;
                            fme_eval_mv_x_r <= me_amvp1_c0_x;
                            fme_eval_mv_y_r <= me_amvp1_c0_y;
                            fme_mvp_x_qp_r  <= me_amvp1_c0_x;
                            fme_mvp_y_qp_r  <= me_amvp1_c0_y;
                        end else begin
                            fme_bi_refine_r <= (ref_slot_l1_r != ref_slot_l0_r) && !me_rt_fast_r;
                            fme_eval_mv_x_r <= l1_mv_x_r;
                            fme_eval_mv_y_r <= l1_mv_y_r;
                            fme_mvp_x_qp_r  <= l1_mvp_flag_r ? me_amvp1_c1_x : me_amvp1_c0_x;
                            fme_mvp_y_qp_r  <= l1_mvp_flag_r ? me_amvp1_c1_y : me_amvp1_c0_y;
                        end
                        fme_start_r <= 1'b1;
                        me_state    <= ME_BI_L1_WAIT;
                    end
                end

                ME_BI_L1_WAIT: begin
                    if (fme_done) begin
                        if (me_mvd_l1_zero_r && !bi_cand_idx_r) begin
                            bi_valid_r       <= !bi_drop_l1;
                            bi_l1_mv_x_r     <= fme_mv_x_w;
                            bi_l1_mv_y_r     <= fme_mv_y_w;
                            bi_sad_r         <= fme_sad_w;
                            bi_mvp_flag_l1_r <= 1'b0;
                            bi_l1_mvd_bits_r <= 7'd2;
                            if ((me_amvp1_c1_x != me_amvp1_c0_x) || (me_amvp1_c1_y != me_amvp1_c0_y)) begin
                                bi_cand_idx_r   <= 1'b1;
                                fme_eval_mv_x_r <= me_amvp1_c1_x;
                                fme_eval_mv_y_r <= me_amvp1_c1_y;
                                fme_mvp_x_qp_r  <= me_amvp1_c1_x;
                                fme_mvp_y_qp_r  <= me_amvp1_c1_y;
                                fme_start_r     <= 1'b1;
                            end else begin
                                fme_active_r         <= 1'b0;
                                search_use_l1_slot_r <= 1'b0;
                                me_state             <= ME_COMPARE;
                            end
                        end else if (me_mvd_l1_zero_r && bi_cand_idx_r) begin
                            if (!bi_drop_l1 && (!bi_valid_r || fme_sad_w < bi_sad_r)) begin
                                bi_valid_r <= 1'b1;
                                bi_l1_mv_x_r     <= fme_mv_x_w;
                                bi_l1_mv_y_r     <= fme_mv_y_w;
                                bi_sad_r         <= fme_sad_w;
                                bi_mvp_flag_l1_r <= 1'b1;
                            end
                            fme_active_r         <= 1'b0;
                            search_use_l1_slot_r <= 1'b0;
                            me_state             <= ME_COMPARE;
                        end else begin
                            bi_valid_r           <= !bi_drop_l1;
                            bi_l1_mv_x_r         <= fme_mv_x_w;
                            bi_l1_mv_y_r         <= fme_mv_y_w;
                            bi_sad_r             <= fme_sad_w;
                            bi_mvp_flag_l1_r     <= l1_flag_w;
                            bi_l1_mvd_bits_r     <= l1_bits_w;
                            fme_active_r         <= 1'b0;
                            search_use_l1_slot_r <= 1'b0;
                            me_state             <= ME_COMPARE;
                        end
                    end
                end

                ME_COMPARE: begin
                    if (ref_pair==0 || pair_cost<best_amvp_cost) begin
                        best_refs <= prefer_bi ? ref_pair : prefer_l1 ? (ref_pair & 2'b10) : (ref_pair & 2'b01);
                        if (prefer_bi) begin
                            best_inter_dir   <= 2'd2;
                            best_mv_x        <= l0_mv_x_r;
                            best_mv_y        <= l0_mv_y_r;
                            best_mv_l1_x     <= bi_l1_mv_x_r;
                            best_mv_l1_y     <= bi_l1_mv_y_r;
                            best_mvp_flag_l0 <= l0_mvp_flag_r;
                            best_mvp_flag_l1 <= bi_mvp_flag_l1_r;
                            best_sad         <= bi_sad_r;
                            best_amvp_cost   <= cost_bi_cmp;
                        end else if (prefer_l1) begin
                            best_inter_dir   <= 2'd1;
                            best_mv_x        <= {MV_QP_W{1'b0}};
                            best_mv_y        <= {MV_QP_W{1'b0}};
                            best_mv_l1_x     <= l1_mv_x_r;
                            best_mv_l1_y     <= l1_mv_y_r;
                            best_mvp_flag_l0 <= 1'b0;
                            best_mvp_flag_l1 <= l1_mvp_flag_r;
                            best_sad         <= l1_sad_r;
                            best_amvp_cost   <= cost_l1_cmp;
                        end else begin
                            best_inter_dir   <= 2'd0;
                            best_mv_x        <= l0_mv_x_r;
                            best_mv_y        <= l0_mv_y_r;
                            best_mv_l1_x     <= {MV_QP_W{1'b0}};
                            best_mv_l1_y     <= {MV_QP_W{1'b0}};
                            best_mvp_flag_l0 <= l0_mvp_flag_r;
                            best_mvp_flag_l1 <= 1'b0;
                            best_sad         <= l0_sad_r;
                            best_amvp_cost   <= cost_l0_cmp;
                        end
                    end
                    if (more_pairs) begin
                        ref_pair <= next_pair;
                        ref_slot_l0_r <= next_pair[0] ? slot_alt0 : ref_slot_in;
                        ref_slot_l1_r <= next_pair[1] ? slot_alt1 : ref_slot_l1;
                        me_amvp0_c0_x<=next_x0; me_amvp0_c0_y<=next_y0;
                        me_amvp0_c1_x<=next_pair[0] ? alt0[63:48] : amvp_l0_c1_x;
                        me_amvp0_c1_y<=next_pair[0] ? alt0[47:32] : amvp_l0_c1_y;
                        me_amvp1_c0_x<=next_pair[1] ? alt1[31:16] : amvp_l1_c0_x;
                        me_amvp1_c0_y<=next_pair[1] ? alt1[15:0] : amvp_l1_c0_y;
                        me_amvp1_c1_x<=next_pair[1] ? alt1[63:48] : amvp_l1_c1_x;
                        me_amvp1_c1_y<=next_pair[1] ? alt1[47:32] : amvp_l1_c1_y;
                        tz_mvp_x_r<=next_x0>>>2; tz_mvp_y_r<=next_y0>>>2;
                        tz_mvp_x_qp_r<=next_x0; tz_mvp_y_qp_r<=next_y0;
                        search_use_l1_slot_r<=0;
                        bi_valid_r<=0;
                        tz_start_r<=1;
                        me_state<=ME_L0_WAIT;
                    end else if (!me_tz_only_r && mrg_in_known && (me_cu_size_log2_r >= 3'd3)) begin
                        me_state <= ME_MRG_INIT;
                    end else begin
                        best_merge_valid <= 1'b0;
                        best_merge_idx   <= 3'd0;
                        best_merge_sad   <= {COST_W{1'b1}};
                        best_merge_cost  <= {COST_W{1'b1}};
                        search_done      <= 1'b1;
                        me_state         <= ME_IDLE;
                    end
                end

                ME_MRG_INIT: begin
                    me_mrg_valid_r    <= merge_valid_s2_in;
                    mrg_idx_r         <= 3'd0;
                    mrg_best_idx_r    <= 3'd0;
                    mrg_best_cost_r   <= {COST_W{1'b1}};
                    mrg_best_sad_r    <= {COST_W{1'b1}};
                    mrg_best_valid_r  <= 1'b0;
                    mrg_cand_sad_flat <= {5{{COST_W{1'b1}}}};
                    fme_active_r      <= 1'b0;
                    me_state          <= ME_MRG_EVAL;
                end

                ME_MRG_EVAL: begin
                    if (fme_done) begin
                        fme_active_r         <= 1'b0;
                        search_use_l1_slot_r <= 1'b0;
                        mrg_cand_sad_flat[mrg_idx_r*COST_W +: COST_W] <= fme_sad_w;
                        if (!mrg_best_valid_r || (cur_mrg_cost_w < mrg_best_cost_r)) begin
                            mrg_best_valid_r <= 1'b1;
                            mrg_best_cost_r  <= cur_mrg_cost_w;
                            mrg_best_sad_r   <= fme_sad_w;
                            mrg_best_idx_r   <= mrg_idx_r;
                        end
                        mrg_idx_r      <= mrg_idx_r + 3'd1;
                        me_mrg_valid_r <= {1'b0, me_mrg_valid_r[4:1]};
                    end else if (!fme_active_r) begin
                        ref_slot_l0_r<=merge_slot0;
                        ref_slot_l1_r<=merge_slot1;
                        if ((mrg_idx_r >= mrg_max_cnt) || !me_mrg_valid_r[0]) begin
                            best_merge_valid     <= mrg_best_valid_r;
                            best_merge_idx       <= mrg_best_idx_r;
                            best_merge_sad       <= mrg_best_sad_r;
                            best_merge_cost      <= mrg_best_cost_r;
                            search_use_l1_slot_r <= 1'b0;
                            search_done          <= 1'b1;
                            me_state             <= ME_IDLE;
                        end else if ((cur_mrg_dir == 2'd2) && !cur_mrg_bi_same) begin
                            search_use_l1_slot_r <= 1'b0;
                            fme_active_r         <= 1'b1;
                            fme_eval_mode_r      <= 2'd1;
                            fme_bi_refine_r      <= 1'b0;
                            fme_eval_mv_x_r      <= cur_mrg_mv0_x;
                            fme_eval_mv_y_r      <= cur_mrg_mv0_y;
                            fme_mvp_x_qp_r       <= cur_mrg_mv0_x;
                            fme_mvp_y_qp_r       <= cur_mrg_mv0_y;
                            fme_start_r          <= 1'b1;
                            me_state             <= ME_MRG_BI_WAIT;
                        end else begin
                            search_use_l1_slot_r <= (cur_mrg_dir == 2'd1);
                            fme_active_r         <= 1'b1;
                            fme_eval_mode_r      <= 2'd3;
                            fme_bi_refine_r      <= 1'b0;
                            fme_eval_mv_x_r      <= (cur_mrg_dir == 2'd1) ? cur_mrg_mv1_x : cur_mrg_mv0_x;
                            fme_eval_mv_y_r      <= (cur_mrg_dir == 2'd1) ? cur_mrg_mv1_y : cur_mrg_mv0_y;
                            fme_mvp_x_qp_r       <= (cur_mrg_dir == 2'd1) ? cur_mrg_mv1_x : cur_mrg_mv0_x;
                            fme_mvp_y_qp_r       <= (cur_mrg_dir == 2'd1) ? cur_mrg_mv1_y : cur_mrg_mv0_y;
                            fme_start_r          <= 1'b1;
                        end
                    end
                end

                ME_MRG_BI_WAIT: begin
                    if (fme_done) begin
                        search_use_l1_slot_r <= 1'b1;
                        fme_active_r         <= 1'b1;
                        fme_eval_mode_r      <= 2'd2;
                        fme_bi_refine_r      <= 1'b0;
                        fme_eval_mv_x_r      <= cur_mrg_mv1_x;
                        fme_eval_mv_y_r      <= cur_mrg_mv1_y;
                        fme_mvp_x_qp_r       <= cur_mrg_mv1_x;
                        fme_mvp_y_qp_r       <= cur_mrg_mv1_y;
                        fme_start_r          <= 1'b1;
                        me_state             <= ME_MRG_EVAL;
                    end
                end

                default: me_state <= ME_IDLE;
            endcase
        end
    end

    wire [3:0] tz_orig_tile_idx;
    wire [3:0] fme_orig_tile_idx;
    wire [3:0] orig_ram_rd_idx = fme_active_r ? fme_orig_tile_idx : tz_orig_tile_idx;
    wire [PIXEL_WIDTH*16-1:0] orig_ram_rd_data = cu_orig_tile_ram[orig_ram_rd_idx];
    
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active_client <= 2'd0;
        end else if (ref_req_valid_in && ref_req_ready) begin
            if (mc_ref_req_valid)       active_client <= 2'd2;
            else if (fme_ref_req_valid) active_client <= 2'd1;
            else                        active_client <= 2'd0;
        end
    end

    wire [PIXEL_WIDTH*16-1:0] tz_ref_data_4x4;
    genvar r;
    generate
        for (r = 0; r < 4; r = r + 1) begin : ext_tz
            assign tz_ref_data_4x4[PIXEL_WIDTH*4*r +: PIXEL_WIDTH*4] = 
                   ref_resp_y_flat[PIXEL_WIDTH*12*r +: PIXEL_WIDTH*4]; // 12x12 width
        end
    endgenerate

    ref_search_cache #(
        .PIXEL_WIDTH      (PIXEL_WIDTH),
        .BLK_EXT_Y        (12),
        .BLK_EXT_C        (5),
        .FRAME_W_Y        (FRAME_W_Y),
        .FRAME_H_Y        (FRAME_H_Y),
        .FRAME_W_C        (FRAME_W_C),
        .FRAME_H_C        (FRAME_H_C),
        .AXI_DW           (AXI_DW),
        .AXI_AW           (AXI_AW)
    ) u_ref_search_cache (
        .clk              (clk),
        .rst_n            (rst_n),
        .cache_invalidate (cache_invalidate),
        .ctu_base_x       (ctu_base_x_w),
        .ctu_base_y       (ctu_base_y_w),

        .req_valid        (ref_req_valid_in),
        .req_ready        (ref_req_ready),
        .req_comp         (ref_req_comp),
        .req_slot         (ref_req_slot),
        .req_x            (ref_req_x[11:0]),
        .req_y            (ref_req_y[11:0]),
        .req_is_4x4       (ref_req_is_4x4),
        .req_force_bypass (mc_ref_req_valid),
        .resp_valid       (ref_resp_valid),
        .resp_y_flat      (ref_resp_y_flat),
        .resp_cb_flat     (ref_resp_cb_flat),
        .resp_cr_flat     (ref_resp_cr_flat),

        .buf_req_valid    (buf_ref_req_valid),
        .buf_req_ready    (buf_ref_req_ready),
        .buf_req_comp     (buf_ref_req_comp),
        .buf_req_slot     (buf_ref_req_slot),
        .buf_req_x        (buf_ref_req_x),
        .buf_req_y        (buf_ref_req_y),
        .buf_req_is_4x4   (buf_ref_req_is_4x4),
        .buf_resp_valid   (buf_ref_resp_valid),
        .buf_resp_y_flat  (buf_ref_resp_y_flat),
        .buf_resp_cb_flat (buf_ref_resp_cb_flat),
        .buf_resp_cr_flat (buf_ref_resp_cr_flat),

        .axi_active       (cache_axi_active),
        .axi_arvalid      (cache_axi_arvalid),
        .axi_arready      (cache_axi_arready),
        .axi_araddr       (cache_axi_araddr),
        .axi_arlen        (cache_axi_arlen),
        .axi_arsize       (cache_axi_arsize),
        .axi_arburst      (cache_axi_arburst),
        .axi_rvalid       (cache_axi_rvalid),
        .axi_rready       (cache_axi_rready),
        .axi_rdata        (cache_axi_rdata),
        .axi_rlast        (cache_axi_rlast),
        .active_frame_w   (active_frame_w),
        .active_frame_h   (active_frame_h),
        .active_slot_stride(active_slot_stride)
    );

    ref_frame_buffer #(
        .PIXEL_WIDTH(PIXEL_WIDTH),
        .FRAME_W_Y(FRAME_W_Y),
        .FRAME_H_Y(FRAME_H_Y),
        .FRAME_W_C(FRAME_W_C),
        .FRAME_H_C(FRAME_H_C),
        .LUMA_SAMPLES(FRAME_W_Y * FRAME_H_Y),
        .CHROMA_SAMPLES(FRAME_W_C * FRAME_H_C),
        .LUMA_WORDS(FRAME_W_Y * FRAME_H_Y / 2),
        .CHROMA_WORDS(FRAME_W_C * FRAME_H_C / 2),
        .FRAME_WORDS(FRAME_W_Y * FRAME_H_Y / 2 + FRAME_W_C * FRAME_H_C),
        .CB_OFFSET(FRAME_W_Y * FRAME_H_Y * 2),
        .CR_OFFSET(FRAME_W_Y * FRAME_H_Y * 2 + FRAME_W_C * FRAME_H_C * 2),
        .SLOT_STRIDE((FRAME_W_Y * FRAME_H_Y / 2 + FRAME_W_C * FRAME_H_C) * 4),
        .BLK_EXT_Y(12) // Override for FME
    ) u_ref_frame_buffer (
        .clk              (clk),
        .rst_n            (rst_n),
        .ref_req_valid    (buf_ref_req_valid),
        .ref_req_ready    (buf_ref_req_ready),
        .ref_req_comp     (buf_ref_req_comp),
        .ref_req_slot     (buf_ref_req_slot),
        .ref_req_x        (buf_ref_req_x),
        .ref_req_y        (buf_ref_req_y),
        .ref_req_is_4x4   (buf_ref_req_is_4x4),
        
        .ref_resp_valid   (buf_ref_resp_valid),
        .ref_resp_y_flat  (buf_ref_resp_y_flat),
        .ref_resp_cb_flat (buf_ref_resp_cb_flat),
        .ref_resp_cr_flat (buf_ref_resp_cr_flat),
        
        .axi_arvalid      (buf_axi_arvalid),
        .axi_arready      (buf_axi_arready),
        .axi_araddr       (buf_axi_araddr),
        .axi_arlen        (buf_axi_arlen),
        .axi_arsize       (buf_axi_arsize),
        .axi_arburst      (buf_axi_arburst),
        .axi_rvalid       (buf_axi_rvalid),
        .axi_rready       (buf_axi_rready),
        .axi_rdata        (buf_axi_rdata),
        .axi_rlast        (buf_axi_rlast),
        .active_frame_w   (active_frame_w),
        .active_frame_h   (active_frame_h),
        .active_cb_off    (active_cb_off),
        .active_cr_off    (active_cr_off),
        .active_slot_stride(active_slot_stride)
    );

    // =========================================================================
    // TZ Search (Motion Estimation)
    // =========================================================================
    tz_search #(
        .PIXEL_WIDTH      (PIXEL_WIDTH),
        .MV_W             (MV_W),
        .CU_COORD_W       (CU_COORD_W),
        .COST_W           (COST_W),
        .BEST_SAD_W       (COST_W)
    ) u_tz_search (
        .depth_code(depth_code),
        .weighted(weighted),.tap_current(tap_current),
        .clk              (clk),
        .rst_n            (rst_n),
        .search_valid     (tz_start_r),
        .search_ready     (tz_ready_int),
        .cu_orig_flat     (cu_orig_flat),
        .cu_x             (me_cu_x_r),
        .cu_y             (me_cu_y_r),
        .mvp_x            (tz_mvp_x_r),
        .mvp_y            (tz_mvp_y_r),
        
        .ref_req_valid    (tz_ref_req_valid),
        .ref_req_x        (tz_ref_req_x),
        .ref_req_y        (tz_ref_req_y),
        .ref_req_ready    (tz_ref_req_ready),
        .ref_resp_valid   (ref_resp_valid && (active_client == 2'd0)), // Route response to TZ
        .ref_resp_data    (tz_ref_data_4x4), // TZ Search uses 4x4 flat
        
        .result_valid     (tz_done),
        .best_mv_x        (tz_best_mv_x),
        .best_mv_y        (tz_best_mv_y),
        .best_sad         (tz_best_sad),

        .cu_size_log2     (me_cu_size_log2_r),
        .lambda_motion_q8 (me_lambda_r),
        .mvp_x_qp         (tz_mvp_x_qp_r),
        .mvp_y_qp         (tz_mvp_y_qp_r),
        .rt_fast_mode     (me_rt_fast_r),
        .orig_tile_idx    (tz_orig_tile_idx),
        .orig_tile_data   (orig_ram_rd_data),
        .pu_rect_en       (me_rect_en_r),
        .pu_grid_w        (me_grid_w_r),
        .pu_grid_h        (me_grid_h_r),
        .pu_stride_8      (me_stride_8_r),
        .fast_prepass_en  (me_tz_only_r)
    );

    // =========================================================================
    // FME Search (Fractional Motion Estimation & Dual-List Evaluator)
    // =========================================================================
    fme_search #(
        .PIXEL_WIDTH      (PIXEL_WIDTH),
        .CU_COORD_W       (CU_COORD_W),
        .MV_W             (MV_W),
        .COST_W           (COST_W),
        .BEST_SAD_W       (COST_W),
        .MV_TOTAL_BITS    (MV_QP_W)
    ) u_fme_search (
        .depth_code(depth_code),
        .weighted(weighted),.tap_current(tap_current),.tap0(tap0),
        .clk              (clk),
        .rst_n            (rst_n),
        .fme_start        (fme_start_r),
        .fme_done         (fme_done),
        .cu_x             (me_cu_x_r),
        .cu_y             (me_cu_y_r),
        .cu_orig_flat     (cu_orig_flat),
        .tz_best_mv_x     (tz_best_mv_x),
        .tz_best_mv_y     (tz_best_mv_y),
        .tz_best_sad      (tz_best_sad),
        
        .ref_req_valid    (fme_ref_req_valid),
        .ref_req_x        (fme_ref_req_x),
        .ref_req_y        (fme_ref_req_y),
        .ref_req_ready    (fme_ref_req_ready),
        .ref_resp_valid   (ref_resp_valid && (active_client == 2'd1)),
        .ref_resp_y_flat  (ref_resp_y_flat),
        
        .fme_mv_x         (fme_mv_x_w),
        .fme_mv_y         (fme_mv_y_w),
        .fme_sad          (fme_sad_w),

        .cu_size_log2     (me_cu_size_log2_r),
        .mvp_x_qp         (fme_mvp_x_qp_r),
        .mvp_y_qp         (fme_mvp_y_qp_r),
        .lambda_motion_q8 (me_lambda_r),
        .orig_tile_idx    (fme_orig_tile_idx),
        .orig_tile_data   (orig_ram_rd_data),
        .eval_mode_in     (fme_eval_mode_r),
        .bi_refine_en     (fme_bi_refine_r),
        .eval_mv_x_qp     (fme_eval_mv_x_r),
        .eval_mv_y_qp     (fme_eval_mv_y_r),
        .pu_rect_en       (me_rect_en_r),
        .pu_grid_w        (me_grid_w_r),
        .pu_grid_h        (me_grid_h_r),
        .pu_stride_8      (me_stride_8_r)
    );

    // =========================================================================
    // MC Unit (Motion Compensation with Bi-Prediction Support)
    // =========================================================================
    wire [121*PIXEL_WIDTH-1:0] mc_ref_resp_y_flat; // 11x11
    generate
        for (r = 0; r < 11; r = r + 1) begin : ext_mc
            assign mc_ref_resp_y_flat[PIXEL_WIDTH*11*r +: PIXEL_WIDTH*11] = 
                   ref_resp_y_flat[PIXEL_WIDTH*12*r +: PIXEL_WIDTH*11];
        end
    endgenerate

    // Bi-prediction Sequencer
    localparam [1:0]
        MC_S_IDLE = 2'd0,
        MC_S_L0   = 2'd1,
        MC_S_L1   = 2'd2; // 2'd3 (MC_S_DONE) retired

    reg [1:0] mc_state;
    reg       sub_mc_start;
    wire      sub_mc_ready, sub_mc_done;
    reg signed [MV_QP_W-1:0] sub_mc_mv_x, sub_mc_mv_y;
    wire [PX_Y-1:0] sub_pred_y;
    wire [PX_C-1:0] sub_pred_cb, sub_pred_cr;

    reg [PX_Y-1:0] l0_pred_y;
    reg [PX_C-1:0] l0_pred_cb, l0_pred_cr;
    reg            mc_done_r;

    assign mc_done  = mc_done_r;
    assign mc_ready = (mc_state == MC_S_IDLE);

    mc_unit #(
        .PIXEL_WIDTH      (PIXEL_WIDTH),
        .BLK_SIZE         (BLK_SIZE),
        .MV_QP_W          (MV_QP_W),
        .CU_COORD_W       (CU_COORD_W)
    ) u_mc_unit (
        .depth_code(depth_code),
        .clk              (clk),
        .rst_n            (rst_n),
        .mc_start         (sub_mc_start),
        .mc_ready         (sub_mc_ready),
        .mc_ref_slot      (sub_mc_slot),
        .mc_cu_x          (cu_x),
        .mc_cu_y          (cu_y),
        .mc_mv_x          (sub_mc_mv_x),
        .mc_mv_y          (sub_mc_mv_y),
        
        .ref_req_valid    (mc_ref_req_valid),
        .ref_req_comp     (mc_ref_req_comp),
        .ref_req_slot     (mc_ref_req_slot),
        .ref_req_x        (mc_ref_req_x),
        .ref_req_y        (mc_ref_req_y),
        .ref_req_ready    (mc_ref_req_ready),
        .ref_resp_valid   (ref_resp_valid && (active_client == 2'd2)), // Route response to MC
        .ref_resp_y_flat  (mc_ref_resp_y_flat),
        .ref_resp_cb_flat (ref_resp_cb_flat),
        .ref_resp_cr_flat (ref_resp_cr_flat),
        
        .mc_done          (sub_mc_done),
        .pred_y_flat      (sub_pred_y),
        .pred_cb_flat     (sub_pred_cb),
        .pred_cr_flat     (sub_pred_cr)
    );

    integer pi;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mc_state       <= MC_S_IDLE;
            sub_mc_start   <= 1'b0;
            sub_mc_slot    <= 3'd0;
            sub_mc_mv_x    <= 0;
            sub_mc_mv_y    <= 0;
            mc_done_r      <= 1'b0;
            mc_pred_y_flat <= 0;
            mc_pred_cb_flat<= 0;
            mc_pred_cr_flat<= 0;
            l0_pred_y      <= 0;
            l0_pred_cb     <= 0;
            l0_pred_cr     <= 0;
        end else begin
            case (mc_state)
                MC_S_IDLE: begin
                    mc_done_r <= 1'b0;
                    if (mc_start) begin
                        if (inter_pred_idc == 2'd1) begin // Pred_L1
                            sub_mc_start <= 1'b1;
                            sub_mc_slot  <= ref_slot_l1;
                            sub_mc_mv_x  <= mc_mv_l1_x;
                            sub_mc_mv_y  <= mc_mv_l1_y;
                            mc_state     <= MC_S_L1;
                        end else begin // Pred_L0 or Pred_BI (start with L0)
                            sub_mc_start <= 1'b1;
                            sub_mc_slot  <= ref_slot_in;
                            sub_mc_mv_x  <= mc_mv_x;
                            sub_mc_mv_y  <= mc_mv_y;
                            mc_state     <= MC_S_L0;
                        end
                    end
                end

                MC_S_L0: begin
                    sub_mc_start <= 1'b0;
                    if (sub_mc_done) begin
                        if (inter_pred_idc == 2'd2) begin // Pred_BI -> Proceed to L1
                            l0_pred_y    <= sub_pred_y;
                            l0_pred_cb   <= sub_pred_cb;
                            l0_pred_cr   <= sub_pred_cr;
                            sub_mc_start <= 1'b1;
                            sub_mc_slot  <= ref_slot_l1;
                            sub_mc_mv_x  <= mc_mv_l1_x;
                            sub_mc_mv_y  <= mc_mv_l1_y;
                            mc_state     <= MC_S_L1;
                        end else begin // Uni-pred L0 done
                            mc_pred_y_flat  <= sub_pred_y;
                            mc_pred_cb_flat <= sub_pred_cb;
                            mc_pred_cr_flat <= sub_pred_cr;
                            mc_done_r       <= 1'b1;
                            mc_state        <= MC_S_IDLE;
                        end
                    end
                end

                MC_S_L1: begin
                    sub_mc_start <= 1'b0;
                    if (sub_mc_done) begin
                        if (inter_pred_idc == 2'd2) begin // Pred_BI: Blend L0 + L1
                            for (pi = 0; pi < 16; pi = pi + 1) begin
                                mc_pred_y_flat[pi*PIXEL_WIDTH +: PIXEL_WIDTH] <= 
                                    ({1'b0, l0_pred_y[pi*PIXEL_WIDTH +: PIXEL_WIDTH]} + {1'b0, sub_pred_y[pi*PIXEL_WIDTH +: PIXEL_WIDTH]} + 11'd1) >> 1;
                            end
                            for (pi = 0; pi < 4; pi = pi + 1) begin
                                mc_pred_cb_flat[pi*PIXEL_WIDTH +: PIXEL_WIDTH] <= 
                                    ({1'b0, l0_pred_cb[pi*PIXEL_WIDTH +: PIXEL_WIDTH]} + {1'b0, sub_pred_cb[pi*PIXEL_WIDTH +: PIXEL_WIDTH]} + 11'd1) >> 1;
                                mc_pred_cr_flat[pi*PIXEL_WIDTH +: PIXEL_WIDTH] <= 
                                    ({1'b0, l0_pred_cr[pi*PIXEL_WIDTH +: PIXEL_WIDTH]} + {1'b0, sub_pred_cr[pi*PIXEL_WIDTH +: PIXEL_WIDTH]} + 11'd1) >> 1;
                            end
                        end else begin // Uni-pred L1
                            mc_pred_y_flat  <= sub_pred_y;
                            mc_pred_cb_flat <= sub_pred_cb;
                            mc_pred_cr_flat <= sub_pred_cr;
                        end
                        mc_done_r <= 1'b1;
                        mc_state  <= MC_S_IDLE;
                    end
                end

                default: mc_state <= MC_S_IDLE;
            endcase
        end
    end

endmodule
