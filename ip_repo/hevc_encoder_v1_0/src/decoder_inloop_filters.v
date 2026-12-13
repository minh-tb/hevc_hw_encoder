//=============================================================================
// decoder_inloop_filters.v
// Decoder In-loop Filters — Deblock + SAO integration wrapper
//
// Pipeline per CTU:
//   S_FILL   — receive 6144 recon pixels into SRAMs + original pixels
//   S_DB     — run deblock_top (reads/writes SRAMs in-place)
//   S_NBR_EO — apply finalized 3x3 EO to neighbor CTU strips before S_STATS
//   S_STATS  — run sao_stats (reads SRAMs + original, decides SAO params + merge)
//   S_DUMP   — output all 6144 pixels (Y/Cb/Cr) to DPB via frame_store
//=============================================================================

`include "parameter_pkg.vh"

module decoder_inloop_filters #(
    parameter FRAME_WIDTH  = `DEFAULT_FRAME_WIDTH,
    parameter FRAME_HEIGHT = `DEFAULT_FRAME_HEIGHT
)(
    input  wire         clk,
    input  wire         rst_n,

    // CTU position
    input  wire [`CTU_COORD_WIDTH-1:0] ctu_x,
    input  wire [`CTU_COORD_WIDTH-1:0] ctu_y,
    input  wire [63:0] slice_heads,xheads,yheads,
    input  wire [`CTU_ADDR_WIDTH-1:0]  ctu_addr,
    input  wire [`FRAME_DIM_WIDTH-1:0] frame_width_px,
    input  wire [`FRAME_DIM_WIDTH-1:0] frame_height_px,

    // Reconstructed pixel input (from recon_unit)
    input  wire         in_valid,
    input  wire [9:0]   in_pixel,
    input  wire [5:0]   in_x,
    input  wire [5:0]   in_y,
    input  wire [1:0]   in_comp,

    // Original pixel input (for SAO stats RDO)
    input  wire         orig_in_valid,
    input  wire [9:0]   orig_in_y,
    input  wire [9:0]   orig_in_u,
    input  wire [9:0]   orig_in_v,

    // CU map update (for deblock boundary strength)
    input  wire         map_protected,
    input  wire         map_update_valid,
    input  wire         map_update_cbf_only,
    input  wire [5:0]   map_update_x,
    input  wire [5:0]   map_update_y,
    input  wire [2:0]   map_update_size_log2,
    input  wire [1:0]   map_update_comp,
    input  wire         map_update_cbf,
    input  wire         map_update_pred_mode,
    input  wire [5:0]   map_update_qp,
    input  wire [15:0]  map_update_mvx,
    input  wire [15:0]  map_update_mvy,
    input  wire [15:0]  map_update_mvx_l1,
    input  wire [15:0]  map_update_mvy_l1,
    input  wire [3:0]   map_update_ref_l0,
    input  wire [3:0]   map_update_ref_l1,
    input  wire         map_update_bi_pred,
    input  wire signed [3:0] beta_offset_div2,
    input  wire signed [3:0] tc_offset_div2,
    input  wire signed [4:0] pps_cb_qp_offset,
    input  wire signed [4:0] pps_cr_qp_offset,

    // Phase 4B.2 optional rectangular PU map update (X/Z-safe)
    input  wire         map_update_rect_en,
    input  wire [4:0]   map_update_w_4x4,
    input  wire [4:0]   map_update_h_4x4,
    input  wire         map_update_no_tu_ver,
    input  wire         map_update_no_tu_hor,

    // Output to DPB (Frame Store)
    output wire         out_valid,
    input  wire         out_ready,    // backpressure from frame_store
    output wire [9:0]   out_pixel,
    output wire [1:0]   out_comp,
    output wire [11:0]  out_abs_x,
    output wire [11:0]  out_abs_y,

    // SAO parameters output (for CABAC encoding)
    output wire [5:0]   out_sao_type,
    output wire [5:0]   out_eo_class,
    output wire [74:0]  out_eo_offset,
    output wire [14:0]  out_band_pos,
    output wire [59:0]  out_bo_offset,
    output wire         out_sao_merge_left,
    output wire         out_sao_merge_up,

    // SAO Control & Status
    input  wire         sao_enable,
    input  wire [5:0]   ctu_qp,
    output wire         sao_stats_done,

    // Done
    output reg          inloop_ctu_done,
    output wire         inloop_ready
);

    //=========================================================================
    // FSM
    //=========================================================================
    localparam [2:0]
        S_FILL   = 3'd0,
        S_DB     = 3'd1,
        S_STATS  = 3'd2,
        S_NBR_EO = 3'd3,
        S_DUMP   = 3'd4;

    reg [2:0] filter_state;
    reg       fill_bank;
    reg       proc_bank;
    reg [1:0] bank_full;
    reg [`CTU_ADDR_WIDTH-1:0] bank_ctu_addr [0:1];
    reg [5:0] bank_ctu_qp [0:1];

    assign inloop_ready = !bank_full[fill_bank];

    //=========================================================================
    // SRAM Buffers — 2-bank CTU Ping-Pong reconstructed pixels (Block RAM)
    //=========================================================================
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] luma_ram_0 [0:4095]; // 64x64 bank 0
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] luma_ram_1 [0:4095]; // 64x64 bank 1
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] cb_ram_0   [0:1023]; // 32x32 bank 0
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] cb_ram_1   [0:1023]; // 32x32 bank 1
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] cr_ram_0   [0:1023]; // 32x32 bank 0
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] cr_ram_1   [0:1023]; // 32x32 bank 1

    // Original pixel SRAMs (2-bank CTU Ping-Pong for SAO stats)
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] orig_y_ram_0 [0:4095];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] orig_y_ram_1 [0:4095];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] orig_u_ram_0 [0:1023];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] orig_u_ram_1 [0:1023];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] orig_v_ram_0 [0:1023];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] orig_v_ram_1 [0:1023];

    localparam integer CTU_COLS   = (FRAME_WIDTH + `CTU_SIZE - 1) >> `CTU_SIZE_LOG2;
    localparam integer LINE_BUF_W_Y = CTU_COLS * 64;
    localparam integer LINE_BUF_W_C = CTU_COLS * 32;

    //=========================================================================
    // Cross-CTU Line Buffers and Column Buffers (Deblock + Pre-SAO G-25 Strip)
    //=========================================================================
    // Each plane writes at most one pixel per clock to each boundary RAM.
    // Columns use two banks since the previous column is tapped throughout
    // the dump. Its bank changes with proc_bank after the last output drains.
    // Lines are consumed on output row zero, long before the final rows of
    // that plane arrive. Read the old corner before overwriting each sample.
    localparam integer LINE_Y_BITS = $clog2(LINE_BUF_W_Y);
    localparam integer LINE_C_BITS = $clog2(LINE_BUF_W_C);
    localparam integer LINE_Y_DEPTH = 5 << LINE_Y_BITS;
    localparam integer LINE_C_DEPTH = 3 << LINE_C_BITS;
    (* ram_style = "distributed" *) reg [9:0] line_buf_luma [0:LINE_Y_DEPTH-1];
    (* ram_style = "distributed" *) reg [9:0] line_buf_cb   [0:LINE_C_DEPTH-1];
    (* ram_style = "distributed" *) reg [9:0] line_buf_cr   [0:LINE_C_DEPTH-1];
    (* ram_style = "distributed" *) reg [9:0] col_buf_luma  [0:1023];
    (* ram_style = "distributed" *) reg [9:0] col_buf_cb    [0:511];
    (* ram_style = "distributed" *) reg [9:0] col_buf_cr    [0:511];

    function automatic [LINE_Y_BITS+2:0] line_y_addr;
        input [2:0] row;
        input [LINE_Y_BITS-1:0] x;
        line_y_addr = {row,x};
    endfunction
    function automatic [LINE_C_BITS+1:0] line_c_addr;
        input [1:0] row;
        input [LINE_C_BITS-1:0] x;
        line_c_addr = {row,x};
    endfunction
    function automatic [9:0] col_y_addr;
        input bank;
        input [5:0] y;
        input [2:0] col;
        col_y_addr = {bank,col,y};
    endfunction
    function automatic [8:0] col_c_addr;
        input bank;
        input [4:0] y;
        input [2:0] col;
        col_c_addr = {bank,col,y};
    endfunction

    // Cross-CTU metadata copied on retirement.
    reg [15:0]   left_map_pred_mode;
    reg [15:0]   left_map_cbf_luma;
    reg [15:0]   left_map_cbf_chroma;
    reg [63:0]   left_map_ref_l0;
    reg [63:0]   left_map_ref_l1;
    reg [15:0]   left_map_bi_pred;
    reg [255:0]  left_map_mvx_l0;
    reg [255:0]  left_map_mvy_l0;
    reg [255:0]  left_map_mvx_l1;
    reg [255:0]  left_map_mvy_l1;
    reg [95:0]   left_map_qp;
    reg [15:0]   left_map_edge_hor;
    reg [15:0]   left_map_tu_edge_hor;

    // Above CTU's bottom row (row 15, 16 blocks per CTU column)
    reg [15:0]   top_map_pred_mode  [0:CTU_COLS-1];
    reg [15:0]   top_map_cbf_luma   [0:CTU_COLS-1];
    reg [15:0]   top_map_cbf_chroma [0:CTU_COLS-1];
    reg [63:0]   top_map_ref_l0     [0:CTU_COLS-1];
    reg [63:0]   top_map_ref_l1     [0:CTU_COLS-1];
    reg [15:0]   top_map_bi_pred    [0:CTU_COLS-1];
    reg [255:0]  top_map_mvx_l0     [0:CTU_COLS-1];
    reg [255:0]  top_map_mvy_l0     [0:CTU_COLS-1];
    reg [255:0]  top_map_mvx_l1     [0:CTU_COLS-1];
    reg [255:0]  top_map_mvy_l1     [0:CTU_COLS-1];
    reg [95:0]   top_map_qp         [0:CTU_COLS-1];

    // 5x6 (Y) / 3x6 (C) Corner Buffer (holds bottom-right of above-left CTU)
    reg [9:0] corner_buf_luma [0:4][0:5];
    reg [9:0] corner_buf_cb   [0:2][0:5];
    reg [9:0] corner_buf_cr   [0:2][0:5];
    reg        corner_pred_mode;
    reg [5:0]  corner_qp;
    reg        corner_cbf_luma;
    reg        corner_cbf_chroma;
    reg [3:0]  corner_ref_l0;
    reg [3:0]  corner_ref_l1;
    reg        corner_bi_pred;
    reg signed [15:0] corner_mvx_l0;
    reg signed [15:0] corner_mvy_l0;
    reg signed [15:0] corner_mvx_l1;
    reg signed [15:0] corner_mvy_l1;
    reg        corner_edge_hor;

    integer init_i, init_j;
    initial begin
        for (init_i=0;init_i<LINE_Y_DEPTH;init_i=init_i+1)
            line_buf_luma[init_i] = 0;
        for (init_i=0;init_i<LINE_C_DEPTH;init_i=init_i+1) begin
            line_buf_cb[init_i] = 0;
            line_buf_cr[init_i] = 0;
        end
        for (init_i=0;init_i<1024;init_i=init_i+1)
            col_buf_luma[init_i] = 0;
        for (init_i=0;init_i<512;init_i=init_i+1) begin
            col_buf_cb[init_i] = 0;
            col_buf_cr[init_i] = 0;
        end
        for (init_i = 0; init_i < 5; init_i = init_i + 1)
            for (init_j = 0; init_j < 6; init_j = init_j + 1)
                corner_buf_luma[init_i][init_j] = 10'd0;
        for (init_i = 0; init_i < 3; init_i = init_i + 1)
            for (init_j = 0; init_j < 6; init_j = init_j + 1) begin
                corner_buf_cb[init_i][init_j] = 10'd0;
                corner_buf_cr[init_i][init_j] = 10'd0;
            end
    end

    //=========================================================================
    // Counters & Fused Streaming SAO+Dump Pipeline
    //=========================================================================
    reg [12:0] pixel_count;
    reg [12:0] d_rd_step;
    reg [1:0]  d_rd_comp;
    reg        d_rd_active;
    wire [12:0] dump_count = d_rd_step;
    reg        dump_wait_drain;
    wire       dump_last_drained;
    wire [5:0] cur_ctu_x,cur_ctu_y,fill_ctu_x,fill_ctu_y;
    wire [5:0] tile_start_x,tile_start_y;
    wire [6:0] tile_end_x,tile_end_y;
    reg [`CTU_COORD_WIDTH-1:0] dump_ctu_x_q, dump_ctu_y_q;

    wire [11:0] eff_pic_w = (frame_width_px  > 12'd0) ? frame_width_px  : FRAME_WIDTH[11:0];
    wire [11:0] eff_pic_h = (frame_height_px > 12'd0) ? frame_height_px : FRAME_HEIGHT[11:0];
    wire [5:0]  pic_width_in_ctu  = eff_pic_w[11:6] + (|eff_pic_w[5:0] ? 6'd1 : 6'd0);
    wire [5:0]  pic_height_in_ctu = eff_pic_h[11:6] + (|eff_pic_h[5:0] ? 6'd1 : 6'd0);

    // 2-slot registered output skid buffer (decouples db/SAO/dump combinational timing)
    reg        pre_out_valid;
    reg [9:0]  pre_out_pixel;
    reg [1:0]  pre_out_comp;
    reg [11:0] pre_out_abs_x;
    reg [11:0] pre_out_abs_y;

    reg        out_valid_r;
    reg [9:0]  out_pixel_r;
    reg [1:0]  out_comp_r;
    reg [11:0] out_abs_x_r;
    reg [11:0] out_abs_y_r;

    reg        skid_valid_r;
    reg [9:0]  skid_pixel_r;
    reg [1:0]  skid_comp_r;
    reg [11:0] skid_abs_x_r;
    reg [11:0] skid_abs_y_r;

    wire       pre_out_ready = !skid_valid_r;

    assign out_valid = out_valid_r;
    assign out_pixel = out_pixel_r;
    assign out_comp  = out_comp_r;
    assign out_abs_x = out_abs_x_r;
    assign out_abs_y = out_abs_y_r;

    wire col_start = cur_ctu_x==tile_start_x;
    wire row_start = cur_ctu_y==tile_start_y || (slice_heads[cur_ctu_y]===1'b1);
    wire row_end = (cur_ctu_y+7'd1 >= tile_end_y) ||
                   (slice_heads[cur_ctu_y+6'd1]===1'b1);
    wire [11:0] row_y_px = {cur_ctu_y,6'd0};
    wire [11:0] filter_x_min = {tile_start_x,6'd0};
    wire [11:0] filter_x_end = tile_end_x<pic_width_in_ctu ? {tile_end_x[5:0],6'd0} : eff_pic_w;
    wire [11:0] filter_y_min = row_start ? row_y_px : {tile_start_y,6'd0};
    wire [11:0] filter_y_end = row_end && (eff_pic_h-row_y_px > 64) ?
                               row_y_px+12'd64 : tile_end_y<pic_height_in_ctu ? {tile_end_y[5:0],6'd0} : eff_pic_h;
    wire [11:0] fill_rem_w = (eff_pic_w > {fill_ctu_x, 6'd0}) ? (eff_pic_w - {fill_ctu_x, 6'd0}) : 12'd64;
    wire [11:0] fill_rem_h = (eff_pic_h > {fill_ctu_y, 6'd0}) ? (eff_pic_h - {fill_ctu_y, 6'd0}) : 12'd64;
    wire [6:0]  fill_eff_w = (fill_rem_w >= 12'd64) ? 7'd64 : fill_rem_w[6:0];
    wire [6:0]  fill_eff_h = (fill_rem_h >= 12'd64) ? 7'd64 : fill_rem_h[6:0];
    wire [13:0] fill_area_y = {7'd0, fill_eff_w} * {7'd0, fill_eff_h};
    wire [12:0] fill_ctu_total_pix_m1 = fill_area_y[12:0] + fill_area_y[12:1] - 13'd1;

    wire fill_accept    = in_valid && !bank_full[fill_bank];
    wire ctu_recon_done = fill_accept && (pixel_count == fill_ctu_total_pix_m1);

    //=========================================================================
    // Shadow Maps for Deblock (2-bank Ping-Pong)
    //=========================================================================
    reg [255:0]  cu_map_pred_mode_0,  cu_map_pred_mode_1;
    reg [255:0]  cu_map_cbf_luma_0,   cu_map_cbf_luma_1;
    reg [255:0]  cu_map_cbf_chroma_0, cu_map_cbf_chroma_1;
    reg [1535:0] cu_map_qp_0,         cu_map_qp_1;
    reg [255:0]  cu_map_edge_ver_0,    cu_map_edge_ver_1;
    reg [255:0]  cu_map_edge_hor_0,    cu_map_edge_hor_1;
    reg [255:0]  cu_map_tu_edge_ver_0, cu_map_tu_edge_ver_1;
    reg [255:0]  cu_map_tu_edge_hor_0, cu_map_tu_edge_hor_1;

    wire [255:0]  proc_cu_map_pred_mode  = proc_bank ? cu_map_pred_mode_1  : cu_map_pred_mode_0;
    wire [255:0]  proc_cu_map_cbf_luma   = proc_bank ? cu_map_cbf_luma_1   : cu_map_cbf_luma_0;
    wire [255:0]  proc_cu_map_cbf_chroma = proc_bank ? cu_map_cbf_chroma_1 : cu_map_cbf_chroma_0;
    wire [1535:0] proc_cu_map_qp         = proc_bank ? cu_map_qp_1         : cu_map_qp_0;
    wire [255:0]  proc_cu_map_edge_ver    = proc_bank ? cu_map_edge_ver_1    : cu_map_edge_ver_0;
    wire [255:0]  proc_cu_map_edge_hor    = proc_bank ? cu_map_edge_hor_1    : cu_map_edge_hor_0;
    wire [255:0]  proc_cu_map_tu_edge_ver = proc_bank ? cu_map_tu_edge_ver_1 : cu_map_tu_edge_ver_0;
    wire [255:0]  proc_cu_map_tu_edge_hor = proc_bank ? cu_map_tu_edge_hor_1 : cu_map_tu_edge_hor_0;

    integer map_i, map_j, c_k;
    wire [3:0] map_luma_log2 = (map_update_comp == 2'd0 || map_update_comp == 2'd3) ? map_update_size_log2 : (map_update_size_log2 + 3'd1);
    wire [3:0] map_blk_mask  = (map_luma_log2 >= 4'd6) ? 4'b0000 :
                               (map_luma_log2 == 4'd5) ? 4'b1000 :
                               (map_luma_log2 == 4'd4) ? 4'b1100 :
                               (map_luma_log2 == 4'd3) ? 4'b1110 : 4'b1111;
    wire [5:0] map_up_x_luma = (map_update_comp == 2'd0 || map_update_comp == 2'd3) ? map_update_x : {map_update_x[4:0], 1'b0};
    wire [5:0] map_up_y_luma = (map_update_comp == 2'd0 || map_update_comp == 2'd3) ? map_update_y : {map_update_y[4:0], 1'b0};
    wire [3:0] map_cx = map_up_x_luma[5:2];
    wire [3:0] map_cy = map_up_y_luma[5:2];

`ifdef SYNTHESIS
    wire       eff_map_rect_en   = map_update_rect_en;
    wire [4:0] eff_map_w_4x4     = map_update_w_4x4;
    wire [4:0] eff_map_h_4x4     = map_update_h_4x4;
    wire       eff_map_no_tu_ver = map_update_no_tu_ver;
    wire       eff_map_no_tu_hor = map_update_no_tu_hor;
`else
    wire       eff_map_rect_en   = (map_update_rect_en === 1'b1);
    wire [4:0] eff_map_w_4x4     = ((^map_update_w_4x4 === 1'b0) || (^map_update_w_4x4 === 1'b1)) ? map_update_w_4x4 : 5'd0;
    wire [4:0] eff_map_h_4x4     = ((^map_update_h_4x4 === 1'b0) || (^map_update_h_4x4 === 1'b1)) ? map_update_h_4x4 : 5'd0;
    wire       eff_map_no_tu_ver = (map_update_no_tu_ver === 1'b1);
    wire       eff_map_no_tu_hor = (map_update_no_tu_hor === 1'b1);
`endif

    wire [255:0] map_mask;
    wire [15:0] map_x_hit, map_y_hit;
    genvar mx,my;
    generate for (mx=0;mx<16;mx=mx+1) begin : map_axis
        assign map_x_hit[mx] = eff_map_rect_en ?
            (mx >= map_cx && mx < ({1'b0,map_cx}+eff_map_w_4x4)) :
            (((mx[3:0]^map_cx) & map_blk_mask)==0);
        assign map_y_hit[mx] = eff_map_rect_en ?
            (mx >= map_cy && mx < ({1'b0,map_cy}+eff_map_h_4x4)) :
            (((mx[3:0]^map_cy) & map_blk_mask)==0);
        for (my=0;my<16;my=my+1) begin : map_cells
            assign map_mask[my*16+mx] = map_x_hit[mx] && map_y_hit[my];
        end
    end endgenerate

    wire [7:0] motion_p_idx, motion_q_idx;
    wire [72:0] motion_p, motion_q;
    wire [16*73-1:0] motion_right, motion_bottom;
    wire [72:0] map_motion = {
        map_update_ref_l0, map_update_ref_l1, map_update_bi_pred,
        map_update_mvx, map_update_mvy,
        ((^map_update_mvx_l1 === 1'bx) ? 16'd0 : map_update_mvx_l1),
        ((^map_update_mvy_l1 === 1'bx) ? 16'd0 : map_update_mvy_l1)
    };
    deblock_motion_store u_motion_store (
        .clk(clk), .rst_n(rst_n), .fill_bank(fill_bank), .proc_bank(proc_bank),
        .wr(map_update_valid && !map_update_cbf_only), .mask(map_mask), .motion(map_motion),
        .fill_done(ctu_recon_done),
        .release_bank(filter_state == S_DUMP && dump_wait_drain && dump_last_drained),
        .p_idx(motion_p_idx), .q_idx(motion_q_idx), .p_motion(motion_p), .q_motion(motion_q),
        .right_col(motion_right), .bottom_row(motion_bottom)
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cu_map_pred_mode_0  <= 256'd0;  cu_map_pred_mode_1  <= 256'd0;
            cu_map_cbf_luma_0   <= 256'd0;  cu_map_cbf_luma_1   <= 256'd0;
            cu_map_cbf_chroma_0 <= 256'd0;  cu_map_cbf_chroma_1 <= 256'd0;
            cu_map_qp_0         <= 1536'd0; cu_map_qp_1         <= 1536'd0;
            cu_map_edge_ver_0   <= 256'd0;  cu_map_edge_ver_1   <= 256'd0;
            cu_map_edge_hor_0   <= 256'd0;  cu_map_edge_hor_1   <= 256'd0;
            cu_map_tu_edge_ver_0<= 256'd0;  cu_map_tu_edge_ver_1<= 256'd0;
            cu_map_tu_edge_hor_0<= 256'd0;  cu_map_tu_edge_hor_1<= 256'd0;

            left_map_pred_mode  <= 16'd0;
            left_map_cbf_luma   <= 16'd0;
            left_map_cbf_chroma <= 16'd0;
            left_map_ref_l0     <= 64'd0;
            left_map_ref_l1     <= 64'd0;
            left_map_bi_pred    <= 16'd0;
            left_map_mvx_l0     <= 256'd0;
            left_map_mvy_l0     <= 256'd0;
            left_map_mvx_l1     <= 256'd0;
            left_map_mvy_l1     <= 256'd0;
            left_map_qp         <= 96'd0;
            left_map_edge_hor   <= 16'd0;
            left_map_tu_edge_hor<= 16'd0;

            for (c_k = 0; c_k < CTU_COLS; c_k = c_k + 1) begin
                top_map_pred_mode[c_k]   <= 16'd0;
                top_map_cbf_luma[c_k]    <= 16'd0;
                top_map_cbf_chroma[c_k]  <= 16'd0;
                top_map_ref_l0[c_k]      <= 64'd0;
                top_map_ref_l1[c_k]      <= 64'd0;
                top_map_bi_pred[c_k]     <= 16'd0;
                top_map_mvx_l0[c_k]      <= 256'd0;
                top_map_mvy_l0[c_k]      <= 256'd0;
                top_map_mvx_l1[c_k]      <= 256'd0;
                top_map_mvy_l1[c_k]      <= 256'd0;
                top_map_qp[c_k]          <= 96'd0;
            end
            corner_pred_mode   <= 1'b0;
            corner_qp          <= 6'd0;
            corner_cbf_luma    <= 1'b0;
            corner_cbf_chroma  <= 1'b0;
            corner_ref_l0      <= 3'd0;
            corner_ref_l1      <= 3'd0;
            corner_bi_pred     <= 1'b0;
            corner_mvx_l0      <= 16'd0;
            corner_mvy_l0      <= 16'd0;
            corner_mvx_l1      <= 16'd0;
            corner_mvy_l1      <= 16'd0;
            corner_edge_hor    <= 1'b0;
        end else begin
            // Clear CBFs and latch neighbor CU caches when proc_bank finishes dumping to frame store
            if (filter_state == S_DUMP && dump_wait_drain && dump_last_drained) begin
                if (!proc_bank) begin
                    cu_map_cbf_luma_0   <= 256'd0;
                    cu_map_cbf_chroma_0 <= 256'd0;
                    cu_map_edge_ver_0   <= 256'd0;
                    cu_map_edge_hor_0   <= 256'd0;
                    cu_map_tu_edge_ver_0<= 256'd0;
                    cu_map_tu_edge_hor_0<= 256'd0;
                end else begin
                    cu_map_cbf_luma_1   <= 256'd0;
                    cu_map_cbf_chroma_1 <= 256'd0;
                    cu_map_edge_ver_1   <= 256'd0;
                    cu_map_edge_hor_1   <= 256'd0;
                    cu_map_tu_edge_ver_1<= 256'd0;
                    cu_map_tu_edge_hor_1<= 256'd0;
                end

                // Snapshot block (15,15) from above CTU (cur_ctu_x, cur_ctu_y-1) before updating top_map[cur_ctu_x]
                corner_pred_mode   <= top_map_pred_mode[cur_ctu_x][15];
                corner_qp          <= top_map_qp[cur_ctu_x][15*6 +: 6];
                corner_cbf_luma    <= top_map_cbf_luma[cur_ctu_x][15];
                corner_cbf_chroma  <= top_map_cbf_chroma[cur_ctu_x][15];
                corner_ref_l0      <= top_map_ref_l0[cur_ctu_x][15*4 +: 4];
                corner_ref_l1      <= top_map_ref_l1[cur_ctu_x][15*4 +: 4];
                corner_bi_pred     <= top_map_bi_pred[cur_ctu_x][15];
                corner_mvx_l0      <= top_map_mvx_l0[cur_ctu_x][15*16 +: 16];
                corner_mvy_l0      <= top_map_mvy_l0[cur_ctu_x][15*16 +: 16];
                corner_mvx_l1      <= top_map_mvx_l1[cur_ctu_x][15*16 +: 16];
                corner_mvy_l1      <= top_map_mvy_l1[cur_ctu_x][15*16 +: 16];
                corner_edge_hor    <= proc_cu_map_edge_hor[(15*16) + 15];

                for (c_k = 0; c_k < 16; c_k = c_k + 1) begin
                    left_map_pred_mode[c_k]              <= proc_cu_map_pred_mode[(c_k*16) + 15];
                    left_map_cbf_luma[c_k]               <= proc_cu_map_cbf_luma[(c_k*16) + 15];
                    left_map_cbf_chroma[c_k]             <= proc_cu_map_cbf_chroma[(c_k*16) + 15];
                    {left_map_ref_l0[c_k*4 +: 4],
                     left_map_ref_l1[c_k*4 +: 4],
                     left_map_bi_pred[c_k],
                     left_map_mvx_l0[c_k*16 +: 16],
                     left_map_mvy_l0[c_k*16 +: 16],
                     left_map_mvx_l1[c_k*16 +: 16],
                     left_map_mvy_l1[c_k*16 +: 16]} <= motion_right[73*c_k +: 73];
                    left_map_qp[c_k*6 +: 6]              <= proc_cu_map_qp[((c_k*16) + 15)*6 +: 6];
                    left_map_edge_hor[c_k]               <= proc_cu_map_edge_hor[(c_k*16) + 15];
                    left_map_tu_edge_hor[c_k]            <= proc_cu_map_tu_edge_hor[(c_k*16) + 15];

                    top_map_pred_mode[cur_ctu_x][c_k]          <= proc_cu_map_pred_mode[(15*16) + c_k];
                    top_map_cbf_luma[cur_ctu_x][c_k]           <= proc_cu_map_cbf_luma[(15*16) + c_k];
                    top_map_cbf_chroma[cur_ctu_x][c_k]         <= proc_cu_map_cbf_chroma[(15*16) + c_k];
                    {top_map_ref_l0[cur_ctu_x][c_k*4 +: 4],
                     top_map_ref_l1[cur_ctu_x][c_k*4 +: 4],
                     top_map_bi_pred[cur_ctu_x][c_k],
                     top_map_mvx_l0[cur_ctu_x][c_k*16 +: 16],
                     top_map_mvy_l0[cur_ctu_x][c_k*16 +: 16],
                     top_map_mvx_l1[cur_ctu_x][c_k*16 +: 16],
                     top_map_mvy_l1[cur_ctu_x][c_k*16 +: 16]} <= motion_bottom[73*c_k +: 73];
                    top_map_qp[cur_ctu_x][c_k*6 +: 6]          <= proc_cu_map_qp[((15*16) + c_k)*6 +: 6];
                end
            end

            if (map_update_valid) begin
                for (map_i = 0; map_i < 16; map_i = map_i + 1) begin
                    for (map_j = 0; map_j < 16; map_j = map_j + 1) begin
                        if (map_mask[map_i*16+map_j]) begin
                            if (!fill_bank) begin
                                if (map_update_cbf_only) begin
                                    if (map_update_comp == 2'd0) begin
                                        cu_map_cbf_luma_0[(map_i*16)+map_j] <= map_update_cbf;
                                        if (map_j[3:0] == map_cx) begin
                                            cu_map_edge_ver_0[(map_i*16)+map_j] <= 1'b1;
                                            if (!eff_map_no_tu_ver)
                                                cu_map_tu_edge_ver_0[(map_i*16)+map_j] <= 1'b1;
                                        end
                                        if (map_i[3:0] == map_cy) begin
                                            cu_map_edge_hor_0[(map_i*16)+map_j] <= 1'b1;
                                            if (!eff_map_no_tu_hor)
                                                cu_map_tu_edge_hor_0[(map_i*16)+map_j] <= 1'b1;
                                        end
                                    end else if (map_update_comp == 2'd1) begin
                                        cu_map_cbf_chroma_0[(map_i*16)+map_j] <= cu_map_cbf_chroma_0[(map_i*16)+map_j] | map_update_cbf;
                                    end else if (map_update_comp == 2'd2) begin
                                        cu_map_cbf_chroma_0[(map_i*16)+map_j] <= cu_map_cbf_chroma_0[(map_i*16)+map_j] | map_update_cbf;
                                        cu_map_qp_0[((map_i*16)+map_j)*6 +: 6] <= map_update_qp;
                                    end else begin
                                        cu_map_qp_0[((map_i*16)+map_j)*6 +: 6] <= map_update_qp;
                                    end
                                end else begin
                                    cu_map_pred_mode_0[(map_i*16)+map_j] <= map_update_pred_mode;
                                    cu_map_qp_0[((map_i*16)+map_j)*6 +: 6] <= map_update_qp;
                                    cu_map_cbf_luma_0[(map_i*16)+map_j]   <= map_update_cbf;
                                    cu_map_cbf_chroma_0[(map_i*16)+map_j] <= 1'b0;

                                    if (map_j[3:0] == map_cx)
                                        cu_map_edge_ver_0[(map_i*16)+map_j] <= 1'b1;
                                    if (map_i[3:0] == map_cy)
                                        cu_map_edge_hor_0[(map_i*16)+map_j] <= 1'b1;
                                    if (!eff_map_no_tu_ver && (map_j[3:0] == map_cx))
                                        cu_map_tu_edge_ver_0[(map_i*16)+map_j] <= 1'b1;
                                    if (!eff_map_no_tu_hor && (map_i[3:0] == map_cy))
                                        cu_map_tu_edge_hor_0[(map_i*16)+map_j] <= 1'b1;
                                end
                            end else begin
                                if (map_update_cbf_only) begin
                                    if (map_update_comp == 2'd0) begin
                                        cu_map_cbf_luma_1[(map_i*16)+map_j] <= map_update_cbf;
                                        if (map_j[3:0] == map_cx) begin
                                            cu_map_edge_ver_1[(map_i*16)+map_j] <= 1'b1;
                                            if (!eff_map_no_tu_ver)
                                                cu_map_tu_edge_ver_1[(map_i*16)+map_j] <= 1'b1;
                                        end
                                        if (map_i[3:0] == map_cy) begin
                                            cu_map_edge_hor_1[(map_i*16)+map_j] <= 1'b1;
                                            if (!eff_map_no_tu_hor)
                                                cu_map_tu_edge_hor_1[(map_i*16)+map_j] <= 1'b1;
                                        end
                                    end else if (map_update_comp == 2'd1) begin
                                        cu_map_cbf_chroma_1[(map_i*16)+map_j] <= cu_map_cbf_chroma_1[(map_i*16)+map_j] | map_update_cbf;
                                    end else if (map_update_comp == 2'd2) begin
                                        cu_map_cbf_chroma_1[(map_i*16)+map_j] <= cu_map_cbf_chroma_1[(map_i*16)+map_j] | map_update_cbf;
                                        cu_map_qp_1[((map_i*16)+map_j)*6 +: 6] <= map_update_qp;
                                    end else begin
                                        cu_map_qp_1[((map_i*16)+map_j)*6 +: 6] <= map_update_qp;
                                    end
                                end else begin
                                    cu_map_pred_mode_1[(map_i*16)+map_j] <= map_update_pred_mode;
                                    cu_map_qp_1[((map_i*16)+map_j)*6 +: 6] <= map_update_qp;
                                    cu_map_cbf_luma_1[(map_i*16)+map_j]   <= map_update_cbf;
                                    cu_map_cbf_chroma_1[(map_i*16)+map_j] <= 1'b0;

                                    if (map_j[3:0] == map_cx)
                                        cu_map_edge_ver_1[(map_i*16)+map_j] <= 1'b1;
                                    if (map_i[3:0] == map_cy)
                                        cu_map_edge_hor_1[(map_i*16)+map_j] <= 1'b1;
                                    if (!eff_map_no_tu_ver && (map_j[3:0] == map_cx))
                                        cu_map_tu_edge_ver_1[(map_i*16)+map_j] <= 1'b1;
                                    if (!eff_map_no_tu_hor && (map_i[3:0] == map_cy))
                                        cu_map_tu_edge_hor_1[(map_i*16)+map_j] <= 1'b1;
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    // 1-cycle pipeline delay for input coordinates to match orig_in_valid (1-cycle SRAM read)
    reg [5:0] in_x_d, in_y_d;
    reg [1:0] in_comp_d;
    reg       in_valid_fill_d;
    reg       in_fill_bank_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            in_x_d          <= 6'd0;
            in_y_d          <= 6'd0;
            in_comp_d       <= 2'd0;
            in_valid_fill_d <= 1'b0;
            in_fill_bank_d  <= 1'b0;
        end else begin
            in_x_d          <= in_x;
            in_y_d          <= in_y;
            in_comp_d       <= in_comp;
            in_valid_fill_d <= fill_accept;
            in_fill_bank_d  <= fill_bank;
        end
    end

    //=========================================================================
    // Fill Logic (Original Pixels for SAO stats, 2-bank Ping-Pong)
    //=========================================================================
    always @(posedge clk) begin
        if (orig_in_valid && in_valid_fill_d) begin
            if (!in_fill_bank_d) begin
                case (in_comp_d)
                    2'd0: orig_y_ram_0[{in_y_d[5:0], in_x_d[5:0]}] <= orig_in_y;
                    2'd1: orig_u_ram_0[{in_y_d[4:0], in_x_d[4:0]}] <= orig_in_u;
                    2'd2: orig_v_ram_0[{in_y_d[4:0], in_x_d[4:0]}] <= orig_in_v;
                    default: ;
                endcase
            end else begin
                case (in_comp_d)
                    2'd0: orig_y_ram_1[{in_y_d[5:0], in_x_d[5:0]}] <= orig_in_y;
                    2'd1: orig_u_ram_1[{in_y_d[4:0], in_x_d[4:0]}] <= orig_in_u;
                    2'd2: orig_v_ram_1[{in_y_d[4:0], in_x_d[4:0]}] <= orig_in_v;
                    default: ;
                endcase
            end
        end
    end

    //=========================================================================
    // Deblock Interface Wires
    //=========================================================================
    wire        db_ctu_done;
    wire        db_pix_rd_valid;
    reg         db_pix_rd_ready;
    reg         db_pix_resp_valid_q;
    wire [5:0]  db_pix_rd_x, db_pix_rd_y;
    wire [1:0]  db_pix_rd_comp;
    reg  [9:0]  db_pix_resp_data;
    // Protect 8x8 CU owners. Deblock decisions still see the original samples
    // and both sides' bS, QP, gradients and deltas. Gate only destination writes.
    reg [63:0] protect_map[0:1];
    reg [7:0] protect_left,protect_top[0:63];
    reg protect_corner;
    wire [63:0] protect_cur=protect_map[proc_bank];
    function automatic [5:0] owner8(input [1:0] c,input [5:0] x,input [5:0] y);
        owner8=c==0 ? {y[5:3],x[5:3]} : {y[4:2],x[4:2]};
    endfunction
    wire db_pix_wr_valid,db_pix_wr_raw;
    wire db_protected,neo_protected;
    wire [5:0]  db_pix_wr_x, db_pix_wr_y;
    wire [1:0]  db_pix_wr_comp;
    wire [9:0]  db_pix_wr_data;

    wire        db_pix_rd_neighbor;
    wire        db_pix_rd_is_vert;
    wire        db_pix_rd_corner;
    wire        db_pix_wr_neighbor;
    wire        db_pix_wr_is_vert;
    wire        db_pix_wr_corner;
    wire db_nbr_in_bounds;
    wire db_nbr_emit;
    wire db_pix_wr_ready = db_pix_wr_neighbor ? (db_nbr_emit ? pre_out_ready : 1'b1) : 1'b1;

    deblock_top #(.INDEXED_MOTION(1)) u_deblock (
        .motion_p_idx(motion_p_idx), .motion_q_idx(motion_q_idx),
        .motion_p(motion_p), .motion_q(motion_q),
        .clk(clk), .rst_n(rst_n),
        .ctu_valid      (filter_state == S_DB && !db_ctu_done),
        .ctu_ready      (),
        .ctu_addr       ({3'd0, bank_ctu_addr[proc_bank]}),
        .ctu_x          ({4'd0,cur_ctu_x-tile_start_x}),
        .ctu_y          (row_start ? 10'd0 : {4'd0,cur_ctu_y-tile_start_y}),
        .frame_width_px (filter_x_end-filter_x_min),
        .frame_height_px(filter_y_end-filter_y_min),
        .cu_map_pred_mode (proc_cu_map_pred_mode),
        .cu_map_cbf_luma  (proc_cu_map_cbf_luma),
        .cu_map_cbf_chroma(proc_cu_map_cbf_chroma),
        .cu_map_ref_l0    (1024'b0),
        .cu_map_ref_l1    (1024'b0),
        .cu_map_bi_pred   (256'b0),
        .cu_map_mvx_l0    (4096'b0),
        .cu_map_mvy_l0    (4096'b0),
        .cu_map_mvx_l1    (4096'b0),
        .cu_map_mvy_l1    (4096'b0),
        .cu_map_qp        (proc_cu_map_qp),
        .cu_map_edge_ver    (proc_cu_map_edge_ver),
        .cu_map_edge_hor    (proc_cu_map_edge_hor),
        .cu_map_tu_edge_ver (proc_cu_map_tu_edge_ver),
        .cu_map_tu_edge_hor (proc_cu_map_tu_edge_hor),
        .pix_rd_valid   (db_pix_rd_valid),
        .pix_rd_ready   (db_pix_rd_ready),
        .pix_rd_x       (db_pix_rd_x),
        .pix_rd_y       (db_pix_rd_y),
        .pix_rd_comp    (db_pix_rd_comp),
        .pix_resp_valid (db_pix_resp_valid_q),
        .pix_resp_ready (),
        .pix_resp_data  (db_pix_resp_data),
        .pix_wr_valid   (db_pix_wr_raw),
        .pix_wr_ready   (db_pix_wr_ready),
        .pix_wr_x       (db_pix_wr_x),
        .pix_wr_y       (db_pix_wr_y),
        .pix_wr_comp    (db_pix_wr_comp),
        .pix_wr_data    (db_pix_wr_data),
        .nbr_col_pred_mode  (left_map_pred_mode),
        .nbr_col_cbf_luma   (left_map_cbf_luma),
        .nbr_col_cbf_chroma (left_map_cbf_chroma),
        .nbr_col_ref_l0     (left_map_ref_l0),
        .nbr_col_ref_l1     (left_map_ref_l1),
        .nbr_col_bi_pred    (left_map_bi_pred),
        .nbr_col_mvx_l0     (left_map_mvx_l0),
        .nbr_col_mvy_l0     (left_map_mvy_l0),
        .nbr_col_mvx_l1     (left_map_mvx_l1),
        .nbr_col_mvy_l1     (left_map_mvy_l1),
        .nbr_col_qp         (left_map_qp),
        .nbr_col_edge_hor    (left_map_edge_hor),
        .nbr_col_tu_edge_hor (left_map_tu_edge_hor),
        .nbr_row_pred_mode  (db_pix_rd_corner ? {corner_pred_mode, 15'd0}  : top_map_pred_mode[cur_ctu_x]),
        .nbr_row_cbf_luma   (db_pix_rd_corner ? {corner_cbf_luma, 15'd0}   : top_map_cbf_luma[cur_ctu_x]),
        .nbr_row_cbf_chroma (db_pix_rd_corner ? {corner_cbf_chroma, 15'd0} : top_map_cbf_chroma[cur_ctu_x]),
        .nbr_row_ref_l0     (db_pix_rd_corner ? {corner_ref_l0, 60'd0}     : top_map_ref_l0[cur_ctu_x]),
        .nbr_row_ref_l1     (db_pix_rd_corner ? {corner_ref_l1, 60'd0}     : top_map_ref_l1[cur_ctu_x]),
        .nbr_row_bi_pred    (db_pix_rd_corner ? {corner_bi_pred, 15'd0}    : top_map_bi_pred[cur_ctu_x]),
        .nbr_row_mvx_l0     (db_pix_rd_corner ? {corner_mvx_l0, 240'd0}    : top_map_mvx_l0[cur_ctu_x]),
        .nbr_row_mvy_l0     (db_pix_rd_corner ? {corner_mvy_l0, 240'd0}    : top_map_mvy_l0[cur_ctu_x]),
        .nbr_row_mvx_l1     (db_pix_rd_corner ? {corner_mvx_l1, 240'd0}    : top_map_mvx_l1[cur_ctu_x]),
        .nbr_row_mvy_l1     (db_pix_rd_corner ? {corner_mvy_l1, 240'd0}    : top_map_mvy_l1[cur_ctu_x]),
        .nbr_row_qp         (db_pix_rd_corner ? {corner_qp, 90'd0}         : top_map_qp[cur_ctu_x]),
        .beta_offset_div2   (beta_offset_div2),
        .tc_offset_div2     (tc_offset_div2),
        .pps_cb_qp_offset   (pps_cb_qp_offset),
        .pps_cr_qp_offset   (pps_cr_qp_offset),
        .pix_rd_neighbor    (db_pix_rd_neighbor),
        .pix_rd_is_vert     (db_pix_rd_is_vert),
        .pix_rd_corner      (db_pix_rd_corner),
        .pix_wr_neighbor    (db_pix_wr_neighbor),
        .pix_wr_is_vert     (db_pix_wr_is_vert),
        .pix_wr_corner      (db_pix_wr_corner),
        .ctu_done       (db_ctu_done)
    );

    //=========================================================================
    // Cross-CTU Neighbor SAO Parameter Latches (Merge RDO, BO fwd, G-25 S_NBR_EO)
    //=========================================================================
    reg [5:0]  left_sao_type;
    reg [5:0]  left_sao_eo_class;
    reg [74:0] left_sao_eo_offset;
    reg [14:0] left_sao_band_pos;
    reg [59:0] left_sao_bo_offset;
    reg [5:0]  top_left_sao_type;
    reg [5:0]  top_left_sao_eo_class;
    reg [74:0] top_left_sao_eo_offset;
    reg [14:0] top_left_sao_band_pos;
    reg [59:0] top_left_sao_bo_offset;
    reg [5:0]  top_sao_type      [0:CTU_COLS-1];
    reg [5:0]  top_sao_eo_class  [0:CTU_COLS-1];
    reg [74:0] top_sao_eo_offset [0:CTU_COLS-1];
    reg [14:0] top_sao_band_pos  [0:CTU_COLS-1];
    reg [59:0] top_sao_bo_offset [0:CTU_COLS-1];
    integer    sao_lat_i;

    wire [5:0]  dump_eff_sao_type = sao_enable ? out_sao_type  : 6'd0;
    wire [5:0]  dump_eff_eo_class = sao_enable ? out_eo_class  : 6'd0;
    wire [74:0] dump_eff_eo_off   = sao_enable ? out_eo_offset : 75'd0;
    wire [14:0] dump_eff_band_pos = sao_enable ? out_band_pos  : 15'd0;
    wire [59:0] dump_eff_bo_off   = sao_enable ? out_bo_offset : 60'd0;

    //=========================================================================
    // SAO Stats Interface (Single-Pass 3-Plane Parallel Y+Cb+Cr + G-24/G-25)
    //=========================================================================
    wire        stats_ctu_done;
    assign sao_stats_done = stats_ctu_done;
    wire        stats_rec_rd_valid;
    wire [5:0]  stats_rec_rd_x, stats_rec_rd_y;
    wire [1:0]  stats_rec_rd_comp;
    reg  [9:0]  stats_rec_resp_data;
    wire        stats_org_rd_valid;
    wire [5:0]  stats_org_rd_x, stats_org_rd_y;
    wire [1:0]  stats_org_rd_comp;
    reg  [9:0]  stats_org_resp_data;
    wire [9:0]  luma_rd_q, cb_rd_q, cr_rd_q;
    wire [9:0]  orig_y_rd_q, orig_u_rd_q, orig_v_rd_q;

    sao_stats #(
        .SINGLE_PASS_CAUSAL_SYNC(0),
        .PARALLEL_YCBCR_MODE(1),
        .FULL_FRAME_EO_EN(1)
    ) u_sao_stats (
        .protect_map(protect_cur),
        .clk(clk), .rst_n(rst_n),
        .start            (filter_state == S_STATS && !stats_ctu_done),
        .done             (stats_ctu_done),
        .ctu_x            (cur_ctu_x),
        .ctu_y            (cur_ctu_y),
        .tile_start_x     (tile_start_x),.tile_start_y(tile_start_y),
        .tile_end_x       (tile_end_x),.tile_end_y(tile_end_y),
        .frame_width_px   (frame_width_px),
        .frame_height_px  (filter_y_end),
        .ctu_qp           (bank_ctu_qp[proc_bank]),
        .rec_rd_valid     (stats_rec_rd_valid),
        .rec_rd_x         (stats_rec_rd_x),
        .rec_rd_y         (stats_rec_rd_y),
        .rec_rd_comp      (stats_rec_rd_comp),
        .rec_resp_data    (stats_rec_resp_data),
        .org_rd_valid     (stats_org_rd_valid),
        .org_rd_x         (stats_org_rd_x),
        .org_rd_y         (stats_org_rd_y),
        .org_rd_comp      (stats_org_rd_comp),
        .org_resp_data    (stats_org_resp_data),
        .rec_cb_resp_data (cb_rd_q),
        .rec_cr_resp_data (cr_rd_q),
        .org_u_resp_data  (orig_u_rd_q),
        .org_v_resp_data  (orig_v_rd_q),
        .left_sao_valid   (!col_start),
        .left_sao_type    (left_sao_type),
        .left_eo_class    (left_sao_eo_class),
        .left_eo_offset   (left_sao_eo_offset),
        .left_band_pos    (left_sao_band_pos),
        .left_bo_offset   (left_sao_bo_offset),
        .top_sao_valid    (!row_start),
        .top_sao_type     (top_sao_type[cur_ctu_x]),
        .top_eo_class     (top_sao_eo_class[cur_ctu_x]),
        .top_eo_offset    (top_sao_eo_offset[cur_ctu_x]),
        .top_band_pos     (top_sao_band_pos[cur_ctu_x]),
        .top_bo_offset    (top_sao_bo_offset[cur_ctu_x]),
        .sao_type         (out_sao_type),
        .eo_class         (out_eo_class),
        .eo_offset        (out_eo_offset),
        .band_pos         (out_band_pos),
        .bo_offset        (out_bo_offset),
        .sao_merge_left   (out_sao_merge_left),
        .sao_merge_up     (out_sao_merge_up)
    );

    //=========================================================================
    // G-25 Row-Major Post-DB Neighbor EO Strip Engine (S_NBR_EO)
    //=========================================================================
    wire [11:0] cur_ctu_px_x  = {6'd0, cur_ctu_x} << 6;
    wire [11:0] cur_ctu_px_y  = {6'd0, cur_ctu_y} << 6;
    wire [11:0] cur_rem_w_y   = (eff_pic_w > cur_ctu_px_x) ? (eff_pic_w - cur_ctu_px_x) : 12'd64;
    wire [11:0] cur_rem_h_y   = (eff_pic_h > cur_ctu_px_y) ? (eff_pic_h - cur_ctu_px_y) : 12'd64;
    wire [6:0]  cur_ctu_w_y   = (cur_rem_w_y >= 12'd64) ? 7'd64 : cur_rem_w_y[6:0];
    wire [6:0]  cur_ctu_h_y   = (cur_rem_h_y >= 12'd64) ? 7'd64 : cur_rem_h_y[6:0];
    wire [5:0]  cur_ctu_w_c   = cur_ctu_w_y[6:1];
    wire [5:0]  cur_ctu_h_c   = cur_ctu_h_y[6:1];
    wire        has_right_ctu = ({1'b0, cur_ctu_x} + 7'd1 < tile_end_x);
    wire        cur_last_col  = !has_right_ctu;
    wire        cur_last_row  = row_end;

    wire        nbr_tl_en     = sao_enable && (!col_start) && (!row_start);
    wire        nbr_top_en    = sao_enable && (!row_start);
    wire        nbr_left_en   = sao_enable && (!col_start);

    wire [8:0]  neo_task_mask = {
        nbr_left_en && (left_sao_type[5:4] == 2'd1),
        nbr_left_en && (left_sao_type[3:2] == 2'd1),
        nbr_left_en && (left_sao_type[1:0] == 2'd1),
        nbr_top_en  && (top_sao_type[cur_ctu_x][5:4] == 2'd1),
        nbr_top_en  && (top_sao_type[cur_ctu_x][3:2] == 2'd1),
        nbr_top_en  && (top_sao_type[cur_ctu_x][1:0] == 2'd1),
        nbr_tl_en   && (top_left_sao_type[5:4] == 2'd1),
        nbr_tl_en   && (top_left_sao_type[3:2] == 2'd1),
        nbr_tl_en   && (top_left_sao_type[1:0] == 2'd1)
    };
    wire        any_nbr_eo = |neo_task_mask;

    function automatic [3:0] neo_find_next;
        input [8:0] mask;
        input [3:0] start_tid;
        integer k;
        reg found;
        begin
            neo_find_next = 4'd9;
            found = 1'b0;
            for (k = 0; k < 9; k = k + 1) begin
                if (!found && (k >= start_tid) && mask[k]) begin
                    neo_find_next = k[3:0];
                    found = 1'b1;
                end
            end
        end
    endfunction

    function automatic [5:0] neo_task_xmin;
        input [3:0] tid;
        begin
            case (tid)
                4'd0: neo_task_xmin = 6'd59;
                4'd1, 4'd2: neo_task_xmin = 6'd27;
                4'd3, 4'd4, 4'd5: neo_task_xmin = 6'd0;
                4'd6: neo_task_xmin = 6'd59;
                default: neo_task_xmin = 6'd27;
            endcase
        end
    endfunction

    function automatic [5:0] neo_task_ymin;
        input [3:0] tid;
        begin
            case (tid)
                4'd0, 4'd3: neo_task_ymin = 6'd60;
                4'd1, 4'd2, 4'd4, 4'd5: neo_task_ymin = 6'd30;
                default: neo_task_ymin = 6'd0;
            endcase
        end
    endfunction

    reg        neo_issue_active;
    reg [3:0]  neo_tid;
    reg [5:0]  neo_x, neo_y;

    wire [1:0] neo_reg  = (neo_tid < 4'd3) ? 2'd0 : ((neo_tid < 4'd6) ? 2'd1 : 2'd2);
    wire [1:0] neo_comp = (neo_tid == 4'd0 || neo_tid == 4'd3 || neo_tid == 4'd6) ? 2'd0 :
                          (neo_tid == 4'd1 || neo_tid == 4'd4 || neo_tid == 4'd7) ? 2'd1 : 2'd2;

    wire [6:0] top_xmax_y_w  = cur_last_col ? (cur_ctu_w_y - 7'd1) : 7'd58;
    wire [5:0] top_xmax_c_w  = cur_last_col ? (cur_ctu_w_c - 6'd1) : 6'd26;
    wire [6:0] left_ymax_y_w = cur_last_row ? (cur_ctu_h_y - 7'd1) : 7'd59;
    wire [5:0] left_ymax_c_w = cur_last_row ? (cur_ctu_h_c - 6'd1) : 6'd29;

    wire [5:0] neo_xmin = neo_task_xmin(neo_tid);
    wire [5:0] neo_ymin = neo_task_ymin(neo_tid);
    wire [5:0] neo_xmax = (neo_reg == 2'd0) ? ((neo_comp == 2'd0) ? 6'd63 : 6'd31) :
                          (neo_reg == 2'd1) ? ((neo_comp == 2'd0) ? top_xmax_y_w[5:0] : top_xmax_c_w) :
                                              ((neo_comp == 2'd0) ? 6'd63 : 6'd31);
    wire [5:0] neo_ymax = (neo_reg == 2'd0) ? ((neo_comp == 2'd0) ? 6'd63 : 6'd31) :
                          (neo_reg == 2'd1) ? ((neo_comp == 2'd0) ? 6'd63 : 6'd31) :
                                              ((neo_comp == 2'd0) ? left_ymax_y_w[5:0] : left_ymax_c_w);

    wire [5:0] neo_ec_vec = (neo_reg == 2'd0) ? top_left_sao_eo_class :
                            (neo_reg == 2'd1) ? top_sao_eo_class[cur_ctu_x] : left_sao_eo_class;
    wire [74:0] neo_eo_vec_all = (neo_reg == 2'd0) ? top_left_sao_eo_offset :
                                 (neo_reg == 2'd1) ? top_sao_eo_offset[cur_ctu_x] : left_sao_eo_offset;
    wire [1:0]  neo_ec     = (neo_comp == 2'd0) ? neo_ec_vec[1:0] :
                             (neo_comp == 2'd1) ? neo_ec_vec[3:2] : neo_ec_vec[5:4];
    wire [24:0] neo_eo_off = (neo_comp == 2'd0) ? neo_eo_vec_all[24:0] :
                             (neo_comp == 2'd1) ? neo_eo_vec_all[49:25] : neo_eo_vec_all[74:50];

    reg signed [7:0] neo_dx0, neo_dy0, neo_dx1, neo_dy1;
    always @(*) begin
        case (neo_ec)
            2'd0: begin neo_dx0 = -8'sd1; neo_dy0 =  8'sd0; neo_dx1 =  8'sd1; neo_dy1 =  8'sd0; end
            2'd1: begin neo_dx0 =  8'sd0; neo_dy0 = -8'sd1; neo_dx1 =  8'sd0; neo_dy1 =  8'sd1; end
            2'd2: begin neo_dx0 = -8'sd1; neo_dy0 = -8'sd1; neo_dx1 =  8'sd1; neo_dy1 =  8'sd1; end
            2'd3: begin neo_dx0 =  8'sd1; neo_dy0 = -8'sd1; neo_dx1 = -8'sd1; neo_dy1 =  8'sd1; end
        endcase
    end

    wire [5:0] neo_tgt_cx = (neo_reg == 2'd1) ? cur_ctu_x : (cur_ctu_x - 6'd1);
    wire [5:0] neo_tgt_cy = (neo_reg == 2'd2) ? cur_ctu_y : (cur_ctu_y - 6'd1);
    wire [11:0] neo_abs_x = (neo_comp == 2'd0) ? (({6'd0, neo_tgt_cx} << 6) + {6'd0, neo_x})
                                               : (({6'd0, neo_tgt_cx} << 5) + {6'd0, neo_x});
    wire [11:0] neo_abs_y = (neo_comp == 2'd0) ? (({6'd0, neo_tgt_cy} << 6) + {6'd0, neo_y})
                                               : (({6'd0, neo_tgt_cy} << 5) + {6'd0, neo_y});

    wire signed [7:0] neo_tx_a = $signed({2'b00, neo_x}) + neo_dx0;
    wire signed [7:0] neo_ty_a = $signed({2'b00, neo_y}) + neo_dy0;
    wire signed [7:0] neo_tx_b = $signed({2'b00, neo_x}) + neo_dx1;
    wire signed [7:0] neo_ty_b = $signed({2'b00, neo_y}) + neo_dy1;

    reg [9:0]  neo_c_buf_pix;
    reg [9:0]  neo_n0_buf_pix, neo_n1_buf_pix;
    reg        neo_tap0_ram, neo_tap1_ram;
    reg [5:0]  neo_tap0_rx, neo_tap0_ry, neo_tap1_rx, neo_tap1_ry;
    reg        neo_tap0_oob, neo_tap1_oob;

    always @(*) begin : neo_tap_resolve_blk
        reg [11:0] pw_c, ph_c, top_base;
        reg signed [12:0] abx, aby;
        reg [5:0]  cx0, cy0;
        reg [2:0]  ylast;
        reg signed [7:0] maxc;
        integer ti;
        reg signed [7:0] ttx, tty;
        reg        oob, fram;
        reg [5:0]  rx, ry;
        reg [9:0]  bval;

        pw_c     = (neo_comp == 2'd0) ? filter_x_end : (filter_x_end >> 1);
        ph_c     = (neo_comp == 2'd0) ? filter_y_end : (filter_y_end >> 1);
        top_base = (neo_comp == 2'd0) ? ({6'd0, cur_ctu_x} << 6) : ({6'd0, cur_ctu_x} << 5);
        cx0      = (neo_comp == 2'd0) ? 6'd58 : 6'd26;
        cy0      = (neo_comp == 2'd0) ? 6'd59 : 6'd29;
        ylast    = (neo_comp == 2'd0) ? 3'd4  : 3'd2;
        maxc     = (neo_comp == 2'd0) ? 8'sd64 : 8'sd32;

        // Center pixel always lives in pre-SAO neighbor registers
        if (neo_reg == 2'd0) begin
            if (neo_comp == 2'd0)      neo_c_buf_pix = corner_buf_luma[neo_y - cy0][neo_x - cx0];
            else if (neo_comp == 2'd1) neo_c_buf_pix = corner_buf_cb  [neo_y - cy0][neo_x - cx0];
            else                       neo_c_buf_pix = corner_buf_cr  [neo_y - cy0][neo_x - cx0];
        end else if (neo_reg == 2'd1) begin
            if (neo_comp == 2'd0)      neo_c_buf_pix = line_buf_luma[line_y_addr(neo_y - cy0,top_base + {6'd0, neo_x})];
            else if (neo_comp == 2'd1) neo_c_buf_pix = line_buf_cb[line_c_addr(neo_y - cy0,top_base + {6'd0, neo_x})];
            else                       neo_c_buf_pix = line_buf_cr[line_c_addr(neo_y - cy0,top_base + {6'd0, neo_x})];
        end else begin
            if (neo_comp == 2'd0)      neo_c_buf_pix = col_buf_luma[col_y_addr(proc_bank,neo_y,neo_x - cx0)];
            else if (neo_comp == 2'd1) neo_c_buf_pix = col_buf_cb[col_c_addr(proc_bank,neo_y,neo_x - cx0)];
            else                       neo_c_buf_pix = col_buf_cr[col_c_addr(proc_bank,neo_y,neo_x - cx0)];
        end

        neo_n0_buf_pix = 10'd0; neo_tap0_ram = 1'b0; neo_tap0_rx = 6'd0; neo_tap0_ry = 6'd0; neo_tap0_oob = 1'b0;
        neo_n1_buf_pix = 10'd0; neo_tap1_ram = 1'b0; neo_tap1_rx = 6'd0; neo_tap1_ry = 6'd0; neo_tap1_oob = 1'b0;

        for (ti = 0; ti < 2; ti = ti + 1) begin
            ttx  = (ti == 0) ? neo_tx_a : neo_tx_b;
            tty  = (ti == 0) ? neo_ty_a : neo_ty_b;
            abx  = $signed({1'b0, (neo_comp == 2'd0) ? ({6'd0, neo_tgt_cx} << 6) : ({6'd0, neo_tgt_cx} << 5)}) + $signed({{5{ttx[7]}}, ttx});
            aby  = $signed({1'b0, (neo_comp == 2'd0) ? ({6'd0, neo_tgt_cy} << 6) : ({6'd0, neo_tgt_cy} << 5)}) + $signed({{5{tty[7]}}, tty});
            oob  = (abx < $signed({1'b0,(neo_comp==0 ? filter_x_min : filter_x_min>>1)})) || (aby < $signed({1'b0,(neo_comp==0 ? filter_y_min : filter_y_min>>1)})) || (abx >= $signed({1'b0, pw_c})) || (aby >= $signed({1'b0, ph_c}));
            fram = 1'b0;
            rx   = 6'd0;
            ry   = 6'd0;
            bval = 10'd0;

            if (!oob) begin
                if (neo_reg == 2'd0) begin // TL
                    if (ttx == maxc && tty == maxc) begin
                        fram = 1'b1; rx = 6'd0; ry = 6'd0;
                    end else if (ttx == maxc) begin
                        if (neo_comp == 2'd0)      bval = line_buf_luma[line_y_addr(tty[5:0] - cy0,top_base)];
                        else if (neo_comp == 2'd1) bval = line_buf_cb[line_c_addr(tty[5:0] - cy0,top_base)];
                        else                       bval = line_buf_cr[line_c_addr(tty[5:0] - cy0,top_base)];
                    end else if (tty == maxc) begin
                        if (neo_comp == 2'd0)      bval = col_buf_luma[col_y_addr(proc_bank,0,ttx[5:0] - cx0)];
                        else if (neo_comp == 2'd1) bval = col_buf_cb[col_c_addr(proc_bank,0,ttx[5:0] - cx0)];
                        else                       bval = col_buf_cr[col_c_addr(proc_bank,0,ttx[5:0] - cx0)];
                    end else begin
                        if (neo_comp == 2'd0)      bval = corner_buf_luma[tty[5:0] - cy0][ttx[5:0] - cx0];
                        else if (neo_comp == 2'd1) bval = corner_buf_cb  [tty[5:0] - cy0][ttx[5:0] - cx0];
                        else                       bval = corner_buf_cr  [tty[5:0] - cy0][ttx[5:0] - cx0];
                    end
                end else if (neo_reg == 2'd1) begin // TOP
                    if (ttx < 8'sd0) begin
                        if (tty == maxc) begin
                            if (neo_comp == 2'd0)      bval = col_buf_luma[col_y_addr(proc_bank,0,5)];
                            else if (neo_comp == 2'd1) bval = col_buf_cb[col_c_addr(proc_bank,0,5)];
                            else                       bval = col_buf_cr[col_c_addr(proc_bank,0,5)];
                        end else begin
                            if (neo_comp == 2'd0)      bval = corner_buf_luma[tty[5:0] - cy0][5];
                            else if (neo_comp == 2'd1) bval = corner_buf_cb  [tty[5:0] - cy0][5];
                            else                       bval = corner_buf_cr  [tty[5:0] - cy0][5];
                        end
                    end else if (tty == maxc) begin
                        fram = 1'b1; rx = ttx[5:0]; ry = 6'd0;
                    end else begin
                        if (neo_comp == 2'd0)      bval = line_buf_luma[line_y_addr(tty[5:0] - cy0,top_base + {6'd0, ttx[5:0]})];
                        else if (neo_comp == 2'd1) bval = line_buf_cb[line_c_addr(tty[5:0] - cy0,top_base + {6'd0, ttx[5:0]})];
                        else                       bval = line_buf_cr[line_c_addr(tty[5:0] - cy0,top_base + {6'd0, ttx[5:0]})];
                    end
                end else begin // LEFT
                    if (tty < 8'sd0) begin
                        if (ttx == maxc) begin
                            if (neo_comp == 2'd0)      bval = line_buf_luma[line_y_addr(ylast,top_base)];
                            else if (neo_comp == 2'd1) bval = line_buf_cb[line_c_addr(ylast,top_base)];
                            else                       bval = line_buf_cr[line_c_addr(ylast,top_base)];
                        end else begin
                            if (neo_comp == 2'd0)      bval = corner_buf_luma[ylast][ttx[5:0] - cx0];
                            else if (neo_comp == 2'd1) bval = corner_buf_cb  [ylast][ttx[5:0] - cx0];
                            else                       bval = corner_buf_cr  [ylast][ttx[5:0] - cx0];
                        end
                    end else if (ttx == maxc) begin
                        fram = 1'b1; rx = 6'd0; ry = tty[5:0];
                    end else begin
                        if (neo_comp == 2'd0)      bval = col_buf_luma[col_y_addr(proc_bank,tty[5:0],ttx[5:0] - cx0)];
                        else if (neo_comp == 2'd1) bval = col_buf_cb[col_c_addr(proc_bank,tty[5:0],ttx[5:0] - cx0)];
                        else                       bval = col_buf_cr[col_c_addr(proc_bank,tty[5:0],ttx[5:0] - cx0)];
                    end
                end
            end

            if (ti == 0) begin
                neo_n0_buf_pix = bval; neo_tap0_ram = fram; neo_tap0_rx = rx; neo_tap0_ry = ry; neo_tap0_oob = oob;
            end else begin
                neo_n1_buf_pix = bval; neo_tap1_ram = fram; neo_tap1_rx = rx; neo_tap1_ry = ry; neo_tap1_oob = oob;
            end
        end
    end

    wire [5:0] neo_ram_rd_x = neo_tap0_ram ? neo_tap0_rx : neo_tap1_rx;
    wire [5:0] neo_ram_rd_y = neo_tap0_ram ? neo_tap0_ry : neo_tap1_ry;
    wire       neo_px_end   = (neo_x == neo_xmax) && (neo_y == neo_ymax);
    wire [3:0] neo_next_tid = neo_find_next(neo_task_mask, neo_tid + 4'd1);
    wire       neo_is_last  = neo_px_end && (neo_next_tid == 4'd9);

    reg        n1_valid;
    reg        n1_last;
    reg [1:0]  n1_comp;
    reg [11:0] n1_abs_x, n1_abs_y;
    reg [9:0]  n1_c_pix, n1_n0_buf, n1_n1_buf;
    reg        n1_a_from_ram, n1_b_from_ram, n1_pic_bnd;
    reg [24:0] n1_eo_off;

    wire       neo_stall = (filter_state == S_NBR_EO) && n1_valid && !pre_out_ready;

    wire [9:0]        n1_ram_pix = (n1_comp == 2'd0) ? luma_rd_q : ((n1_comp == 2'd1) ? cb_rd_q : cr_rd_q);
    wire [9:0]        n1_n0      = n1_a_from_ram ? n1_ram_pix : n1_n0_buf;
    wire [9:0]        n1_n1      = n1_b_from_ram ? n1_ram_pix : n1_n1_buf;
    wire signed [1:0] n1_eo_s0   = (n1_c_pix > n1_n0) ? 2'sd1 : ((n1_c_pix < n1_n0) ? -2'sd1 : 2'sd0);
    wire signed [1:0] n1_eo_s1   = (n1_c_pix > n1_n1) ? 2'sd1 : ((n1_c_pix < n1_n1) ? -2'sd1 : 2'sd0);
    wire signed [2:0] n1_eo_idx  = $signed({n1_eo_s0[1], n1_eo_s0}) + $signed({n1_eo_s1[1], n1_eo_s1});
    wire [2:0]        n1_eo_cat  = n1_eo_idx[2:0] + 3'd2;

    reg signed [4:0]  n1_sel_off;
    reg signed [11:0] n1_sao_sum;
    reg [9:0]         n1_sao_pix;
    always @(*) begin
        n1_sel_off = 5'sd0;
        if (!n1_pic_bnd) begin
            case (n1_eo_cat)
                3'd0:    n1_sel_off = n1_eo_off[4:0];
                3'd1:    n1_sel_off = n1_eo_off[9:5];
                3'd3:    n1_sel_off = n1_eo_off[19:15];
                3'd4:    n1_sel_off = n1_eo_off[24:20];
                default: n1_sel_off = 5'sd0;
            endcase
        end
        n1_sao_sum = $signed({2'b00, n1_c_pix}) + $signed({{7{n1_sel_off[4]}}, n1_sel_off});
        if (n1_sao_sum < 12'sd0)
            n1_sao_pix = 10'd0;
        else if (n1_sao_sum > 12'sd1023)
            n1_sao_pix = 10'd1023;
        else
            n1_sao_pix = n1_sao_sum[9:0];
    end

    //=========================================================================
    // SRAM Read Multiplexer (Deblock / S_NBR_EO / SAO Stats / Streaming SAO+Dump)
    //=========================================================================
    reg [5:0] rd_x, rd_y;
    reg [1:0] rd_comp;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            db_pix_resp_valid_q <= 1'b0;
        else
            db_pix_resp_valid_q <= (filter_state == S_DB && db_pix_rd_valid && db_pix_rd_ready);
    end

    // db_pix_rd_ready pulses for 1 cycle when we accept the request
    always @(*) begin
        rd_x = 6'd0; rd_y = 6'd0; rd_comp = 2'd0;
        db_pix_rd_ready = 1'b0;

        case (filter_state)
            S_DB: begin
                rd_x = db_pix_rd_x; rd_y = db_pix_rd_y; rd_comp = db_pix_rd_comp;
                // Pillar 4: Pipelined 1-cycle SRAM read throughput (always ready in S_DB)
                db_pix_rd_ready = 1'b1;
            end
            S_NBR_EO: begin
                rd_x = neo_ram_rd_x; rd_y = neo_ram_rd_y; rd_comp = neo_comp;
            end
            S_STATS: begin
                rd_x = stats_rec_rd_x; rd_y = stats_rec_rd_y; rd_comp = stats_rec_rd_comp;
            end
            default: ;
        endcase
    end

    wire db_rd_from_corner = db_pix_rd_corner && (db_pix_rd_comp == 2'd0 ? (db_pix_rd_y >= 6'd60) : (db_pix_rd_y >= 6'd30));
    wire db_rd_from_col    = db_pix_rd_corner ? (db_pix_rd_comp == 2'd0 ? (db_pix_rd_y < 6'd60) : (db_pix_rd_y < 6'd30)) : db_pix_rd_is_vert;

    wire [2:0] db_rd_cx_y = db_pix_rd_x[5:0] - 6'd58;
    wire [2:0] db_rd_cx_c = db_pix_rd_x[4:0] - 5'd26;
    wire [2:0] db_rd_ry_y = db_pix_rd_y[5:0] - 6'd59;
    wire [1:0] db_rd_ry_c = db_pix_rd_y[4:0] - 5'd29;

    // Unified synchronous read addresses for Block RAM inference (S_DB / S_STATS / S_DUMP)
    wire [11:0] syn_luma_rd_addr = (filter_state == S_DUMP) ? d_rd_step[11:0] : {rd_y[5:0], rd_x[5:0]};
    wire [9:0]  syn_cb_rd_addr   = (filter_state == S_DUMP) ? d_rd_step[9:0]  : {rd_y[4:0], rd_x[4:0]};
    wire [9:0]  syn_cr_rd_addr   = (filter_state == S_DUMP) ? d_rd_step[9:0]  : {rd_y[4:0], rd_x[4:0]};

    reg [9:0] luma_rd_0_q, luma_rd_1_q;
    reg [9:0] cb_rd_0_q,   cb_rd_1_q;
    reg [9:0] cr_rd_0_q,   cr_rd_1_q;
    reg       proc_bank_rd_q;
    assign luma_rd_q = proc_bank_rd_q ? luma_rd_1_q : luma_rd_0_q;
    assign cb_rd_q   = proc_bank_rd_q ? cb_rd_1_q   : cb_rd_0_q;
    assign cr_rd_q   = proc_bank_rd_q ? cr_rd_1_q   : cr_rd_0_q;
    reg [1:0] rd_comp_q;
    reg [9:0] db_nbr_rd_q;
    reg       db_rd_neighbor_q;

    // SAO stats original pixel synchronous read registers
    reg [9:0] orig_y_rd_0_q, orig_y_rd_1_q;
    reg [9:0] orig_u_rd_0_q, orig_u_rd_1_q;
    reg [9:0] orig_v_rd_0_q, orig_v_rd_1_q;
    reg       proc_bank_orig_q;
    assign orig_y_rd_q = proc_bank_orig_q ? orig_y_rd_1_q : orig_y_rd_0_q;
    assign orig_u_rd_q = proc_bank_orig_q ? orig_u_rd_1_q : orig_u_rd_0_q;
    assign orig_v_rd_q = proc_bank_orig_q ? orig_v_rd_1_q : orig_v_rd_0_q;
    reg [1:0] stats_org_rd_comp_q;

    // Fused Streaming SAO+Dump Pipeline Registers (Stages 1..3)
    reg        p1_valid;
    reg [1:0]  p1_comp;
    reg [12:0] p1_step;

    reg [9:0] eo_rbuf0 [0:63];
    reg [9:0] eo_rbuf1 [0:63];
    reg [9:0] win_t0, win_t1;
    reg [9:0] win_m0, win_m1;
    reg [9:0] win_b0, win_b1;

    reg        s2_valid;
    reg        s2_last;
    reg [1:0]  s2_comp;
    reg [1:0]  s2_st;
    reg [9:0]  s2_c_pix;
    reg [9:0]  s2_n0;
    reg [9:0]  s2_n1;
    reg        s2_pic_bnd;
    reg [11:0] s2_abs_x;
    reg [11:0] s2_abs_y;

    reg        s3_valid;
    reg        s3_last;
    reg [1:0]  s3_comp;
    reg [9:0]  s3_pixel;
    reg [11:0] s3_abs_x;
    reg [11:0] s3_abs_y;

    wire       s3_in_bounds = (s3_comp == 2'd0)
        ? ((s3_abs_x < eff_pic_w) && (s3_abs_y < eff_pic_h))
        : ((s3_abs_x < (eff_pic_w >> 1)) && (s3_abs_y < (eff_pic_h >> 1)));

    wire dump_stall = (filter_state == S_DUMP) && s3_valid && s3_in_bounds && !pre_out_ready;

    // Synchronous reads for main pixel, deblock neighbors, and original pixels
    always @(posedge clk) begin
        db_rd_neighbor_q <= (filter_state == S_DB && db_pix_rd_neighbor);
        if (filter_state == S_DB && db_pix_rd_neighbor) begin
            if (db_rd_from_corner) begin
                case (db_pix_rd_comp)
                    2'd0: db_nbr_rd_q <= corner_buf_luma[db_rd_ry_y][db_rd_cx_y];
                    2'd1: db_nbr_rd_q <= corner_buf_cb  [db_rd_ry_c][db_rd_cx_c];
                    2'd2: db_nbr_rd_q <= corner_buf_cr  [db_rd_ry_c][db_rd_cx_c];
                    default: db_nbr_rd_q <= 10'd0;
                endcase
            end else if (db_rd_from_col) begin
                case (db_pix_rd_comp)
                    2'd0: db_nbr_rd_q <= col_buf_luma[col_y_addr(proc_bank,db_pix_rd_y[5:0],db_rd_cx_y)];
                    2'd1: db_nbr_rd_q <= col_buf_cb[col_c_addr(proc_bank,db_pix_rd_y[4:0],db_rd_cx_c)];
                    2'd2: db_nbr_rd_q <= col_buf_cr[col_c_addr(proc_bank,db_pix_rd_y[4:0],db_rd_cx_c)];
                    default: db_nbr_rd_q <= 10'd0;
                endcase
            end else begin
                case (db_pix_rd_comp)
                    2'd0: db_nbr_rd_q <= line_buf_luma[line_y_addr(db_rd_ry_y,({7'd0, cur_ctu_x} << 6) + {1'b0, db_pix_rd_x[5:0]})];
                    2'd1: db_nbr_rd_q <= line_buf_cb[line_c_addr(db_rd_ry_c,({6'd0, cur_ctu_x} << 5) + {1'b0, db_pix_rd_x[4:0]})];
                    2'd2: db_nbr_rd_q <= line_buf_cr[line_c_addr(db_rd_ry_c,({6'd0, cur_ctu_x} << 5) + {1'b0, db_pix_rd_x[4:0]})];
                    default: db_nbr_rd_q <= 10'd0;
                endcase
            end
        end

        if (!dump_stall && !neo_stall) begin
            luma_rd_0_q         <= luma_ram_0[syn_luma_rd_addr];
            luma_rd_1_q         <= luma_ram_1[syn_luma_rd_addr];
            cb_rd_0_q           <= cb_ram_0[syn_cb_rd_addr];
            cb_rd_1_q           <= cb_ram_1[syn_cb_rd_addr];
            cr_rd_0_q           <= cr_ram_0[syn_cr_rd_addr];
            cr_rd_1_q           <= cr_ram_1[syn_cr_rd_addr];
            proc_bank_rd_q      <= proc_bank;
            rd_comp_q           <= rd_comp;
        end

        // SAO stats original pixel read
        orig_y_rd_0_q       <= orig_y_ram_0[{stats_org_rd_y[5:0], stats_org_rd_x[5:0]}];
        orig_y_rd_1_q       <= orig_y_ram_1[{stats_org_rd_y[5:0], stats_org_rd_x[5:0]}];
        orig_u_rd_0_q       <= orig_u_ram_0[{stats_org_rd_y[4:0], stats_org_rd_x[4:0]}];
        orig_u_rd_1_q       <= orig_u_ram_1[{stats_org_rd_y[4:0], stats_org_rd_x[4:0]}];
        orig_v_rd_0_q       <= orig_v_ram_0[{stats_org_rd_y[4:0], stats_org_rd_x[4:0]}];
        orig_v_rd_1_q       <= orig_v_ram_1[{stats_org_rd_y[4:0], stats_org_rd_x[4:0]}];
        proc_bank_orig_q    <= proc_bank;
        stats_org_rd_comp_q <= stats_org_rd_comp;
    end

    always @(*) begin
        if (db_rd_neighbor_q) begin
            db_pix_resp_data    = db_nbr_rd_q;
            stats_rec_resp_data = luma_rd_q;
        end else if (rd_comp_q == 2'd0) begin
            db_pix_resp_data    = luma_rd_q;
            stats_rec_resp_data = luma_rd_q;
        end else if (rd_comp_q == 2'd1) begin
            db_pix_resp_data    = cb_rd_q;
            stats_rec_resp_data = cb_rd_q;
        end else begin
            db_pix_resp_data    = cr_rd_q;
            stats_rec_resp_data = cr_rd_q;
        end

        if (stats_org_rd_comp_q == 2'd0)
            stats_org_resp_data = orig_y_rd_q;
        else if (stats_org_rd_comp_q == 2'd1)
            stats_org_resp_data = orig_u_rd_q;
        else
            stats_org_resp_data = orig_v_rd_q;
    end

    //=========================================================================
    // Fused Streaming SAO (NONE / BO / EO) + CTU Dump Pipeline (S_DUMP)
    //=========================================================================
    wire [1:0] d_rd_st = sao_enable
                       ? ((d_rd_comp == 2'd0) ? out_sao_type[1:0] :
                          (d_rd_comp == 2'd1) ? out_sao_type[3:2] : out_sao_type[5:4])
                       : 2'd0;
    wire        d_rd_is_eo     = (d_rd_st == 2'd1);
    wire [12:0] d_rd_last_step = (d_rd_comp == 2'd0) ? (d_rd_is_eo ? 13'd4160 : 13'd4095)
                                                     : (d_rd_is_eo ? 13'd1056 : 13'd1023);

    wire [1:0]  p1_st = sao_enable
                      ? ((p1_comp == 2'd0) ? out_sao_type[1:0] :
                         (p1_comp == 2'd1) ? out_sao_type[3:2] : out_sao_type[5:4])
                      : 2'd0;
    wire        p1_is_eo  = (p1_st == 2'd1);
    wire [1:0]  p1_ec     = (p1_comp == 2'd0) ? out_eo_class[1:0] :
                            (p1_comp == 2'd1) ? out_eo_class[3:2] : out_eo_class[5:4];
    wire [9:0]  p1_pix    = (p1_comp == 2'd0) ? luma_rd_q :
                            (p1_comp == 2'd1) ? cb_rd_q   : cr_rd_q;
    wire [5:0]  p1_wx     = (p1_comp == 2'd0) ? p1_step[5:0] : {1'b0, p1_step[4:0]};
    wire [9:0]  p1_pix_in = (p1_step < ((p1_comp == 2'd0) ? 13'd4096 : 13'd1024)) ? p1_pix : 10'd0;

    wire [9:0]  p1_eo_win_t2 = eo_rbuf1[p1_wx];
    wire [9:0]  p1_eo_win_m2 = eo_rbuf0[p1_wx];
    wire [9:0]  p1_eo_win_b2 = p1_pix_in;

    wire        em_valid  = p1_valid && (!p1_is_eo || (p1_step >= ((p1_comp == 2'd0) ? 13'd65 : 13'd33)));
    wire [12:0] em_idx    = p1_is_eo ? (p1_step - ((p1_comp == 2'd0) ? 13'd65 : 13'd33)) : p1_step;
    wire [5:0]  em_x      = (p1_comp == 2'd0) ? em_idx[5:0]  : {1'b0, em_idx[4:0]};
    wire [5:0]  em_y      = (p1_comp == 2'd0) ? em_idx[11:6] : {1'b0, em_idx[9:5]};
    wire [5:0]  em_max_dim= (p1_comp == 2'd0) ? 6'd63 : 6'd31;
    wire        em_last   = em_valid && (p1_comp == 2'd2) && (em_idx[9:0] == 10'd1023);

    wire [11:0] em_abs_x  = (p1_comp == 2'd0) ? (({6'd0, cur_ctu_x} << 6) + {6'd0, em_x})
                                              : (({7'd0, cur_ctu_x} << 5) + {7'd0, em_x[4:0]});
    wire [11:0] em_abs_y  = (p1_comp == 2'd0) ? (({6'd0, cur_ctu_y} << 6) + {6'd0, em_y})
                                              : (({7'd0, cur_ctu_y} << 5) + {7'd0, em_y[4:0]});
    wire [11:0] em_min_pic_x = (p1_comp == 2'd0) ? filter_x_min : (filter_x_min>>1);
    wire [11:0] em_max_pic_x = (p1_comp == 2'd0) ? (filter_x_end - 12'd1) : ((filter_x_end >> 1) - 12'd1);
    wire [11:0] em_min_pic_y = (p1_comp == 2'd0) ? filter_y_min : (filter_y_min>>1);
    wire [11:0] em_max_pic_y = (p1_comp == 2'd0) ? (filter_y_end - 12'd1) : ((filter_y_end >> 1) - 12'd1);
    wire        em_eo_pic_bnd =
        (p1_ec == 2'd0 && (em_abs_x == em_min_pic_x || em_abs_x == em_max_pic_x)) ||
        (p1_ec == 2'd1 && (em_abs_y == em_min_pic_y || em_abs_y == em_max_pic_y)) ||
        ((p1_ec == 2'd2 || p1_ec == 2'd3) &&
         (em_abs_x == em_min_pic_x || em_abs_y == em_min_pic_y || em_abs_x == em_max_pic_x || em_abs_y == em_max_pic_y));

    wire [11:0] nbr_top_idx_y = ({6'd0, cur_ctu_x} << 6) + {6'd0, em_x};
    wire [10:0] nbr_top_idx_c = ({6'd0, cur_ctu_x} << 5) + {6'd0, em_x[4:0]};
    wire [9:0] nbr_left_y_m1 = (em_y == 6'd0) ? 10'd0 :
                               ((p1_comp == 2'd0) ? col_buf_luma[col_y_addr(proc_bank,em_y - 6'd1,5)] :
                                (p1_comp == 2'd1) ? col_buf_cb[col_c_addr(proc_bank,em_y[4:0] - 5'd1,5)] :
                                                    col_buf_cr[col_c_addr(proc_bank,em_y[4:0] - 5'd1,5)]);
    wire [9:0] nbr_left_y_0  = (p1_comp == 2'd0) ? col_buf_luma[col_y_addr(proc_bank,em_y,5)] :
                               (p1_comp == 2'd1) ? col_buf_cb[col_c_addr(proc_bank,em_y[4:0],5)] :
                                                   col_buf_cr[col_c_addr(proc_bank,em_y[4:0],5)];
    wire [9:0] nbr_left_y_p1 = (em_y >= em_max_dim) ? 10'd0 :
                               ((p1_comp == 2'd0) ? col_buf_luma[col_y_addr(proc_bank,em_y + 6'd1,5)] :
                                (p1_comp == 2'd1) ? col_buf_cb[col_c_addr(proc_bank,em_y[4:0] + 5'd1,5)] :
                                                    col_buf_cr[col_c_addr(proc_bank,em_y[4:0] + 5'd1,5)]);
    wire [9:0] nbr_top_x_m1  = (p1_comp == 2'd0) ? ((nbr_top_idx_y > 12'd0) ? line_buf_luma[line_y_addr(4,nbr_top_idx_y - 12'd1)] : 10'd0) :
                               (p1_comp == 2'd1) ? ((nbr_top_idx_c > 11'd0) ? line_buf_cb[line_c_addr(2,nbr_top_idx_c - 11'd1)]   : 10'd0) :
                                                   ((nbr_top_idx_c > 11'd0) ? line_buf_cr[line_c_addr(2,nbr_top_idx_c - 11'd1)]   : 10'd0);
    wire [9:0] nbr_top_x_0   = (p1_comp == 2'd0) ? line_buf_luma[line_y_addr(4,nbr_top_idx_y)] :
                               (p1_comp == 2'd1) ? line_buf_cb[line_c_addr(2,nbr_top_idx_c)]   :
                                                   line_buf_cr[line_c_addr(2,nbr_top_idx_c)];
    wire [9:0] nbr_top_x_p1  = (p1_comp == 2'd0) ? (((nbr_top_idx_y + 12'd1) < eff_pic_w)        ? line_buf_luma[line_y_addr(4,nbr_top_idx_y + 12'd1)] : 10'd0) :
                               (p1_comp == 2'd1) ? (((nbr_top_idx_c + 11'd1) < (eff_pic_w >> 1)) ? line_buf_cb[line_c_addr(2,nbr_top_idx_c + 11'd1)]   : 10'd0) :
                                                   (((nbr_top_idx_c + 11'd1) < (eff_pic_w >> 1)) ? line_buf_cr[line_c_addr(2,nbr_top_idx_c + 11'd1)]   : 10'd0);
    wire [9:0] nbr_tl_val    = (p1_comp == 2'd0) ? corner_buf_luma[4][5] :
                               (p1_comp == 2'd1) ? corner_buf_cb[2][5] :
                                                   corner_buf_cr[2][5];

    reg [9:0] em_n0_comb, em_n1_comb;
    always @(*) begin
        em_n0_comb = 10'd0;
        em_n1_comb = 10'd0;
        case (p1_ec)
            2'd0: begin // Horizontal: (x-1,y) and (x+1,y)
                em_n0_comb = (em_x > 6'd0) ? win_m0 : ((!col_start) ? nbr_left_y_0 : 10'd0);
                em_n1_comb = (em_x < em_max_dim) ? p1_eo_win_m2 : 10'd0;
            end
            2'd1: begin // Vertical: (x,y-1) and (x,y+1)
                em_n0_comb = (em_y > 6'd0) ? win_t1 : ((!row_start) ? nbr_top_x_0 : 10'd0);
                em_n1_comb = (em_y < em_max_dim) ? win_b1 : 10'd0;
            end
            2'd2: begin // 135 deg: (x-1,y-1) and (x+1,y+1)
                if (em_x > 6'd0 && em_y > 6'd0)
                    em_n0_comb = win_t0;
                else if (em_x == 6'd0 && em_y == 6'd0)
                    em_n0_comb = (!col_start && !row_start) ? nbr_tl_val : 10'd0;
                else if (em_x == 6'd0)
                    em_n0_comb = (!col_start) ? nbr_left_y_m1 : 10'd0;
                else
                    em_n0_comb = (!row_start) ? nbr_top_x_m1 : 10'd0;
                em_n1_comb = (em_x < em_max_dim && em_y < em_max_dim) ? p1_eo_win_b2 : 10'd0;
            end
            default: begin // 45 deg: (x+1,y-1) and (x-1,y+1)
                if (em_y > 6'd0 && em_x < em_max_dim)
                    em_n0_comb = p1_eo_win_t2;
                else if ((em_y == 6'd0) && (!row_start) && ((em_x < em_max_dim) || has_right_ctu))
                    em_n0_comb = nbr_top_x_p1;
                else
                    em_n0_comb = 10'd0;

                if (em_x > 6'd0 && em_y < em_max_dim)
                    em_n1_comb = win_b0;
                else if (em_x == 6'd0 && em_y < em_max_dim)
                    em_n1_comb = (!col_start) ? nbr_left_y_p1 : 10'd0;
                else
                    em_n1_comb = 10'd0;
            end
        endcase
    end

    // Stage 3 Combinational BO/EO Offset + Clip1 Logic
    wire [4:0]  s2_bo_bp = (s2_comp == 2'd0) ? out_band_pos[4:0] :
                           (s2_comp == 2'd1) ? out_band_pos[9:5] : out_band_pos[14:10];
    wire [19:0] s2_bo_off_vec = (s2_comp == 2'd0) ? out_bo_offset[19:0] :
                                (s2_comp == 2'd1) ? out_bo_offset[39:20] : out_bo_offset[59:40];
    wire [24:0] s2_eo_off_vec = (s2_comp == 2'd0) ? out_eo_offset[24:0] :
                                (s2_comp == 2'd1) ? out_eo_offset[49:25] : out_eo_offset[74:50];

    wire [4:0]        s2_band_diff = s2_c_pix[9:5] - s2_bo_bp;
    wire              s2_bo_match  = (s2_band_diff < 5'd4);
    wire signed [1:0] s2_eo_s0     = (s2_c_pix > s2_n0) ? 2'sd1 : ((s2_c_pix < s2_n0) ? -2'sd1 : 2'sd0);
    wire signed [1:0] s2_eo_s1     = (s2_c_pix > s2_n1) ? 2'sd1 : ((s2_c_pix < s2_n1) ? -2'sd1 : 2'sd0);
    wire signed [2:0] s2_eo_idx    = $signed({s2_eo_s0[1], s2_eo_s0}) + $signed({s2_eo_s1[1], s2_eo_s1});
    wire [2:0]        s2_eo_cat    = s2_eo_idx[2:0] + 3'd2;

    reg signed [4:0]  s2_sel_off;
    reg signed [11:0] s2_sao_sum;
    reg [9:0]         s2_sao_pix;
    always @(*) begin
        s2_sel_off = 5'sd0;
        if (s2_st == 2'd2) begin
            if (s2_bo_match) begin
                case (s2_band_diff[1:0])
                    2'd0: s2_sel_off = s2_bo_off_vec[4:0];
                    2'd1: s2_sel_off = s2_bo_off_vec[9:5];
                    2'd2: s2_sel_off = s2_bo_off_vec[14:10];
                    2'd3: s2_sel_off = s2_bo_off_vec[19:15];
                endcase
            end
        end else if ((s2_st == 2'd1) && !s2_pic_bnd) begin
            case (s2_eo_cat)
                3'd0:    s2_sel_off = s2_eo_off_vec[4:0];
                3'd1:    s2_sel_off = s2_eo_off_vec[9:5];
                3'd3:    s2_sel_off = s2_eo_off_vec[19:15];
                3'd4:    s2_sel_off = s2_eo_off_vec[24:20];
                default: s2_sel_off = 5'sd0;
            endcase
        end
        s2_sao_sum = $signed({2'b00, s2_c_pix}) + $signed({{7{s2_sel_off[4]}}, s2_sel_off});
        if (s2_sao_sum < 12'sd0)
            s2_sao_pix = 10'd0;
        else if (s2_sao_sum > 12'sd1023)
            s2_sao_pix = 10'd1023;
        else
            s2_sao_pix = s2_sao_sum[9:0];
    end

    integer eo_r_i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            d_rd_step   <= 13'd0;
            d_rd_comp   <= 2'd0;
            d_rd_active <= 1'b0;
            dump_ctu_x_q <= 0;
            dump_ctu_y_q <= 0;
            p1_valid    <= 1'b0;
            p1_comp     <= 2'd0;
            p1_step     <= 13'd0;
            win_t0 <= 10'd0; win_t1 <= 10'd0;
            win_m0 <= 10'd0; win_m1 <= 10'd0;
            win_b0 <= 10'd0; win_b1 <= 10'd0;
            for (eo_r_i = 0; eo_r_i < 64; eo_r_i = eo_r_i + 1) begin
                eo_rbuf0[eo_r_i] <= 10'd0;
                eo_rbuf1[eo_r_i] <= 10'd0;
            end
            s2_valid   <= 1'b0;
            s2_last    <= 1'b0;
            s2_comp    <= 2'd0;
            s2_st      <= 2'd0;
            s2_c_pix   <= 10'd0;
            s2_n0      <= 10'd0;
            s2_n1      <= 10'd0;
            s2_pic_bnd <= 1'b1;
            s2_abs_x   <= 12'd0;
            s2_abs_y   <= 12'd0;
            s3_valid   <= 1'b0;
            s3_last    <= 1'b0;
            s3_comp    <= 2'd0;
            s3_pixel   <= 10'd0;
            s3_abs_x   <= 12'd0;
            s3_abs_y   <= 12'd0;
        end else begin
            if (filter_state == S_DUMP) begin
                if (!dump_stall && !dump_wait_drain) begin
                    // Stage 0: Stream Y -> Cb -> Cr addresses (with 65/33-cyc prime for EO)
                    if (d_rd_active) begin
                        if (d_rd_step == d_rd_last_step) begin
                            d_rd_step <= 13'd0;
                            if (d_rd_comp == 2'd2)
                                d_rd_active <= 1'b0;
                            else
                                d_rd_comp <= d_rd_comp + 2'd1;
                        end else begin
                            d_rd_step <= d_rd_step + 13'd1;
                        end
                    end

                    // Stage 1: Capture BRAM read return & update 2-row EO sliding window
                    p1_valid <= d_rd_active;
                    p1_comp  <= d_rd_comp;
                    p1_step  <= d_rd_step;
                    if (p1_valid && p1_is_eo) begin
                        win_t0 <= win_t1; win_t1 <= eo_rbuf1[p1_wx];
                        win_m0 <= win_m1; win_m1 <= eo_rbuf0[p1_wx];
                        win_b0 <= win_b1; win_b1 <= p1_pix_in;
                        eo_rbuf1[p1_wx] <= eo_rbuf0[p1_wx];
                        eo_rbuf0[p1_wx] <= p1_pix_in;
                    end

                    // Stage 2: Capture center pixel & neighbors
                    s2_valid   <= em_valid;
                    s2_last    <= em_last;
                    s2_comp    <= p1_comp;
                    s2_st      <= p1_st;
                    s2_c_pix   <= p1_is_eo ? win_m1 : p1_pix;
                    s2_n0      <= p1_is_eo ? em_n0_comb : p1_pix;
                    s2_n1      <= p1_is_eo ? em_n1_comb : p1_pix;
                    s2_pic_bnd <= p1_is_eo ? em_eo_pic_bnd : 1'b1;
                    s2_abs_x   <= em_abs_x;
                    s2_abs_y   <= em_abs_y;

                    // Stage 3: Registered SAO filtered pixel -> pre_out_valid
                    s3_valid <= s2_valid;
                    s3_last  <= s2_last;
                    s3_comp  <= s2_comp;
                    s3_pixel <= protect_cur[owner8(s2_comp,s2_abs_x[5:0],s2_abs_y[5:0])] ? s2_c_pix : s2_sao_pix;
                    s3_abs_x <= s2_abs_x;
                    s3_abs_y <= s2_abs_y;
                end else if (dump_wait_drain) begin
                    s3_valid <= 1'b0;
                end
            end else begin
                // Pre-arm Stage 0 immediately upon S_DB/S_STATS -> S_DUMP entry
                if ((filter_state == S_STATS && stats_ctu_done) ||
                    (filter_state == S_DB && db_ctu_done && !sao_enable)) begin
                    d_rd_active  <= 1'b1;
                    d_rd_comp    <= 2'd0;
                    d_rd_step    <= 13'd0;
                    dump_ctu_x_q <= cur_ctu_x;
                    dump_ctu_y_q <= cur_ctu_y;
                end else begin
                    d_rd_active  <= 1'b0;
                    d_rd_comp    <= 2'd0;
                    d_rd_step    <= 13'd0;
                end
                p1_valid <= 1'b0;
                s2_valid <= 1'b0;
                s3_valid <= 1'b0;
            end
        end
    end

    //=========================================================================
    // Unified SRAM Write Ports (2-Bank Ping-Pong: Fill Bank + Proc Bank)
    //=========================================================================
    // Capture final post-deblock (pre-SAO) boundary pixels during S_DUMP (6 cols x=58..63 Y / 26..31 C, 5 Y / 3 C rows)
    wire p1_in_active_dump = (p1_comp == 2'd0) ? (p1_step < 13'd4096) : (p1_step < 13'd1024);

    // Bank 0 pixel BRAMs
    always @(posedge clk) begin
        if (fill_accept && !fill_bank) begin
            case (in_comp)
                2'd0: luma_ram_0[{in_y[5:0], in_x[5:0]}] <= in_pixel;
                2'd1: cb_ram_0  [{in_y[4:0], in_x[4:0]}] <= in_pixel;
                2'd2: cr_ram_0  [{in_y[4:0], in_x[4:0]}] <= in_pixel;
                default: ;
            endcase
        end else if ((filter_state != S_FILL) && !proc_bank && db_pix_wr_valid && db_pix_wr_ready && !db_pix_wr_neighbor) begin
            case (db_pix_wr_comp)
                2'd0: luma_ram_0[{db_pix_wr_y[5:0], db_pix_wr_x[5:0]}] <= db_pix_wr_data;
                2'd1: cb_ram_0  [{db_pix_wr_y[4:0], db_pix_wr_x[4:0]}] <= db_pix_wr_data;
                2'd2: cr_ram_0  [{db_pix_wr_y[4:0], db_pix_wr_x[4:0]}] <= db_pix_wr_data;
                default: ;
            endcase
        end
    end

    // Bank 1 pixel BRAMs
    always @(posedge clk) begin
        if (fill_accept && fill_bank) begin
            case (in_comp)
                2'd0: luma_ram_1[{in_y[5:0], in_x[5:0]}] <= in_pixel;
                2'd1: cb_ram_1  [{in_y[4:0], in_x[4:0]}] <= in_pixel;
                2'd2: cr_ram_1  [{in_y[4:0], in_x[4:0]}] <= in_pixel;
                default: ;
            endcase
        end else if ((filter_state != S_FILL) && proc_bank && db_pix_wr_valid && db_pix_wr_ready && !db_pix_wr_neighbor) begin
            case (db_pix_wr_comp)
                2'd0: luma_ram_1[{db_pix_wr_y[5:0], db_pix_wr_x[5:0]}] <= db_pix_wr_data;
                2'd1: cb_ram_1  [{db_pix_wr_y[4:0], db_pix_wr_x[4:0]}] <= db_pix_wr_data;
                2'd2: cr_ram_1  [{db_pix_wr_y[4:0], db_pix_wr_x[4:0]}] <= db_pix_wr_data;
                default: ;
            endcase
        end
    end

    // Deblock modifies the active strips. S_DUMP streams pre-SAO pixels
    // into the next CTU's strips on accepted steps only, including stalls.
    wire dumping = filter_state==S_DUMP;
    wire db_border = db_pix_wr_valid && db_pix_wr_ready && db_pix_wr_neighbor;
    wire dump_border = filter_state==S_DUMP && p1_valid && p1_in_active_dump &&
                       !dump_stall && !dump_wait_drain;
    wire [1:0] border_plane = dumping ? p1_comp : db_pix_wr_comp;
    wire [9:0] border_data = dumping ? p1_pix : db_pix_wr_data;
    wire is_y_border = border_plane == 0;
    wire [5:0] border_x = dumping ? p1_wx : db_pix_wr_x;
    wire [5:0] border_y = dumping ?
        (is_y_border ? p1_step[11:6] : {1'b0,p1_step[9:5]}) : db_pix_wr_y;
    wire [2:0] border_col = border_x - (is_y_border ? 6'd58 : 6'd26);
    wire [2:0] border_row = border_y - (is_y_border ? 6'd59 : 6'd29);
    wire in_bottom = border_y >= (is_y_border ? 6'd59 : 6'd29);
    wire in_right = border_x >= (is_y_border ? 6'd58 : 6'd26);
    wire db_to_corner = db_pix_wr_corner && border_y >= (is_y_border ? 6'd60 : 6'd30);
    wire col_write = (dump_border && in_right) ||
        (db_border && (db_pix_wr_corner ? !db_to_corner : db_pix_wr_is_vert));
    wire line_write = (dump_border && in_bottom) ||
        (db_border && !db_pix_wr_corner &&
            (!db_pix_wr_is_vert || (in_bottom && cur_ctu_x!=0)));
    wire corner_write = (dump_border && in_right && in_bottom) || (db_border && db_to_corner);
    wire [5:0] line_ctu_x = cur_ctu_x - (!dumping && db_pix_wr_is_vert ? 6'd1 : 6'd0);
    wire [LINE_Y_BITS+2:0] line_y_wr = line_y_addr(border_row,{line_ctu_x,border_x});
    wire [LINE_C_BITS+1:0] line_c_wr = line_c_addr(border_row[1:0],{line_ctu_x,border_x[4:0]});
    wire [9:0] col_y_wr = col_y_addr(proc_bank ^ dumping,border_y,border_col);
    wire [8:0] col_c_wr = col_c_addr(proc_bank ^ dumping,border_y[4:0],border_col);

    always @(posedge clk) begin
        if (col_write && border_plane==0) col_buf_luma[col_y_wr] <= border_data;
        if (col_write && border_plane==1) col_buf_cb[col_c_wr] <= border_data;
        if (col_write && border_plane==2) col_buf_cr[col_c_wr] <= border_data;
        if (line_write && border_plane==0) line_buf_luma[line_y_wr] <= border_data;
        if (line_write && border_plane==1) line_buf_cb[line_c_wr] <= border_data;
        if (line_write && border_plane==2) line_buf_cr[line_c_wr] <= border_data;

        if (corner_write) begin
            case (border_plane)
                2'd0: corner_buf_luma[border_row][border_col] <=
                    dumping ? line_buf_luma[line_y_wr] : db_pix_wr_data;
                2'd1: corner_buf_cb[border_row[1:0]][border_col] <=
                    dumping ? line_buf_cb[line_c_wr] : db_pix_wr_data;
                2'd2: corner_buf_cr[border_row[1:0]][border_col] <=
                    dumping ? line_buf_cr[line_c_wr] : db_pix_wr_data;
                default: ;
            endcase
        end
    end

    //=========================================================================
    // Main FSM & 2-Slot Output Skid Buffer
    //=========================================================================
    // Fill and dump advance on different handshakes.
    tile_cursor #(.COLS(CTU_COLS),.ROWS((FRAME_HEIGHT+63)/64)) u_fill_grid(
        .clk(clk),.rst_n(rst_n),.clear(1'b0),.advance(ctu_recon_done),
        .xheads(xheads),.yheads(yheads),.x(fill_ctu_x),.y(fill_ctu_y));
    tile_cursor #(.COLS(CTU_COLS),.ROWS((FRAME_HEIGHT+63)/64)) u_filter_grid(
        .clk(clk),.rst_n(rst_n),.clear(1'b0),
        .advance(filter_state==S_DUMP && dump_wait_drain && dump_last_drained),
        .xheads(xheads),.yheads(yheads),.x(cur_ctu_x),.y(cur_ctu_y),
        .tile_start_x(tile_start_x),.tile_start_y(tile_start_y),.tile_end_x(tile_end_x),.tile_end_y(tile_end_y));
    assign dump_last_drained = (!out_valid_r && !skid_valid_r);
    wire pre_out_push      = pre_out_valid && pre_out_ready;
    wire out_pop           = out_valid_r && out_ready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            filter_state           <= S_FILL;
            fill_bank              <= 1'b0;
            proc_bank              <= 1'b0;
            bank_full              <= 2'b00;
            bank_ctu_addr[0]       <= 0;
            bank_ctu_addr[1]       <= 0;
            bank_ctu_qp[0]         <= 6'd0;
            bank_ctu_qp[1]         <= 6'd0;
            pixel_count            <= 13'd0;
            dump_wait_drain        <= 1'b0;
            out_valid_r            <= 1'b0;
            out_pixel_r            <= 10'd0;
            out_comp_r             <= 2'd0;
            out_abs_x_r            <= 12'd0;
            out_abs_y_r            <= 12'd0;
            skid_valid_r           <= 1'b0;
            skid_pixel_r           <= 10'd0;
            skid_comp_r            <= 2'd0;
            skid_abs_x_r           <= 12'd0;
            skid_abs_y_r           <= 12'd0;
            left_sao_type          <= 6'd0;
            left_sao_eo_class      <= 6'd0;
            left_sao_eo_offset     <= 75'd0;
            left_sao_band_pos      <= 15'd0;
            left_sao_bo_offset     <= 60'd0;
            top_left_sao_type      <= 6'd0;
            top_left_sao_eo_class  <= 6'd0;
            top_left_sao_eo_offset <= 75'd0;
            top_left_sao_band_pos  <= 15'd0;
            top_left_sao_bo_offset <= 60'd0;
            for (sao_lat_i = 0; sao_lat_i < CTU_COLS; sao_lat_i = sao_lat_i + 1) begin
                top_sao_type[sao_lat_i]      <= 6'd0;
                top_sao_eo_class[sao_lat_i]  <= 6'd0;
                top_sao_eo_offset[sao_lat_i] <= 75'd0;
                top_sao_band_pos[sao_lat_i]  <= 15'd0;
                top_sao_bo_offset[sao_lat_i] <= 60'd0;
            end
            neo_issue_active <= 1'b0;
            neo_tid          <= 4'd0;
            neo_x            <= 6'd0;
            neo_y            <= 6'd0;
            n1_valid         <= 1'b0;
            n1_last          <= 1'b0;
            n1_comp          <= 2'd0;
            n1_abs_x         <= 12'd0;
            n1_abs_y         <= 12'd0;
            n1_c_pix         <= 10'd0;
            n1_n0_buf        <= 10'd0;
            n1_n1_buf        <= 10'd0;
            n1_a_from_ram    <= 1'b0;
            n1_b_from_ram    <= 1'b0;
            n1_pic_bnd       <= 1'b1;
            n1_eo_off        <= 25'd0;
        end else begin
            // 2-slot output skid buffer (breaks combinational forward & backpressure paths)
            if (!out_valid_r) begin
                if (pre_out_push) begin
                    out_valid_r <= 1'b1;
                    out_pixel_r <= pre_out_pixel;
                    out_comp_r  <= pre_out_comp;
                    out_abs_x_r <= pre_out_abs_x;
                    out_abs_y_r <= pre_out_abs_y;
                end
            end else if (out_pop) begin
                if (skid_valid_r) begin
                    out_valid_r  <= 1'b1;
                    out_pixel_r  <= skid_pixel_r;
                    out_comp_r   <= skid_comp_r;
                    out_abs_x_r  <= skid_abs_x_r;
                    out_abs_y_r  <= skid_abs_y_r;
                    skid_valid_r <= 1'b0;
                end else if (pre_out_push) begin
                    out_valid_r <= 1'b1;
                    out_pixel_r <= pre_out_pixel;
                    out_comp_r  <= pre_out_comp;
                    out_abs_x_r <= pre_out_abs_x;
                    out_abs_y_r <= pre_out_abs_y;
                end else begin
                    out_valid_r <= 1'b0;
                end
            end else if (pre_out_push) begin
                skid_valid_r <= 1'b1;
                skid_pixel_r <= pre_out_pixel;
                skid_comp_r  <= pre_out_comp;
                skid_abs_x_r <= pre_out_abs_x;
                skid_abs_y_r <= pre_out_abs_y;
            end

            // Independent Ping-Pong Fill Engine (runs concurrently with S_DB..S_DUMP)
            if (fill_accept) begin
                if (ctu_recon_done) begin
                    pixel_count              <= 13'd0;
                    bank_full[fill_bank]     <= 1'b1;
                    bank_ctu_addr[fill_bank] <= ctu_addr;
                    bank_ctu_qp[fill_bank]   <= ctu_qp;
                    fill_bank                <= ~fill_bank;
                end else begin
                    pixel_count <= pixel_count + 13'd1;
                end
            end

            case (filter_state)
                S_FILL: begin
                    if (bank_full[proc_bank]) begin
                        filter_state <= S_DB;
                        // synthesis translate_off
`ifndef QUIET_SIM
                        $display("Time=%0t: [INLOOP_FILTERS] CTU (%0d,%0d) Reconstructed. Starting Deblocking Filter...", $time, cur_ctu_x, cur_ctu_y);
`endif
                        // synthesis translate_on
                    end
                end
                S_DB: if (db_ctu_done) begin
                    if (any_nbr_eo) begin : enter_nbr_eo
                        reg [3:0] first_tid;
                        first_tid        = neo_find_next(neo_task_mask, 4'd0);
                        neo_tid          <= first_tid;
                        neo_x            <= neo_task_xmin(first_tid);
                        neo_y            <= neo_task_ymin(first_tid);
                        neo_issue_active <= 1'b1;
                        n1_valid         <= 1'b0;
                        n1_last          <= 1'b0;
                        filter_state     <= S_NBR_EO;
                    end else if (sao_enable) begin
                        // synthesis translate_off
`ifndef QUIET_SIM
                        $display("Time=%0t: [INLOOP_FILTERS] Deblock complete. Starting SAO stats (sao_enable=1)...", $time);
`endif
                        // synthesis translate_on
                        filter_state <= S_STATS;
                    end else begin
                        // synthesis translate_off
`ifndef QUIET_SIM
                        $display("Time=%0t: [INLOOP_FILTERS] Deblock complete. Bypassing SAO (sao_enable=0)...", $time);
`endif
                        // synthesis translate_on
                        filter_state <= S_DUMP;
                    end
                end
                S_NBR_EO: begin
                    if (!neo_stall) begin
                        n1_valid <= neo_issue_active;
                        if (neo_issue_active) begin
                            n1_last       <= neo_is_last;
                            n1_comp       <= neo_comp;
                            n1_abs_x      <= neo_abs_x;
                            n1_abs_y      <= neo_abs_y;
                            n1_c_pix      <= neo_c_buf_pix;
                            n1_n0_buf     <= neo_n0_buf_pix;
                            n1_n1_buf     <= neo_n1_buf_pix;
                            n1_a_from_ram <= neo_tap0_ram;
                            n1_b_from_ram <= neo_tap1_ram;
                            n1_pic_bnd    <= neo_tap0_oob || neo_tap1_oob;
                            n1_eo_off     <= neo_protected ? 25'd0 : neo_eo_off;

                            if (!neo_px_end) begin
                                if (neo_x < neo_xmax) begin
                                    neo_x <= neo_x + 6'd1;
                                end else begin
                                    neo_x <= neo_xmin;
                                    neo_y <= neo_y + 6'd1;
                                end
                            end else if (neo_next_tid < 4'd9) begin
                                neo_tid <= neo_next_tid;
                                neo_x   <= neo_task_xmin(neo_next_tid);
                                neo_y   <= neo_task_ymin(neo_next_tid);
                            end else begin
                                neo_issue_active <= 1'b0;
                            end
                        end

                        if (n1_valid && n1_last) begin
                            n1_valid <= 1'b0;
                            n1_last  <= 1'b0;
                            // synthesis translate_off
`ifndef QUIET_SIM
                            $display("Time=%0t: [INLOOP_FILTERS] Neighbor EO complete. Starting SAO stats (sao_enable=1)...", $time);
`endif
                            // synthesis translate_on
                            filter_state <= S_STATS;
                        end
                    end
                end
                S_STATS: if (stats_ctu_done) begin
                    // synthesis translate_off
`ifndef QUIET_SIM
                    $display("Time=%0t: [INLOOP_FILTERS] SAO Stats complete. Starting fused SAO+Dump (6144 pixels)...", $time);
`endif
                    // synthesis translate_on
                    filter_state <= S_DUMP;
                end
                S_DUMP: begin
                    if (!dump_wait_drain) begin
                        if (s3_valid && s3_last && (!s3_in_bounds || pre_out_ready)) begin
                            dump_wait_drain <= 1'b1;
                        end
                    end else if (dump_last_drained) begin
                        dump_wait_drain              <= 1'b0;
                        filter_state                 <= S_FILL;
                        bank_full[proc_bank]         <= 1'b0;
                        proc_bank                    <= ~proc_bank;
                        top_sao_type[cur_ctu_x]      <= dump_eff_sao_type;
                        top_sao_eo_class[cur_ctu_x]  <= dump_eff_eo_class;
                        top_sao_eo_offset[cur_ctu_x] <= dump_eff_eo_off;
                        top_sao_band_pos[cur_ctu_x]  <= dump_eff_band_pos;
                        top_sao_bo_offset[cur_ctu_x] <= dump_eff_bo_off;
                        if (cur_last_col) begin
                            left_sao_type          <= 6'd0;
                            left_sao_eo_class      <= 6'd0;
                            left_sao_eo_offset     <= 75'd0;
                            left_sao_band_pos      <= 15'd0;
                            left_sao_bo_offset     <= 60'd0;
                            top_left_sao_type      <= 6'd0;
                            top_left_sao_eo_class  <= 6'd0;
                            top_left_sao_eo_offset <= 75'd0;
                            top_left_sao_band_pos  <= 15'd0;
                            top_left_sao_bo_offset <= 60'd0;
                        end else begin
                            left_sao_type          <= dump_eff_sao_type;
                            left_sao_eo_class      <= dump_eff_eo_class;
                            left_sao_eo_offset     <= dump_eff_eo_off;
                            left_sao_band_pos      <= dump_eff_band_pos;
                            left_sao_bo_offset     <= dump_eff_bo_off;
                            top_left_sao_type      <= top_sao_type[cur_ctu_x];
                            top_left_sao_eo_class  <= top_sao_eo_class[cur_ctu_x];
                            top_left_sao_eo_offset <= top_sao_eo_offset[cur_ctu_x];
                            top_left_sao_band_pos  <= top_sao_band_pos[cur_ctu_x];
                            top_left_sao_bo_offset <= top_sao_bo_offset[cur_ctu_x];
                        end
                        // synthesis translate_off
`ifndef QUIET_SIM
                        $display("Time=%0t: [INLOOP_FILTERS] Dump complete for CTU (%0d,%0d).", $time, cur_ctu_x, cur_ctu_y);
`endif
                        // synthesis translate_on
                    end
                end
            endcase
        end
    end

    //=========================================================================
    // Dump and Neighbor Write Logic — output pixels from SRAMs / Filters to DPB
    //=========================================================================
    // Absolute frame coordinates for neighbor writes during deblock
    wire db_wr_is_top_ctu = db_pix_wr_corner ? 
                            (db_pix_wr_y >= (db_pix_wr_comp == 2'd0 ? 6'd60 : 6'd30)) :
                            (!db_pix_wr_is_vert);
    wire db_wr_is_left_ctu = db_pix_wr_corner ? 
                             1'b1 :
                             db_pix_wr_is_vert;

    integer px,py;
    always @(posedge clk) begin
        if(map_update_valid && !map_update_cbf_only)
            for(py=0;py<8;py=py+1)
                for(px=0;px<8;px=px+1)
                    if(map_mask[py*32+px*2])
                        protect_map[fill_bank][py*8+px]<=map_protected===1'b1;
        if(filter_state==S_DUMP && dump_wait_drain && dump_last_drained) begin
            protect_top[cur_ctu_x]<=protect_cur[63:56];
            protect_corner<=protect_top[cur_ctu_x][7];
            for(py=0;py<8;py=py+1) protect_left[py]<=protect_cur[py*8+7];
        end
    end

    wire [5:0] db_owner=owner8(db_pix_wr_comp,db_pix_wr_x,db_pix_wr_y);
    wire [5:0] neo_owner=owner8(neo_comp,neo_x,neo_y);
    assign db_protected = !db_pix_wr_neighbor ? protect_cur[db_owner] :
        db_wr_is_top_ctu && db_wr_is_left_ctu ? protect_corner :
        db_wr_is_top_ctu ? protect_top[cur_ctu_x][db_owner[2:0]] : protect_left[db_owner[5:3]];
    assign db_pix_wr_valid=db_pix_wr_raw && !db_protected;
    assign neo_protected = neo_reg==0 ? protect_corner :
        neo_reg==1 ? protect_top[cur_ctu_x][neo_owner[2:0]] : protect_left[neo_owner[5:3]];

    wire [11:0] db_nbr_ctu_x = (db_wr_is_left_ctu && !col_start) ? ({6'd0, cur_ctu_x} - 12'd1) : {6'd0, cur_ctu_x};
    wire [11:0] db_nbr_ctu_y = (db_wr_is_top_ctu  && !row_start) ? ({6'd0, cur_ctu_y} - 12'd1) : {6'd0, cur_ctu_y};
    wire [11:0] db_nbr_abs_x = (db_pix_wr_comp == 2'd0) ?
                               ((db_nbr_ctu_x << 6) + {6'd0, db_pix_wr_x[5:0]}) :
                               ((db_nbr_ctu_x << 5) + {7'd0, db_pix_wr_x[4:0]});
    wire [11:0] db_nbr_abs_y = (db_pix_wr_comp == 2'd0) ?
                               ((db_nbr_ctu_y << 6) + {6'd0, db_pix_wr_y[5:0]}) :
                               ((db_nbr_ctu_y << 5) + {7'd0, db_pix_wr_y[4:0]});

    // Apply neighbor CTU BO on DPB-bound post-DB neighbor writes (while col/line/corner SRAMs remain pre-SAO)
    wire [5:0]  db_nbr_sao_type_w = (db_wr_is_top_ctu && db_wr_is_left_ctu) ? top_left_sao_type :
                                    db_wr_is_top_ctu                        ? top_sao_type[cur_ctu_x] :
                                    db_wr_is_left_ctu                       ? left_sao_type : 6'd0;
    wire [14:0] db_nbr_band_pos_w = (db_wr_is_top_ctu && db_wr_is_left_ctu) ? top_left_sao_band_pos :
                                    db_wr_is_top_ctu                        ? top_sao_band_pos[cur_ctu_x] :
                                    db_wr_is_left_ctu                       ? left_sao_band_pos : 15'd0;
    wire [59:0] db_nbr_bo_off_w   = (db_wr_is_top_ctu && db_wr_is_left_ctu) ? top_left_sao_bo_offset :
                                    db_wr_is_top_ctu                        ? top_sao_bo_offset[cur_ctu_x] :
                                    db_wr_is_left_ctu                       ? left_sao_bo_offset : 60'd0;

    wire [1:0]  db_nbr_comp_type  = (db_pix_wr_comp == 2'd0) ? db_nbr_sao_type_w[1:0] :
                                    (db_pix_wr_comp == 2'd1) ? db_nbr_sao_type_w[3:2] : db_nbr_sao_type_w[5:4];
    wire [4:0]  db_nbr_comp_bp    = (db_pix_wr_comp == 2'd0) ? db_nbr_band_pos_w[4:0] :
                                    (db_pix_wr_comp == 2'd1) ? db_nbr_band_pos_w[9:5] : db_nbr_band_pos_w[14:10];
    wire [19:0] db_nbr_comp_bo    = (db_pix_wr_comp == 2'd0) ? db_nbr_bo_off_w[19:0] :
                                    (db_pix_wr_comp == 2'd1) ? db_nbr_bo_off_w[39:20] : db_nbr_bo_off_w[59:40];

    wire [4:0]  db_nbr_band_diff  = db_pix_wr_data[9:5] - db_nbr_comp_bp;
    wire        db_nbr_bo_match   = sao_enable && (db_nbr_comp_type == 2'd2) && (db_nbr_band_diff < 5'd4);
    reg signed [4:0]  db_nbr_sel_off;
    reg signed [11:0] db_nbr_sao_sum;
    reg [9:0]         db_nbr_sao_pixel;

    always @(*) begin
        case (db_nbr_band_diff[1:0])
            2'd0: db_nbr_sel_off = db_nbr_comp_bo[4:0];
            2'd1: db_nbr_sel_off = db_nbr_comp_bo[9:5];
            2'd2: db_nbr_sel_off = db_nbr_comp_bo[14:10];
            2'd3: db_nbr_sel_off = db_nbr_comp_bo[19:15];
        endcase
        if (db_nbr_bo_match) begin
            db_nbr_sao_sum = $signed({2'b00, db_pix_wr_data}) + $signed({{7{db_nbr_sel_off[4]}}, db_nbr_sel_off});
            if (db_nbr_sao_sum < 12'sd0)
                db_nbr_sao_pixel = 10'd0;
            else if (db_nbr_sao_sum > 12'sd1023)
                db_nbr_sao_pixel = 10'd1023;
            else
                db_nbr_sao_pixel = db_nbr_sao_sum[9:0];
        end else begin
            db_nbr_sao_sum   = $signed({2'b00, db_pix_wr_data});
            db_nbr_sao_pixel = db_pix_wr_data;
        end
    end

    assign db_nbr_in_bounds = (db_pix_wr_comp == 2'd0)
        ? ((db_nbr_abs_x < eff_pic_w) && (db_nbr_abs_y < eff_pic_h))
        : ((db_nbr_abs_x < (eff_pic_w >> 1)) && (db_nbr_abs_y < (eff_pic_h >> 1)));

    // G-25: Defer neighbor EO pixel emission during S_DB to row-major S_NBR_EO
    assign db_nbr_emit = db_nbr_in_bounds && !(sao_enable && (db_nbr_comp_type == 2'd1));

    always @(*) begin
        pre_out_valid = 1'b0;
        pre_out_comp  = 2'd0;
        pre_out_pixel = 10'd0;
        pre_out_abs_x = 12'd0;
        pre_out_abs_y = 12'd0;

        if (filter_state == S_DB && db_pix_wr_valid && db_pix_wr_neighbor) begin
            pre_out_valid = db_nbr_emit;
            pre_out_comp  = db_pix_wr_comp;
            pre_out_pixel = db_nbr_sao_pixel;
            pre_out_abs_x = db_nbr_abs_x;
            pre_out_abs_y = db_nbr_abs_y;
        end else if (filter_state == S_NBR_EO && n1_valid) begin
            pre_out_valid = 1'b1;
            pre_out_comp  = n1_comp;
            pre_out_pixel = n1_sao_pix;
            pre_out_abs_x = n1_abs_x;
            pre_out_abs_y = n1_abs_y;
        end else if (s3_valid) begin
            pre_out_valid = s3_in_bounds;
            pre_out_comp  = s3_comp;
            pre_out_pixel = s3_pixel;
            pre_out_abs_x = s3_abs_x;
            pre_out_abs_y = s3_abs_y;
        end else if (filter_state == S_DUMP) begin
            pre_out_abs_x = ({12'd0, cur_ctu_x} << 6);
            pre_out_abs_y = ({12'd0, cur_ctu_y} << 6);
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            inloop_ctu_done <= 1'b0;
        end else begin
            inloop_ctu_done <= 1'b0;
            if ((filter_state == S_DUMP) && dump_wait_drain && dump_last_drained) begin
                inloop_ctu_done <= 1'b1;
            end
        end
    end

    // synthesis translate_off
`ifndef QUIET_SIM
    always @(posedge clk)
        if (rst_n && inloop_ctu_done)
            $display("INFO [inloop_filters] CTU (%0d,%0d) done t=%0t", cur_ctu_x, cur_ctu_y, $time);
`endif
    // synthesis translate_on

endmodule

// One motion tuple per committed PU. A CTU has 256 cells and at most
// 256 nonempty PUs. CBF and QP updates do not allocate new tuples.
// The deblocker supplies the cell addresses one clock before S_BS_REQ.
// Only the two borders must be available in parallel at CTU retirement.
module deblock_motion_store (
    input wire clk, rst_n,
    input wire fill_bank, proc_bank, fill_done, release_bank,
    input wire wr,
    input wire [255:0] mask,
    input wire [72:0] motion,
    input wire [7:0] p_idx, q_idx,
    output wire [72:0] p_motion, q_motion,
    output wire [16*73-1:0] right_col, bottom_row
);
    // The fill engine changes banks only on fill_done. An independent
    // validity bitmap allows partial CTUs and reuse without clearing RAM.
    reg [7:0] next_id;
    (* ram_style="distributed" *) reg [72:0] records [0:511];
    always @(posedge clk) begin
        if (!rst_n || fill_done) next_id <= 0;
        else if (wr) next_id <= next_id + 1'b1;
        if (wr) records[{fill_bank,next_id}] <= motion;
    end

    wire [7:0] p_id [0:1], q_id [0:1];
    wire [255:0] available [0:1];
    genvar bank,cell_no,edge_no;
    generate for (bank=0;bank<2;bank=bank+1) begin : banks
        reg [255:0] valid;
        reg [7:0] owner [0:255];
        wire write_bank = wr && fill_bank==bank;
        always @(posedge clk) begin
            if (!rst_n || (release_bank && proc_bank==bank)) valid <= 0;
            else if (write_bank) valid <= valid | mask;
        end
        assign available[bank] = valid;
        for (cell_no=0;cell_no<256;cell_no=cell_no+1) begin : cells
            always @(posedge clk)
                if (write_bank && mask[cell_no]) owner[cell_no] <= next_id;
        end
        assign p_id[bank] = owner[p_idx];
        assign q_id[bank] = owner[q_idx];
    end endgenerate

    reg [8:0] p_addr, q_addr;
    reg p_valid, q_valid;
    always @(posedge clk) begin
        p_addr <= {proc_bank,p_id[proc_bank]};
        q_addr <= {proc_bank,q_id[proc_bank]};
        p_valid <= available[proc_bank][p_idx];
        q_valid <= available[proc_bank][q_idx];
    end
    assign p_motion = p_valid ? records[p_addr] : 73'd0;
    assign q_motion = q_valid ? records[q_addr] : 73'd0;

    generate for (edge_no=0;edge_no<16;edge_no=edge_no+1) begin : borders
        localparam integer R = 16*edge_no+15;
        localparam integer B = 240+edge_no;
        reg [72:0] right [0:1], bottom [0:1];
        always @(posedge clk) begin
            if (wr && mask[R]) right[fill_bank] <= motion;
            if (wr && mask[B]) bottom[fill_bank] <= motion;
        end
        assign right_col[73*edge_no +: 73] = available[proc_bank][R] ? right[proc_bank] : 73'd0;
        assign bottom_row[73*edge_no +: 73] = available[proc_bank][B] ? bottom[proc_bank] : 73'd0;
    end endgenerate

    // synthesis translate_off
    reg full;
    always @(posedge clk) begin
        if (!rst_n || fill_done) full <= 1'b0;
        else if (wr && &next_id) full <= 1'b1;
        if (rst_n && wr && full) $fatal(1,"More than 256 motion updates in one CTU");
        if (rst_n && wr && release_bank && fill_bank==proc_bank)
            $fatal(1,"Motion bank released while still being filled");
    end
    // synthesis translate_on
endmodule

// Uniform spacing starts tile i at floor(i * extent / count). Evaluate
// the boundary test incrementally during sequence startup. No divider.
module tile_axis #(parameter EXTENT=2)(
    input wire clk,rst_n,start,input wire [7:0] minus1,
    output reg [63:0] heads
);
    reg [6:0] at;
    reg [7:0] count,remainder;
    wire [8:0] sum={1'b0,remainder}+count;
    always @(posedge clk) begin
        if(!rst_n || start) begin
            heads<=64'd1; at<=1;
            count<=minus1+1'b1; remainder<=minus1;
        end else if(at<EXTENT) begin
            heads[at[5:0]]<=sum>=EXTENT;
            remainder<=sum>=EXTENT ? sum-EXTENT : sum;
            at<=at+1'b1;
        end
    end
endmodule

// Independent cursors consume the same uniform grid at source replay,
// reconstruction, filtering and delayed arithmetic coding rates.
module tile_cursor #(parameter COLS=2,ROWS=2)(
    input wire clk,rst_n,clear,advance,
    input wire [63:0] xheads,yheads,
    output reg [5:0] x,y,
    output reg [5:0] tile_start_x,tile_start_y,
    output wire [6:0] tile_end_x,tile_end_y,
    output wire tile_last,
    output wire [11:0] next_rs
);
    wire end_col=(x==COLS-1) || (xheads[x+6'd1]===1'b1);
    wire end_row=(y==ROWS-1) || (yheads[y+6'd1]===1'b1);
    assign tile_last=end_col && end_row;
    wire [5:0] nx=!end_col ? x+1'b1 : !end_row ? tile_start_x :
                         x==COLS-1 ? 0 : x+1'b1;
    wire [5:0] ny=!end_col ? y : !end_row ? y+1'b1 : x!=COLS-1 ?
                         tile_start_y : y==ROWS-1 ? 0 : y+1'b1;
    assign next_rs=ny*COLS+nx;
    function automatic [6:0] end_of_tile;
        input [5:0] pos;
        input [63:0] heads;
        input integer extent;
        integer k;
        begin
            end_of_tile=extent;
            for(k=63;k>0;k=k-1)
                if(k<extent && k>pos && heads[k]===1'b1) end_of_tile=k;
        end
    endfunction
    assign tile_end_x=end_of_tile(x,xheads,COLS);
    assign tile_end_y=end_of_tile(y,yheads,ROWS);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin x<=0;y<=0;tile_start_x<=0;tile_start_y<=0; end
        else if(clear) begin x<=0;y<=0;tile_start_x<=0;tile_start_y<=0; end
        else if(advance) begin
            x<=nx; y<=ny;
            if(tile_last) begin tile_start_x<=nx;tile_start_y<=ny; end
        end
    end
endmodule
