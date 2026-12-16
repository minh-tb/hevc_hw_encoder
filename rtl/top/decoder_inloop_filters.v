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
    parameter FRAME_HEIGHT = `DEFAULT_FRAME_HEIGHT,
    parameter PIXEL_WIDTH = 10
)(
    input  wire         clk,
    input  wire [1:0] depth_code,
    input wire monochrome,
    input wire [1:0] chroma_format,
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
    input  wire [PIXEL_WIDTH-1:0]   in_pixel,
    input  wire [5:0]   in_x,
    input  wire [5:0]   in_y,
    input  wire [1:0]   in_comp,

    // Original pixel input (for SAO stats RDO)
    input  wire         orig_in_valid,
    input  wire [PIXEL_WIDTH-1:0]   orig_in_y,
    input  wire [PIXEL_WIDTH-1:0]   orig_in_u,
    input  wire [PIXEL_WIDTH-1:0]   orig_in_v,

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

    // optional rectangular PU map update (X/Z-safe)
    input  wire         map_update_rect_en,
    input  wire [4:0]   map_update_w_4x4,
    input  wire [4:0]   map_update_h_4x4,
    input  wire         map_update_no_tu_ver,
    input  wire         map_update_no_tu_hor,

    // Output to DPB (Frame Store)
    output wire         out_valid,
    input  wire         out_ready,    // backpressure from frame_store
    output wire [PIXEL_WIDTH-1:0]   out_pixel,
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
    output wire         inloop_ready,

    // runtime resolution & sequence clear (X/Z/0-safe)
    input  wire [5:0]   active_ctu_cols,
    input  wire [5:0]   active_ctu_rows,
    input  wire         seq_clear
);
    wire mono = (monochrome === 1'b1);
    localparam integer C_BITS = PIXEL_WIDTH > 10 ? 6 : 5;
    localparam C_RAM_STYLE = PIXEL_WIDTH > 10 ? "ultra" : "block";
    wire full_x = (chroma_format === 2'd3);
    wire full_y = (chroma_format[1] === 1'b1);
    wire [6:0] c_width = full_x ? 7'd64 : 7'd32;
    wire [5:0] c_max_x = full_x ? 6'd63 : 6'd31;
    wire [5:0] c_max_y = full_y ? 6'd63 : 6'd31;
    wire [12:0] c_samples = full_x ? 13'd4096 : full_y ? 13'd2048 : 13'd1024;
    // Store the six rightmost columns and three bottom rows. The
    // outer five columns and two rows are finalized by neighbor EO.
    wire [5:0] c_col_start = c_max_x - 6'd5;
    wire [5:0] c_row_start = c_max_y - 6'd2;

    function automatic [2*C_BITS-1:0] c_address;
        input [5:0] y, x;
        begin
            c_address = {y[C_BITS-1:0],x[C_BITS-1:0]};
        end
    endfunction
    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;
    wire signed [PIXEL_WIDTH+1:0] max_pel = (1 << sample_depth) - 1'b1;


    //=========================================================================
    // FSM
    //=========================================================================
    localparam [2:0]
        S_FILL     = 3'd0,
        S_DB       = 3'd1,
        S_STATS    = 3'd2,
        S_NBR_EO   = 3'd3,
        S_DUMP     = 3'd4,
        S_LOAD_TOP = 3'd5,
        S_SAVE_TOP = 3'd6;

    reg [2:0] filter_state;
    reg [6:0] top_load_cnt;
    reg [3:0] top_save_cnt;
    reg       fill_bank;
    reg       proc_bank;
    reg [1:0] bank_full;
    reg [`CTU_ADDR_WIDTH-1:0] bank_ctu_addr [0:1];
    reg [5:0] bank_ctu_qp [0:1];

    assign inloop_ready = !bank_full[fill_bank];

    //=========================================================================
    // SRAM Buffers — 2-bank CTU Ping-Pong reconstructed pixels (Block RAM)
    //=========================================================================
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [PIXEL_WIDTH-1:0] luma_ram_0 [0:4095]; // 64x64 bank 0
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [PIXEL_WIDTH-1:0] luma_ram_1 [0:4095]; // 64x64 bank 1
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] cb_ram_0 [0:(1<<(2*C_BITS))-1]; // 32x32 bank 0
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] cb_ram_1 [0:(1<<(2*C_BITS))-1]; // 32x32 bank 1
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] cr_ram_0 [0:(1<<(2*C_BITS))-1]; // 32x32 bank 0
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] cr_ram_1 [0:(1<<(2*C_BITS))-1]; // 32x32 bank 1

    // Original pixel SRAMs (2-bank CTU Ping-Pong for SAO stats)
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [PIXEL_WIDTH-1:0] orig_y_ram_0 [0:4095];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [PIXEL_WIDTH-1:0] orig_y_ram_1 [0:4095];
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] orig_u_ram_0 [0:(1<<(2*C_BITS))-1];
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] orig_u_ram_1 [0:(1<<(2*C_BITS))-1];
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] orig_v_ram_0 [0:(1<<(2*C_BITS))-1];
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] orig_v_ram_1 [0:(1<<(2*C_BITS))-1];

    localparam integer CTU_COLS   = (FRAME_WIDTH + `CTU_SIZE - 1) >> `CTU_SIZE_LOG2;
    localparam integer LINE_BUF_W_Y = CTU_COLS * 64;
    localparam integer LINE_BUF_W_C = CTU_COLS << C_BITS;

    //=========================================================================
    // Cross-CTU Line Buffers (Backing Single-Port BRAMs + 1-CTU Active Cache)
    // and Column Buffers
    //=========================================================================
    localparam integer LINE_Y_BITS = $clog2(LINE_BUF_W_Y);
    localparam integer LINE_C_BITS = $clog2(LINE_BUF_W_C);
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_y_r0  [0:LINE_BUF_W_Y-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_y_r1  [0:LINE_BUF_W_Y-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_y_r2  [0:LINE_BUF_W_Y-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_y_r3  [0:LINE_BUF_W_Y-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_y_r4  [0:LINE_BUF_W_Y-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_cb_r0 [0:LINE_BUF_W_C-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_cb_r1 [0:LINE_BUF_W_C-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_cb_r2 [0:LINE_BUF_W_C-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_cr_r0 [0:LINE_BUF_W_C-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_cr_r1 [0:LINE_BUF_W_C-1];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] line_buf_cr_r2 [0:LINE_BUF_W_C-1];

    // 1-CTU local strip cache (constant size, <= 3 read ports + 1 write port)
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_y0  [0:63];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_y1  [0:63];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_y2  [0:63];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_y3  [0:63];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_y4  [0:63];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_cb0 [0:(1<<C_BITS)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_cb1 [0:(1<<C_BITS)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_cb2 [0:(1<<C_BITS)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_cr0 [0:(1<<C_BITS)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_cr1 [0:(1<<C_BITS)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] cur_line_cr2 [0:(1<<C_BITS)-1];
    reg [PIXEL_WIDTH-1:0] cur_line_y_r4_p1;
    reg [PIXEL_WIDTH-1:0] cur_line_cb_r2_p1;
    reg [PIXEL_WIDTH-1:0] cur_line_cr_r2_p1;

    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] col_buf_luma  [0:1023];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] col_buf_cb    [0:(16<<C_BITS)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] col_buf_cr    [0:(16<<C_BITS)-1];

    function automatic [9:0] col_y_addr;
        input bank;
        input [5:0] y;
        input [2:0] col;
        col_y_addr = {bank,col,y};
    endfunction
    function automatic [C_BITS+3:0] col_c_addr;
        input bank;
        input [5:0] y;
        input [2:0] col;
        col_c_addr = {bank,col,y[C_BITS-1:0]};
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

    // Above CTU's bottom row: backing BRAM + 1-CTU active register bank
    (* ram_style = "block" *) reg [81:0] top_map_mem [0:(CTU_COLS*16)-1];
    reg [81:0]   top_map_rd_q;
    reg [15:0]   cur_top_map_pred_mode;
    reg [15:0]   cur_top_map_cbf_luma;
    reg [15:0]   cur_top_map_cbf_chroma;
    reg [63:0]   cur_top_map_ref_l0;
    reg [63:0]   cur_top_map_ref_l1;
    reg [15:0]   cur_top_map_bi_pred;
    reg [255:0]  cur_top_map_mvx_l0;
    reg [255:0]  cur_top_map_mvy_l0;
    reg [255:0]  cur_top_map_mvx_l1;
    reg [255:0]  cur_top_map_mvy_l1;
    reg [95:0]   cur_top_map_qp;

    // 5x6 (Y) / 3x6 (C) Corner Buffer (holds bottom-right of above-left CTU)
    reg [PIXEL_WIDTH-1:0] corner_buf_luma [0:4][0:5];
    reg [PIXEL_WIDTH-1:0] corner_buf_cb   [0:2][0:5];
    reg [PIXEL_WIDTH-1:0] corner_buf_cr   [0:2][0:5];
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

    // synthesis translate_off
    integer init_i, init_j;
    initial begin
        for (init_i=0;init_i<LINE_BUF_W_Y;init_i=init_i+1) begin
            line_buf_y_r0[init_i] = 0; line_buf_y_r1[init_i] = 0;
            line_buf_y_r2[init_i] = 0; line_buf_y_r3[init_i] = 0;
            line_buf_y_r4[init_i] = 0;
        end
        for (init_i=0;init_i<LINE_BUF_W_C;init_i=init_i+1) begin
            line_buf_cb_r0[init_i] = 0; line_buf_cb_r1[init_i] = 0; line_buf_cb_r2[init_i] = 0;
            line_buf_cr_r0[init_i] = 0; line_buf_cr_r1[init_i] = 0; line_buf_cr_r2[init_i] = 0;
        end
        for (init_i=0;init_i<64;init_i=init_i+1) begin
            cur_line_y0[init_i] = 0; cur_line_y1[init_i] = 0;
            cur_line_y2[init_i] = 0; cur_line_y3[init_i] = 0; cur_line_y4[init_i] = 0;
        end
        for (init_i=0;init_i<(1<<C_BITS);init_i=init_i+1) begin
            cur_line_cb0[init_i] = 0; cur_line_cb1[init_i] = 0; cur_line_cb2[init_i] = 0;
            cur_line_cr0[init_i] = 0; cur_line_cr1[init_i] = 0; cur_line_cr2[init_i] = 0;
        end
        for (init_i=0;init_i<(CTU_COLS*16);init_i=init_i+1)
            top_map_mem[init_i] = 82'd0;
        for (init_i=0;init_i<1024;init_i=init_i+1)
            col_buf_luma[init_i] = 0;
        for (init_i=0;init_i<(16<<C_BITS);init_i=init_i+1) begin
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
    // synthesis translate_on

    //=========================================================================
    // Counters & Fused Streaming SAO+Dump Pipeline
    //=========================================================================
    reg [13:0] pixel_count;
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
    wire [11:0] chroma_pic_w = full_x ? eff_pic_w : (eff_pic_w >> 1);
    wire [11:0] chroma_pic_h = full_y ? eff_pic_h : (eff_pic_h >> 1);
    wire [5:0]  pic_width_in_ctu  = eff_pic_w[11:6] + (|eff_pic_w[5:0] ? 6'd1 : 6'd0);
    wire [5:0]  pic_height_in_ctu = eff_pic_h[11:6] + (|eff_pic_h[5:0] ? 6'd1 : 6'd0);
`ifdef SYNTHESIS
    wire        eff_seq_clear = seq_clear;
    wire [5:0]  eff_ctu_cols  = (active_ctu_cols != 6'd0) ? active_ctu_cols : pic_width_in_ctu;
    wire [5:0]  eff_ctu_rows  = (active_ctu_rows != 6'd0) ? active_ctu_rows : pic_height_in_ctu;
`else
    wire        ac_cols_known = (^active_ctu_cols === 1'b0) || (^active_ctu_cols === 1'b1);
    wire        ac_rows_known = (^active_ctu_rows === 1'b0) || (^active_ctu_rows === 1'b1);
    wire        eff_seq_clear = (seq_clear === 1'b1);
    wire [5:0]  eff_ctu_cols  = (ac_cols_known && (active_ctu_cols != 6'd0)) ? active_ctu_cols : pic_width_in_ctu;
    wire [5:0]  eff_ctu_rows  = (ac_rows_known && (active_ctu_rows != 6'd0)) ? active_ctu_rows : pic_height_in_ctu;
`endif

    // 2-slot registered output skid buffer (decouples db/SAO/dump combinational timing)
    reg        pre_out_valid;
    reg [PIXEL_WIDTH-1:0]  pre_out_pixel;
    reg [1:0]  pre_out_comp;
    reg [11:0] pre_out_abs_x;
    reg [11:0] pre_out_abs_y;

    reg        out_valid_r;
    reg [PIXEL_WIDTH-1:0]  out_pixel_r;
    reg [1:0]  out_comp_r;
    reg [11:0] out_abs_x_r;
    reg [11:0] out_abs_y_r;

    reg        skid_valid_r;
    reg [PIXEL_WIDTH-1:0]  skid_pixel_r;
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
    wire has_right_ctu = ({1'b0, cur_ctu_x} + 7'd1 < tile_end_x);
    wire [11:0] row_y_px = {cur_ctu_y,6'd0};
    wire [11:0] filter_x_min = {tile_start_x,6'd0};
    wire [11:0] filter_x_end = tile_end_x<pic_width_in_ctu ? {tile_end_x[5:0],6'd0} : eff_pic_w;
    wire [11:0] filter_y_min = row_start ? row_y_px : {tile_start_y,6'd0};
    wire [11:0] filter_y_end = row_end && (eff_pic_h-row_y_px > 64) ?
                               row_y_px+12'd64 : tile_end_y<pic_height_in_ctu ? {tile_end_y[5:0],6'd0} : eff_pic_h;
    reg [5:0]  tile_start_x_r, tile_start_y_r;
    reg [6:0]  tile_end_x_r, tile_end_y_r;
    reg        col_start_r, row_start_r, row_end_r, has_right_ctu_r;
    reg [11:0] filter_x_min_r, filter_x_end_r, filter_y_min_r, filter_y_end_r;
    wire [11:0] fill_rem_w = (eff_pic_w > {fill_ctu_x, 6'd0}) ? (eff_pic_w - {fill_ctu_x, 6'd0}) : 12'd64;
    wire [11:0] fill_rem_h = (eff_pic_h > {fill_ctu_y, 6'd0}) ? (eff_pic_h - {fill_ctu_y, 6'd0}) : 12'd64;
    wire [6:0]  fill_eff_w = (fill_rem_w >= 12'd64) ? 7'd64 : fill_rem_w[6:0];
    wire [6:0]  fill_eff_h = (fill_rem_h >= 12'd64) ? 7'd64 : fill_rem_h[6:0];
    wire [13:0] fill_area_y = {7'd0, fill_eff_w} * {7'd0, fill_eff_h};
    wire [13:0] fill_area_chroma = mono ? 14'd0 :
        full_x ? (fill_area_y << 1) : full_y ? fill_area_y : (fill_area_y >> 1);
    wire [13:0] fill_ctu_total_pix_m1 = fill_area_y + fill_area_chroma - 14'd1;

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
    wire map_chroma = (map_update_comp == 2'd1 || map_update_comp == 2'd2);
    wire map_sub_x = map_chroma && !full_x;
    wire map_sub_y = map_chroma && !full_y;
    function automatic [3:0] map_extent_mask;
        input [2:0] l2;
        begin
            case (l2)
                3'd6: map_extent_mask = 4'b0000;
                3'd5: map_extent_mask = 4'b1000;
                3'd4: map_extent_mask = 4'b1100;
                3'd3: map_extent_mask = 4'b1110;
                default: map_extent_mask = 4'b1111;
            endcase
        end
    endfunction
    wire [3:0] map_mask_x = map_extent_mask(map_update_size_log2 + {2'd0,map_sub_x});
    wire [3:0] map_mask_y = map_extent_mask(map_update_size_log2 + {2'd0,map_sub_y});
    wire [5:0] map_up_x_luma = map_sub_x ? (map_update_x << 1) : map_update_x;
    wire [5:0] map_up_y_luma = map_sub_y ? (map_update_y << 1) : map_update_y;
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
            (((mx[3:0]^map_cx) & map_mask_x)==0);
        assign map_y_hit[mx] = eff_map_rect_en ?
            (mx >= map_cy && mx < ({1'b0,map_cy}+eff_map_h_4x4)) :
            (((mx[3:0]^map_cy) & map_mask_y)==0);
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
    wire ctu_save_done = (filter_state == S_SAVE_TOP) && (top_save_cnt == 4'd15);
    deblock_motion_store u_motion_store (
        .clk(clk), .rst_n(rst_n), .fill_bank(fill_bank), .proc_bank(proc_bank),
        .wr(map_update_valid && !map_update_cbf_only), .mask(map_mask), .motion(map_motion),
        .fill_done(ctu_recon_done),
        .release_bank(ctu_save_done),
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

            cur_top_map_pred_mode   <= 16'd0;
            cur_top_map_cbf_luma    <= 16'd0;
            cur_top_map_cbf_chroma  <= 16'd0;
            cur_top_map_ref_l0      <= 64'd0;
            cur_top_map_ref_l1      <= 64'd0;
            cur_top_map_bi_pred     <= 16'd0;
            cur_top_map_mvx_l0      <= 256'd0;
            cur_top_map_mvy_l0      <= 256'd0;
            cur_top_map_mvx_l1      <= 256'd0;
            cur_top_map_mvy_l1      <= 256'd0;
            cur_top_map_qp          <= 96'd0;
            corner_pred_mode   <= 1'b0;
            corner_qp          <= 6'd0;
            corner_cbf_luma    <= 1'b0;
            corner_cbf_chroma  <= 1'b0;
            corner_ref_l0      <= 4'd0;
            corner_ref_l1      <= 4'd0;
            corner_bi_pred     <= 1'b0;
            corner_mvx_l0      <= 16'd0;
            corner_mvy_l0      <= 16'd0;
            corner_mvx_l1      <= 16'd0;
            corner_mvy_l1      <= 16'd0;
            corner_edge_hor    <= 1'b0;
        end else if (eff_seq_clear) begin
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

            cur_top_map_pred_mode   <= 16'd0;
            cur_top_map_cbf_luma    <= 16'd0;
            cur_top_map_cbf_chroma  <= 16'd0;
            cur_top_map_ref_l0      <= 64'd0;
            cur_top_map_ref_l1      <= 64'd0;
            cur_top_map_bi_pred     <= 16'd0;
            cur_top_map_mvx_l0      <= 256'd0;
            cur_top_map_mvy_l0      <= 256'd0;
            cur_top_map_mvx_l1      <= 256'd0;
            cur_top_map_mvy_l1      <= 256'd0;
            cur_top_map_qp          <= 96'd0;
            corner_pred_mode   <= 1'b0;
            corner_qp          <= 6'd0;
            corner_cbf_luma    <= 1'b0;
            corner_cbf_chroma  <= 1'b0;
            corner_ref_l0      <= 4'd0;
            corner_ref_l1      <= 4'd0;
            corner_bi_pred     <= 1'b0;
            corner_mvx_l0      <= 16'd0;
            corner_mvy_l0      <= 16'd0;
            corner_mvx_l1      <= 16'd0;
            corner_mvy_l1      <= 16'd0;
            corner_edge_hor    <= 1'b0;
        end else begin
            // Unpack synchronous top_map_mem BRAM read during S_LOAD_TOP
            if (filter_state == S_LOAD_TOP && top_load_cnt >= 7'd1 && top_load_cnt <= 7'd16) begin : unpack_top_map_blk
                reg [3:0]  tidx;
                reg [81:0] trow;
                tidx = top_load_cnt[3:0] - 4'd1;
                trow = row_start_r ? 82'd0 : top_map_rd_q;
                cur_top_map_pred_mode[tidx]          <= trow[81];
                cur_top_map_cbf_luma[tidx]           <= trow[80];
                cur_top_map_cbf_chroma[tidx]         <= trow[79];
                {cur_top_map_ref_l0[tidx*4 +: 4],
                 cur_top_map_ref_l1[tidx*4 +: 4],
                 cur_top_map_bi_pred[tidx],
                 cur_top_map_mvx_l0[tidx*16 +: 16],
                 cur_top_map_mvy_l0[tidx*16 +: 16],
                 cur_top_map_mvx_l1[tidx*16 +: 16],
                 cur_top_map_mvy_l1[tidx*16 +: 16]}  <= trow[78:6];
                cur_top_map_qp[tidx*6 +: 6]          <= trow[5:0];
            end

            // Snapshot corner & left neighbor CU caches when S_DUMP finishes
            if (filter_state == S_DUMP && dump_wait_drain && dump_last_drained) begin
                corner_pred_mode   <= cur_top_map_pred_mode[15];
                corner_qp          <= cur_top_map_qp[15*6 +: 6];
                corner_cbf_luma    <= cur_top_map_cbf_luma[15];
                corner_cbf_chroma  <= cur_top_map_cbf_chroma[15];
                corner_ref_l0      <= cur_top_map_ref_l0[15*4 +: 4];
                corner_ref_l1      <= cur_top_map_ref_l1[15*4 +: 4];
                corner_bi_pred     <= cur_top_map_bi_pred[15];
                corner_mvx_l0      <= cur_top_map_mvx_l0[15*16 +: 16];
                corner_mvy_l0      <= cur_top_map_mvy_l0[15*16 +: 16];
                corner_mvx_l1      <= cur_top_map_mvx_l1[15*16 +: 16];
                corner_mvy_l1      <= cur_top_map_mvy_l1[15*16 +: 16];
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
                end
            end

            // Clear CBFs / edges after S_SAVE_TOP finishes streaming to top_map_mem
            if (ctu_save_done) begin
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
    reg in_fill_bank_d;
    // Use the delayed fill coordinates for the original-data beat. Keep the
    // address stable at the clock edge even as the next beat advances.
    wire [2*C_BITS-1:0] orig_c_wr_addr = c_address(in_y_d,in_x_d);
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
                    2'd1: orig_u_ram_0[orig_c_wr_addr] <= orig_in_u;
                    2'd2: orig_v_ram_0[orig_c_wr_addr] <= orig_in_v;
                    default: ;
                endcase
            end else begin
                case (in_comp_d)
                    2'd0: orig_y_ram_1[{in_y_d[5:0], in_x_d[5:0]}] <= orig_in_y;
                    2'd1: orig_u_ram_1[orig_c_wr_addr] <= orig_in_u;
                    2'd2: orig_v_ram_1[orig_c_wr_addr] <= orig_in_v;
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
    reg  [PIXEL_WIDTH-1:0]  db_pix_resp_data;
    // Protect 8x8 CU owners. Deblock decisions still see the original samples
    // and both sides' bS, QP, gradients and deltas. Gate only destination writes.
    reg [63:0] protect_map[0:1];
    reg [7:0] protect_left,protect_top[0:63];
    reg protect_corner;
    wire [63:0] protect_cur=protect_map[proc_bank];
    function automatic [5:0] owner8(input [1:0] c,input [5:0] x,input [5:0] y);
        owner8 = {(c==0 || full_y) ? y[5:3] : y[4:2],
                  (c==0 || full_x) ? x[5:3] : x[4:2]};
    endfunction
    wire db_pix_wr_valid,db_pix_wr_raw;
    wire db_protected,neo_protected;
    wire [5:0]  db_pix_wr_x, db_pix_wr_y;
    wire [1:0]  db_pix_wr_comp;
    wire [PIXEL_WIDTH-1:0]  db_pix_wr_data;

    wire        db_pix_rd_neighbor;
    wire        db_pix_rd_is_vert;
    wire        db_pix_rd_corner;
    wire        db_pix_wr_neighbor;
    wire        db_pix_wr_is_vert;
    wire        db_pix_wr_corner;
    wire db_nbr_in_bounds;
    wire db_nbr_emit;
    wire db_pix_wr_ready = db_pix_wr_neighbor ? (db_nbr_emit ? pre_out_ready : 1'b1) : 1'b1;

    deblock_top #(.INDEXED_MOTION(1), .PIXEL_WIDTH(PIXEL_WIDTH)) u_deblock (
        .depth_code(depth_code),.monochrome(mono),.chroma_format(chroma_format),
        .motion_p_idx(motion_p_idx), .motion_q_idx(motion_q_idx),
        .motion_p(motion_p), .motion_q(motion_q),
        .clk(clk), .rst_n(rst_n),
        .ctu_valid      (filter_state == S_DB && !db_ctu_done),
        .ctu_ready      (),
        .ctu_addr       ({3'd0, bank_ctu_addr[proc_bank]}),
        .ctu_x          ({4'd0,cur_ctu_x-tile_start_x_r}),
        .ctu_y          (row_start_r ? 10'd0 : {4'd0,cur_ctu_y-tile_start_y_r}),
        .frame_width_px (filter_x_end_r-filter_x_min_r),
        .frame_height_px(filter_y_end_r-filter_y_min_r),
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
        .nbr_row_pred_mode  (db_pix_rd_corner ? {corner_pred_mode, 15'd0}  : cur_top_map_pred_mode),
        .nbr_row_cbf_luma   (db_pix_rd_corner ? {corner_cbf_luma, 15'd0}   : cur_top_map_cbf_luma),
        .nbr_row_cbf_chroma (db_pix_rd_corner ? {corner_cbf_chroma, 15'd0} : cur_top_map_cbf_chroma),
        .nbr_row_ref_l0     (db_pix_rd_corner ? {corner_ref_l0, 60'd0}     : cur_top_map_ref_l0),
        .nbr_row_ref_l1     (db_pix_rd_corner ? {corner_ref_l1, 60'd0}     : cur_top_map_ref_l1),
        .nbr_row_bi_pred    (db_pix_rd_corner ? {corner_bi_pred, 15'd0}    : cur_top_map_bi_pred),
        .nbr_row_mvx_l0     (db_pix_rd_corner ? {corner_mvx_l0, 240'd0}    : cur_top_map_mvx_l0),
        .nbr_row_mvy_l0     (db_pix_rd_corner ? {corner_mvy_l0, 240'd0}    : cur_top_map_mvy_l0),
        .nbr_row_mvx_l1     (db_pix_rd_corner ? {corner_mvx_l1, 240'd0}    : cur_top_map_mvx_l1),
        .nbr_row_mvy_l1     (db_pix_rd_corner ? {corner_mvy_l1, 240'd0}    : cur_top_map_mvy_l1),
        .nbr_row_qp         (db_pix_rd_corner ? {corner_qp, 90'd0}         : cur_top_map_qp),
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
    (* ram_style = "distributed" *) reg [161:0] top_sao_mem [0:CTU_COLS-1];
    reg [161:0] top_sao_rd_q;
    reg [161:0] cur_top_sao;
    wire [5:0]  cur_top_sao_type      = cur_top_sao[161:156];
    wire [5:0]  cur_top_sao_eo_class  = cur_top_sao[155:150];
    wire [74:0] cur_top_sao_eo_offset = cur_top_sao[149:75];
    wire [14:0] cur_top_sao_band_pos  = cur_top_sao[74:60];
    wire [59:0] cur_top_sao_bo_offset = cur_top_sao[59:0];

    wire [5:0]  dump_eff_sao_type = sao_enable ? out_sao_type  : 6'd0;
    wire [5:0]  dump_eff_eo_class = sao_enable ? out_eo_class  : 6'd0;
    wire [74:0] dump_eff_eo_off   = sao_enable ? out_eo_offset : 75'd0;
    wire [14:0] dump_eff_band_pos = sao_enable ? out_band_pos  : 15'd0;
    wire [59:0] dump_eff_bo_off   = sao_enable ? out_bo_offset : 60'd0;
    wire [161:0] dump_eff_sao_pack = {dump_eff_sao_type, dump_eff_eo_class, dump_eff_eo_off, dump_eff_band_pos, dump_eff_bo_off};

    //=========================================================================
    // SAO Stats Interface (Single-Pass 3-Plane Parallel Y+Cb+Cr + G-24/G-25)
    //=========================================================================
    wire        stats_ctu_done;
    assign sao_stats_done = stats_ctu_done;
    wire        stats_rec_rd_valid;
    wire [5:0]  stats_rec_rd_x, stats_rec_rd_y;
    wire [1:0]  stats_rec_rd_comp;
    reg  [PIXEL_WIDTH-1:0]  stats_rec_resp_data;
    wire        stats_org_rd_valid;
    wire [5:0]  stats_org_rd_x, stats_org_rd_y;
    wire [1:0]  stats_org_rd_comp;
    reg  [PIXEL_WIDTH-1:0]  stats_org_resp_data;
    wire [PIXEL_WIDTH-1:0]  luma_rd_q, cb_rd_q, cr_rd_q;
    wire [PIXEL_WIDTH-1:0]  orig_y_rd_q, orig_u_rd_q, orig_v_rd_q;

    sao_stats #(
        .PIXEL_WIDTH(PIXEL_WIDTH),
        .SINGLE_PASS_CAUSAL_SYNC(0),
        .PARALLEL_YCBCR_MODE(1),
        .FULL_FRAME_EO_EN(1)
    ) u_sao_stats (
        .depth_code(depth_code),.monochrome(mono),.chroma_format(chroma_format),
        .protect_map(protect_cur),
        .clk(clk), .rst_n(rst_n),
        .start            (filter_state == S_STATS && !stats_ctu_done),
        .done             (stats_ctu_done),
        .ctu_x            (cur_ctu_x),
        .ctu_y            (cur_ctu_y),
        .tile_start_x     (tile_start_x_r),.tile_start_y(tile_start_y_r),
        .tile_end_x       (tile_end_x_r),.tile_end_y(tile_end_y_r),
        .frame_width_px   (eff_pic_w),
        .frame_height_px  (filter_y_end_r),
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
        .left_sao_valid   (!col_start_r),
        .left_sao_type    (left_sao_type),
        .left_eo_class    (left_sao_eo_class),
        .left_eo_offset   (left_sao_eo_offset),
        .left_band_pos    (left_sao_band_pos),
        .left_bo_offset   (left_sao_bo_offset),
        .top_sao_valid    (!row_start_r),
        .top_sao_type     (cur_top_sao_type),
        .top_eo_class     (cur_top_sao_eo_class),
        .top_eo_offset    (cur_top_sao_eo_offset),
        .top_band_pos     (cur_top_sao_band_pos),
        .top_bo_offset    (cur_top_sao_bo_offset),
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
    wire [6:0] cur_ctu_w_c = full_x ? cur_ctu_w_y : (cur_ctu_w_y >> 1);
    wire [6:0] cur_ctu_h_c = full_y ? cur_ctu_h_y : (cur_ctu_h_y >> 1);
    wire        cur_last_col  = !has_right_ctu_r;
    wire        cur_last_row  = row_end_r;

    wire        nbr_tl_en     = sao_enable && (!col_start_r) && (!row_start_r);
    wire        nbr_top_en    = sao_enable && (!row_start_r);
    wire        nbr_left_en   = sao_enable && (!col_start_r);

    // Keep the luma task in each top-left, top and left group.
    wire [8:0] neo_task_mask = (mono ? 9'b001001001 : 9'h1ff) & {
        nbr_left_en && (left_sao_type[5:4] == 2'd1),
        nbr_left_en && (left_sao_type[3:2] == 2'd1),
        nbr_left_en && (left_sao_type[1:0] == 2'd1),
        nbr_top_en  && (cur_top_sao_type[5:4] == 2'd1),
        nbr_top_en  && (cur_top_sao_type[3:2] == 2'd1),
        nbr_top_en  && (cur_top_sao_type[1:0] == 2'd1),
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
                4'd1, 4'd2: neo_task_xmin = c_col_start + 6'd1;
                4'd3, 4'd4, 4'd5: neo_task_xmin = 6'd0;
                4'd6: neo_task_xmin = 6'd59;
                default: neo_task_xmin = c_col_start + 6'd1;
            endcase
        end
    endfunction

    function automatic [5:0] neo_task_ymin;
        input [3:0] tid;
        begin
            case (tid)
                4'd0, 4'd3: neo_task_ymin = 6'd60;
                4'd1, 4'd2, 4'd4, 4'd5: neo_task_ymin = c_row_start + 6'd1;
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
    wire [5:0] top_xmax_c_w = cur_last_col ? (cur_ctu_w_c[5:0] - 6'd1) : c_col_start;
    wire [6:0] left_ymax_y_w = cur_last_row ? (cur_ctu_h_y - 7'd1) : 7'd59;
    wire [5:0] left_ymax_c_w = cur_last_row ? (cur_ctu_h_c[5:0] - 6'd1) : c_row_start;

    wire [5:0] neo_xmin = neo_task_xmin(neo_tid);
    wire [5:0] neo_ymin = neo_task_ymin(neo_tid);
    wire [5:0] neo_xmax = (neo_reg == 2'd0) ? ((neo_comp == 2'd0) ? 6'd63 : c_max_x) :
                          (neo_reg == 2'd1) ? ((neo_comp == 2'd0) ? top_xmax_y_w[5:0] : top_xmax_c_w) :
                                              ((neo_comp == 2'd0) ? 6'd63 : c_max_x);
    wire [5:0] neo_ymax = (neo_reg == 2'd0) ? ((neo_comp == 2'd0) ? 6'd63 : c_max_y) :
                          (neo_reg == 2'd1) ? ((neo_comp == 2'd0) ? 6'd63 : c_max_y) :
                                              ((neo_comp == 2'd0) ? left_ymax_y_w[5:0] : left_ymax_c_w);

    wire [5:0] neo_ec_vec = (neo_reg == 2'd0) ? top_left_sao_eo_class :
                            (neo_reg == 2'd1) ? cur_top_sao_eo_class : left_sao_eo_class;
    wire [74:0] neo_eo_vec_all = (neo_reg == 2'd0) ? top_left_sao_eo_offset :
                                 (neo_reg == 2'd1) ? cur_top_sao_eo_offset : left_sao_eo_offset;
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
    wire [11:0] neo_abs_x = (neo_comp == 2'd0 || full_x) ? (({6'd0, neo_tgt_cx} << 6) + {6'd0, neo_x})
                                               : (({6'd0, neo_tgt_cx} << 5) + {6'd0, neo_x});
    wire [11:0] neo_abs_y = (neo_comp == 2'd0 || full_y) ? (({6'd0, neo_tgt_cy} << 6) + {6'd0, neo_y})
                                               : (({6'd0, neo_tgt_cy} << 5) + {6'd0, neo_y});

    wire signed [7:0] neo_tx_a = $signed({2'b00, neo_x}) + neo_dx0;
    wire signed [7:0] neo_ty_a = $signed({2'b00, neo_y}) + neo_dy0;
    wire signed [7:0] neo_tx_b = $signed({2'b00, neo_x}) + neo_dx1;
    wire signed [7:0] neo_ty_b = $signed({2'b00, neo_y}) + neo_dy1;

    reg [PIXEL_WIDTH-1:0]  neo_c_buf_pix;
    reg [PIXEL_WIDTH-1:0]  neo_n0_buf_pix, neo_n1_buf_pix;
    reg        neo_tap0_ram, neo_tap1_ram;
    reg [5:0]  neo_tap0_rx, neo_tap0_ry, neo_tap1_rx, neo_tap1_ry;
    reg        neo_tap0_oob, neo_tap1_oob;

    // Shared 3-port read addresses for cur_line_* distributed RAMs (assigned after dump/border wires)
    wire [5:0] cl_ra_y, cl_rb_y, cl_rc_y;
    wire [C_BITS-1:0] cl_ra_c, cl_rb_c, cl_rc_c;

    function automatic [PIXEL_WIDTH-1:0] read_cur_line;
        input [1:0] comp;
        input [2:0] row;
        input [1:0] port_sel; // 0:A, 1:B, 2:C
        begin
            if (comp == 2'd0) begin
                case (row)
                    3'd0: read_cur_line = (port_sel == 2'd0) ? cur_line_y0[cl_ra_y] : (port_sel == 2'd1) ? cur_line_y0[cl_rb_y] : cur_line_y0[cl_rc_y];
                    3'd1: read_cur_line = (port_sel == 2'd0) ? cur_line_y1[cl_ra_y] : (port_sel == 2'd1) ? cur_line_y1[cl_rb_y] : cur_line_y1[cl_rc_y];
                    3'd2: read_cur_line = (port_sel == 2'd0) ? cur_line_y2[cl_ra_y] : (port_sel == 2'd1) ? cur_line_y2[cl_rb_y] : cur_line_y2[cl_rc_y];
                    3'd3: read_cur_line = (port_sel == 2'd0) ? cur_line_y3[cl_ra_y] : (port_sel == 2'd1) ? cur_line_y3[cl_rb_y] : cur_line_y3[cl_rc_y];
                    default: read_cur_line = (port_sel == 2'd0) ? cur_line_y4[cl_ra_y] : (port_sel == 2'd1) ? cur_line_y4[cl_rb_y] : cur_line_y4[cl_rc_y];
                endcase
            end else if (comp == 2'd1) begin
                case (row[1:0])
                    2'd0: read_cur_line = (port_sel == 2'd0) ? cur_line_cb0[cl_ra_c] : (port_sel == 2'd1) ? cur_line_cb0[cl_rb_c] : cur_line_cb0[cl_rc_c];
                    2'd1: read_cur_line = (port_sel == 2'd0) ? cur_line_cb1[cl_ra_c] : (port_sel == 2'd1) ? cur_line_cb1[cl_rb_c] : cur_line_cb1[cl_rc_c];
                    default: read_cur_line = (port_sel == 2'd0) ? cur_line_cb2[cl_ra_c] : (port_sel == 2'd1) ? cur_line_cb2[cl_rb_c] : cur_line_cb2[cl_rc_c];
                endcase
            end else begin
                case (row[1:0])
                    2'd0: read_cur_line = (port_sel == 2'd0) ? cur_line_cr0[cl_ra_c] : (port_sel == 2'd1) ? cur_line_cr0[cl_rb_c] : cur_line_cr0[cl_rc_c];
                    2'd1: read_cur_line = (port_sel == 2'd0) ? cur_line_cr1[cl_ra_c] : (port_sel == 2'd1) ? cur_line_cr1[cl_rb_c] : cur_line_cr1[cl_rc_c];
                    default: read_cur_line = (port_sel == 2'd0) ? cur_line_cr2[cl_ra_c] : (port_sel == 2'd1) ? cur_line_cr2[cl_rb_c] : cur_line_cr2[cl_rc_c];
                endcase
            end
        end
    endfunction

    always @(*) begin : neo_tap_resolve_blk
        reg [11:0] pw_c, ph_c;
        reg signed [12:0] abx, aby;
        reg [5:0]  cx0, cy0;
        reg [2:0]  ylast;
        reg signed [7:0] max_x, max_y;
        integer ti;
        reg signed [7:0] ttx, tty;
        reg        oob, fram;
        reg [5:0]  rx, ry;
        reg [PIXEL_WIDTH-1:0]  bval;
        reg [2:0]  cy_off, ty_off;

        pw_c     = (neo_comp == 2'd0 || full_x) ? filter_x_end_r : (filter_x_end_r >> 1);
        ph_c     = (neo_comp == 2'd0 || full_y) ? filter_y_end_r : (filter_y_end_r >> 1);
        cx0      = (neo_comp == 2'd0) ? 6'd58 : c_col_start;
        cy0      = (neo_comp == 2'd0) ? 6'd59 : c_row_start;
        ylast    = (neo_comp == 2'd0) ? 3'd4  : 3'd2;
        max_x = (neo_comp == 2'd0 || full_x) ? 8'sd64 : 8'sd32;
        max_y = (neo_comp == 2'd0 || full_y) ? 8'sd64 : 8'sd32;
        cy_off   = neo_y[2:0] - cy0[2:0];

        // Center pixel always lives in pre-SAO neighbor registers / cur_line cache
        if (neo_reg == 2'd0) begin
            if (neo_comp == 2'd0)      neo_c_buf_pix = corner_buf_luma[neo_y - cy0][neo_x - cx0];
            else if (neo_comp == 2'd1) neo_c_buf_pix = corner_buf_cb  [neo_y - cy0][neo_x - cx0];
            else                       neo_c_buf_pix = corner_buf_cr  [neo_y - cy0][neo_x - cx0];
        end else if (neo_reg == 2'd1) begin
            neo_c_buf_pix = read_cur_line(neo_comp, cy_off, 2'd0);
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
            abx  = $signed({1'b0, (neo_comp == 2'd0 || full_x) ? ({6'd0, neo_tgt_cx} << 6) : ({6'd0, neo_tgt_cx} << 5)}) + $signed({{5{ttx[7]}}, ttx});
            aby  = $signed({1'b0, (neo_comp == 2'd0 || full_y) ? ({6'd0, neo_tgt_cy} << 6) : ({6'd0, neo_tgt_cy} << 5)}) + $signed({{5{tty[7]}}, tty});
            oob  = (abx < $signed({1'b0,((neo_comp==0 || full_x) ? filter_x_min_r : filter_x_min_r>>1)})) || (aby < $signed({1'b0,((neo_comp==0 || full_y) ? filter_y_min_r : filter_y_min_r>>1)})) || (abx >= $signed({1'b0, pw_c})) || (aby >= $signed({1'b0, ph_c}));
            fram = 1'b0;
            rx   = 6'd0;
            ry   = 6'd0;
            bval = 10'd0;
            ty_off = tty[2:0] - cy0[2:0];

            if (!oob) begin
                if (neo_reg == 2'd0) begin // TL
                    if (ttx == max_x && tty == max_y) begin
                        fram = 1'b1; rx = 6'd0; ry = 6'd0;
                    end else if (ttx == max_x) begin
                        bval = read_cur_line(neo_comp, ty_off, ti[1:0] + 2'd1);
                    end else if (tty == max_y) begin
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
                        if (tty == max_y) begin
                            if (neo_comp == 2'd0)      bval = col_buf_luma[col_y_addr(proc_bank,0,5)];
                            else if (neo_comp == 2'd1) bval = col_buf_cb[col_c_addr(proc_bank,0,5)];
                            else                       bval = col_buf_cr[col_c_addr(proc_bank,0,5)];
                        end else begin
                            if (neo_comp == 2'd0)      bval = corner_buf_luma[tty[5:0] - cy0][5];
                            else if (neo_comp == 2'd1) bval = corner_buf_cb  [tty[5:0] - cy0][5];
                            else                       bval = corner_buf_cr  [tty[5:0] - cy0][5];
                        end
                    end else if (tty == max_y) begin
                        fram = 1'b1; rx = ttx[5:0]; ry = 6'd0;
                    end else begin
                        bval = read_cur_line(neo_comp, ty_off, ti[1:0] + 2'd1);
                    end
                end else begin // LEFT
                    if (tty < 8'sd0) begin
                        if (ttx == max_x) begin
                            bval = read_cur_line(neo_comp, ylast, ti[1:0] + 2'd1);
                        end else begin
                            if (neo_comp == 2'd0)      bval = corner_buf_luma[ylast][ttx[5:0] - cx0];
                            else if (neo_comp == 2'd1) bval = corner_buf_cb  [ylast][ttx[5:0] - cx0];
                            else                       bval = corner_buf_cr  [ylast][ttx[5:0] - cx0];
                        end
                    end else if (ttx == max_x) begin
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
    reg [PIXEL_WIDTH-1:0]  n1_c_pix, n1_n0_buf, n1_n1_buf;
    reg        n1_a_from_ram, n1_b_from_ram, n1_pic_bnd;
    reg [24:0] n1_eo_off;

    wire       neo_stall = (filter_state == S_NBR_EO) && n1_valid && !pre_out_ready;

    wire [PIXEL_WIDTH-1:0]        n1_ram_pix = (n1_comp == 2'd0) ? luma_rd_q : ((n1_comp == 2'd1) ? cb_rd_q : cr_rd_q);
    wire [PIXEL_WIDTH-1:0]        n1_n0      = n1_a_from_ram ? n1_ram_pix : n1_n0_buf;
    wire [PIXEL_WIDTH-1:0]        n1_n1      = n1_b_from_ram ? n1_ram_pix : n1_n1_buf;
    wire signed [1:0] n1_eo_s0   = (n1_c_pix > n1_n0) ? 2'sd1 : ((n1_c_pix < n1_n0) ? -2'sd1 : 2'sd0);
    wire signed [1:0] n1_eo_s1   = (n1_c_pix > n1_n1) ? 2'sd1 : ((n1_c_pix < n1_n1) ? -2'sd1 : 2'sd0);
    wire signed [2:0] n1_eo_idx  = $signed({n1_eo_s0[1], n1_eo_s0}) + $signed({n1_eo_s1[1], n1_eo_s1});
    wire [2:0]        n1_eo_cat  = n1_eo_idx[2:0] + 3'd2;

    reg signed [4:0]  n1_sel_off;
    reg signed [PIXEL_WIDTH+1:0] n1_sao_sum;
    reg [PIXEL_WIDTH-1:0]         n1_sao_pix;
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
        n1_sao_sum = $signed({2'b00, n1_c_pix}) + $signed({{(PIXEL_WIDTH-3){n1_sel_off[4]}}, n1_sel_off});
        if (n1_sao_sum < 12'sd0)
            n1_sao_pix = 10'd0;
        else if (n1_sao_sum > max_pel)
            n1_sao_pix = max_pel[PIXEL_WIDTH-1:0];
        else
            n1_sao_pix = n1_sao_sum[PIXEL_WIDTH-1:0];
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

    wire db_rd_from_corner = db_pix_rd_corner && (db_pix_rd_comp == 2'd0 ? (db_pix_rd_y >= 6'd60) : (db_pix_rd_y > c_row_start));
    wire db_rd_from_col    = db_pix_rd_corner ? (db_pix_rd_comp == 2'd0 ? (db_pix_rd_y < 6'd60) : (db_pix_rd_y <= c_row_start)) : db_pix_rd_is_vert;

    wire [2:0] db_rd_cx_y = db_pix_rd_x[5:0] - 6'd58;
    wire [2:0] db_rd_cx_c = db_pix_rd_x - c_col_start;
    wire [2:0] db_rd_ry_y = db_pix_rd_y[5:0] - 6'd59;
    wire [1:0] db_rd_ry_c = db_pix_rd_y - c_row_start;

    // Unified synchronous read addresses for Block RAM inference (S_DB / S_STATS / S_DUMP)
    wire [11:0] syn_luma_rd_addr = (filter_state == S_DUMP) ? d_rd_step[11:0] : {rd_y[5:0], rd_x[5:0]};
    wire [5:0] c_dump_x = full_x ? d_rd_step[5:0] : {1'b0,d_rd_step[4:0]};
    wire [5:0] c_dump_y = full_x ? d_rd_step[11:6] : d_rd_step[10:5];
    wire [2*C_BITS-1:0] syn_cb_rd_addr = (filter_state == S_DUMP) ?
        c_address(c_dump_y,c_dump_x) : c_address(rd_y,rd_x);
    wire [2*C_BITS-1:0] syn_cr_rd_addr = syn_cb_rd_addr;

    reg [PIXEL_WIDTH-1:0] luma_rd_0_q, luma_rd_1_q;
    reg [PIXEL_WIDTH-1:0] cb_rd_0_q,   cb_rd_1_q;
    reg [PIXEL_WIDTH-1:0] cr_rd_0_q,   cr_rd_1_q;
    reg       proc_bank_rd_q;
    assign luma_rd_q = proc_bank_rd_q ? luma_rd_1_q : luma_rd_0_q;
    assign cb_rd_q   = proc_bank_rd_q ? cb_rd_1_q   : cb_rd_0_q;
    assign cr_rd_q   = proc_bank_rd_q ? cr_rd_1_q   : cr_rd_0_q;
    reg [1:0] rd_comp_q;
    reg [PIXEL_WIDTH-1:0] db_nbr_rd_q;
    reg       db_rd_neighbor_q;

    // SAO stats original pixel synchronous read registers
    reg [PIXEL_WIDTH-1:0] orig_y_rd_0_q, orig_y_rd_1_q;
    reg [PIXEL_WIDTH-1:0] orig_u_rd_0_q, orig_u_rd_1_q;
    reg [PIXEL_WIDTH-1:0] orig_v_rd_0_q, orig_v_rd_1_q;
    reg       proc_bank_orig_q;
    assign orig_y_rd_q = proc_bank_orig_q ? orig_y_rd_1_q : orig_y_rd_0_q;
    assign orig_u_rd_q = proc_bank_orig_q ? orig_u_rd_1_q : orig_u_rd_0_q;
    assign orig_v_rd_q = proc_bank_orig_q ? orig_v_rd_1_q : orig_v_rd_0_q;
    reg [1:0] stats_org_rd_comp_q;

    // Fused Streaming SAO+Dump Pipeline Registers (Stages 1..3)
    reg        p1_valid;
    reg [1:0]  p1_comp;
    reg [12:0] p1_step;

    reg [PIXEL_WIDTH-1:0] eo_rbuf0 [0:63];
    reg [PIXEL_WIDTH-1:0] eo_rbuf1 [0:63];
    reg [PIXEL_WIDTH-1:0] win_t0, win_t1;
    reg [PIXEL_WIDTH-1:0] win_m0, win_m1;
    reg [PIXEL_WIDTH-1:0] win_b0, win_b1;

    reg        s2_valid;
    reg        s2_last;
    reg [1:0]  s2_comp;
    reg [1:0]  s2_st;
    reg [PIXEL_WIDTH-1:0]  s2_c_pix;
    reg [PIXEL_WIDTH-1:0]  s2_n0;
    reg [PIXEL_WIDTH-1:0]  s2_n1;
    reg        s2_pic_bnd;
    reg [11:0] s2_abs_x;
    reg [11:0] s2_abs_y;

    reg        s3_valid;
    reg        s3_last;
    reg [1:0]  s3_comp;
    reg [PIXEL_WIDTH-1:0]  s3_pixel;
    reg [11:0] s3_abs_x;
    reg [11:0] s3_abs_y;

    wire       s3_in_bounds = (s3_comp == 2'd0)
        ? ((s3_abs_x < eff_pic_w) && (s3_abs_y < eff_pic_h))
        : ((s3_abs_x < chroma_pic_w) && (s3_abs_y < chroma_pic_h));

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
                    2'd1: db_nbr_rd_q <= col_buf_cb[col_c_addr(proc_bank,db_pix_rd_y,db_rd_cx_c)];
                    2'd2: db_nbr_rd_q <= col_buf_cr[col_c_addr(proc_bank,db_pix_rd_y,db_rd_cx_c)];
                    default: db_nbr_rd_q <= 10'd0;
                endcase
            end else begin
                db_nbr_rd_q <= read_cur_line(db_pix_rd_comp, (db_pix_rd_comp == 2'd0) ? db_rd_ry_y : {1'b0, db_rd_ry_c}, 2'd0);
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
        orig_u_rd_0_q       <= orig_u_ram_0[c_address(stats_org_rd_y,stats_org_rd_x)];
        orig_u_rd_1_q       <= orig_u_ram_1[c_address(stats_org_rd_y,stats_org_rd_x)];
        orig_v_rd_0_q       <= orig_v_ram_0[c_address(stats_org_rd_y,stats_org_rd_x)];
        orig_v_rd_1_q       <= orig_v_ram_1[c_address(stats_org_rd_y,stats_org_rd_x)];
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
    wire [12:0] d_rd_last_step = (d_rd_comp == 2'd0) ? (d_rd_is_eo ? 13'd4160 : 13'd4095) :
        (d_rd_is_eo ? c_samples + {6'd0,c_width} : c_samples - 13'd1);

    wire [1:0]  p1_st = sao_enable
                      ? ((p1_comp == 2'd0) ? out_sao_type[1:0] :
                         (p1_comp == 2'd1) ? out_sao_type[3:2] : out_sao_type[5:4])
                      : 2'd0;
    wire        p1_is_eo  = (p1_st == 2'd1);
    wire [1:0]  p1_ec     = (p1_comp == 2'd0) ? out_eo_class[1:0] :
                            (p1_comp == 2'd1) ? out_eo_class[3:2] : out_eo_class[5:4];
    wire [PIXEL_WIDTH-1:0]  p1_pix    = (p1_comp == 2'd0) ? luma_rd_q :
                            (p1_comp == 2'd1) ? cb_rd_q   : cr_rd_q;
    wire p1_full_x = (p1_comp == 0) || full_x;
    wire p1_full_y = (p1_comp == 0) || full_y;
    wire [5:0] p1_wx = p1_full_x ? p1_step[5:0] : {1'b0,p1_step[4:0]};
    wire [5:0] p1_wy = p1_full_x ? p1_step[11:6] : p1_step[10:5];
    wire [12:0] p1_samples = (p1_comp == 0) ? 13'd4096 : c_samples;
    wire [PIXEL_WIDTH-1:0] p1_pix_in = (p1_step < p1_samples) ? p1_pix : {PIXEL_WIDTH{1'b0}};

    wire [PIXEL_WIDTH-1:0]  p1_eo_win_t2 = eo_rbuf1[p1_wx];
    wire [PIXEL_WIDTH-1:0]  p1_eo_win_m2 = eo_rbuf0[p1_wx];
    wire [PIXEL_WIDTH-1:0]  p1_eo_win_b2 = p1_pix_in;

    wire [12:0] eo_delay = p1_full_x ? 13'd65 : 13'd33;
    wire em_valid = p1_valid && (!p1_is_eo || (p1_step >= eo_delay));
    wire [12:0] em_idx = p1_is_eo ? (p1_step - eo_delay) : p1_step;
    wire [5:0] em_x = p1_full_x ? em_idx[5:0] : {1'b0,em_idx[4:0]};
    wire [5:0] em_y = p1_full_x ? em_idx[11:6] : em_idx[10:5];
    wire [5:0] em_max_x = p1_full_x ? 6'd63 : 6'd31;
    wire [5:0] em_max_y = p1_full_y ? 6'd63 : 6'd31;
    wire em_last = em_valid && (mono || p1_comp == 2'd2) && (em_idx == p1_samples - 13'd1);
    wire [11:0] em_abs_x = p1_full_x ? {cur_ctu_x,em_x} : {1'b0,cur_ctu_x,em_x[4:0]};
    wire [11:0] em_abs_y = p1_full_y ? {cur_ctu_y,em_y} : {1'b0,cur_ctu_y,em_y[4:0]};
    wire [11:0] em_min_pic_x = p1_full_x ? filter_x_min_r : (filter_x_min_r >> 1);
    wire [11:0] em_max_pic_x = (p1_full_x ? filter_x_end_r : (filter_x_end_r >> 1)) - 12'd1;
    wire [11:0] em_min_pic_y = p1_full_y ? filter_y_min_r : (filter_y_min_r >> 1);
    wire [11:0] em_max_pic_y = (p1_full_y ? filter_y_end_r : (filter_y_end_r >> 1)) - 12'd1;
    wire        em_eo_pic_bnd =
        (p1_ec == 2'd0 && (em_abs_x == em_min_pic_x || em_abs_x == em_max_pic_x)) ||
        (p1_ec == 2'd1 && (em_abs_y == em_min_pic_y || em_abs_y == em_max_pic_y)) ||
        ((p1_ec == 2'd2 || p1_ec == 2'd3) &&
         (em_abs_x == em_min_pic_x || em_abs_y == em_min_pic_y || em_abs_x == em_max_pic_x || em_abs_y == em_max_pic_y));

    wire [11:0] nbr_top_idx_y = ({6'd0, cur_ctu_x} << 6) + {6'd0, em_x};
    wire [11:0] nbr_top_idx_c = full_x ? nbr_top_idx_y : {1'b0,cur_ctu_x,em_x[4:0]};
    wire [PIXEL_WIDTH-1:0] nbr_left_y_m1 = (em_y == 6'd0) ? 10'd0 :
                               ((p1_comp == 2'd0) ? col_buf_luma[col_y_addr(proc_bank,em_y - 6'd1,5)] :
                                (p1_comp == 2'd1) ? col_buf_cb[col_c_addr(proc_bank,em_y - 6'd1,5)] :
                                                    col_buf_cr[col_c_addr(proc_bank,em_y - 6'd1,5)]);
    wire [PIXEL_WIDTH-1:0] nbr_left_y_0  = (p1_comp == 2'd0) ? col_buf_luma[col_y_addr(proc_bank,em_y,5)] :
                               (p1_comp == 2'd1) ? col_buf_cb[col_c_addr(proc_bank,em_y,5)] :
                                                   col_buf_cr[col_c_addr(proc_bank,em_y,5)];
    wire [PIXEL_WIDTH-1:0] nbr_left_y_p1 = (em_y >= em_max_y) ? 10'd0 :
                               ((p1_comp == 2'd0) ? col_buf_luma[col_y_addr(proc_bank,em_y + 6'd1,5)] :
                                (p1_comp == 2'd1) ? col_buf_cb[col_c_addr(proc_bank,em_y + 6'd1,5)] :
                                                    col_buf_cr[col_c_addr(proc_bank,em_y + 6'd1,5)]);
    wire [PIXEL_WIDTH-1:0] nbr_top_x_m1  = (em_x == 6'd0) ? ((!col_start_r && !row_start_r) ? corner_buf_luma[4][5] : 10'd0) :
                               ((p1_comp == 2'd0) ? cur_line_y4[cl_rb_y] :
                                (p1_comp == 2'd1) ? cur_line_cb2[cl_rb_c] : cur_line_cr2[cl_rb_c]);
    wire [PIXEL_WIDTH-1:0] nbr_top_x_0   = (p1_comp == 2'd0) ? cur_line_y4[cl_ra_y] :
                               (p1_comp == 2'd1) ? cur_line_cb2[cl_ra_c] : cur_line_cr2[cl_ra_c];
    wire [PIXEL_WIDTH-1:0] nbr_top_x_p1  = (p1_comp == 2'd0) ? ((em_x == 6'd63) ? (has_right_ctu_r ? cur_line_y_r4_p1 : 10'd0) :
                                                    (((nbr_top_idx_y + 12'd1) < eff_pic_w) ? cur_line_y4[cl_rc_y] : 10'd0)) :
                               (p1_comp == 2'd1) ? ((em_x == c_max_x) ? (has_right_ctu_r ? cur_line_cb_r2_p1 : 10'd0) :
                                                    (((nbr_top_idx_c + 12'd1) < chroma_pic_w) ? cur_line_cb2[cl_rc_c] : 10'd0)) :
                                                   ((em_x == c_max_x) ? (has_right_ctu_r ? cur_line_cr_r2_p1 : 10'd0) :
                                                    (((nbr_top_idx_c + 12'd1) < chroma_pic_w) ? cur_line_cr2[cl_rc_c] : 10'd0));
    wire [PIXEL_WIDTH-1:0] nbr_tl_val    = (p1_comp == 2'd0) ? corner_buf_luma[4][5] :
                               (p1_comp == 2'd1) ? corner_buf_cb[2][5] :
                                                   corner_buf_cr[2][5];

    reg [PIXEL_WIDTH-1:0] em_n0_comb, em_n1_comb;
    always @(*) begin
        em_n0_comb = 10'd0;
        em_n1_comb = 10'd0;
        case (p1_ec)
            2'd0: begin // Horizontal: (x-1,y) and (x+1,y)
                em_n0_comb = (em_x > 6'd0) ? win_m0 : ((!col_start_r) ? nbr_left_y_0 : 10'd0);
                em_n1_comb = (em_x < em_max_x) ? p1_eo_win_m2 : 10'd0;
            end
            2'd1: begin // Vertical: (x,y-1) and (x,y+1)
                em_n0_comb = (em_y > 6'd0) ? win_t1 : ((!row_start_r) ? nbr_top_x_0 : 10'd0);
                em_n1_comb = (em_y < em_max_y) ? win_b1 : 10'd0;
            end
            2'd2: begin // 135 deg: (x-1,y-1) and (x+1,y+1)
                if (em_x > 6'd0 && em_y > 6'd0)
                    em_n0_comb = win_t0;
                else if (em_x == 6'd0 && em_y == 6'd0)
                    em_n0_comb = (!col_start_r && !row_start_r) ? nbr_tl_val : 10'd0;
                else if (em_x == 6'd0)
                    em_n0_comb = (!col_start_r) ? nbr_left_y_m1 : 10'd0;
                else
                    em_n0_comb = (!row_start_r) ? nbr_top_x_m1 : 10'd0;
                em_n1_comb = (em_x < em_max_x && em_y < em_max_y) ? p1_eo_win_b2 : 10'd0;
            end
            default: begin // 45 deg: (x+1,y-1) and (x-1,y+1)
                if (em_y > 6'd0 && em_x < em_max_x)
                    em_n0_comb = p1_eo_win_t2;
                else if ((em_y == 6'd0) && (!row_start_r) && ((em_x < em_max_x) || has_right_ctu_r))
                    em_n0_comb = nbr_top_x_p1;
                else
                    em_n0_comb = 10'd0;

                if (em_x > 6'd0 && em_y < em_max_y)
                    em_n1_comb = win_b0;
                else if (em_x == 6'd0 && em_y < em_max_y)
                    em_n1_comb = (!col_start_r) ? nbr_left_y_p1 : 10'd0;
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

    wire [4:0]        s2_band_diff = (s2_c_pix >> (sample_depth-5)) - s2_bo_bp;
    wire              s2_bo_match  = (s2_band_diff < 5'd4);
    wire signed [1:0] s2_eo_s0     = (s2_c_pix > s2_n0) ? 2'sd1 : ((s2_c_pix < s2_n0) ? -2'sd1 : 2'sd0);
    wire signed [1:0] s2_eo_s1     = (s2_c_pix > s2_n1) ? 2'sd1 : ((s2_c_pix < s2_n1) ? -2'sd1 : 2'sd0);
    wire signed [2:0] s2_eo_idx    = $signed({s2_eo_s0[1], s2_eo_s0}) + $signed({s2_eo_s1[1], s2_eo_s1});
    wire [2:0]        s2_eo_cat    = s2_eo_idx[2:0] + 3'd2;

    reg signed [4:0]  s2_sel_off;
    reg signed [PIXEL_WIDTH+1:0] s2_sao_sum;
    reg [PIXEL_WIDTH-1:0]         s2_sao_pix;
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
        s2_sao_sum = $signed({2'b00, s2_c_pix}) + $signed({{(PIXEL_WIDTH-3){s2_sel_off[4]}}, s2_sel_off});
        if (s2_sao_sum < 12'sd0)
            s2_sao_pix = 10'd0;
        else if (s2_sao_sum > max_pel)
            s2_sao_pix = max_pel[PIXEL_WIDTH-1:0];
        else
            s2_sao_pix = s2_sao_sum[PIXEL_WIDTH-1:0];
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
                            if (mono || d_rd_comp == 2'd2)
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
    wire p1_in_active_dump = p1_step < p1_samples;
    wire [2*C_BITS-1:0] fill_c_wr_addr = c_address(in_y,in_x);
    wire [2*C_BITS-1:0] db_c_wr_addr = c_address(db_pix_wr_y,db_pix_wr_x);

    // Bank 0 pixel BRAMs
    always @(posedge clk) begin
        if (fill_accept && !fill_bank) begin
            case (in_comp)
                2'd0: luma_ram_0[{in_y[5:0], in_x[5:0]}] <= in_pixel;
                2'd1: cb_ram_0  [fill_c_wr_addr] <= in_pixel;
                2'd2: cr_ram_0  [fill_c_wr_addr] <= in_pixel;
                default: ;
            endcase
        end else if ((filter_state != S_FILL) && !proc_bank && db_pix_wr_valid && db_pix_wr_ready && !db_pix_wr_neighbor) begin
            case (db_pix_wr_comp)
                2'd0: luma_ram_0[{db_pix_wr_y[5:0], db_pix_wr_x[5:0]}] <= db_pix_wr_data;
                2'd1: cb_ram_0  [db_c_wr_addr] <= db_pix_wr_data;
                2'd2: cr_ram_0  [db_c_wr_addr] <= db_pix_wr_data;
                default: ;
            endcase
        end
    end

    // Bank 1 pixel BRAMs
    always @(posedge clk) begin
        if (fill_accept && fill_bank) begin
            case (in_comp)
                2'd0: luma_ram_1[{in_y[5:0], in_x[5:0]}] <= in_pixel;
                2'd1: cb_ram_1  [fill_c_wr_addr] <= in_pixel;
                2'd2: cr_ram_1  [fill_c_wr_addr] <= in_pixel;
                default: ;
            endcase
        end else if ((filter_state != S_FILL) && proc_bank && db_pix_wr_valid && db_pix_wr_ready && !db_pix_wr_neighbor) begin
            case (db_pix_wr_comp)
                2'd0: luma_ram_1[{db_pix_wr_y[5:0], db_pix_wr_x[5:0]}] <= db_pix_wr_data;
                2'd1: cb_ram_1  [db_c_wr_addr] <= db_pix_wr_data;
                2'd2: cr_ram_1  [db_c_wr_addr] <= db_pix_wr_data;
                default: ;
            endcase
        end
    end

    // Deblock modifies active local strips (cur_line_* for cur_ctu_x) or backing
    // BRAM (cur_ctu_x - 1 on vert edge). S_DUMP streams bottom strip directly to
    // backing BRAM while reading old cur_line_* for corner preservation.
    wire dumping = filter_state==S_DUMP;
    wire loading_top = filter_state==S_LOAD_TOP;
    wire saving_top  = filter_state==S_SAVE_TOP;
    wire db_border = db_pix_wr_valid && db_pix_wr_ready && db_pix_wr_neighbor;
    wire dump_border = filter_state==S_DUMP && p1_valid && p1_in_active_dump &&
                       !dump_stall && !dump_wait_drain;
    wire [1:0] border_plane = dumping ? p1_comp : db_pix_wr_comp;
    wire [PIXEL_WIDTH-1:0] border_data = dumping ? p1_pix : db_pix_wr_data;
    wire is_y_border = border_plane == 0;
    // Deblock addresses wrap in a 6-bit domain, including negative
    // taps on subsampled planes. Normalize before selecting border storage.
    wire [5:0] border_x = dumping ? p1_wx : db_pix_wr_x & (is_y_border ? 6'd63 : c_max_x);
    wire [5:0] border_y = dumping ? p1_wy : db_pix_wr_y & (is_y_border ? 6'd63 : c_max_y);
    wire [2:0] border_col = border_x - (is_y_border ? 6'd58 : c_col_start);
    wire [2:0] border_row = border_y - (is_y_border ? 6'd59 : c_row_start);
    wire in_bottom = border_y >= (is_y_border ? 6'd59 : c_row_start);
    wire in_right = border_x >= (is_y_border ? 6'd58 : c_col_start);
    wire db_to_corner = db_pix_wr_corner && border_y >= (is_y_border ? 6'd60 : (c_row_start + 6'd1));
    wire col_write = (dump_border && in_right) ||
        (db_border && (db_pix_wr_corner ? !db_to_corner : db_pix_wr_is_vert));
    wire cur_line_write = db_border && !db_pix_wr_corner && !db_pix_wr_is_vert;
    wire line_bram_write = (dump_border && in_bottom) ||
        (db_border && !db_pix_wr_corner && db_pix_wr_is_vert && in_bottom && cur_ctu_x != 0);
    wire corner_write = (dump_border && in_right && in_bottom) || (db_border && db_to_corner);
    wire [5:0] line_ctu_x = cur_ctu_x - (!dumping && db_pix_wr_is_vert ? 6'd1 : 6'd0);
    wire [9:0] col_y_wr = col_y_addr(proc_bank ^ dumping,border_y,border_col);
    wire [C_BITS+3:0] col_c_wr = col_c_addr(proc_bank ^ dumping,border_y,border_col);

    assign cl_ra_y = (filter_state == S_DB)     ? db_pix_rd_x[5:0] :
                     (filter_state == S_NBR_EO) ? neo_x :
                     (dumping && in_bottom)     ? border_x : em_x;
    assign cl_rb_y = (filter_state == S_NBR_EO)
                     ? ((neo_reg == 2'd1 && neo_tx_a >= 8'sd0 && neo_tx_a < 8'sd64) ? neo_tx_a[5:0] : 6'd0)
                     : (em_x - 6'd1);
    assign cl_rc_y = (filter_state == S_NBR_EO)
                     ? ((neo_reg == 2'd1 && neo_tx_b >= 8'sd0 && neo_tx_b < 8'sd64) ? neo_tx_b[5:0] : 6'd0)
                     : (em_x + 6'd1);

    assign cl_ra_c = cl_ra_y[C_BITS-1:0];
    assign cl_rb_c = cl_rb_y[C_BITS-1:0];
    assign cl_rc_c = cl_rc_y[C_BITS-1:0];

    // Single-port backing BRAM addresses & read registers
    wire [LINE_Y_BITS-1:0] load_y_addr =
        (top_load_cnt < 7'd64) ? {cur_ctu_x, top_load_cnt[5:0]} :
        ((top_load_cnt == 7'd64) && ({1'b0, cur_ctu_x} + 7'd1 < {1'b0, eff_ctu_cols})) ? {cur_ctu_x + 6'd1, 6'd0} :
        {LINE_Y_BITS{1'b0}};
    wire [LINE_C_BITS-1:0] load_c_addr =
        (top_load_cnt < c_width) ? {cur_ctu_x,top_load_cnt[C_BITS-1:0]} :
        ((top_load_cnt == c_width) && has_right_ctu_r) ?
            {cur_ctu_x + 6'd1,{C_BITS{1'b0}}} : {LINE_C_BITS{1'b0}};
    wire [LINE_Y_BITS-1:0] lby_addr = loading_top ? load_y_addr : {line_ctu_x, border_x};
    wire [LINE_C_BITS-1:0] lbc_addr = loading_top ? load_c_addr : {line_ctu_x, border_x[C_BITS-1:0]};

    reg [PIXEL_WIDTH-1:0] line_buf_y_r0_q,  line_buf_y_r1_q,  line_buf_y_r2_q,  line_buf_y_r3_q,  line_buf_y_r4_q;
    reg [PIXEL_WIDTH-1:0] line_buf_cb_r0_q, line_buf_cb_r1_q, line_buf_cb_r2_q;
    reg [PIXEL_WIDTH-1:0] line_buf_cr_r0_q, line_buf_cr_r1_q, line_buf_cr_r2_q;

    always @(posedge clk) begin
        if (line_bram_write && border_plane==0 && border_row==3'd0) line_buf_y_r0[lby_addr] <= border_data;
        line_buf_y_r0_q <= line_buf_y_r0[lby_addr];
        if (line_bram_write && border_plane==0 && border_row==3'd1) line_buf_y_r1[lby_addr] <= border_data;
        line_buf_y_r1_q <= line_buf_y_r1[lby_addr];
        if (line_bram_write && border_plane==0 && border_row==3'd2) line_buf_y_r2[lby_addr] <= border_data;
        line_buf_y_r2_q <= line_buf_y_r2[lby_addr];
        if (line_bram_write && border_plane==0 && border_row==3'd3) line_buf_y_r3[lby_addr] <= border_data;
        line_buf_y_r3_q <= line_buf_y_r3[lby_addr];
        if (line_bram_write && border_plane==0 && border_row==3'd4) line_buf_y_r4[lby_addr] <= border_data;
        line_buf_y_r4_q <= line_buf_y_r4[lby_addr];

        if (line_bram_write && border_plane==1 && border_row[1:0]==2'd0) line_buf_cb_r0[lbc_addr] <= border_data;
        line_buf_cb_r0_q <= line_buf_cb_r0[lbc_addr];
        if (line_bram_write && border_plane==1 && border_row[1:0]==2'd1) line_buf_cb_r1[lbc_addr] <= border_data;
        line_buf_cb_r1_q <= line_buf_cb_r1[lbc_addr];
        if (line_bram_write && border_plane==1 && border_row[1:0]==2'd2) line_buf_cb_r2[lbc_addr] <= border_data;
        line_buf_cb_r2_q <= line_buf_cb_r2[lbc_addr];

        if (line_bram_write && border_plane==2 && border_row[1:0]==2'd0) line_buf_cr_r0[lbc_addr] <= border_data;
        line_buf_cr_r0_q <= line_buf_cr_r0[lbc_addr];
        if (line_bram_write && border_plane==2 && border_row[1:0]==2'd1) line_buf_cr_r1[lbc_addr] <= border_data;
        line_buf_cr_r1_q <= line_buf_cr_r1[lbc_addr];
        if (line_bram_write && border_plane==2 && border_row[1:0]==2'd2) line_buf_cr_r2[lbc_addr] <= border_data;
        line_buf_cr_r2_q <= line_buf_cr_r2[lbc_addr];
    end

    // Single-port BRAM for top_map_mem
    localparam integer TOP_MAP_BITS = $clog2(CTU_COLS * 16);
    wire [9:0] top_map_addr_full = saving_top ? {cur_ctu_x, top_save_cnt} : {cur_ctu_x, top_load_cnt[3:0]};
    wire [TOP_MAP_BITS-1:0] top_map_addr = top_map_addr_full[TOP_MAP_BITS-1:0];
    wire [81:0] top_map_wr_data = {
        proc_cu_map_pred_mode[(15*16) + top_save_cnt],
        proc_cu_map_cbf_luma[(15*16) + top_save_cnt],
        proc_cu_map_cbf_chroma[(15*16) + top_save_cnt],
        motion_bottom[73*top_save_cnt +: 73],
        proc_cu_map_qp[((15*16) + top_save_cnt)*6 +: 6]
    };
    always @(posedge clk) begin
        if (saving_top)
            top_map_mem[top_map_addr] <= top_map_wr_data;
        top_map_rd_q <= top_map_mem[top_map_addr];
    end

    // Distributed RAM for top_sao_mem (sync-only block prevents Synth 8-4767 FFs)
    always @(posedge clk) begin
        if (filter_state == S_DUMP && dump_wait_drain && dump_last_drained)
            top_sao_mem[cur_ctu_x] <= dump_eff_sao_pack;
        top_sao_rd_q <= top_sao_mem[cur_ctu_x];
    end

    always @(posedge clk) begin
        if (col_write && border_plane==0) col_buf_luma[col_y_wr] <= border_data;
        if (col_write && border_plane==1) col_buf_cb[col_c_wr] <= border_data;
        if (col_write && border_plane==2) col_buf_cr[col_c_wr] <= border_data;

        // 1-CTU local strip cache writes (preload in S_LOAD_TOP, horizontal DB updates in S_DB)
        if (loading_top && top_load_cnt >= 7'd1 && top_load_cnt <= 7'd64) begin : ld_cur_y_blk
            reg [5:0] ldx_y;
            ldx_y = top_load_cnt[5:0] - 6'd1;
            cur_line_y0[ldx_y] <= row_start_r ? 10'd0 : line_buf_y_r0_q;
            cur_line_y1[ldx_y] <= row_start_r ? 10'd0 : line_buf_y_r1_q;
            cur_line_y2[ldx_y] <= row_start_r ? 10'd0 : line_buf_y_r2_q;
            cur_line_y3[ldx_y] <= row_start_r ? 10'd0 : line_buf_y_r3_q;
            cur_line_y4[ldx_y] <= row_start_r ? 10'd0 : line_buf_y_r4_q;
        end else if (cur_line_write && border_plane==0) begin
            case (border_row)
                3'd0: cur_line_y0[border_x] <= border_data;
                3'd1: cur_line_y1[border_x] <= border_data;
                3'd2: cur_line_y2[border_x] <= border_data;
                3'd3: cur_line_y3[border_x] <= border_data;
                default: cur_line_y4[border_x] <= border_data;
            endcase
        end
        if (loading_top && top_load_cnt == 7'd65)
            cur_line_y_r4_p1 <= (!row_start_r && has_right_ctu_r) ? line_buf_y_r4_q : 10'd0;

        if (loading_top && top_load_cnt >= 7'd1 && top_load_cnt <= c_width) begin : ld_cur_c_blk
            reg [C_BITS-1:0] ldx_c;
            ldx_c = top_load_cnt[C_BITS-1:0] - 1'b1;
            cur_line_cb0[ldx_c] <= row_start_r ? 10'd0 : line_buf_cb_r0_q;
            cur_line_cb1[ldx_c] <= row_start_r ? 10'd0 : line_buf_cb_r1_q;
            cur_line_cb2[ldx_c] <= row_start_r ? 10'd0 : line_buf_cb_r2_q;
            cur_line_cr0[ldx_c] <= row_start_r ? 10'd0 : line_buf_cr_r0_q;
            cur_line_cr1[ldx_c] <= row_start_r ? 10'd0 : line_buf_cr_r1_q;
            cur_line_cr2[ldx_c] <= row_start_r ? 10'd0 : line_buf_cr_r2_q;
        end else if (cur_line_write && border_plane==1) begin
            case (border_row[1:0])
                2'd0: cur_line_cb0[border_x[C_BITS-1:0]] <= border_data;
                2'd1: cur_line_cb1[border_x[C_BITS-1:0]] <= border_data;
                default: cur_line_cb2[border_x[C_BITS-1:0]] <= border_data;
            endcase
        end else if (cur_line_write && border_plane==2) begin
            case (border_row[1:0])
                2'd0: cur_line_cr0[border_x[C_BITS-1:0]] <= border_data;
                2'd1: cur_line_cr1[border_x[C_BITS-1:0]] <= border_data;
                default: cur_line_cr2[border_x[C_BITS-1:0]] <= border_data;
            endcase
        end
        if (loading_top && top_load_cnt == c_width + 7'd1) begin
            cur_line_cb_r2_p1 <= (!row_start_r && has_right_ctu_r) ? line_buf_cb_r2_q : 10'd0;
            cur_line_cr_r2_p1 <= (!row_start_r && has_right_ctu_r) ? line_buf_cr_r2_q : 10'd0;
        end

        if (corner_write) begin
            case (border_plane)
                2'd0: corner_buf_luma[border_row][border_col] <=
                    dumping ? read_cur_line(2'd0, border_row, 2'd0) : db_pix_wr_data;
                2'd1: corner_buf_cb[border_row[1:0]][border_col] <=
                    dumping ? read_cur_line(2'd1, border_row, 2'd0) : db_pix_wr_data;
                2'd2: corner_buf_cr[border_row[1:0]][border_col] <=
                    dumping ? read_cur_line(2'd2, border_row, 2'd0) : db_pix_wr_data;
                default: ;
            endcase
        end
    end

    //=========================================================================
    // Main FSM & 2-Slot Output Skid Buffer
    //=========================================================================
    // Fill and dump advance on different handshakes.
    tile_cursor #(.COLS(CTU_COLS),.ROWS((FRAME_HEIGHT+63)/64)) u_fill_grid(
        .clk(clk),.rst_n(rst_n),.clear(eff_seq_clear),.advance(ctu_recon_done),
        .xheads(xheads),.yheads(yheads),.x(fill_ctu_x),.y(fill_ctu_y),
        .active_cols(eff_ctu_cols),.active_rows(eff_ctu_rows));
    tile_cursor #(.COLS(CTU_COLS),.ROWS((FRAME_HEIGHT+63)/64)) u_filter_grid(
        .clk(clk),.rst_n(rst_n),.clear(eff_seq_clear),
        .advance(ctu_save_done),
        .xheads(xheads),.yheads(yheads),.x(cur_ctu_x),.y(cur_ctu_y),
        .tile_start_x(tile_start_x),.tile_start_y(tile_start_y),.tile_end_x(tile_end_x),.tile_end_y(tile_end_y),
        .active_cols(eff_ctu_cols),.active_rows(eff_ctu_rows));
    assign dump_last_drained = (!out_valid_r && !skid_valid_r);
    wire pre_out_push      = pre_out_valid && pre_out_ready;
    wire out_pop           = out_valid_r && out_ready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            filter_state           <= S_FILL;
            top_load_cnt           <= 7'd0;
            top_save_cnt           <= 4'd0;
            fill_bank              <= 1'b0;
            proc_bank              <= 1'b0;
            bank_full              <= 2'b00;
            bank_ctu_addr[0]       <= 0;
            bank_ctu_addr[1]       <= 0;
            bank_ctu_qp[0]         <= 6'd0;
            bank_ctu_qp[1]         <= 6'd0;
            pixel_count            <= 14'd0;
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
            cur_top_sao            <= 162'd0;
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
            tile_start_x_r   <= 6'd0;
            tile_start_y_r   <= 6'd0;
            tile_end_x_r     <= CTU_COLS[6:0];
            tile_end_y_r     <= ((FRAME_HEIGHT + 63) / 64);
            col_start_r      <= 1'b1;
            row_start_r      <= 1'b1;
            row_end_r        <= 1'b0;
            has_right_ctu_r  <= (CTU_COLS > 1);
            filter_x_min_r   <= 12'd0;
            filter_x_end_r   <= FRAME_WIDTH[11:0];
            filter_y_min_r   <= 12'd0;
            filter_y_end_r   <= FRAME_HEIGHT[11:0];
        end else if (eff_seq_clear) begin
            filter_state           <= S_FILL;
            top_load_cnt           <= 7'd0;
            top_save_cnt           <= 4'd0;
            fill_bank              <= 1'b0;
            proc_bank              <= 1'b0;
            bank_full              <= 2'b00;
            bank_ctu_addr[0]       <= 0;
            bank_ctu_addr[1]       <= 0;
            bank_ctu_qp[0]         <= 6'd0;
            bank_ctu_qp[1]         <= 6'd0;
            pixel_count            <= 14'd0;
            dump_wait_drain        <= 1'b0;
            out_valid_r            <= 1'b0;
            skid_valid_r           <= 1'b0;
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
            cur_top_sao            <= 162'd0;
            neo_issue_active       <= 1'b0;
            n1_valid               <= 1'b0;
            tile_start_x_r         <= 6'd0;
            tile_start_y_r         <= 6'd0;
            tile_end_x_r           <= {1'b0, eff_ctu_cols};
            tile_end_y_r           <= {1'b0, eff_ctu_rows};
            col_start_r            <= 1'b1;
            row_start_r            <= 1'b1;
            row_end_r              <= 1'b0;
            has_right_ctu_r        <= (eff_ctu_cols > 6'd1);
            filter_x_min_r         <= 12'd0;
            filter_x_end_r         <= eff_pic_w;
            filter_y_min_r         <= 12'd0;
            filter_y_end_r         <= eff_pic_h;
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
                    pixel_count              <= 14'd0;
                    bank_full[fill_bank]     <= 1'b1;
                    bank_ctu_addr[fill_bank] <= ctu_addr;
                    bank_ctu_qp[fill_bank]   <= ctu_qp;
                    fill_bank                <= ~fill_bank;
                end else begin
                    pixel_count <= pixel_count + 14'd1;
                end
            end

            case (filter_state)
                S_FILL: begin
                    if (bank_full[proc_bank]) begin
                        top_load_cnt <= 7'd0;
                        filter_state <= S_LOAD_TOP;
                    end
                end
                S_LOAD_TOP: begin
                    if (top_load_cnt == 7'd0) begin
                        tile_start_x_r  <= tile_start_x;
                        tile_start_y_r  <= tile_start_y;
                        tile_end_x_r    <= tile_end_x;
                        tile_end_y_r    <= tile_end_y;
                        col_start_r     <= col_start;
                        row_start_r     <= row_start;
                        row_end_r       <= row_end;
                        has_right_ctu_r <= has_right_ctu;
                        filter_x_min_r  <= filter_x_min;
                        filter_x_end_r  <= filter_x_end;
                        filter_y_min_r  <= filter_y_min;
                        filter_y_end_r  <= filter_y_end;
                    end
                    if (top_load_cnt == 7'd1)
                        cur_top_sao <= row_start_r ? 162'd0 : top_sao_rd_q;
                    if (top_load_cnt < 7'd65) begin
                        top_load_cnt <= top_load_cnt + 7'd1;
                    end else begin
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
                    $display("Time=%0t: [INLOOP_FILTERS] SAO Stats complete. Starting fused SAO+Dump...", $time);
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
                        dump_wait_drain        <= 1'b0;
                        top_save_cnt           <= 4'd0;
                        filter_state           <= S_SAVE_TOP;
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
                            top_left_sao_type      <= cur_top_sao_type;
                            top_left_sao_eo_class  <= cur_top_sao_eo_class;
                            top_left_sao_eo_offset <= cur_top_sao_eo_offset;
                            top_left_sao_band_pos  <= cur_top_sao_band_pos;
                            top_left_sao_bo_offset <= cur_top_sao_bo_offset;
                        end
                    end
                end
                S_SAVE_TOP: begin
                    if (top_save_cnt < 4'd15) begin
                        top_save_cnt <= top_save_cnt + 4'd1;
                    end else begin
                        filter_state           <= S_FILL;
                        bank_full[proc_bank]   <= 1'b0;
                        proc_bank              <= ~proc_bank;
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
                            (db_pix_wr_y >= (db_pix_wr_comp == 2'd0 ? 6'd60 : (c_row_start + 6'd1))) :
                            (!db_pix_wr_is_vert);
    wire db_wr_is_left_ctu = db_pix_wr_corner ? 
                             1'b1 :
                             db_pix_wr_is_vert;

    integer px,py;
    always @(posedge clk) begin
        if (eff_seq_clear) begin
            protect_map[0] <= 64'd0;
            protect_map[1] <= 64'd0;
            protect_left   <= 8'd0;
            protect_corner <= 1'b0;
        end else begin
            if(map_update_valid && !map_update_cbf_only)
                for(py=0;py<8;py=py+1)
                    for(px=0;px<8;px=px+1)
                        if(map_mask[py*32+px*2])
                            protect_map[fill_bank][py*8+px]<=map_protected===1'b1;
            if(ctu_save_done) begin
                protect_top[cur_ctu_x]<=protect_cur[63:56];
                protect_corner<=protect_top[cur_ctu_x][7];
                for(py=0;py<8;py=py+1) protect_left[py]<=protect_cur[py*8+7];
            end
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

    wire [11:0] db_nbr_ctu_x = (db_wr_is_left_ctu && !col_start_r) ? ({6'd0, cur_ctu_x} - 12'd1) : {6'd0, cur_ctu_x};
    wire [11:0] db_nbr_ctu_y = (db_wr_is_top_ctu  && !row_start_r) ? ({6'd0, cur_ctu_y} - 12'd1) : {6'd0, cur_ctu_y};
    wire [11:0] db_nbr_abs_x = (db_pix_wr_comp == 2'd0 || full_x) ?
                               ((db_nbr_ctu_x << 6) + {6'd0, db_pix_wr_x[5:0]}) :
                               ((db_nbr_ctu_x << 5) + {7'd0, db_pix_wr_x[4:0]});
    wire [11:0] db_nbr_abs_y = (db_pix_wr_comp == 2'd0 || full_y) ?
                               ((db_nbr_ctu_y << 6) + {6'd0, db_pix_wr_y[5:0]}) :
                               ((db_nbr_ctu_y << 5) + {7'd0, db_pix_wr_y[4:0]});

    // Apply neighbor CTU BO on DPB-bound post-DB neighbor writes (while col/line/corner SRAMs remain pre-SAO)
    wire [5:0]  db_nbr_sao_type_w = (db_wr_is_top_ctu && db_wr_is_left_ctu) ? top_left_sao_type :
                                    db_wr_is_top_ctu                        ? cur_top_sao_type :
                                    db_wr_is_left_ctu                       ? left_sao_type : 6'd0;
    wire [14:0] db_nbr_band_pos_w = (db_wr_is_top_ctu && db_wr_is_left_ctu) ? top_left_sao_band_pos :
                                    db_wr_is_top_ctu                        ? cur_top_sao_band_pos :
                                    db_wr_is_left_ctu                       ? left_sao_band_pos : 15'd0;
    wire [59:0] db_nbr_bo_off_w   = (db_wr_is_top_ctu && db_wr_is_left_ctu) ? top_left_sao_bo_offset :
                                    db_wr_is_top_ctu                        ? cur_top_sao_bo_offset :
                                    db_wr_is_left_ctu                       ? left_sao_bo_offset : 60'd0;

    wire [1:0]  db_nbr_comp_type  = (db_pix_wr_comp == 2'd0) ? db_nbr_sao_type_w[1:0] :
                                    (db_pix_wr_comp == 2'd1) ? db_nbr_sao_type_w[3:2] : db_nbr_sao_type_w[5:4];
    wire [4:0]  db_nbr_comp_bp    = (db_pix_wr_comp == 2'd0) ? db_nbr_band_pos_w[4:0] :
                                    (db_pix_wr_comp == 2'd1) ? db_nbr_band_pos_w[9:5] : db_nbr_band_pos_w[14:10];
    wire [19:0] db_nbr_comp_bo    = (db_pix_wr_comp == 2'd0) ? db_nbr_bo_off_w[19:0] :
                                    (db_pix_wr_comp == 2'd1) ? db_nbr_bo_off_w[39:20] : db_nbr_bo_off_w[59:40];

    wire [4:0]  db_nbr_band_diff  = (db_pix_wr_data >> (sample_depth-5)) - db_nbr_comp_bp;
    wire        db_nbr_bo_match   = sao_enable && (db_nbr_comp_type == 2'd2) && (db_nbr_band_diff < 5'd4);
    reg signed [4:0]  db_nbr_sel_off;
    reg signed [PIXEL_WIDTH+1:0] db_nbr_sao_sum;
    reg [PIXEL_WIDTH-1:0]         db_nbr_sao_pixel;

    always @(*) begin
        case (db_nbr_band_diff[1:0])
            2'd0: db_nbr_sel_off = db_nbr_comp_bo[4:0];
            2'd1: db_nbr_sel_off = db_nbr_comp_bo[9:5];
            2'd2: db_nbr_sel_off = db_nbr_comp_bo[14:10];
            2'd3: db_nbr_sel_off = db_nbr_comp_bo[19:15];
        endcase
        if (db_nbr_bo_match) begin
            db_nbr_sao_sum = $signed({2'b00, db_pix_wr_data}) + $signed({{(PIXEL_WIDTH-3){db_nbr_sel_off[4]}}, db_nbr_sel_off});
            if (db_nbr_sao_sum < 12'sd0)
                db_nbr_sao_pixel = 10'd0;
            else if (db_nbr_sao_sum > max_pel)
                db_nbr_sao_pixel = max_pel[PIXEL_WIDTH-1:0];
            else
                db_nbr_sao_pixel = db_nbr_sao_sum[PIXEL_WIDTH-1:0];
        end else begin
            db_nbr_sao_sum   = $signed({2'b00, db_pix_wr_data});
            db_nbr_sao_pixel = db_pix_wr_data;
        end
    end

    assign db_nbr_in_bounds = (db_pix_wr_comp == 2'd0)
        ? ((db_nbr_abs_x < eff_pic_w) && (db_nbr_abs_y < eff_pic_h))
        : ((db_nbr_abs_x < chroma_pic_w) && (db_nbr_abs_y < chroma_pic_h));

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
            if (ctu_save_done) begin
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
