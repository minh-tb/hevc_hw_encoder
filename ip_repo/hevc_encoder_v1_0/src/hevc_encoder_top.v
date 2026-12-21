`timescale 1ns / 1ps
//=============================================================================
// hevc_encoder_top.v
// Top-Level Integration for HEVC Hardware Encoder
//
// Wires all subsystems together based on the port connection map.
//=============================================================================

`include "parameter_pkg.vh"
`include "hevc_interfaces.vh"


module hevc_encoder_top #(
    parameter FRAME_WIDTH         = `DEFAULT_FRAME_WIDTH,
    parameter FRAME_HEIGHT        = `DEFAULT_FRAME_HEIGHT,
    parameter GOP_STRUCTURE       = `DEFAULT_GOP_STRUCTURE,  // 0: IPP, 1: IPBB (Low-Delay B), 2: Hierarchical B
    parameter [5:0]  BASE_QP      = `QP_DEFAULT,
    parameter        RC_ENABLE    = `RATE_CONTROL,
    parameter [15:0] TARGET_BITRATE_KBPS = `TARGET_BITRATE_DEFAULT,
    parameter        FAST_EARLY_CU_SPLIT = 0,
    parameter        EXTENDED_PROFILE_EN = 0
)(
    input  wire         clk,
    input  wire         rst_n,

    //=========================================================================
    // Host Control
    //=========================================================================
    input  wire         encode_start,
    input  wire [15:0]  total_frames,
    output wire         encode_done,
    output wire         frame_done,

    //=========================================================================
    // Input Video Stream (YUV 4:2:0)
    //=========================================================================
    input  wire         in_valid,
    output wire         in_ready,
    input  wire [(EXTENDED_PROFILE_EN ? 12 : 10)-1:0] in_pixel_y,
    input  wire [(EXTENDED_PROFILE_EN ? 12 : 10)-1:0] in_pixel_u,
    input  wire [(EXTENDED_PROFILE_EN ? 12 : 10)-1:0] in_pixel_v,

    //=========================================================================
    // Output Bitstream (Annex B Byte Stream)
    //=========================================================================
    output wire         out_valid,
    input  wire         out_ready,
    output wire [7:0]   out_byte,

    //=========================================================================
    // External Memory Interface (AXI4 to DRAM for Ref Frames)
    // Write Address Channel
    output wire         axi_awvalid,
    input  wire         axi_awready,
    output wire [32:0]  axi_awaddr,
    output wire [7:0]   axi_awlen,
    output wire [2:0]   axi_awsize,
    output wire [1:0]   axi_awburst,
    // Write Data Channel
    output wire         axi_wvalid,
    input  wire         axi_wready,
    output wire [255:0] axi_wdata,
    output wire [31:0]  axi_wstrb,
    output wire         axi_wlast,
    // Write Response
    input  wire         axi_bvalid,
    output wire         axi_bready,
    // Read Address Channel
    output wire         axi_arvalid,
    input  wire         axi_arready,
    output wire [32:0]  axi_araddr,
    output wire [7:0]   axi_arlen,
    output wire [2:0]   axi_arsize,
    output wire [1:0]   axi_arburst,
    // Read Data Channel
    input  wire         axi_rvalid,
    output wire         axi_rready,
    input  wire [255:0] axi_rdata,
    input  wire         axi_rlast,

    //=========================================================================
    // Runtime Dynamic Configuration & Status Interface
    //=========================================================================
    input  wire [5:0]   cfg_base_qp,
    input  wire [1:0]   cfg_gop_structure,
    input  wire         cfg_rc_enable,
    input  wire [15:0]  cfg_target_bitrate_kbps,
    input  wire         cfg_sao_enable,
    input  wire         cfg_aud_enable,
    input  wire         cfg_vui_enable,
    input  wire         cfg_sei_hash_enable,
    input  wire         cfg_mvd_l1_zero,
    input  wire         cfg_db_ctrl_en,
    input  wire         cfg_rt_fast_mode,
    input  wire         cfg_sdh_en,
    input  wire         cfg_rdoq_en,
    input  wire         cfg_ts_en,
    input  wire         cfg_aq_en,
    input  wire [2:0]   cfg_aq_strength,
    input  wire         cfg_slice_chroma_qp_en,
    input  wire         cfg_rqt_en,
    input  wire [1:0]   cfg_rqt_max_depth,
    input  wire         cfg_intra_nxn_en,
    input  wire         cfg_sub_pu_en,
    input  wire         cfg_amp_en,
    input  wire         cfg_bup_rdo_en,
    input  wire [3:0]   cfg_cu_mode_wpp,
    input  wire [31:0]  cfg_slice_tile_layout,
    output wire         cabac_record_overflow,
    output wire         ctu_read_limit_error,
    input  wire [31:0]  cfg_pred_scaling_tools,
    input  wire sl_we,
    input  wire [9:0] sl_addr,
    input  wire [7:0] sl_data,
    input  wire         cfg_cu64_skip_en,
    input  wire signed [3:0] cfg_db_beta_offset_div2,
    input  wire signed [3:0] cfg_db_tc_offset_div2,
    input  wire signed [4:0] cfg_pps_cb_qp_offset,
    input  wire signed [4:0] cfg_pps_cr_qp_offset,
    input  wire signed [4:0] cfg_slice_cb_qp_offset,
    input  wire signed [4:0] cfg_slice_cr_qp_offset,
    input  wire [11:0]  cfg_crop_right_px,
    input  wire [11:0]  cfg_crop_bottom_px,
    output wire [15:0]  status_vbv_fullness_pct,
    input  wire [11:0]  cfg_frame_width,
    input  wire [11:0]  cfg_frame_height,
    input  wire [7:0]   cfg_format,
    output reg  [32:0]  active_memory_end,
    output wire         segment_overflow
);
    localparam PIXEL_WIDTH = EXTENDED_PROFILE_EN ? 12 : 10;

    localparam SLICE_B = 2'd0;
    localparam SLICE_P = 2'd1;
    localparam SLICE_I = 2'd2;
    localparam integer CTU_COLS = (FRAME_WIDTH + `CTU_SIZE - 1) >> `CTU_SIZE_LOG2;

    //=========================================================================
    // Defensive Elaboration Guards & Sanity Checks
    //=========================================================================
    initial begin
        // --- Tier 1 Range Validation ---
        if (BASE_QP > 6'd51) begin
            $fatal(1, "[CONFIG ERROR] BASE_QP (%0d) out of range [0..51]!", BASE_QP);
        end
        if (PIXEL_WIDTH != 10 && PIXEL_WIDTH != 12) begin
            $fatal(1, "[CONFIG ERROR] PIXEL_WIDTH (%0d) unsupported! Must be 10 or 12.", PIXEL_WIDTH);
        end

        // --- Tier 2 Invariant Locks ---
        if (`CTU_SIZE != 64) begin
            $fatal(1, "[HARDWARE VIOLATION] CTU_SIZE is fixed to 64. Changing to %0d requires rebuilding partitioners, line buffers, and deblock SRAMs!", `CTU_SIZE);
        end
        if (`NUM_INTRA_MODES != 35) begin
            $fatal(1, "[SPEC VIOLATION] NUM_INTRA_MODES must be 35 per HEVC Clause 8.4.2.");
        end

        // --- Tier 3 Resolution Constraint (Dynamic HLS in param_set_writer) ---
        if (FRAME_WIDTH < 16 || FRAME_WIDTH > 4096 || (FRAME_WIDTH % 8 != 0)) begin
            $fatal(1, "[CONFIG ERROR] FRAME_WIDTH (%0d) must be a multiple of 8 in [16..4096]!", FRAME_WIDTH);
        end
        if (FRAME_HEIGHT < 16 || FRAME_HEIGHT > 4096 || (FRAME_HEIGHT % 8 != 0)) begin
            $fatal(1, "[CONFIG ERROR] FRAME_HEIGHT (%0d) must be a multiple of 8 in [16..4096]!", FRAME_HEIGHT);
        end
    end

    //=========================================================================
    // INTERNAL INTERCONNECT WIRES
    //=========================================================================
    reg               idct_start;
    reg               idct_start_pre;
    reg               idct_p2s_prep;
    reg               idct_active;

    //-------------------------------------------------------------------------
    // 1. Top-Level Control (GOP & Slice)
    //-------------------------------------------------------------------------
    wire        gop_frame_start;
    wire [15:0] gop_frame_poc;
    wire [1:0]  gop_frame_slice_type;
    wire [2:0]  gop_temporal_id;
    wire [5:0]  gop_nal_type;
    wire        gop_frame_done;

    wire        alloc_valid;
    wire        alloc_ready;
    wire [15:0] alloc_poc;
    wire [2:0]  alloc_slot;

    wire        free_valid;
    wire [2:0]  free_slot;

    // Latch the allocated slot at handshake time for stable write addressing
    reg [2:0]   latched_wr_slot;
    always @(posedge clk) begin
        if (!rst_n)
            latched_wr_slot <= 3'd0;
        else if (alloc_valid && alloc_ready)
            latched_wr_slot <= alloc_slot;
    end

    reg [3:0]  cu_mode_wpp;
    reg [31:0] layout_cfg;
    localparam integer CTU_ROWS         = (FRAME_HEIGHT + 63) / 64;
    localparam integer INIT_CTUS        = CTU_COLS * CTU_ROWS;
    localparam [23:0]  INIT_LUMA_PX     = FRAME_WIDTH * FRAME_HEIGHT;
    localparam [31:0]  INIT_CB_OFF      = INIT_LUMA_PX * 2;
    localparam [31:0]  INIT_CR_OFF      = INIT_CB_OFF + (INIT_LUMA_PX / 2);
    localparam [31:0]  INIT_SLOT_STRIDE = INIT_LUMA_PX * 3;
    localparam [32:0]  INIT_ORIG_BASE   = {9'd0, INIT_LUMA_PX} * 33'd24;
    localparam [32:0]  INIT_STAGE_BASE  = INIT_ORIG_BASE + (INIT_CTUS * (EXTENDED_PROFILE_EN ? 524288 : 262144));
    localparam [31:0]  INIT_RAW_DIV32   = ((FRAME_WIDTH + 7) / 8) * ((FRAME_HEIGHT + 7) / 8) * 30;
    localparam integer MF_COLS_INIT     = (FRAME_WIDTH + 15) / 16;
    localparam integer MF_ROWS_INIT     = (FRAME_HEIGHT + 15) / 16;

`ifdef SYNTHESIS
    wire [11:0] eff_cfg_w = (cfg_frame_width  != 12'd0) ? cfg_frame_width  : FRAME_WIDTH[11:0];
    wire [11:0] eff_cfg_h = (cfg_frame_height != 12'd0) ? cfg_frame_height : FRAME_HEIGHT[11:0];
`else
    wire        cw_known  = (^cfg_frame_width  === 1'b0) || (^cfg_frame_width  === 1'b1);
    wire        ch_known  = (^cfg_frame_height === 1'b0) || (^cfg_frame_height === 1'b1);
    wire [11:0] eff_cfg_w = (cw_known && (cfg_frame_width  != 12'd0)) ? cfg_frame_width  : FRAME_WIDTH[11:0];
    wire [11:0] eff_cfg_h = (ch_known && (cfg_frame_height != 12'd0)) ? cfg_frame_height : FRAME_HEIGHT[11:0];
`endif

    reg        geo_d1, geo_d2, core_encode_start;
    reg [11:0] active_w, active_h;
    reg [5:0]  active_ctu_cols, active_ctu_rows;
    reg [11:0] active_total_ctus;
    reg [7:0]  active_mf_cols, active_mf_rows;
    reg [23:0] active_luma_px;
    reg [31:0] active_cb_off, active_cr_off, active_slot_stride, active_raw_div32;
    reg [32:0] active_orig_base, active_stage_base, active_ibc_base;
    wire ibc_ctu_ready, ibc_idle, ibc_decided;
    reg [7:0] active_format;
    wire rdpcm_enabled = EXTENDED_PROFILE_EN && active_format[4];
    wire ibc_enabled = EXTENDED_PROFILE_EN && active_format[6];
    wire ibc_win,ibc_exact,ibc_mv_request,ibc_orig_read,ibc_out_valid,ibc_out_last;
    wire signed [11:0] ibc_dx,ibc_dy,ibc_mvd_x,ibc_mvd_y;
    wire [5:0] ibc_orig_x,ibc_orig_y;
    wire [4:0] ibc_out_x,ibc_out_y;
    wire [9:0] ibc_out_pixel;
    reg latched_ibc;
    // Keep IDR scheduling intra-only for temporal ME and the DPB. Its
    // signalled slice can still use explicit current-picture prediction.
    wire ibc_idr=ibc_enabled && gop_frame_slice_type==SLICE_I;
    wire [1:0] syntax_slice_type=ibc_idr ? SLICE_P : gop_frame_slice_type;
    wire palette_enabled = EXTENDED_PROFILE_EN && active_format[7];
    wire monochrome = EXTENDED_PROFILE_EN && (active_format[1:0] == 0);
    wire chroma_422 = EXTENDED_PROFILE_EN && (active_format[1:0] == 2);
    wire chroma_444 = EXTENDED_PROFILE_EN && (active_format[1:0] == 3);
    wire ccp_enabled = chroma_444 && active_format[5];
    wire chroma_full_height = chroma_422 || chroma_444;
    // The active picture owns its depth until all outstanding samples retire.
    wire [1:0] depth_code = EXTENDED_PROFILE_EN ? active_format[3:2] : 2'd1;
    wire [3:0] sample_depth = PIXEL_WIDTH == 10 ? 4'd10 :
                              depth_code == 0 ? 4'd8 : depth_code == 2 ? 4'd12 : 4'd10;
    wire [2:0] headroom = 14 - sample_depth;
    wire [PIXEL_WIDTH-1:0] mid_gray = 1 << (sample_depth-1);
    wire [PIXEL_WIDTH-1:0] max_pel = (1 << sample_depth)-1;
    wire signed [24:0] mc_round = 25'sd1 <<< (headroom-1);
    wire [31:0] layout_cb, layout_cr, layout_stride;
    wire [32:0] layout_source, layout_segment, layout_end;
    picture_memory_layout #(.EXTENDED_PROFILE_EN(EXTENDED_PROFILE_EN)) u_layout (
        .cfg_chroma_format(active_format[1:0]), .luma_samples(active_luma_px),
        .total_ctus(active_total_ctus), .cb_offset(layout_cb), .cr_offset(layout_cr),
        .slot_stride(layout_stride), .source_base(layout_source),
        .segment_base(layout_segment), .memory_end(layout_end)
    );
    wire [11:0] active_w_c = chroma_444 ? active_w : {1'b0, active_w[11:1]};
    wire [11:0] active_h_c = chroma_full_height ? active_h : {1'b0, active_h[11:1]};
    wire [5:0] chroma_last_x = chroma_444 ? 6'd63 : 6'd31;
    wire [5:0] chroma_last_y = chroma_full_height ? 6'd63 : 6'd31;
    // Constant physical row pitch per wrapper, regardless of runtime format.
    localparam C_PITCH_BITS = EXTENDED_PROFILE_EN ? 6 : 5;
    localparam C_ADDR_BITS = 2*C_PITCH_BITS;
    localparam C_RAM_STYLE = EXTENDED_PROFILE_EN ? "ultra" : "block";
    function automatic [C_ADDR_BITS-1:0] ctu_chroma_addr;
        input [5:0] row, col;
        begin
            ctu_chroma_addr = {row[C_PITCH_BITS-1:0],col[C_PITCH_BITS-1:0]};
        end
    endfunction

    always @(posedge clk) begin
        if (!rst_n) begin
            cu_mode_wpp        <= 4'd0;
            layout_cfg         <= 32'd0;
            geo_d1             <= 1'b0;
            geo_d2             <= 1'b0;
            core_encode_start  <= 1'b0;
            active_w           <= FRAME_WIDTH[11:0];
            active_h           <= FRAME_HEIGHT[11:0];
            active_ctu_cols    <= CTU_COLS[5:0];
            active_ctu_rows    <= CTU_ROWS[5:0];
            active_total_ctus  <= INIT_CTUS[11:0];
            active_mf_cols     <= MF_COLS_INIT[7:0];
            active_mf_rows     <= MF_ROWS_INIT[7:0];
            active_luma_px     <= INIT_LUMA_PX;
            active_cb_off      <= INIT_CB_OFF;
            active_cr_off      <= INIT_CR_OFF;
            active_slot_stride <= INIT_SLOT_STRIDE;
            active_orig_base   <= INIT_ORIG_BASE;
            active_stage_base  <= INIT_STAGE_BASE;
            active_memory_end  <= INIT_STAGE_BASE + (INIT_CTUS * (EXTENDED_PROFILE_EN ? 65536 : 32768));
            active_ibc_base  <= INIT_STAGE_BASE + (INIT_CTUS * (EXTENDED_PROFILE_EN ? 65536 : 32768));
            active_format      <= 8'h05;
            active_raw_div32   <= INIT_RAW_DIV32;
        end else begin
            core_encode_start <= 1'b0;
            if (encode_start) begin
                cu_mode_wpp     <= (^cfg_cu_mode_wpp === 1'bx) ? 4'd0 : cfg_cu_mode_wpp;
                layout_cfg      <= (^cfg_slice_tile_layout === 1'bx) ? 32'd0 : cfg_slice_tile_layout;
                active_format   <= EXTENDED_PROFILE_EN ? cfg_format : 8'h05;
                active_w        <= eff_cfg_w;
                active_h        <= eff_cfg_h;
                active_ctu_cols <= (eff_cfg_w + 12'd63) >> 6;
                active_ctu_rows <= (eff_cfg_h + 12'd63) >> 6;
                active_mf_cols  <= (eff_cfg_w + 12'd15) >> 4;
                active_mf_rows  <= (eff_cfg_h + 12'd15) >> 4;
                geo_d1          <= 1'b1;
                geo_d2          <= 1'b0;
            end else if (geo_d1) begin
                active_luma_px    <= {12'd0, active_w} * {12'd0, active_h};
                active_total_ctus <= {6'd0, active_ctu_cols} * {6'd0, active_ctu_rows};
                geo_d1            <= 1'b0;
                geo_d2            <= 1'b1;
            end else if (geo_d2) begin
                active_cb_off      <= layout_cb;
                active_cr_off      <= layout_cr;
                active_slot_stride <= layout_stride;
                active_orig_base   <= layout_source;
                active_stage_base  <= layout_segment;
                active_ibc_base <= layout_end;
                active_memory_end <= layout_end + (ibc_enabled ? {6'd0,active_total_ctus,15'd0} : 33'd0);
                // RawMinCuBits * PicSizeInMinCbsY / 32 for 8x8 MinCBs.
                // A MinCB contributes 64, 96, 128 or 192 samples, respectively.
                case (depth_code)
                    0: active_raw_div32 <= active_luma_px[23:6] * (monochrome ? 7'd16 : chroma_422 ? 7'd32 : chroma_444 ? 7'd48 : 7'd24);
                    2: active_raw_div32 <= active_luma_px[23:6] * (monochrome ? 7'd24 : chroma_422 ? 7'd48 : chroma_444 ? 7'd72 : 7'd36);
                    default: active_raw_div32 <= active_luma_px[23:6] * (monochrome ? 7'd20 : chroma_422 ? 7'd40 : chroma_444 ? 7'd60 : 7'd30);
                endcase
                geo_d2             <= 1'b0;
                core_encode_start  <= 1'b1;
            end
        end
    end

    reg [15:0] pred_scaling_tools;
    reg [15:0] pic_order [0:7];
    always @(posedge clk) begin
        if (!rst_n) pred_scaling_tools <= 16'd0;
        else if (encode_start) pred_scaling_tools <= (^cfg_pred_scaling_tools === 1'bx) ? 16'd0 : cfg_pred_scaling_tools[15:0];
        if (alloc_valid && alloc_ready) pic_order[alloc_slot] <= alloc_poc;
    end
    wire [1:0] sl_mode=pred_scaling_tools[6:5];
    wire [9:0] sl_read_addr;
    (* ram_style="distributed" *) reg [7:0] sl_mem[0:1023];
    always @(posedge clk) if (sl_we===1'b1 && sl_addr<1000) sl_mem[sl_addr]<=sl_data;
    wire hierarchy=cfg_gop_structure==2;
    wire lt_enable=hierarchy && pred_scaling_tools[2];
    wire [31:0] st_rps;
    wire [5:0] st_length;
    wire lt_present,lt_used,source_request,source_ready;
    wire [15:0] lt_poc;
    wire tiles=|layout_cfg[31:16];
    wire buffered=hierarchy || pred_scaling_tools[3] || pred_scaling_tools[4] || tiles;
    wire [63:0] grid_x,grid_y;
    tile_axis #(.EXTENT(CTU_COLS)) u_tile_columns(
        .clk(clk),.rst_n(rst_n),.start(core_encode_start),.minus1(layout_cfg[23:16]),.heads(grid_x),.active_extent(active_ctu_cols));
    tile_axis #(.EXTENT(CTU_ROWS)) u_tile_rows(
        .clk(clk),.rst_n(rst_n),.start(core_encode_start),.minus1(layout_cfg[31:24]),.heads(grid_y),.active_extent(active_ctu_rows));
    wire [63:0] xheads=tiles ? grid_x : 64'd1;
    wire [63:0] yheads=tiles ? grid_y : 64'd1;
    wire wp_active=(gop_frame_slice_type==SLICE_P && pred_scaling_tools[3]) ||
                   (gop_frame_slice_type==SLICE_B && pred_scaling_tools[4]);
    wire [3*PIXEL_WIDTH-1:0] source_mean;
    wire [47:0] pred_weight[0:3];
    // Two weights per reference list, in the same order for MC and motion search.
    wire [191:0] wp_table;
    assign {pred_weight[3], pred_weight[2], pred_weight[1], pred_weight[0]} = wp_table;
    wire [63:0] wp_luma_table = {
        pred_weight[3][15:0], pred_weight[2][15:0],
        pred_weight[1][15:0], pred_weight[0][15:0]
    };
    wire core_in_valid, core_in_ready;
    // Source replay transfers a packed Y/Cb/Cr sample each cycle.
    wire [3*PIXEL_WIDTH-1:0] source_pixel =
        {monochrome ? {2*PIXEL_WIDTH{1'b0}} : {in_pixel_v, in_pixel_u}, in_pixel_y};
    wire [3*PIXEL_WIDTH-1:0] replay_pixel;
    wire [PIXEL_WIDTH-1:0] core_in_pixel_y, core_in_pixel_u, core_in_pixel_v;
    assign {core_in_pixel_v, core_in_pixel_u, core_in_pixel_y} = replay_pixel;
    wire multi_ref=pred_scaling_tools[1];
    wire use_tmvp = pred_scaling_tools[0];
    wire [14:0] ref_l0;
    wire [14:0] ref_l1;
    wire [2:0]  ref_l0_count;
    wire [2:0]  ref_l1_count;
    wire two_refs=ref_l0_count==2;
    wire [63:0] ref_pocs = {pic_order[ref_l1[5:3]], pic_order[ref_l1[2:0]],
                            pic_order[ref_l0[5:3]], pic_order[ref_l0[2:0]]};
    wire [3:0] ref_long = {2'b00,lt_used,1'b0};
    wp_estimator #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_wp_estimator (
        .clk(clk), .accept(source_request && source_ready),
        .frame_start(gop_frame_start), .sample_depth(sample_depth),
        .source_mean(source_mean), .write_slot(latched_wr_slot),
        .ref_l0(ref_l0[5:0]), .ref_l1(ref_l1[5:0]), .weights(wp_table)
    );

    wire col_from_l0 = gop_frame_slice_type!=SLICE_B || ref_pocs[47:32]<=gop_frame_poc;
    wire [2:0] col_slot = col_from_l0 ? ref_l0[2:0] : ref_l1[2:0];
    wire no_backward = (ref_pocs[15:0]<=gop_frame_poc) &&
        (ref_l0_count<2 || ref_pocs[31:16]<=gop_frame_poc) &&
        (ref_l1_count==0 || ref_pocs[47:32]<=gop_frame_poc) &&
        (ref_l1_count<2 || ref_pocs[63:48]<=gop_frame_poc);
    
    wire [`FRAME_DIM_WIDTH-1:0] frame_width_px;
    wire [`FRAME_DIM_WIDTH-1:0] frame_height_px;

    wire        ctu_frame_start;
    wire        ctu_frame_done;
    wire        ctu_frame_active;
    wire        cu_is_last_in_ctu;

    // Forward declaration — actual logic is after cabac_flush_done and filter_out_valid are declared
    wire sync_frame_done_pulse;

    
    wire        nal_start;
    wire [5:0]  nal_type;
    wire [2:0]  nal_temporal_id;
    wire        nal_end;

    wire        rbsp_valid;
    wire        rbsp_ready;
    wire [7:0]  rbsp_byte;
    wire        rbsp_last;

    //-------------------------------------------------------------------------
    // 2. Partitioning Pipeline (Raster -> Partitioner -> Splitter)
    //-------------------------------------------------------------------------
    wire        inloop_ctu_done;
    wire        inloop_sao_stats_done;
    wire        cabac_bin_drain_en;
    wire        cabac_bin_drain_done;
    reg         fe_ctu_recon_done_d1;
    wire        ctu_valid;
    wire        ctu_partitioner_accepted;
    wire        ctu_ready = fe_ctu_recon_done_d1;
    wire [`CTU_ADDR_WIDTH-1:0]  ctu_addr;
    wire [`CTU_COORD_WIDTH-1:0] ctu_x;
    wire [`CTU_COORD_WIDTH-1:0] ctu_y;
    wire [9:0]  ctu_poc;
    wire [5:0]  ctu_qp;
    wire [1:0]  ctu_slice_type;

    wire        cu_valid;
    wire        cu_ready;
    wire [5:0]  cu_x;
    wire [5:0]  cu_y;
    wire [6:0]  cu_size;
    wire [1:0]  cu_depth;
    wire [`CTU_ADDR_WIDTH-1:0] cu_ctu_addr;

    wire        split_valid;
    wire        split_flag;
    wire        split_ready;

    wire [5:0]  pu_x;
    wire [5:0]  pu_y;
    wire        tu_ready_signal; // Explicit declaration

    reg         tu_valid;
    reg  [5:0]  tu_x;
    reg  [5:0]  tu_y;
    reg  [2:0]  tu_size_log2;
    reg         tu_is_last_in_cu;
    reg  [1:0]  tu_comp;

    //-------------------------------------------------------------------------
    // 3. Prediction & Mode Decision
    //-------------------------------------------------------------------------
    wire        tz_search_valid;
    wire [9:0]  tz_best_mv_x;
    wire [9:0]  tz_best_mv_y;

    wire        mc_start;
    wire        mc_done;
    wire [9:0]  mc_mv_x;
    wire [9:0]  mc_mv_y;
    wire [16*PIXEL_WIDTH-1:0] mc_pred_y_flat;

    wire        intra_pred_valid;
    wire [PIXEL_WIDTH-1:0] intra_pred_pixel;
    wire [9:0]  intra_pred_x;
    wire [9:0]  intra_pred_y;

    wire [23:0] amvp_mv_x_flat;
    wire [23:0] amvp_mv_y_flat;
    wire [23:0] amvp_mv_l1_x_flat;
    wire [23:0] amvp_mv_l1_y_flat;
    wire signed [11:0] mvp_x_qp       = amvp_mv_x_flat[11:0];
    wire signed [11:0] mvp_y_qp       = amvp_mv_y_flat[11:0];
    wire signed [11:0] mvp_x_qp_c1    = amvp_mv_x_flat[23:12];
    wire signed [11:0] mvp_y_qp_c1    = amvp_mv_y_flat[23:12];
    wire signed [11:0] mvp_l1_x_qp_c0 = amvp_mv_l1_x_flat[11:0];
    wire signed [11:0] mvp_l1_y_qp_c0 = amvp_mv_l1_y_flat[11:0];
    wire signed [11:0] mvp_l1_x_qp_c1 = amvp_mv_l1_x_flat[23:12];
    wire signed [11:0] mvp_l1_y_qp_c1 = amvp_mv_l1_y_flat[23:12];

    // Forward declarations
    wire [5:0]  intra_out_x;
    wire [5:0]  intra_out_y;
    wire        intra_out_last;
    wire [9:0]  inter_out_x;
    wire [9:0]  inter_out_y;
    wire        inter_out_last;
    wire        inter_pred_valid;
    wire [PIXEL_WIDTH-1:0] inter_pred_pixel;
    wire        cabac_coeff_done;
    wire        cabac_cu_done;
    wire        master_cu_ready;
    // FSM States for CABAC Frontend (FE) & Backend (BE)
    localparam [3:0] CABAC_PCM_FLAG=8, CABAC_PCM_READ=9, CABAC_PCM_SEND=10, CABAC_PALETTE=11;
    localparam [3:0] CABAC_IDLE             = 4'd0;
    localparam [3:0] CABAC_WAIT_CU_DONE     = 4'd1;
    localparam [3:0] CABAC_WAIT_PRED        = 4'd2;
    localparam [3:0] CABAC_WAIT_PRED_DONE   = 4'd3;
    localparam [3:0] CABAC_RQT_ROOT         = 4'd4;
    localparam [3:0] CABAC_RQT_NODE         = 4'd5;
    localparam [3:0] CABAC_RQT_WAIT_COEFF   = 4'd6;
    localparam [3:0] CABAC_RQT_NEXT_C       = 4'd7;

    localparam [2:0] CABAC_BE_IDLE          = 3'd0;
    localparam [2:0] CABAC_BE_WAIT_SAO_STATS = 3'd1;
    localparam [2:0] CABAC_BE_WAIT_SAO_DONE = 3'd2;
    localparam [2:0] CABAC_BE_DRAIN         = 3'd3;
    localparam [2:0] CABAC_BE_TRM_CTU       = 3'd4;
    
    reg [3:0] cabac_state;
    reg [2:0] cabac_be_state;
    reg [2:0] cu_fifo_count;
    wire cabac_ctx_init_busy;
    wire cabac_bin_wr_ready;
    wire cabac_cu_ready = (cu_fifo_count < 3'd4) && !cabac_ctx_init_busy;

    wire        cabac_pred_done;
    wire        cabac_enc_busy;
    reg         cabac_sao_req_r;
    wire        cabac_sao_done;

    //-------------------------------------------------------------------------
    // 4. Transform & Quantization
    //-------------------------------------------------------------------------
    wire        dct_in_valid;
    wire        dct_fwd_in_done;

    wire        dct_out_valid;
    wire [2:0]  dct_out_tu_size_log2;

    wire [9:0]         dct_stream_in_addr0;
    wire [9:0]         dct_stream_in_addr1;
    wire               dct_stream_in_fwd_sel;
    reg                dct_stream_in_fwd_sel_d1;
    wire signed [15:0] dct_stream_in_data0;
    wire signed [15:0] dct_stream_in_data1;
    wire               dct_stream_out_rd_en0;
    wire               dct_stream_out_rd_en1;
    wire [9:0]         dct_stream_out_rd_addr0;
    wire [9:0]         dct_stream_out_rd_addr1;
    wire signed [15:0] dct_stream_out_rd_data0;
    wire signed [15:0] dct_stream_out_rd_data1;

    wire        quant_out_valid_0;
    wire [15:0] quant_out_level_0;
    wire [9:0]  quant_out_scan_idx_0;
    wire        quant_out_last_0;
    wire [14:0] quant_out_q_floor_0;
    wire [7:0]  quant_out_frac_q8_0;
    wire        quant_out_sign_0;
    wire        quant_out_valid_1;
    wire [15:0] quant_out_level_1;
    wire [9:0]  quant_out_scan_idx_1;
    wire [14:0] quant_out_q_floor_1;
    wire [7:0]  quant_out_frac_q8_1;
    wire        quant_out_sign_1;

    wire        rdoq_in_ready;
    wire        rdoq_out_valid;
    wire [9:0]  rdoq_out_scan_idx_0;
    wire [9:0]  rdoq_out_scan_idx_1;
    wire        rdoq_out_last;
    wire signed [15:0] rdoq_out_level_0;
    wire signed [15:0] rdoq_out_level_1;
    wire        rdoq_out_tu_force_zero;
    wire [31:0] rdoq_out_tu_rd_cost;
    wire [15:0] rdoq_out_tu_est_bits_q2;
    wire        rdoq_busy;
    reg         quant_pipe_busy;

    // 2-pass 4x4 Transform Skip RDO state & winning level bus
    reg  [1:0]  ts_rdo_state;
    reg         ts_pass1_dct_start;
    reg         ts_win_is_ts;
    wire        ts_rdo_busy = (ts_rdo_state != 2'd0);
    wire        commit_out_valid;
    wire [9:0]  commit_out_scan_idx_0;
    wire [9:0]  commit_out_scan_idx_1;
    wire        commit_out_last;
    wire signed [15:0] commit_out_level_0;
    wire signed [15:0] commit_out_level_1;
    wire        commit_out_tu_force_zero;
    wire [15:0] commit_tu_est_bits_q2;

    // RQT forward declarations (shared between TQ, recon, map_update & CABAC_FE)
    reg  [3:0]  rqt_cur_slot;
    reg         rqt_speculative_luma;
    reg  [1:0]  rqt_trial_level;
    reg  [4:0]  rqt_split_mask;
    // Nodes 0..20 are the primary CBF tree. Nodes 21..41 hold only
    // the second square at each 4:2:2 chroma leaf.
    reg [4:0]  rqt_cur_node;
    reg rqt_chroma_bottom;
    reg [41:0] rqt_cbf_cb_node, rqt_cbf_cr_node;
    wire [5:0] chroma_node_index = {1'b0,rqt_cur_node} + (rqt_chroma_bottom ? 6'd21 : 6'd0);
    reg         rqt_cu_any_luma_cbf;
    reg         rqt_cu_any_cb_cbf;
    reg         rqt_cu_any_cr_cbf;
    reg  [5:0]  rqt_cu_eff_qp;
    reg  [5:0]  rqt_cu_x, rqt_cu_y;
    reg  [6:0]  rqt_cu_size;
    reg  [2:0]  rqt_cu_l2;
    reg         rqt_cu_is_intra, rqt_cu_skip, rqt_cu_merge;
    reg  [2:0]  rqt_cu_part_mode;
    reg  [1:0]  rqt_cu_slice_type;
    reg         tq_cu_bank;
    reg  [1:0]  cu_bank_in_use;
    wire        rqt_cu_done_pulse;
    wire        rqt_cu_fin_push;
    wire        rqt_cu_ready;
    reg         rqt_flush_out_valid;
    wire [PIXEL_WIDTH-1:0] rqt_flush_out_pixel;
    reg  [5:0]  rqt_flush_out_x, rqt_flush_out_y;
    wire        inloop_in_valid;
    wire [PIXEL_WIDTH-1:0] inloop_in_pixel;
    wire [5:0]  inloop_in_x, inloop_in_y;
    wire [1:0]  inloop_in_comp;
    reg         rqt_restore_recon_we;
    reg  [5:0]  rqt_restore_recon_x, rqt_restore_recon_y;
    wire [PIXEL_WIDTH-1:0] rqt_restore_recon_pix;
    wire        rqt_restore_coeff_we;
    wire [12:0] rqt_restore_coeff_waddr;
    wire signed [15:0] rqt_restore_coeff_data0, rqt_restore_coeff_data1;
    wire        rqt_map_update_valid;
    wire        rqt_map_update_cbf_only;
    wire [5:0]  rqt_map_update_x, rqt_map_update_y, rqt_map_update_qp;
    wire [6:0]  rqt_map_update_size;
    wire [1:0]  rqt_map_update_comp;
    wire        rqt_map_update_cbf;
    wire [1:0]  tq_scan_mode_w;

    wire        inv_quant_out_valid_0;
    wire [15:0] inv_quant_out_coeff_0;
    wire        inv_quant_out_valid_1;
    wire [15:0] inv_quant_out_coeff_1;

    wire        idct_out_valid;
    wire [2:0]  idct_out_tu_size_log2;
    wire [4:0]  idct_p2s_x_next;
    wire [4:0]  idct_p2s_y_next;
    wire [9:0]  idct_out_x;
    wire [9:0]  idct_out_y;

    //-------------------------------------------------------------------------
    // 5. Residual Subtractor & Reconstruction
    //-------------------------------------------------------------------------
    wire        orig_valid;
    wire [PIXEL_WIDTH-1:0] orig_pixel;
    wire        pred_valid;
    wire [PIXEL_WIDTH-1:0] pred_pixel;
    wire [9:0]  pred_x;
    wire [9:0]  pred_y;

    wire [15:0] residual_data; // Debug: driven after idct_p2s_coeff is declared
    
    wire        recon_out_valid;
    wire [PIXEL_WIDTH-1:0] recon_out_pixel;
    wire [5:0]  recon_out_x;
    wire [5:0]  recon_out_y;
    wire        recon_out_last;
    wire [1:0]  recon_out_comp;

    //-------------------------------------------------------------------------
    // 6. Memory & Frame Store
    //-------------------------------------------------------------------------
    wire        cache_valid;
    wire [PIXEL_WIDTH-1:0] cache_pixel;
    wire [9:0]  cache_x;
    wire [9:0]  cache_y;
    wire [1:0]  cache_comp;

    wire        ref_req_valid;
    wire [9:0]  ref_req_x;
    wire [9:0]  ref_req_y;
    wire [1:0]  ref_req_comp;
    wire        ref_resp_valid;
    wire [PIXEL_WIDTH-1:0] ref_resp_data;

    // Memory Arbiter Signals
    wire         fs_arvalid;
    wire         fs_arready;
    wire [32:0]  fs_araddr;
    wire [7:0]   fs_arlen;
    wire [2:0]   fs_arsize;
    wire [1:0]   fs_arburst;
    wire         fs_rvalid;
    wire         fs_rready;
    wire [255:0] fs_rdata;
    wire         fs_rlast;

    //-------------------------------------------------------------------------
    // 7. In-Loop Filters (Deblock & SAO)
    //-------------------------------------------------------------------------
    wire        deblock_pix_rd_valid;
    wire [9:0]  deblock_pix_rd_x;
    wire [9:0]  deblock_pix_rd_y;
    wire        deblock_pix_wr_valid;
    wire [PIXEL_WIDTH-1:0] deblock_pix_wr_data;
    wire [9:0]  deblock_pix_wr_x;
    wire [9:0]  deblock_pix_wr_y;
    wire        deblock_ctu_done;

    wire        sao_pix_rd_valid;
    wire [9:0]  sao_pix_rd_x;
    wire [9:0]  sao_pix_rd_y;
    wire        sao_pix_wr_valid;
    wire [PIXEL_WIDTH-1:0] sao_pix_wr_data;
    wire [9:0]  sao_pix_wr_x;
    wire [9:0]  sao_pix_wr_y;

    //-------------------------------------------------------------------------
    // 8. Entropy & Output
    //-------------------------------------------------------------------------
    wire        cabac_out_valid;
    wire [7:0]  cabac_out_byte;
    wire        cabac_out_last_au;

    wire        fifo_rd_valid;
    wire [7:0]  fifo_rd_byte;
    wire        fifo_rd_last_au;


    //=========================================================================
    // INSTANTIATIONS
    //=========================================================================

    //-------------------------------------------------------------------------
    // Top-Level Control
    //-------------------------------------------------------------------------
    gop_controller #(
        .GOP_STRUCTURE    (GOP_STRUCTURE)
    ) u_gop_controller (
        .clk              (clk),
        .rst_n            (rst_n),
        .multi_ref(multi_ref),.lt_enable(lt_enable),.lt_interval(pred_scaling_tools[15:8]),
        .st_rps(st_rps),.st_length(st_length),.lt_poc(lt_poc),
        .lt_present(lt_present),.lt_used(lt_used),
        .source_request(source_request),.source_ready(source_ready),
        .cfg_gop_structure(cfg_gop_structure),
        .encode_start     (core_encode_start),
        .total_frames     (total_frames),
        .encode_done      (encode_done),
        .frame_start      (gop_frame_start),
        .frame_done       (sync_frame_done_pulse),
        .frame_poc        (gop_frame_poc),
        .frame_slice_type (gop_frame_slice_type),
        .temporal_id      (gop_temporal_id),
        .nal_type         (gop_nal_type),
        .alloc_valid      (alloc_valid),
        .alloc_ready      (alloc_ready),
        .alloc_poc        (alloc_poc),
        .alloc_slot       (alloc_slot),
        .free_valid       (free_valid),
        .free_slot        (free_slot),
        .ref_l0           (ref_l0),
        .ref_l1           (ref_l1),
        .ref_l0_count     (ref_l0_count),
        .ref_l1_count     (ref_l1_count)
    );

    wire cabac_flush_done;
    wire nal_writer_ready;
    wire slice_frame_done;
    wire [5:0]        rc_frame_qp;
    wire signed [6:0] rc_slice_qp_delta;
    wire [15:0]       rc_vbv_fullness;
    wire [5:0]        rc_ctu_aq_qp;
    wire [19:0]       rc_ctu_luma_var_w;
    assign status_vbv_fullness_pct = rc_vbv_fullness;

    // CTU Variance AQ & Scalar last_coded_qp / ctu_dqp_coded (Catch #3)
    reg  [19:0]       ctu_luma_var_bank [0:1];
    reg               ctu_aq_valid_d1;
    reg  [5:0]        last_coded_qp;
    reg               ctu_dqp_coded;

    // X/Z-safe configuration conditioning
    wire        eff_aud_enable      = (cfg_aud_enable === 1'b1);
    wire        eff_vui_enable      = (cfg_vui_enable === 1'b1);
    wire        eff_sei_hash_enable = (cfg_sei_hash_enable === 1'b1);
    wire        eff_mvd_l1_zero     = (cfg_mvd_l1_zero === 1'b1);
    wire        eff_db_ctrl_en      = (cfg_db_ctrl_en === 1'b1);
    wire        eff_rt_fast_mode    = (cfg_rt_fast_mode === 1'b1);
    wire tq_enabled    = cu_mode_wpp[1:0] != 2'd0;
    wire exact_picture = cu_mode_wpp[1:0] == 2'd2;
    wire pcm_enabled   = cu_mode_wpp[2] || exact_picture;
    // Rows per slice and rows per dependent segment. Build both maps
    // before scanning the rows, without a variable divider.
    wire wpp           = cu_mode_wpp[3];
    wire framed=wpp || tiles;
    wire staged,stage_play,stage_done,stage_ready,stage_valid;
    wire [7:0] stage_byte;
    wire [11:0] stage_entries,stage_index;
    wire [4:0] stage_length_m1;
    wire [31:0] stage_offset;
    wire segmented=|layout_cfg[15:0];
    wire delay_syntax=cfg_sao_enable || pcm_enabled || segmented || framed;
    reg [63:0] slice_heads, segment_heads;
    reg [6:0] plan_row;
    reg [7:0] slice_rows, segment_rows;
    wire [63:0] top_blocked=tiles ? yheads : slice_heads;
    wire independent_head=layout_cfg[7:0]!=0 && slice_rows==layout_cfg[7:0];
    wire dependent_head=layout_cfg[15:8]!=0 && segment_rows==layout_cfg[15:8];
    always @(posedge clk) begin
        if (!rst_n || gop_frame_start) begin
            slice_heads<=1; segment_heads<=1; plan_row<=1;
            slice_rows<=1; segment_rows<=1;
        end else if (plan_row < {1'b0, active_ctu_rows}) begin
            slice_heads[plan_row[5:0]]<=independent_head;
            segment_heads[plan_row[5:0]]<=independent_head || dependent_head;
            slice_rows<=independent_head ? 1 : slice_rows+1'b1;
            segment_rows<=independent_head || dependent_head ? 1 : segment_rows+1'b1;
            plan_row<=plan_row+1'b1;
        end
    end
    reg more_segments, next_segment_dep;
    reg [15:0] next_segment_rs;
    wire segment_restart;
    reg slice_trm_done;
    wire [31:0] picture_bins;
    wire        eff_sdh_en          = (cfg_sdh_en !== 1'b0)  && !eff_rt_fast_mode;
    wire        eff_rdoq_en         = (cfg_rdoq_en !== 1'b0) && !eff_rt_fast_mode;
    wire        eff_ts_en           = (cfg_ts_en !== 1'b0)   && !eff_rt_fast_mode;
    wire        rqt_md_known        = (^cfg_rqt_max_depth === 1'b0) || (^cfg_rqt_max_depth === 1'b1);
    wire        eff_rqt_en          = (cfg_rqt_en !== 1'b0) && !eff_rt_fast_mode;
    wire [1:0]  eff_rqt_max_depth   = eff_rqt_en ? (rqt_md_known ? ((cfg_rqt_max_depth > 2'd2) ? 2'd2 : cfg_rqt_max_depth) : 2'd2) : 2'd0;
    wire [2:0]  rqt_header_depth = {1'b0, eff_rqt_max_depth};
    wire        eff_intra_nxn_en    = (cfg_intra_nxn_en !== 1'b0) && !eff_rt_fast_mode;
    wire        eff_sub_pu_en       = (cfg_sub_pu_en !== 1'b0)    && !eff_rt_fast_mode;
    wire        eff_amp_en          = (cfg_amp_en !== 1'b0)       && !eff_rt_fast_mode;
    wire        eff_inter_rect_en   = eff_sub_pu_en && (eff_rqt_max_depth > 2'd0);
    wire        eff_inter_amp_en    = eff_sub_pu_en && eff_amp_en && (eff_rqt_max_depth > 2'd0);
    wire        eff_bup_rdo_en      = (cfg_bup_rdo_en !== 1'b0)   && !eff_rt_fast_mode;
    wire        eff_cu64_skip_en    = (cfg_cu64_skip_en !== 1'b0) && !tq_enabled;
    wire        eff_aq_en           = (cfg_aq_en === 1'b1) && !exact_picture;
    wire        eff_dqp_en          = eff_aq_en;
    wire [5:0]  ctu_eff_qp          = eff_aq_en ? rc_ctu_aq_qp : ctu_qp;
    reg  [5:0]  ctu_eff_qp_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) ctu_eff_qp_r <= 6'd26;
        else        ctu_eff_qp_r <= ctu_eff_qp;
    end
    wire        aqs_known           = (^cfg_aq_strength === 1'b0) || (^cfg_aq_strength === 1'b1);
    wire [2:0]  eff_aq_strength     = aqs_known ? cfg_aq_strength : 3'd2;
    wire        eff_slice_cqp_en    = !monochrome && (cfg_slice_chroma_qp_en === 1'b1);
    wire        db_beta_known       = (^cfg_db_beta_offset_div2 === 1'b0) || (^cfg_db_beta_offset_div2 === 1'b1);
    wire        db_tc_known         = (^cfg_db_tc_offset_div2   === 1'b0) || (^cfg_db_tc_offset_div2   === 1'b1);
    wire        pcbo_known          = (^cfg_pps_cb_qp_offset    === 1'b0) || (^cfg_pps_cb_qp_offset    === 1'b1);
    wire        pcro_known          = (^cfg_pps_cr_qp_offset    === 1'b0) || (^cfg_pps_cr_qp_offset    === 1'b1);
    wire        scbo_known          = (^cfg_slice_cb_qp_offset  === 1'b0) || (^cfg_slice_cb_qp_offset  === 1'b1);
    wire        scro_known          = (^cfg_slice_cr_qp_offset  === 1'b0) || (^cfg_slice_cr_qp_offset  === 1'b1);
    wire signed [3:0] eff_db_beta_offset_div2 = db_beta_known ? cfg_db_beta_offset_div2 : 4'sd0;
    wire signed [3:0] eff_db_tc_offset_div2   = db_tc_known   ? cfg_db_tc_offset_div2   : 4'sd0;
    wire signed [4:0] raw_pps_cb_off          = pcbo_known    ? cfg_pps_cb_qp_offset    : 5'sd0;
    wire signed [4:0] raw_pps_cr_off          = pcro_known    ? cfg_pps_cr_qp_offset    : 5'sd0;
    wire signed [4:0] raw_slice_cb_off        = scbo_known    ? cfg_slice_cb_qp_offset  : 5'sd0;
    wire signed [4:0] raw_slice_cr_off        = scro_known    ? cfg_slice_cr_qp_offset  : 5'sd0;
    wire signed [4:0] eff_pps_cb_off          = (raw_pps_cb_off   < -5'sd12) ? -5'sd12 : (raw_pps_cb_off   > 5'sd12) ? 5'sd12 : raw_pps_cb_off;
    wire signed [4:0] eff_pps_cr_off          = (raw_pps_cr_off   < -5'sd12) ? -5'sd12 : (raw_pps_cr_off   > 5'sd12) ? 5'sd12 : raw_pps_cr_off;
    wire signed [4:0] eff_slice_cb_off        = (raw_slice_cb_off < -5'sd12) ? -5'sd12 : (raw_slice_cb_off > 5'sd12) ? 5'sd12 : raw_slice_cb_off;
    wire signed [4:0] eff_slice_cr_off        = (raw_slice_cr_off < -5'sd12) ? -5'sd12 : (raw_slice_cr_off > 5'sd12) ? 5'sd12 : raw_slice_cr_off;
    wire signed [5:0] eff_total_cb_off        = $signed({eff_pps_cb_off[4], eff_pps_cb_off}) + (eff_slice_cqp_en ? $signed({eff_slice_cb_off[4], eff_slice_cb_off}) : 6'sd0);
    wire signed [5:0] eff_total_cr_off        = $signed({eff_pps_cr_off[4], eff_pps_cr_off}) + (eff_slice_cqp_en ? $signed({eff_slice_cr_off[4], eff_slice_cr_off}) : 6'sd0);

    // 1-cycle registered Chroma QP offsets (isolates cross-chip CSR routing from fwd_quant/inloop 180 MHz paths)
    reg signed [4:0] eff_pps_cb_off_r, eff_pps_cr_off_r;
    reg signed [5:0] eff_total_cb_off_r, eff_total_cr_off_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            eff_pps_cb_off_r   <= 5'sd0;
            eff_pps_cr_off_r   <= 5'sd0;
            eff_total_cb_off_r <= 6'sd0;
            eff_total_cr_off_r <= 6'sd0;
        end else begin
            eff_pps_cb_off_r   <= eff_pps_cb_off;
            eff_pps_cr_off_r   <= eff_pps_cr_off;
            eff_total_cb_off_r <= eff_total_cb_off;
            eff_total_cr_off_r <= eff_total_cr_off;
        end
    end
    wire        crop_r_known        = (^cfg_crop_right_px  === 1'b0) || (^cfg_crop_right_px  === 1'b1);
    wire        crop_b_known        = (^cfg_crop_bottom_px === 1'b0) || (^cfg_crop_bottom_px === 1'b1);
    wire [11:0] eff_crop_right_px   = crop_r_known ? cfg_crop_right_px  : 12'd0;
    wire [11:0] eff_crop_bottom_px  = crop_b_known ? cfg_crop_bottom_px : 12'd0;

    wire        pic_hash_active;
    wire        pic_hash_valid;
    wire [31:0] pic_hash_y;
    wire [31:0] pic_hash_cb;
    wire [31:0] pic_hash_cr;

    wire [`CTU_ADDR_WIDTH-1:0] scan_addr;
    wire [5:0] scan_x,scan_y,ts_x,ts_y;
    tile_cursor #(.COLS(CTU_COLS),.ROWS(CTU_ROWS)) u_scan_grid(
        .clk(clk),.rst_n(rst_n),.clear(ctu_frame_start),.advance(ctu_valid && ctu_ready),
        .xheads(xheads),.yheads(yheads),.x(ts_x),.y(ts_y),
        .active_cols(active_ctu_cols),.active_rows(active_ctu_rows));
    wire [`CTU_ADDR_WIDTH-1:0] tile_scan_addr = {7'd0, ts_y} * {7'd0, active_ctu_cols} + {7'd0, ts_x};
    assign ctu_addr=tiles ? tile_scan_addr : scan_addr;
    assign ctu_x=tiles ? ts_x : scan_x;
    assign ctu_y=tiles ? ts_y : scan_y;

    slice_controller #(
        .FRAME_WIDTH      (FRAME_WIDTH),
        .FRAME_HEIGHT     (FRAME_HEIGHT)
    ) u_slice_controller (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .clk                (clk),
        .rst_n              (rst_n),
        .frame_start        (gop_frame_start),
        .frame_poc          (gop_frame_poc),
        .frame_slice_type   (gop_frame_slice_type),
        .frame_qp           (rc_frame_qp),
        .temporal_id        (gop_temporal_id),
        .nal_type           (gop_nal_type),
        .sao_enable         (cfg_sao_enable),
        .cfg_aud_enable     (eff_aud_enable),
        .cfg_vui_enable     (eff_vui_enable),
        .cfg_sei_hash_enable(eff_sei_hash_enable),
        .cfg_crop_right_px  (eff_crop_right_px),
        .cfg_crop_bottom_px (eff_crop_bottom_px),
        .cfg_mvd_l1_zero        (eff_mvd_l1_zero),
        .cfg_db_ctrl_en         (eff_db_ctrl_en),
        .cfg_db_beta_offset_div2(eff_db_beta_offset_div2),
        .cfg_db_tc_offset_div2  (eff_db_tc_offset_div2),
        .cfg_pcm_enable(pcm_enabled),
        .tile_config(layout_cfg[31:16]),.wpp_enable(wpp),.staged(staged),.play(stage_play),.entries(stage_entries),
        .length_m1(stage_length_m1),.entry_index(stage_index),.entry_offset(stage_offset),
        .dependent_enabled(|layout_cfg[15:8]),.more_segments(more_segments),
        .next_segment_rs(next_segment_rs),.next_segment_dep(next_segment_dep),
        .segment_restart(segment_restart),
        .cfg_tq_bypass_en       (tq_enabled),
        .cfg_sdh_en             (eff_sdh_en),
        .cfg_ts_en              (eff_ts_en),
        .cfg_rdpcm_en     (rdpcm_enabled),
        .cfg_ccp_en       (ccp_enabled),
        .cfg_ibc_en       (ibc_enabled),
        .cfg_palette_en   (palette_enabled),
        .cfg_cu_qp_delta_en     (eff_dqp_en),
        .cfg_slice_chroma_qp_en (eff_slice_cqp_en),
        .cfg_pps_cb_qp_off      (eff_pps_cb_off),
        .cfg_pps_cr_qp_off      (eff_pps_cr_off),
        .cfg_slice_cb_qp_off    (eff_slice_cb_off),
        .cfg_slice_cr_qp_off    (eff_slice_cr_off),
        .cfg_max_th_inter       (rqt_header_depth),
        .cfg_max_th_intra       (rqt_header_depth),
        .cfg_amp_en             (eff_inter_amp_en),
        .sl_mode(sl_mode),.sl_read_addr(sl_read_addr),.sl_read_data(sl_mem[sl_read_addr]),
        .wp_p(pred_scaling_tools[3]),.wp_b(pred_scaling_tools[4]),.wp_table(wp_table),
        .cfg_multi(multi_ref || hierarchy),.two_refs(two_refs),
        .hierarchy(hierarchy),.lt_enable(lt_enable),
        .lt_poc(lt_poc),.lt_present(lt_present),.lt_used(lt_used),
        .st_rps(st_rps),.st_length(st_length),
        .cfg_tmvp_en            (use_tmvp),
        .col_from_l0            (col_from_l0),
        .pic_hash_valid     (pic_hash_valid),
        .pic_hash_y         (pic_hash_y),
        .pic_hash_cb        (pic_hash_cb),
        .pic_hash_cr        (pic_hash_cr),
        .frame_done         (slice_frame_done),
        .ctu_frame_start    (ctu_frame_start),
        .ctu_frame_done     (framed ? stage_done : cabac_flush_done),
        .nal_start          (nal_start),
        .out_nal_type       (nal_type),
        .out_temporal_id    (nal_temporal_id),
        .nal_end            (nal_end),
        .nal_ready          (nal_writer_ready),
        .rbsp_valid         (rbsp_valid),
        .rbsp_ready         (rbsp_ready),
        .rbsp_byte          (rbsp_byte),
        .rbsp_last          (rbsp_last),
        .cfg_frame_width    (active_w),
        .cfg_frame_height   (active_h),
        .cfg_total_ctus     (active_total_ctus)
    );

    //-------------------------------------------------------------------------
    // Rate Control Subsystem (CBR / VBV / Frame QP Adapter)
    //-------------------------------------------------------------------------
    reg [31:0] frame_bit_counter;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            frame_bit_counter <= 32'd0;
        end else begin
            if (gop_frame_start) begin
                frame_bit_counter <= 32'd0;
            end else if (out_valid && out_ready) begin
                frame_bit_counter <= frame_bit_counter + 32'd8;
            end
        end
    end

    localparam integer RC_TOTAL_CTUS_CNT = ((FRAME_WIDTH + `CTU_SIZE - 1) >> `CTU_SIZE_LOG2) * ((FRAME_HEIGHT + `CTU_SIZE - 1) >> `CTU_SIZE_LOG2);

    rate_controller u_rate_controller (
        .clk                 (clk),
        .rst_n               (rst_n),
        .rc_enable           (cfg_rc_enable),
        .frame_start         (gop_frame_start),
        .frame_done          (sync_frame_done_pulse),
        .slice_type          (gop_frame_slice_type),
        .actual_frame_bits   (frame_bit_counter),
        .target_bitrate_kbps (cfg_target_bitrate_kbps),
        .fps                 (8'd30),
        .base_qp             (cfg_base_qp),
        .frame_qp            (rc_frame_qp),
        .slice_qp_delta      (rc_slice_qp_delta),
        .vbv_fullness_pct    (rc_vbv_fullness),
        .cfg_aq_en           (eff_aq_en),
        .cfg_aq_strength     (eff_aq_strength),
        .ctu_luma_var        (rc_ctu_luma_var_w),
        .ctu_aq_valid        (ctu_aq_valid_d1),
        .cur_frame_bits      (frame_bit_counter),
        .ctu_idx          (scan_addr[11:0]),
        .total_ctus          (active_total_ctus),
        .ctu_aq_qp           (rc_ctu_aq_qp)
    );

    //-------------------------------------------------------------------------
    // Partitioning
    //-------------------------------------------------------------------------
    wire is_last_ctu;
    wire md_mode_valid;
    // Forward declarations for deferred frame start (defined below with ctu_pixels_ready)
    reg frame_start_pending;
    reg deferred_frame_start;
    // Forward declarations for P2S scanners (defined below in DCT/IDCT P2S sections)
    reg p2s_prep;
    reg p2s_active;
    reg idct_p2s_active;
    ctu_raster_scan #(
        .FRAME_WIDTH      (FRAME_WIDTH),
        .FRAME_HEIGHT     (FRAME_HEIGHT)
    ) u_ctu_raster_scan (
        .clk              (clk),
        .rst_n            (rst_n),
        .frame_start      (deferred_frame_start),
        .frame_poc        (gop_frame_poc[9:0]),
        .frame_slice_type (gop_frame_slice_type),
        .frame_qp_in      (rc_frame_qp),
        .ctu_valid        (ctu_valid),
        .ctu_ready        (ctu_ready),
        .ctu_addr         (scan_addr),
        .ctu_x            (scan_x),
        .ctu_y            (scan_y),
        .poc              (ctu_poc),
        .slice_type       (ctu_slice_type),
        .qp               (ctu_qp),
        .frame_width_px   (frame_width_px),
        .frame_height_px  (frame_height_px),
        .is_first_in_row  (),
        .is_last_in_row   (),
        .is_last_ctu      (is_last_ctu),
        .frame_active     (ctu_frame_active),
        .frame_done       (ctu_frame_done),
        .active_frame_width (active_w),
        .active_frame_height(active_h),
        .active_w_ctus    (active_ctu_cols),
        .active_h_ctus    (active_ctu_rows),
        .active_total_ctus(active_total_ctus)
    );

    wire leaf_cu_start = split_ready && (!split_flag || cu_depth == 2'd3);
    wire node_split_start = split_ready && split_flag && cu_depth < 2'd3;

    // Bottom-Up Multi-Depth CU RDO & 64x64 Inter Skip-Only forward decls
    wire        ctu_pixels_ready;
    wire        cu_tree_split;
    wire [27:0] md_lambda_mode_q8;
    reg  [4:0]  bup_state;
    wire        bup_active     = (bup_state != 5'd0) && (bup_state != 5'd16); // !(BUP_IDLE || BUP_COMMIT)
    wire        bup_tree_ready = (bup_state == 5'd16);                         // BUP_COMMIT
    reg  [20:0] bup_split_tree;
    reg         bup_cu64_skip_win;
    reg  [2:0]  bup_cu64_best_idx;
    reg  [1:0]  bup_cu64_dir;
    reg  signed [11:0] bup_cu64_mv0_x, bup_cu64_mv0_y;
    reg  signed [11:0] bup_cu64_mv1_x, bup_cu64_mv1_y;
    reg  [5:0]  bup_node_x, bup_node_y;
    reg  [2:0]  bup_node_l2;
    reg         bup_mvp_mode64;
    reg         bup_mvp_valid_in;
    reg         bup_node_latch;
    reg         bup_rmd_start;
    reg         bup_inter_start;
    reg         bup_inter_merge_only;
    reg         bup_inter_fast;
    wire [109:0] inter_mrg_cand_sad_flat;

    wire [11:0] top_rem_w = active_w - ({6'd0, ctu_x} << 6);
    wire [11:0] top_rem_h = active_h - ({6'd0, ctu_y} << 6);
    wire [6:0]  ctu_eff_w_top = (top_rem_w >= 12'd64) ? 7'd64 : top_rem_w[6:0];
    wire [6:0]  ctu_eff_h_top = (top_rem_h >= 12'd64) ? 7'd64 : top_rem_h[6:0];
    wire        ctu_in_bounds_64 = (ctu_eff_w_top == 7'd64) && (ctu_eff_h_top == 7'd64);
    wire        bup_needed       = eff_bup_rdo_en || (eff_cu64_skip_en && (ctu_slice_type != SLICE_I) && ctu_in_bounds_64);
    wire        bup_start_pulse  = (bup_state == 5'd0) && ctu_valid && ctu_pixels_ready && bup_needed;
    wire        ctu_begin_pulse  = bup_needed ? bup_start_pulse : ctu_partitioner_accepted;

    reg md_result_latched;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            md_result_latched <= 1'b0;
        end else begin
            if (master_cu_ready) md_result_latched <= 1'b0;
            else if (md_mode_valid) md_result_latched <= 1'b1;
        end
    end

    wire tq_cu_idle;

    wire policy_enable=(tq_enabled || pcm_enabled) && cu_size<=32;
    wire policy_decided,policy_pcm,policy_bypass,pcm_recon,pcm_last;
    wire [PIXEL_WIDTH-1:0] pcm_pixel;
    wire [5:0] pcm_x,pcm_y;
    wire [1:0] pcm_comp;
    wire palette_idle, palette_decided, palette_read, palette_valid, palette_last;
    wire [4:0] palette_x, palette_y, palette_rd_x, palette_rd_y;
    wire [9:0] palette_pixel;
    wire [1:0] palette_comp;
    wire [6:0] palette_size, palette_reuse_count;
    wire [11:0] palette_escapes;
    wire [10:0] palette_runs;
    wire [21:0] palette_sad;
    wire palette_bin_valid, palette_bin_value, palette_bin_ready, palette_done, palette_bin_ep;
    wire [7:0] palette_bin_ctx;
    reg latched_palette, cabac_palette;
    // Declare the shared CABAC inputs before the Palette generate scope.
    reg  [2:0]  cabac_cu_l2;
    reg cabac_bypass;
    reg         cabac_cu_code_dqp;
    reg signed [6:0] cabac_cu_dqp_val;
    wire palette_leaf=palette_enabled && cu_size<=32;
    wire palette_scored, palette_win;
    wire palette_simple=palette_size==1 && palette_escapes==0;
    // Select a lossless Palette trial whenever CU bypass is available.
    // The trial and the final CU flag must agree on escape quantization.
    wire palette_bypass=tq_enabled;
    wire palette_ready=!palette_enabled || (palette_leaf ?
                       (palette_decided && (palette_simple || palette_scored)) : palette_idle);
    // Preserve an exact current-picture match. Otherwise prefer the
    // inferred one-colour case or a winning scored multi-symbol trial.
    wire leaf_palette=palette_leaf && palette_decided && !(ibc_win && ibc_exact) &&
                      (palette_simple || (palette_scored && palette_win && !ibc_win));
    wire leaf_pcm=policy_enable && policy_decided && policy_pcm;
    wire leaf_direct=leaf_pcm || leaf_palette;
    wire leaf_ibc=ibc_enabled && ibc_win && !leaf_direct;
    assign master_cu_ready = leaf_cu_start
                           ? (ibc_decided && palette_ready && (!policy_enable || policy_decided) && rqt_cu_ready && cabac_cu_ready && tq_cu_idle && (md_mode_valid || md_result_latched))
                           : node_split_start
                           ? (rqt_cu_ready && cabac_cu_ready && tq_cu_idle)
                           : 1'b0;
    wire trigger_cu = (leaf_cu_start || node_split_start) && master_cu_ready;
    wire trigger_leaf_cu = leaf_cu_start && master_cu_ready;
    always @(posedge clk) begin
        if (!rst_n || ctu_frame_start) latched_ibc<=0;
        else if(trigger_leaf_cu) latched_ibc<=leaf_ibc;
    end

    // synthesis translate_off
`ifndef QUIET_SIM
    always @(posedge clk) begin
        if (trigger_cu)
            $display("Time=%0t: [TRIGGER_CU] leaf=%b node_split=%b cu_depth=%0d split_flag=%b cabac_ready=%b master_cu_ready=%b",
                     $time, leaf_cu_start, node_split_start, cu_depth, split_flag, cabac_cu_ready, master_cu_ready);
    end
`endif
    // synthesis translate_on

    wire        md_best_is_intra;
    wire [5:0]  md_best_intra_mode;
    wire        md_best_skip_flag;
    wire        md_best_merge_flag;
    wire [2:0]  md_best_merge_idx;
    wire [11:0] md_best_inter_mv_x_raw;
    wire [11:0] md_best_inter_mv_y_raw;
`ifdef DIAGNOSTIC_INTEGER_MV
    wire [11:0] md_best_inter_mv_x = {md_best_inter_mv_x_raw[11:3], 3'b000};
    wire [11:0] md_best_inter_mv_y = {md_best_inter_mv_y_raw[11:3], 3'b000};
`else
    wire [11:0] md_best_inter_mv_x = md_best_inter_mv_x_raw;
    wire [11:0] md_best_inter_mv_y = md_best_inter_mv_y_raw;
`endif

    wire [2:0]  rmd_best_chroma_pred_mode;
    wire [5:0]  rmd_best_chroma_dir;
    wire        rmd_eff_is_nxn;
    wire [23:0] rmd_eff_intra_modes_nxn;
    wire [2:0]  rmd_eff_chroma_pred_mode;
    wire [5:0]  rmd_eff_chroma_dir;

    // Dual-list search outputs & Stage-2 merge outputs (forward-declared cleanly for MD/TQ/Maps)
    wire [1:0]         search_best_inter_dir;
    wire signed [11:0] search_best_mv_l1_x_raw, search_best_mv_l1_y_raw;
`ifdef DIAGNOSTIC_INTEGER_MV
    wire signed [11:0] search_best_mv_l1_x = {search_best_mv_l1_x_raw[11:3], 3'b000};
    wire signed [11:0] search_best_mv_l1_y = {search_best_mv_l1_y_raw[11:3], 3'b000};
`else
    wire signed [11:0] search_best_mv_l1_x = search_best_mv_l1_x_raw;
    wire signed [11:0] search_best_mv_l1_y = search_best_mv_l1_y_raw;
`endif
    wire               search_best_mvp_flag_l0, search_best_mvp_flag_l1;
    wire               search_best_merge_valid;
    wire [2:0]         search_best_merge_idx;
    wire [21:0]        search_best_merge_sad;
    wire [21:0]        search_best_amvp_cost;
    wire [21:0]        search_best_merge_cost;
    wire [17:0]        md_lambda_motion_q8;
    wire [17:0] search_lambda_motion_q8 = {3'd0, md_lambda_motion_q8[17:3]};
    wire               eval_inter_request;
    wire               eval_inter_start;
    reg  [2:0]         rmd_pu_size_log2;
    reg                rmd_pu_is_64;

    // Inter Sub-PU (2NxN/Nx2N + 32x32 AMP) forward declarations
    reg                spu_active;
    reg                spu_done_pulse;
    // Logical per-list index bits {L1,L0}. These follow both PU paths and
    // both CABAC queues even when a slice has a single active reference.
    reg [1:0] p2n_mrg_refs,p2n_amvp_refs,bup_cu64_refs;
    reg [1:0] spu_cand_pu0_refs,spu_cand_pu1_refs,spu_best_pu0_refs,spu_best_pu1_refs;
    wire [63:0] alt0,alt1;
    wire [1:0] search_refs;
    reg [1:0] ctu_nbr_refs [0:15][0:15];
    reg [1:0] left_col_refs [0:15], cur_right_col_refs [0:15];
    localparam integer ABOVE_MEM_BITS = $clog2(CTU_COLS * 16);
    (* ram_style = "block" *) reg [52:0] above_row_mem [0:(CTU_COLS*16)-1];
    reg [52:0] above_row_rd_q;
    reg [52:0] cur_above_row [0:16];
    reg        above_wb_active, above_ld_active, above_cache_valid;
    reg [3:0]  above_wb_cnt;
    reg [4:0]  above_ld_cnt;
    reg [5:0]  above_wb_ctu_x;

    reg [1:0] top_left_nbr_refs, saved_above_br_refs;
    reg  [2:0]         spu_best_part;
    reg  [21:0]        spu_best_cost;
    reg  [2:0]         md_latched_part_mode;
    reg                spu_best_pu0_merge;
    reg  [2:0]         spu_best_pu0_merge_idx;
    reg  [1:0]         spu_best_pu0_dir;
    reg                spu_best_pu0_mvp0, spu_best_pu0_mvp1;
    reg  signed [11:0] spu_best_pu0_mv0_x, spu_best_pu0_mv0_y;
    reg  signed [11:0] spu_best_pu0_mv1_x, spu_best_pu0_mv1_y;
    reg  signed [11:0] spu_best_pu0_mvd0_x, spu_best_pu0_mvd0_y;
    reg  signed [11:0] spu_best_pu0_mvd1_x, spu_best_pu0_mvd1_y;
    reg                spu_best_pu1_merge;
    reg  [2:0]         spu_best_pu1_merge_idx;
    reg  [1:0]         spu_best_pu1_dir;
    reg                spu_best_pu1_mvp0, spu_best_pu1_mvp1;
    reg  signed [11:0] spu_best_pu1_mv0_x, spu_best_pu1_mv0_y;
    reg  signed [11:0] spu_best_pu1_mv1_x, spu_best_pu1_mv1_y;
    reg  signed [11:0] spu_best_pu1_mvd0_x, spu_best_pu1_mvd0_y;
    reg  signed [11:0] spu_best_pu1_mvd1_x, spu_best_pu1_mvd1_y;

    // Latched 2Nx2N AMVP & Merge results captured at 2Nx2N search_done (protected from sub-PU MVP reuse)
    reg  [1:0]         p2n_amvp_dir;
    reg                p2n_amvp_mvp0, p2n_amvp_mvp1;
    reg  signed [11:0] p2n_amvp_mv0_x, p2n_amvp_mv0_y;
    reg  signed [11:0] p2n_amvp_mv1_x, p2n_amvp_mv1_y;
    reg  signed [11:0] p2n_amvp_mvd0_x, p2n_amvp_mvd0_y;
    reg  signed [11:0] p2n_amvp_mvd1_x, p2n_amvp_mvd1_y;
    reg  [21:0]        p2n_amvp_sad, p2n_amvp_cost;
    reg                p2n_mrg_valid;
    reg  [2:0]         p2n_mrg_idx;
    reg  [21:0]        p2n_mrg_sad, p2n_mrg_cost;
    wire [31:0] merge_sad_scaled = {8'd0, p2n_mrg_sad, 2'b00};
    reg  [1:0]         p2n_mrg_dir;
    reg  signed [11:0] p2n_mrg_mv0_x, p2n_mrg_mv0_y;
    reg  signed [11:0] p2n_mrg_mv1_x, p2n_mrg_mv1_y;

    wire        merge_s2_valid_out;
    wire [4:0]  merge_valid_s2_bus;
    wire [9:0]  merge_dir_s2_flat;
    wire [59:0] merge_mv_l0_x_s2_flat, merge_mv_l0_y_s2_flat;
    wire [59:0] merge_mv_l1_x_s2_flat, merge_mv_l1_y_s2_flat;
    wire [19:0] merge_ref_l0_s2_flat,  merge_ref_l1_s2_flat;

    reg         md_latched_is_intra;
    reg [5:0]   md_latched_intra_mode;
    reg         md_latched_is_nxn;
    reg [23:0]  md_latched_intra_modes_nxn;
    reg [2:0]   md_latched_chroma_pred_mode;
    reg [5:0]   md_latched_chroma_dir;
    reg         md_latched_skip_flag;
    reg         md_latched_merge_flag;
    reg [2:0]   md_latched_merge_idx;
    reg [11:0]  md_latched_inter_mv_x;
    reg [11:0]  md_latched_inter_mv_y;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            md_latched_is_intra         <= 1'b1;
            md_latched_intra_mode       <= 6'd0;
            md_latched_is_nxn           <= 1'b0;
            md_latched_intra_modes_nxn  <= 24'd0;
            md_latched_chroma_pred_mode <= 3'd4;
            md_latched_chroma_dir       <= 6'd0;
            md_latched_skip_flag        <= 1'b0;
            md_latched_merge_flag       <= 1'b0;
            md_latched_merge_idx        <= 3'd0;
            md_latched_inter_mv_x       <= 12'd0;
            md_latched_inter_mv_y       <= 12'd0;
            md_latched_part_mode        <= 3'd0;
        end else if (md_mode_valid) begin
            md_latched_is_intra         <= md_best_is_intra;
            md_latched_intra_mode       <= md_best_intra_mode;
            md_latched_is_nxn           <= rmd_eff_is_nxn;
            md_latched_intra_modes_nxn  <= rmd_eff_intra_modes_nxn;
            md_latched_chroma_pred_mode <= rmd_eff_chroma_pred_mode;
            md_latched_chroma_dir       <= rmd_eff_chroma_dir;
            md_latched_skip_flag        <= md_best_skip_flag;
            md_latched_merge_flag       <= md_best_merge_flag;
            md_latched_merge_idx        <= md_best_merge_idx;
            md_latched_inter_mv_x       <= md_best_inter_mv_x;
            md_latched_inter_mv_y       <= md_best_inter_mv_y;
            md_latched_part_mode        <= (!md_best_is_intra && !md_best_skip_flag && !md_best_merge_flag) ? spu_best_part : 3'd0;
        end
    end

    wire        md_eff_is_intra          = leaf_ibc ? 0 : leaf_direct ? 1 : md_mode_valid ? md_best_is_intra          : md_latched_is_intra;
    wire [5:0]  md_eff_intra_mode        = leaf_direct ? 1 : md_mode_valid ? md_best_intra_mode        : md_latched_intra_mode;
    wire        md_eff_is_nxn            = leaf_ibc ? 0 : leaf_direct ? 0 : md_mode_valid ? rmd_eff_is_nxn            : md_latched_is_nxn;
    wire [23:0] md_eff_intra_modes_nxn   = md_mode_valid ? rmd_eff_intra_modes_nxn   : md_latched_intra_modes_nxn;
    wire [2:0]  md_eff_chroma_pred_mode  = md_mode_valid ? rmd_eff_chroma_pred_mode  : md_latched_chroma_pred_mode;
    wire [5:0]  md_eff_chroma_dir        = leaf_direct ? 1 : md_mode_valid ? rmd_eff_chroma_dir        : md_latched_chroma_dir;
    // Only promote a protected merge to skip after all three planes prove zero.
    wire leaf_bypass = leaf_palette ? palette_bypass :
                       !leaf_pcm && (exact_picture || (policy_enable && policy_decided && policy_bypass));
    wire md_eff_skip_flag = !leaf_ibc && !leaf_direct && !leaf_bypass && (md_mode_valid ? md_best_skip_flag : md_latched_skip_flag);
    wire        md_eff_merge_flag        = leaf_ibc ? 0 : leaf_direct ? 0 : md_mode_valid ? md_best_merge_flag        : md_latched_merge_flag;
    wire [2:0]  md_eff_merge_idx         = md_mode_valid ? md_best_merge_idx         : md_latched_merge_idx;
    wire [11:0] md_eff_inter_mv_x        = md_mode_valid ? md_best_inter_mv_x        : md_latched_inter_mv_x;
    wire [11:0] md_eff_inter_mv_y        = md_mode_valid ? md_best_inter_mv_y        : md_latched_inter_mv_y;
    wire        md_is_cu64_skip          = (cu_depth[1:0] == 2'd0) && bup_cu64_skip_win;
    wire [2:0]  md_eff_part_mode         = (leaf_ibc || md_eff_is_intra || md_is_cu64_skip || md_eff_skip_flag) ? 3'd0 :
                                           (md_mode_valid ? ((!md_best_skip_flag && !md_best_merge_flag) ? spu_best_part : 3'd0) : md_latched_part_mode);
    wire        md_is_subpu              = !md_eff_is_intra && (md_eff_part_mode != 3'd0);

    wire [1:0] temporal_refs=md_eff_is_intra ? 0 : md_is_cu64_skip ? bup_cu64_refs :
        md_is_subpu ? spu_best_pu0_refs : md_eff_merge_flag ? p2n_mrg_refs : p2n_amvp_refs;
    wire [1:0]  md_cu_eff_inter_dir = (leaf_ibc || md_eff_is_intra)   ? 2'd0 :
                                      md_is_cu64_skip   ? bup_cu64_dir :
                                      md_is_subpu       ? spu_best_pu0_dir :
                                      md_eff_merge_flag ? p2n_mrg_dir : p2n_amvp_dir;
    // Uni-L0 never consumes an L1 index. Reserve it as the currPic
    // tag through the CU FIFO, neighbour maps and the border stores.
    wire [1:0] md_cu_eff_refs=leaf_ibc ? 2'b10 :
        (ibc_enabled && md_cu_eff_inter_dir==0) ? {1'b0,temporal_refs[0]} : temporal_refs;
    wire [1:0] pu1_refs=(ibc_enabled && spu_best_pu1_dir==0) ?
                        {1'b0,spu_best_pu1_refs[0]} : spu_best_pu1_refs;
    wire signed [11:0] md_cu_eff_mv_l0_x = leaf_ibc ? ibc_dx : md_eff_is_intra   ? 12'sd0 :
                                           md_is_cu64_skip   ? bup_cu64_mv0_x :
                                           md_is_subpu       ? spu_best_pu0_mv0_x :
                                           md_eff_merge_flag ? p2n_mrg_mv0_x : p2n_amvp_mv0_x;
    wire signed [11:0] md_cu_eff_mv_l0_y = leaf_ibc ? ibc_dy : md_eff_is_intra   ? 12'sd0 :
                                           md_is_cu64_skip   ? bup_cu64_mv0_y :
                                           md_is_subpu       ? spu_best_pu0_mv0_y :
                                           md_eff_merge_flag ? p2n_mrg_mv0_y : p2n_amvp_mv0_y;
    wire signed [11:0] md_cu_eff_mv_l1_x = md_eff_is_intra   ? 12'sd0 :
                                           md_is_cu64_skip   ? bup_cu64_mv1_x :
                                           md_is_subpu       ? spu_best_pu0_mv1_x :
                                           md_eff_merge_flag ? p2n_mrg_mv1_x : p2n_amvp_mv1_x;
    wire signed [11:0] md_cu_eff_mv_l1_y = md_eff_is_intra   ? 12'sd0 :
                                           md_is_cu64_skip   ? bup_cu64_mv1_y :
                                           md_is_subpu       ? spu_best_pu0_mv1_y :
                                           md_eff_merge_flag ? p2n_mrg_mv1_y : p2n_amvp_mv1_y;
    wire        md_cu_eff_mvp_l0     = leaf_ibc ? 1'b0 : md_is_subpu ? spu_best_pu0_mvp0 : ((!md_eff_is_intra && !md_eff_merge_flag && (p2n_amvp_dir != 2'd1)) ? p2n_amvp_mvp0 : 1'b0);
    wire        md_cu_eff_mvp_l1     = leaf_ibc ? 1'b0 : md_is_subpu ? spu_best_pu0_mvp1 : ((!md_eff_is_intra && !md_eff_merge_flag && (p2n_amvp_dir != 2'd0)) ? p2n_amvp_mvp1 : 1'b0);
    wire signed [11:0] md_cu_eff_mvd_l0_x = leaf_ibc ? ibc_mvd_x : md_is_subpu ? spu_best_pu0_mvd0_x : p2n_amvp_mvd0_x;
    wire signed [11:0] md_cu_eff_mvd_l0_y = leaf_ibc ? ibc_mvd_y : md_is_subpu ? spu_best_pu0_mvd0_y : p2n_amvp_mvd0_y;
    wire signed [11:0] md_cu_eff_mvd_l1_x = md_is_subpu ? spu_best_pu0_mvd1_x : p2n_amvp_mvd1_x;
    wire signed [11:0] md_cu_eff_mvd_l1_y = md_is_subpu ? spu_best_pu0_mvd1_y : p2n_amvp_mvd1_y;

    // TQ-domain leaf CU context (updated strictly on trigger_leaf_cu)
    reg         latched_cu_is_intra;
    reg [5:0]   latched_cu_intra_mode;
    reg         latched_cu_is_nxn;
    reg [23:0]  latched_cu_intra_modes_nxn;
    reg [5:0]   latched_cu_chroma_dir;
    reg latched_bypass,latched_pcm;
    always @(posedge clk) if(trigger_leaf_cu) latched_pcm<=leaf_pcm;
    always @(posedge clk) if(trigger_leaf_cu) latched_palette<=leaf_palette;
    always @(posedge clk) begin
        if (!rst_n) latched_bypass<=0;
        else if(trigger_leaf_cu) latched_bypass<=leaf_bypass;
    end
    reg         latched_cu_skip;
    reg         latched_cu_merge;
    reg [2:0]   latched_cu_part_mode;
    reg [5:0]   latched_cu_x, latched_cu_y;
    reg [6:0]   latched_cu_size;
    reg [1:0]   latched_cu_refs;
    reg [1:0]   latched_cu_inter_dir;
    reg signed [11:0]  latched_cu_mv_x;
    reg signed [11:0]  latched_cu_mv_y;
    reg signed [11:0]  latched_cu_mv_l1_x;
    reg signed [11:0]  latched_cu_mv_l1_y;
    reg [1:0]   latched_cu_pu1_refs;
    reg [1:0]   latched_cu_pu1_inter_dir;
    reg signed [11:0]  latched_cu_pu1_mv_x;
    reg signed [11:0]  latched_cu_pu1_mv_y;
    reg signed [11:0]  latched_cu_pu1_mv_l1_x;
    reg signed [11:0]  latched_cu_pu1_mv_l1_y;
    reg [5:0]   latched_cu_ctu_x;
    reg [5:0]   latched_cu_ctu_y;
    
    // Forward declaration of cu_split_ctx (derived below from ctu_depth_map)
    wire [1:0]  cu_split_ctx;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            latched_cu_is_intra         <= 1'b1;
            latched_cu_intra_mode       <= 6'd0;
            latched_cu_is_nxn           <= 1'b0;
            latched_cu_intra_modes_nxn  <= 24'd0;
            latched_cu_chroma_dir       <= 6'd0;
            latched_cu_skip             <= 1'b0;
            latched_cu_merge            <= 1'b0;
            latched_cu_part_mode        <= 3'd0;
            latched_cu_x                <= 6'd0;
            latched_cu_y                <= 6'd0;
            latched_cu_size             <= 7'd32;
            latched_cu_refs        <= 2'd0;
            latched_cu_inter_dir        <= 2'd0;
            latched_cu_mv_x             <= 12'd0;
            latched_cu_mv_y             <= 12'd0;
            latched_cu_mv_l1_x          <= 12'd0;
            latched_cu_mv_l1_y          <= 12'd0;
            latched_cu_pu1_refs    <= 2'd0;
            latched_cu_pu1_inter_dir    <= 2'd0;
            latched_cu_pu1_mv_x         <= 12'd0;
            latched_cu_pu1_mv_y         <= 12'd0;
            latched_cu_pu1_mv_l1_x      <= 12'd0;
            latched_cu_pu1_mv_l1_y      <= 12'd0;
            latched_cu_ctu_x            <= 6'd0;
            latched_cu_ctu_y            <= 6'd0;
        end else if (trigger_leaf_cu) begin
            latched_cu_is_intra         <= md_eff_is_intra;
            latched_cu_intra_mode       <= md_eff_intra_mode;
            latched_cu_is_nxn           <= md_eff_is_nxn;
            latched_cu_intra_modes_nxn  <= md_eff_intra_modes_nxn;
            latched_cu_chroma_dir       <= md_eff_chroma_dir;
            latched_cu_skip             <= md_eff_skip_flag;
            latched_cu_merge            <= md_eff_merge_flag;
            latched_cu_part_mode        <= md_eff_part_mode;
            latched_cu_x                <= cu_x;
            latched_cu_y                <= cu_y;
            latched_cu_size             <= cu_size;
            latched_cu_refs        <= md_cu_eff_refs;
            latched_cu_inter_dir        <= md_cu_eff_inter_dir;
            latched_cu_mv_x             <= md_cu_eff_mv_l0_x;
            latched_cu_mv_y             <= md_cu_eff_mv_l0_y;
            latched_cu_mv_l1_x          <= md_cu_eff_mv_l1_x;
            latched_cu_mv_l1_y          <= md_cu_eff_mv_l1_y;
            latched_cu_pu1_refs    <= spu_best_pu1_refs;
            latched_cu_pu1_inter_dir    <= spu_best_pu1_dir;
            latched_cu_pu1_mv_x         <= spu_best_pu1_mv0_x;
            latched_cu_pu1_mv_y         <= spu_best_pu1_mv0_y;
            latched_cu_pu1_mv_l1_x      <= spu_best_pu1_mv1_x;
            latched_cu_pu1_mv_l1_y      <= spu_best_pu1_mv1_y;
            latched_cu_ctu_x            <= ctu_x;
            latched_cu_ctu_y            <= ctu_y;
        end
    end

    wire inloop_ready;
    wire ctu_partitioner_ready;
    reg  ctu_partitioner_ready_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) ctu_partitioner_ready_d <= 1'b1;
        else ctu_partitioner_ready_d <= ctu_partitioner_ready;
    end
    wire ctu_done_pulse = ctu_partitioner_ready && !ctu_partitioner_ready_d;

    wire        cu_is_last_ctu;
    ctu_partitioner #(
        .FRAME_WIDTH      (FRAME_WIDTH),
        .FRAME_HEIGHT     (FRAME_HEIGHT)
    ) u_ctu_partitioner (
        .clk              (clk),
        .rst_n            (rst_n),
        .ctu_valid        (bup_needed ? bup_tree_ready : (ctu_valid && ctu_pixels_ready)),
        .ctu_ready        (ctu_partitioner_ready),
        .ctu_accepted     (ctu_partitioner_accepted),
        .ctu_is_last      (is_last_ctu),
        .ctu_x            (ctu_x),
        .ctu_y            (ctu_y),
        .cu_valid         (cu_valid),
        .cu_ready         (master_cu_ready), // Stalls until CABAC and splitter are ready
        .cu_x             (cu_x),
        .cu_y             (cu_y),
        .cu_size          (cu_size),
        .cu_depth         (cu_depth[1:0]),
        .cu_is_last_in_ctu(cu_is_last_in_ctu),
        .cu_is_last_ctu   (cu_is_last_ctu),
        .split_valid      (split_valid),
        .split_flag       (split_flag),
        .split_ready      (split_ready),
        .tree_mode_en     (eff_bup_rdo_en || bup_cu64_skip_win),
        .ctu_split_tree   (bup_split_tree),
        .cu_tree_split    (cu_tree_split),
        .active_frame_width (active_w),
        .active_frame_height(active_h)
    );


    // pu_cu_splitter is superseded by the unified RQT Controller FSM below
    wire pu_cu_splitter_cu_ready_unused;
    pu_cu_splitter u_pu_cu_splitter (
        .clk              (clk),
        .rst_n            (rst_n),
        .cu_valid         (1'b0),
        .cu_ready         (pu_cu_splitter_cu_ready_unused),
        .cu_x             (cu_x[5:0]),
        .cu_y             (cu_y[5:0]),
        .cu_size          (cu_size),
        .cu_depth         (cu_depth[1:0]),
        .part_mode        (3'd0),
        .skip_flag        (1'b0),
        .pu_valid         (),
        .pu_ready         (1'b1),
        .pu_x             (),
        .pu_y             (),
        .tu_split_fb_valid(1'b1),
        .tu_split_fb_flag (1'b0),
        .tu_split_fb_ready(),
        .tu_valid         (),
        .tu_ready         (1'b0),
        .tu_x             (),
        .tu_y             (),
        .tu_size_log2     (),
        .tu_comp          (),
        .tu_is_last_in_cu ()
    );
    assign pu_x = rqt_cu_x;
    assign pu_y = rqt_cu_y;

    wire        search_done;
    wire [11:0] search_best_mv_x_raw;
    wire [11:0] search_best_mv_y_raw;
`ifdef DIAGNOSTIC_INTEGER_MV
    wire [11:0] search_best_mv_x = {search_best_mv_x_raw[11:3], 3'b000};
    wire [11:0] search_best_mv_y = {search_best_mv_y_raw[11:3], 3'b000};
`else
    wire [11:0] search_best_mv_x = search_best_mv_x_raw;
    wire [11:0] search_best_mv_y = search_best_mv_y_raw;
`endif
    wire [21:0] search_best_sad;
    
    wire [31:0] md_best_rd_cost;
    
    // -------------------------------------------------------------------------
    // Dual-List Spatial Neighbor Tracking for AMVP / Merge (D-01 + G-16)
    // -------------------------------------------------------------------------
    reg        ctu_nbr_pred_l0  [0:15][0:15];
    reg        ctu_nbr_pred_l1  [0:15][0:15];
    reg [11:0] ctu_nbr_mv_x     [0:15][0:15];
    reg [11:0] ctu_nbr_mv_y     [0:15][0:15];
    reg [11:0] ctu_nbr_mv_l1_x  [0:15][0:15];
    reg [11:0] ctu_nbr_mv_l1_y  [0:15][0:15];
    reg        ctu_nbr_coded    [0:15][0:15];

    reg        left_col_pred_l0 [0:15];
    reg        left_col_pred_l1 [0:15];
    reg [11:0] left_col_mv_x    [0:15];
    reg [11:0] left_col_mv_y    [0:15];
    reg [11:0] left_col_mv_l1_x [0:15];
    reg [11:0] left_col_mv_l1_y [0:15];
    reg        left_col_valid   [0:15];

    reg        cur_right_col_pred_l0 [0:15];
    reg        cur_right_col_pred_l1 [0:15];
    reg [11:0] cur_right_col_mv_x    [0:15];
    reg [11:0] cur_right_col_mv_y    [0:15];
    reg [11:0] cur_right_col_mv_l1_x [0:15];
    reg [11:0] cur_right_col_mv_l1_y [0:15];
    reg        cur_right_col_valid   [0:15];

    reg        top_left_nbr_valid, top_left_nbr_pred_l0, top_left_nbr_pred_l1;
    reg [11:0] top_left_nbr_mv_x,  top_left_nbr_mv_y, top_left_nbr_mv_l1_x, top_left_nbr_mv_l1_y;
    reg        saved_above_br_valid, saved_above_br_pred_l0, saved_above_br_pred_l1;
    reg [11:0] saved_above_br_mv_x,  saved_above_br_mv_y, saved_above_br_mv_l1_x, saved_above_br_mv_l1_y;

    wire [3:0] cur_bx = cu_x[5:2];
    wire [3:0] cur_by = cu_y[5:2];
    wire [4:0] cur_bs = (cu_size >= 7'd64) ? 5'd16 :
                        (cu_size >= 7'd32) ? 5'd8  :
                        (cu_size >= 7'd16) ? 5'd4  : 5'd2;

    // Inter Sub-PU RDO FSM & geometry control declarations
    localparam [3:0]
        SPU_IDLE       = 4'd0,
        SPU_2NX2N_WAIT = 4'd1,
        SPU_MVP_TRIG   = 4'd2,
        SPU_MVP_WAIT1  = 4'd3,
        SPU_MVP_WAIT2  = 4'd4,
        SPU_PU_LAUNCH  = 4'd5,
        SPU_PU_WAIT    = 4'd6,
        SPU_CAND_CMP   = 4'd7,
        SPU_DONE       = 4'd8;

    reg  [3:0] spu_state;
    reg        spu_mvp_valid_in, spu_pu0_shadow_en, spu_pu_idx;
    reg  [2:0] spu_cand_part;
    reg  [2:0] spu_cu_l2_r;
    reg  [3:0] spu_cu_bx_r, spu_cu_by_r;
    reg  [5:0] spu_cu_x_r, spu_cu_y_r;
    reg  [5:0] spu_ctu_x_r, spu_ctu_y_r;
    reg  [6:0] spu_cu_size_r;
    reg        spu_slice_b_r;
    reg  [22:0] spu_cand_2nxn_cost, spu_cand_nx2n_cost;
    reg         spu_cand_pu0_merge, spu_cand_pu0_mvp0, spu_cand_pu0_mvp1;
    reg  [2:0]  spu_cand_pu0_merge_idx;
    reg  [1:0]  spu_cand_pu0_dir;
    reg  signed [11:0] spu_cand_pu0_mv0_x, spu_cand_pu0_mv0_y, spu_cand_pu0_mv1_x, spu_cand_pu0_mv1_y;
    reg  signed [11:0] spu_cand_pu0_mvd0_x, spu_cand_pu0_mvd0_y, spu_cand_pu0_mvd1_x, spu_cand_pu0_mvd1_y;
    reg  [21:0] spu_cand_pu0_cost;
    reg         spu_cand_pu1_merge, spu_cand_pu1_mvp0, spu_cand_pu1_mvp1;
    reg  [2:0]  spu_cand_pu1_merge_idx;
    reg  [1:0]  spu_cand_pu1_dir;
    reg  signed [11:0] spu_cand_pu1_mv0_x, spu_cand_pu1_mv0_y, spu_cand_pu1_mv1_x, spu_cand_pu1_mv1_y;
    reg  signed [11:0] spu_cand_pu1_mvd0_x, spu_cand_pu1_mvd0_y, spu_cand_pu1_mvd1_x, spu_cand_pu1_mvd1_y;
    reg  [21:0] spu_cand_pu1_cost;

    reg  [3:0] spu_bx_off, spu_by_off;
    reg  [2:0] spu_grid_w, spu_grid_h;
    reg  [4:0] spu_pu0_bw, spu_pu0_bh;
    always @(*) begin
        spu_bx_off = 4'd0; spu_by_off = 4'd0;
        spu_grid_w = 3'd4; spu_grid_h = 3'd4;
        spu_pu0_bw = 5'd4; spu_pu0_bh = 5'd4;
        if (spu_cu_l2_r == 3'd3) begin
            if (spu_cand_part == 3'd1) begin // 8x8 2NxN: 8x4 + 8x4
                spu_grid_w = 3'd2; spu_grid_h = 3'd1; spu_pu0_bw = 5'd2; spu_pu0_bh = 5'd1;
                spu_by_off = spu_pu_idx ? 4'd1 : 4'd0;
            end else begin // 8x8 Nx2N: 4x8 + 4x8
                spu_grid_w = 3'd1; spu_grid_h = 3'd2; spu_pu0_bw = 5'd1; spu_pu0_bh = 5'd2;
                spu_bx_off = spu_pu_idx ? 4'd1 : 4'd0;
            end
        end else if (spu_cu_l2_r == 3'd4) begin
            case (spu_cand_part)
                3'd1: begin // 16x16 2NxN: 16x8 + 16x8
                    spu_grid_w = 3'd4; spu_grid_h = 3'd2; spu_pu0_bw = 5'd4; spu_pu0_bh = 5'd2;
                    spu_by_off = spu_pu_idx ? 4'd2 : 4'd0;
                end
                3'd2: begin // 16x16 Nx2N: 8x16 + 8x16
                    spu_grid_w = 3'd2; spu_grid_h = 3'd4; spu_pu0_bw = 5'd2; spu_pu0_bh = 5'd4;
                    spu_bx_off = spu_pu_idx ? 4'd2 : 4'd0;
                end
                3'd4: begin // 16x16 2NxnU: 16x4 + 16x12
                    spu_grid_w = 3'd4; spu_grid_h = spu_pu_idx ? 3'd3 : 3'd1; spu_pu0_bw = 5'd4; spu_pu0_bh = 5'd1;
                    spu_by_off = spu_pu_idx ? 4'd1 : 4'd0;
                end
                3'd5: begin // 16x16 2NxnD: 16x12 + 16x4
                    spu_grid_w = 3'd4; spu_grid_h = spu_pu_idx ? 3'd1 : 3'd3; spu_pu0_bw = 5'd4; spu_pu0_bh = 5'd3;
                    spu_by_off = spu_pu_idx ? 4'd3 : 4'd0;
                end
                3'd6: begin // 16x16 nLx2N: 4x16 + 12x16
                    spu_grid_w = spu_pu_idx ? 3'd3 : 3'd1; spu_grid_h = 3'd4; spu_pu0_bw = 5'd1; spu_pu0_bh = 5'd4;
                    spu_bx_off = spu_pu_idx ? 4'd1 : 4'd0;
                end
                default: begin // 3'd7 16x16 nRx2N: 12x16 + 4x16
                    spu_grid_w = spu_pu_idx ? 3'd1 : 3'd3; spu_grid_h = 3'd4; spu_pu0_bw = 5'd3; spu_pu0_bh = 5'd4;
                    spu_bx_off = spu_pu_idx ? 4'd3 : 4'd0;
                end
            endcase
        end else begin
            case (spu_cand_part)
                3'd1: begin // 32x32 2NxN: 32x16 + 32x16
                    spu_grid_w = 3'd4; spu_grid_h = 3'd2; spu_pu0_bw = 5'd8; spu_pu0_bh = 5'd4;
                    spu_by_off = spu_pu_idx ? 4'd4 : 4'd0;
                end
                3'd2: begin // 32x32 Nx2N: 16x32 + 16x32
                    spu_grid_w = 3'd2; spu_grid_h = 3'd4; spu_pu0_bw = 5'd4; spu_pu0_bh = 5'd8;
                    spu_bx_off = spu_pu_idx ? 4'd4 : 4'd0;
                end
                3'd4: begin // 32x32 2NxnU: 32x8 + 32x24
                    spu_grid_w = 3'd4; spu_grid_h = spu_pu_idx ? 3'd3 : 3'd1; spu_pu0_bw = 5'd8; spu_pu0_bh = 5'd2;
                    spu_by_off = spu_pu_idx ? 4'd2 : 4'd0;
                end
                3'd5: begin // 32x32 2NxnD: 32x24 + 32x8
                    spu_grid_w = 3'd4; spu_grid_h = spu_pu_idx ? 3'd1 : 3'd3; spu_pu0_bw = 5'd8; spu_pu0_bh = 5'd6;
                    spu_by_off = spu_pu_idx ? 4'd6 : 4'd0;
                end
                3'd6: begin // 32x32 nLx2N: 8x32 + 24x32
                    spu_grid_w = spu_pu_idx ? 3'd3 : 3'd1; spu_grid_h = 3'd4; spu_pu0_bw = 5'd2; spu_pu0_bh = 5'd8;
                    spu_bx_off = spu_pu_idx ? 4'd2 : 4'd0;
                end
                default: begin // 3'd7 32x32 nRx2N: 24x32 + 8x32
                    spu_grid_w = spu_pu_idx ? 3'd1 : 3'd3; spu_grid_h = 3'd4; spu_pu0_bw = 5'd6; spu_pu0_bh = 5'd8;
                    spu_bx_off = spu_pu_idx ? 4'd6 : 4'd0;
                end
            endcase
        end
    end

    wire [3:0] spu_nbr_bx = spu_cu_bx_r + spu_bx_off;
    wire [3:0] spu_nbr_by = spu_cu_by_r + spu_by_off;
    wire [4:0] spu_nbr_bw = (spu_cu_l2_r == 3'd5) ? {1'b0, spu_grid_w, 1'b0} : {2'b00, spu_grid_w};
    wire [4:0] spu_nbr_bh = (spu_cu_l2_r == 3'd5) ? {1'b0, spu_grid_h, 1'b0} : {2'b00, spu_grid_h};
    reg  [3:0] spu_nbr_bx_r, spu_nbr_by_r;
    reg  [4:0] spu_nbr_bw_r, spu_nbr_bh_r, spu_pu0_bw_r, spu_pu0_bh_r;
    reg        spu_mask_a1_r, spu_mask_b1_r;
    reg  [4:0] bup_nbr_bw_r;
    // cu_valid remains asserted through the split handshake. Use the
    // single engine request to issue exactly one normal prediction, and
    // wait for both AMVP and Merge before starting the inter search.
    wire mvp_request = bup_active ? bup_mvp_valid_in :
                       spu_active ? spu_mvp_valid_in : eval_inter_request;
    assign eval_inter_start = merge_s2_valid_out && !bup_active && !spu_active;
    wire [3:0] req_pu_bx  = bup_active ? (bup_mvp_mode64 ? 4'd0 : bup_node_x[5:2]) : (spu_active ? spu_nbr_bx_r : cur_bx);
    wire [3:0] req_pu_by  = bup_active ? (bup_mvp_mode64 ? 4'd0 : bup_node_y[5:2]) : (spu_active ? spu_nbr_by_r : cur_by);
    wire [4:0] req_pu_bw  = bup_active ? (bup_mvp_mode64 ? 5'd16 : bup_nbr_bw_r)   : (spu_active ? spu_nbr_bw_r : cur_bs);
    wire [4:0] req_pu_bh  = bup_active ? (bup_mvp_mode64 ? 5'd16 : bup_nbr_bw_r)   : (spu_active ? spu_nbr_bh_r : cur_bs);

    reg [3:0] eff_pu_bx, eff_pu_by;
    reg [4:0] eff_pu_bw, eff_pu_bh;
    reg query_valid, address_valid, predictor_valid;
    // Reuse the neighbour and collocated RAM ports after normal ME.
    // An IBC-only request must not launch another temporal search.
    reg [2:0] ibc_query_pipe;
    always @(posedge clk)
        ibc_query_pipe<=rst_n ? {ibc_query_pipe[1:0],ibc_mv_request} : 3'b000;
    always @(posedge clk) begin
        if (!rst_n) begin
            query_valid <= 0;
            address_valid <= 0;
            predictor_valid <= 0;
        end else begin
            query_valid <= mvp_request || ibc_mv_request;
            address_valid <= query_valid;
            predictor_valid <= address_valid && !ibc_query_pipe[1];
        end
        if (ibc_mv_request) begin
            eff_pu_bx<=cur_bx;
            eff_pu_by<=cur_by;
            eff_pu_bw<=cur_bs;
            eff_pu_bh<=cur_bs;
        end else if (mvp_request) begin
            eff_pu_bx <= req_pu_bx;
            eff_pu_by <= req_pu_by;
            eff_pu_bw <= req_pu_bw;
            eff_pu_bh <= req_pu_bh;
        end
    end

    wire [19:0] nbr_idx0, nbr_idx1;
    wire [49:0] spu_pu0_shadow_rec = {
        (spu_cand_pu0_dir != 2'd1), (spu_cand_pu0_dir != 2'd0),
        spu_cand_pu0_mv0_x, spu_cand_pu0_mv0_y,
        spu_cand_pu0_mv1_x, spu_cand_pu0_mv1_y
    };

    wire signed [5:0] nbr_a1_x = $signed({2'b00, eff_pu_bx}) - 6'sd1;
    wire signed [5:0] nbr_a1_y = $signed({2'b00, eff_pu_by}) + $signed({1'b0, eff_pu_bh}) - 6'sd1;

    wire signed [5:0] nbr_a0_x = $signed({2'b00, eff_pu_bx}) - 6'sd1;
    wire signed [5:0] nbr_a0_y = $signed({2'b00, eff_pu_by}) + $signed({1'b0, eff_pu_bh});

    wire signed [5:0] nbr_b1_x = $signed({2'b00, eff_pu_bx}) + $signed({1'b0, eff_pu_bw}) - 6'sd1;
    wire signed [5:0] nbr_b1_y = $signed({2'b00, eff_pu_by}) - 6'sd1;

    wire signed [5:0] nbr_b0_x = $signed({2'b00, eff_pu_bx}) + $signed({1'b0, eff_pu_bw});
    wire signed [5:0] nbr_b0_y = $signed({2'b00, eff_pu_by}) - 6'sd1;

    wire signed [5:0] nbr_b2_x = $signed({2'b00, eff_pu_bx}) - 6'sd1;
    wire signed [5:0] nbr_b2_y = $signed({2'b00, eff_pu_by}) - 6'sd1;

    // 50-bit packed dual-list record: {pred_l0[1b], pred_l1[1b], mv0_x[12b], mv0_y[12b], mv1_x[12b], mv1_y[12b]}
    // Generate-based continuous lookup ensures direct IEEE-1800 sensitivity to all CTU/border neighbor arrays.
    wire signed [5:0] nbr_q_x [0:4];
    wire signed [5:0] nbr_q_y [0:4];
    assign nbr_q_x[0] = nbr_a1_x; assign nbr_q_y[0] = nbr_a1_y;
    assign nbr_q_x[1] = nbr_a0_x; assign nbr_q_y[1] = nbr_a0_y;
    assign nbr_q_x[2] = nbr_b1_x; assign nbr_q_y[2] = nbr_b1_y;
    assign nbr_q_x[3] = nbr_b0_x; assign nbr_q_y[3] = nbr_b0_y;
    assign nbr_q_x[4] = nbr_b2_x; assign nbr_q_y[4] = nbr_b2_y;

    wire [49:0] info_nbr [0:4];

    genvar gn_q;
    generate
        for (gn_q = 0; gn_q < 5; gn_q = gn_q + 1) begin : gen_nbr_query
            wire signed [5:0] qx = nbr_q_x[gn_q];
            wire signed [5:0] qy = nbr_q_y[gn_q];
            wire [3:0] q_qx4 = qx[3:0];
            wire [3:0] q_qy4 = qy[3:0];
            wire [4:0] q_cur_above_idx = (qx == 6'sd16) ? 5'd16 : {1'b0, q_qx4};
            wire [52:0] q_above_entry  = cur_above_row[q_cur_above_idx];
            wire        q_above_valid  = q_above_entry[52];
            wire [1:0]  q_above_refs   = q_above_entry[51:50];
            wire [49:0] q_rec_above    = q_above_entry[49:0];

            wire q_hit_above_cur = (qy < 6'sd0) && (!top_blocked[ctu_y]) && (qx >= 6'sd0) && (qx < 6'sd16) &&
                                   ({ctu_x, q_qx4, 2'd0} < active_w) && q_above_valid;
            wire q_hit_above_nxt = (qy < 6'sd0) && (!top_blocked[ctu_y]) && (qx == 6'sd16) && !xheads[ctu_x+6'd1] &&
                                   (({1'b0, ctu_x} + 7'd1) < {1'b0, active_ctu_cols}) &&
                                   ({ctu_x + 6'd1, 4'd0, 2'd0} < active_w) && q_above_valid;
            wire q_hit_tl        = (qy < 6'sd0) && (!top_blocked[ctu_y]) && (qx == -6'sd1) && (!xheads[ctu_x]) && top_left_nbr_valid;
            wire q_hit_left      = (qy >= 6'sd0) && (qx < 6'sd0) && (!xheads[ctu_x]) && (qy < 6'sd16) &&
                                   ({ctu_y, q_qy4, 2'd0} < active_h) && left_col_valid[q_qy4];
            wire q_hit_cur       = (qx >= 6'sd0) && (qx < 6'sd16) && (qy >= 6'sd0) && (qy < 6'sd16) &&
                                   ({ctu_x, q_qx4, 2'd0} < active_w) && ({ctu_y, q_qy4, 2'd0} < active_h) &&
                                   ctu_nbr_coded[q_qy4][q_qx4];
            wire q_hit_pu0       = spu_pu0_shadow_en &&
                                   (qx >= $signed({2'b00, spu_cu_bx_r})) && (qx < ($signed({2'b00, spu_cu_bx_r}) + $signed({1'b0, spu_pu0_bw_r}))) &&
                                   (qy >= $signed({2'b00, spu_cu_by_r})) && (qy < ($signed({2'b00, spu_cu_by_r}) + $signed({1'b0, spu_pu0_bh_r})));

            wire [49:0] q_rec_tl = {
                top_left_nbr_pred_l0, top_left_nbr_pred_l1,
                top_left_nbr_mv_x,    top_left_nbr_mv_y,
                top_left_nbr_mv_l1_x, top_left_nbr_mv_l1_y
            };
            wire [49:0] q_rec_left = {
                left_col_pred_l0[q_qy4], left_col_pred_l1[q_qy4],
                left_col_mv_x[q_qy4],    left_col_mv_y[q_qy4],
                left_col_mv_l1_x[q_qy4], left_col_mv_l1_y[q_qy4]
            };
            wire [49:0] q_rec_cur = {
                ctu_nbr_pred_l0[q_qy4][q_qx4], ctu_nbr_pred_l1[q_qy4][q_qx4],
                ctu_nbr_mv_x[q_qy4][q_qx4],    ctu_nbr_mv_y[q_qy4][q_qx4],
                ctu_nbr_mv_l1_x[q_qy4][q_qx4], ctu_nbr_mv_l1_y[q_qy4][q_qx4]
            };

            wire [1:0] idx_pair = (q_hit_above_cur || q_hit_above_nxt) ? q_above_refs :
                                  q_hit_tl ? top_left_nbr_refs :
                                  q_hit_left ? left_col_refs[q_qy4] :
                                  q_hit_pu0 ? spu_cand_pu0_refs :
                                  q_hit_cur ? ctu_nbr_refs[q_qy4][q_qx4] : 2'd0;
            wire is_current=ibc_enabled && !q_hit_pu0 && idx_pair[1] &&
                            info_nbr[gn_q][49:48]==2'b10;
            assign nbr_idx0[gn_q*4 +: 4] = {is_current,2'b00,idx_pair[0]};
            assign nbr_idx1[gn_q*4 +: 4] = {3'b000,idx_pair[1]};
            assign info_nbr[gn_q] = (q_hit_above_cur || q_hit_above_nxt) ? q_rec_above :
                                    q_hit_tl   ? q_rec_tl   :
                                    q_hit_left ? q_rec_left :
                                    q_hit_pu0  ? spu_pu0_shadow_rec :
                                    q_hit_cur  ? q_rec_cur  : 50'd0;
        end
    endgenerate

    wire [49:0] info_A1 = info_nbr[0];
    wire [49:0] info_A0 = info_nbr[1];
    wire [49:0] info_B1 = info_nbr[2];
    wire [49:0] info_B0 = info_nbr[3];
    wire [49:0] info_B2 = info_nbr[4];

    wire [4:0]  top_nbr_pred_l0    = {info_B2[49], info_B0[49], info_B1[49], info_A0[49], info_A1[49]};
    wire [4:0]  top_nbr_pred_l1    = {info_B2[48], info_B0[48], info_B1[48], info_A0[48], info_A1[48]};
    wire [59:0] top_nbr_mv_x_bus   = {info_B2[47:36], info_B0[47:36], info_B1[47:36], info_A0[47:36], info_A1[47:36]};
    wire [59:0] top_nbr_mv_y_bus   = {info_B2[35:24], info_B0[35:24], info_B1[35:24], info_A0[35:24], info_A1[35:24]};
    wire [59:0] top_nbr_mv_l1_x_bus= {info_B2[23:12], info_B0[23:12], info_B1[23:12], info_A0[23:12], info_A1[23:12]};
    wire [59:0] top_nbr_mv_l1_y_bus= {info_B2[11:0],  info_B0[11:0],  info_B1[11:0],  info_A0[11:0],  info_A1[11:0]};

    wire [4:0]  merge_valid_bus;
    wire [59:0] merge_mv_x_flat;
    wire [59:0] merge_mv_y_flat;
    wire [19:0] merge_ref_flat;
    wire        amvp_valid_out;

    wire spu_mask_a1_comb = spu_active && spu_pu_idx && ((spu_cand_part == 3'd2) || (spu_cand_part == 3'd6) || (spu_cand_part == 3'd7));
    wire spu_mask_b1_comb = spu_active && spu_pu_idx && ((spu_cand_part == 3'd1) || (spu_cand_part == 3'd4) || (spu_cand_part == 3'd5));
    wire spu_mask_a1 = spu_active && spu_mask_a1_r;
    wire spu_mask_b1 = spu_active && spu_mask_b1_r;

    // The motion field retains each referenced POC as it was at commit time.
    // A later slot reassignment cannot change the collocated picture's distances.
    // Single True Dual-Port UltraRAM bank: Port A muxes writes when !address_valid
    // with br_addr reads on address_valid; Port B reads ctr_addr on address_valid.
    localparam integer MF_COLS = (FRAME_WIDTH+15)/16;
    localparam integer MF_ROWS = (FRAME_HEIGHT+15)/16;
    localparam integer MF_SIZE = MF_COLS*MF_ROWS;
    localparam integer MF_ADDR_W = $clog2(8*MF_SIZE);
    (* ram_style="ultra" *) reg [83:0] motion_field [0:8*MF_SIZE-1];
    reg [1:0] mf_first_x;
    reg [4:0] mf_remaining;
    reg [3:0] mf_origin;
    reg [5:0] mf_cx,mf_cy;
    reg [6:0] mf_xend,mf_yend;
    wire [3:0] mf_x={mf_origin[1:0],2'b0};
    wire [3:0] mf_y={mf_origin[3:2],2'b0};
    wire [1:0] mf_refs=ctu_nbr_refs[mf_y][mf_x];
    wire [7:0] mf_abs_x={mf_cx,mf_origin[1:0]};
    wire [7:0] mf_abs_y={mf_cy,mf_origin[3:2]};
    wire [MF_ADDR_W-1:0] mf_wr_addr = latched_wr_slot*MF_SIZE + mf_abs_y*MF_COLS + mf_abs_x;
    wire mf_current=ibc_enabled && mf_refs[1] &&
                    ctu_nbr_pred_l0[mf_y][mf_x] && !ctu_nbr_pred_l1[mf_y][mf_x];
    wire [83:0] mf_wr_data = {
        ctu_nbr_pred_l1[mf_y][mf_x], ref_long[2+mf_refs[1]], ref_pocs[32+mf_refs[1]*16 +: 16],
        ctu_nbr_mv_l1_x[mf_y][mf_x], ctu_nbr_mv_l1_y[mf_y][mf_x],
        ctu_nbr_pred_l0[mf_y][mf_x], mf_current || ref_long[mf_refs[0]],
        mf_current ? gop_frame_poc : ref_pocs[mf_refs[0]*16 +: 16],
        ctu_nbr_mv_x[mf_y][mf_x],    ctu_nbr_mv_y[mf_y][mf_x]
    };
    wire mf_wr_en = (mf_remaining != 0) && !address_valid;
    wire mf_wr_commit = mf_wr_en && (mf_abs_x < active_mf_cols) && (mf_abs_y < active_mf_rows);

    always @(posedge clk) begin
        if (!rst_n || gop_frame_start) mf_remaining <= 0;
        else if (trigger_leaf_cu && use_tmvp) begin
            // Only CUs containing a 16-aligned sample contribute.
            mf_remaining <= ((cu_x[3:0]==0) && (cu_y[3:0]==0)) ? 16 : 0;
            mf_first_x <= cu_x[5:4]; mf_cx <= ctu_x; mf_cy <= ctu_y;
            mf_origin <= {cu_y[5:4],cu_x[5:4]};
            mf_xend <= cu_x+cu_size; mf_yend <= cu_y+cu_size;
        end else if (mf_wr_en) begin
            if ({1'b0,mf_origin[1:0],4'b0}+16 < mf_xend) mf_origin <= mf_origin+1'b1;
            else if ({1'b0,mf_origin[3:2],4'b0}+16 < mf_yend) begin
                mf_origin[3:2] <= mf_origin[3:2]+1'b1;
                mf_origin[1:0] <= mf_first_x;
            end else mf_remaining <= 0;
        end
    end
    wire [12:0] pb_x={1'b0,ctu_x,eff_pu_bx,2'b0};
    wire [12:0] pb_y={1'b0,ctu_y,eff_pu_by,2'b0};
    wire [12:0] br_x=pb_x+{eff_pu_bw,2'b0}, br_y=pb_y+{eff_pu_bh,2'b0};
    wire [12:0] ctr_x=pb_x+{eff_pu_bw,1'b0}, ctr_y=pb_y+{eff_pu_bh,1'b0};
    wire br_ok=br_x<{1'b0, active_w} && br_y<{1'b0, active_h} && pb_y[12:6]==br_y[12:6];
    // Separate address generation from the motion-field RAM read. Hold
    // all five neighbours and both collocated records for the entire PU.
    reg [MF_ADDR_W-1:0] br_addr, ctr_addr;
    reg br_valid;
    reg [83:0] mf_br_data, mf_ctr;
    reg mf_br_valid;
    wire [83:0] mf_br = mf_br_valid ? mf_br_data : 84'd0;
    reg [4:0] query_l0, query_l1;
    reg [59:0] query_x0, query_y0, query_x1, query_y1;
    reg [19:0] query_idx0, query_idx1;

    wire [MF_ADDR_W-1:0] mf_port_a_addr = address_valid ? br_addr : mf_wr_addr;
    wire                 mf_port_a_ce   = address_valid || mf_wr_commit;
    wire                 mf_port_a_we   = !address_valid && mf_wr_commit;
    always @(posedge clk) begin
        if (mf_port_a_ce) begin
            if (mf_port_a_we)
                motion_field[mf_port_a_addr] <= mf_wr_data;
            else
                mf_br_data <= motion_field[mf_port_a_addr];
        end
    end
    always @(posedge clk) begin
        if (address_valid)
            mf_ctr <= motion_field[ctr_addr];
    end

    always @(posedge clk) begin
        if (query_valid) begin
            br_addr <= col_slot*MF_SIZE + br_y[12:4]*MF_COLS + br_x[12:4];
            ctr_addr <= col_slot*MF_SIZE + ctr_y[12:4]*MF_COLS + ctr_x[12:4];
            br_valid <= br_ok;
        end
        if (address_valid) begin
            // Gate the result after the synchronous read for URAM inference.
            mf_br_valid <= br_valid;
            query_l0 <= top_nbr_pred_l0;
            query_l1 <= top_nbr_pred_l1;
            query_x0 <= top_nbr_mv_x_bus;
            query_y0 <= top_nbr_mv_y_bus;
            query_x1 <= top_nbr_mv_l1_x_bus;
            query_y1 <= top_nbr_mv_l1_y_bus;
            query_idx0 <= nbr_idx0;
            query_idx1 <= nbr_idx1;
        end
    end
    // 7-40: this PPS keeps deblocking enabled, so a current-picture
    // reference always requires two versions of the decoded picture.
    // Capture the requested PU dimensions in units of four luma pixels.
    reg merge_8x8;
    always @(posedge clk) begin
        if (!rst_n) merge_8x8<=0;
        else if (mvp_request) merge_8x8<=req_pu_bw==2 && req_pu_bh==2;
    end

    // Apply 8-102/103 after the complete list is built. Keep the merge
    // index intact. MC, RDO and stored motion must see the same direction.
    wire [9:0] raw_merge_dir;
    wire [59:0] raw_merge_x1, raw_merge_y1;
    wire [19:0] raw_merge_ref1;
    genvar mi;
    generate for (mi=0;mi<5;mi=mi+1) begin : merge_restriction
        wire [2:0] slot0=merge_ref_l0_s2_flat[4*mi] ? ref_l0[5:3] : ref_l0[2:0];
        wire [2:0] slot1=raw_merge_ref1[4*mi] ? ref_l1[5:3] : ref_l1[2:0];
        wire drop_l1;
        bipred_restriction u_rule (
            .two_versions(ibc_enabled),.block_8x8(merge_8x8),.same_picture(slot0==slot1),
            .x0(merge_mv_l0_x_s2_flat[12*mi+:12]),.y0(merge_mv_l0_y_s2_flat[12*mi+:12]),
            .x1(raw_merge_x1[12*mi+:12]),.y1(raw_merge_y1[12*mi+:12]),.drop_l1(drop_l1)
        );
        wire l0_only=raw_merge_dir[2*mi+:2]==2 && drop_l1;
        assign merge_dir_s2_flat[2*mi+:2]=l0_only ? 2'd0 : raw_merge_dir[2*mi+:2];
        assign merge_mv_l1_x_s2_flat[12*mi+:12]=l0_only ? 12'd0 : raw_merge_x1[12*mi+:12];
        assign merge_mv_l1_y_s2_flat[12*mi+:12]=l0_only ? 12'd0 : raw_merge_y1[12*mi+:12];
        assign merge_ref_l1_s2_flat[4*mi+:4]=l0_only ? 4'd0 : raw_merge_ref1[4*mi+:4];
    end endgenerate

    mvp_predictor #(
        .PIPELINED (1),
        .MV_W      (12),
        .RIF_W     (4),
        .N_MERGE   (5),
        .N_NBR     (5)
    ) u_mvp_predictor (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .valid_in              (predictor_valid),
        .two_refs(two_refs),.append_current(ibc_enabled),.alt0(alt0),.alt1(alt1),
        .temporal_enable(use_tmvp && ctu_slice_type!=SLICE_I),
        .cur_poc(gop_frame_poc),.col_poc(pic_order[col_slot]),
        .ref_pocs(ref_pocs),.ref_long(ref_long),
        .col_br(mf_br),.col_ctr(mf_ctr),
        .no_backward(no_backward),.col_from_l0(col_from_l0),
        .target_ref_idx        (4'd0),
        .nbr_inter             (query_l0 | query_l1),
        .nbr_mv_x_flat         (query_x0),
        .nbr_mv_y_flat         (query_y0),
        .nbr_ref_flat          (query_idx0),
        .valid_out             (amvp_valid_out),
        .amvp_mv_x_flat        (amvp_mv_x_flat),
        .amvp_mv_y_flat        (amvp_mv_y_flat),
        .merge_valid           (merge_valid_bus),
        .merge_mv_x_flat       (merge_mv_x_flat),
        .merge_mv_y_flat       (merge_mv_y_flat),
        .merge_ref_flat        (merge_ref_flat),

        .slice_is_b            (ctu_slice_type == SLICE_B),
        .target_ref_idx_l1     (4'd0),
        .same_ref_poc_l0_l1    (ref_l0[2:0] == ref_l1[2:0]),
        .nbr_pred_l0           (query_l0),
        .nbr_pred_l1           (query_l1),
        .nbr_mv_l1_x_flat      (query_x1),
        .nbr_mv_l1_y_flat      (query_y1),
        .nbr_ref_l1_flat       (query_idx1),
        .mask_a1               (spu_mask_a1),
        .mask_b1               (spu_mask_b1),
        .bipred_restricted     (spu_active && (spu_cu_l2_r == 3'd3)),
        .amvp_mv_l1_x_flat     (amvp_mv_l1_x_flat),
        .amvp_mv_l1_y_flat     (amvp_mv_l1_y_flat),
        .merge_valid_out       (merge_s2_valid_out),
        .merge_valid_s2        (merge_valid_s2_bus),
        .merge_dir_s2_flat     (raw_merge_dir),
        .merge_mv_l0_x_s2_flat (merge_mv_l0_x_s2_flat),
        .merge_mv_l0_y_s2_flat (merge_mv_l0_y_s2_flat),
        .merge_mv_l1_x_s2_flat (raw_merge_x1),
        .merge_mv_l1_y_s2_flat (raw_merge_y1),
        .merge_ref_l0_s2_flat  (merge_ref_l0_s2_flat),
        .merge_ref_l1_s2_flat  (raw_merge_ref1)
    );

    // Inter Sub-PU RDO Controller FSM
    wire       spu_cur_mrg_wins   = search_best_merge_valid && (search_best_merge_cost <= search_best_amvp_cost);
    wire [1:0] spu_mrg_sel_dir    = merge_dir_s2_flat    [search_best_merge_idx*2  +: 2];
    wire signed [11:0] spu_mrg_sel_mv0_x = merge_mv_l0_x_s2_flat[search_best_merge_idx*12 +: 12];
    wire signed [11:0] spu_mrg_sel_mv0_y = merge_mv_l0_y_s2_flat[search_best_merge_idx*12 +: 12];
    wire signed [11:0] spu_mrg_sel_mv1_x = merge_mv_l1_x_s2_flat[search_best_merge_idx*12 +: 12];
    wire signed [11:0] spu_mrg_sel_mv1_y = merge_mv_l1_y_s2_flat[search_best_merge_idx*12 +: 12];

    wire [1:0] merge_refs={merge_ref_l1_s2_flat[4*search_best_merge_idx],merge_ref_l0_s2_flat[4*search_best_merge_idx]};
    wire [1:0] spu_cur_refs=spu_cur_mrg_wins ? merge_refs : search_refs;
    wire signed [11:0] spu_amvp_mvd0_x_w = (search_best_inter_dir == 2'd1) ? 12'sd0 :
        ($signed(search_best_mv_x) - (search_refs[0] ? (search_best_mvp_flag_l0 ? alt0[59 -: 12] : alt0[27 -: 12]) :
         (search_best_mvp_flag_l0 ? mvp_x_qp_c1 : mvp_x_qp)));
    wire signed [11:0] spu_amvp_mvd0_y_w = (search_best_inter_dir == 2'd1) ? 12'sd0 :
        ($signed(search_best_mv_y) - (search_refs[0] ? (search_best_mvp_flag_l0 ? alt0[43 -: 12] : alt0[11 -: 12]) :
         (search_best_mvp_flag_l0 ? mvp_y_qp_c1 : mvp_y_qp)));
    wire signed [11:0] spu_amvp_mvd1_x_w = (eff_mvd_l1_zero && (search_best_inter_dir == 2'd2)) ? 12'sd0 :
        ((search_best_inter_dir == 2'd0) ? 12'sd0 : ($signed(search_best_mv_l1_x) - (search_refs[1] ? (search_best_mvp_flag_l1 ? alt1[59 -: 12] : alt1[27 -: 12]) :
         (search_best_mvp_flag_l1 ? mvp_l1_x_qp_c1 : mvp_l1_x_qp_c0))));
    wire signed [11:0] spu_amvp_mvd1_y_w = (eff_mvd_l1_zero && (search_best_inter_dir == 2'd2)) ? 12'sd0 :
        ((search_best_inter_dir == 2'd0) ? 12'sd0 : ($signed(search_best_mv_l1_y) - (search_refs[1] ? (search_best_mvp_flag_l1 ? alt1[43 -: 12] : alt1[11 -: 12]) :
         (search_best_mvp_flag_l1 ? mvp_l1_y_qp_c1 : mvp_l1_y_qp_c0))));

    wire [21:0] spu_p2n_best_cost_w = (search_best_merge_valid && (search_best_merge_cost <= search_best_amvp_cost))
                                    ? search_best_merge_cost : search_best_amvp_cost;
    wire [31:0] spu_skip_thresh_w   = (spu_cu_size_r == 7'd8)  ? {19'd0, md_lambda_motion_q8[17:5]} :
                                      (spu_cu_size_r == 7'd16) ? {17'd0, md_lambda_motion_q8[17:3]} :
                                      (spu_cu_size_r == 7'd32) ? {15'd0, md_lambda_motion_q8[17:1]} :
                                                                 {13'd0, md_lambda_motion_q8[17:0], 1'b0};
    wire        spu_skip_hit_w      = search_best_merge_valid && ({8'd0, search_best_merge_sad, 2'b00} <= spu_skip_thresh_w);
    wire [8:0]  spu_part_delta_cost = (spu_cand_part <= 3'd2)
                                    ? (eff_inter_amp_en ? {1'b0, md_lambda_motion_q8[17:10]} : {2'b0, md_lambda_motion_q8[17:11]})
                                    : ({1'b0, md_lambda_motion_q8[17:10]} + {2'b0, md_lambda_motion_q8[17:11]});
    wire [22:0] spu_cand_total_cost = {1'b0, spu_cand_pu0_cost} + {1'b0, spu_cand_pu1_cost} + {14'd0, spu_part_delta_cost};
    wire        spu_run_h_amp       = (spu_cand_2nxn_cost <= spu_cand_total_cost) &&
                                      (spu_cand_2nxn_cost <= ({1'b0, spu_best_cost} + {4'd0, spu_best_cost[21:3]}));
    wire        spu_run_v_amp       = (spu_cand_total_cost < spu_cand_2nxn_cost) &&
                                      (spu_cand_total_cost <= ({1'b0, spu_best_cost} + {4'd0, spu_best_cost[21:3]}));

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            spu_state           <= SPU_IDLE;
            spu_active          <= 1'b0;
            spu_done_pulse      <= 1'b0;
            spu_mvp_valid_in    <= 1'b0;
            spu_pu0_shadow_en   <= 1'b0;
            spu_pu_idx          <= 1'b0;
            spu_nbr_bx_r        <= 4'd0; spu_nbr_by_r <= 4'd0;
            spu_nbr_bw_r        <= 5'd4; spu_nbr_bh_r <= 5'd4;
            spu_pu0_bw_r        <= 5'd4; spu_pu0_bh_r <= 5'd4;
            spu_mask_a1_r       <= 1'b0; spu_mask_b1_r <= 1'b0;
            spu_cand_part       <= 3'd0;
            spu_best_part       <= 3'd0;
            spu_best_cost       <= 22'h3FFFFF;
            spu_cu_l2_r         <= 3'd4;
            spu_cu_bx_r         <= 4'd0;
            spu_cu_by_r         <= 4'd0;
            spu_cu_x_r          <= 6'd0;
            spu_cu_y_r          <= 6'd0;
            spu_ctu_x_r         <= 6'd0;
            spu_ctu_y_r         <= 6'd0;
            spu_cu_size_r       <= 7'd16;
            spu_slice_b_r       <= 1'b0;
            spu_cand_2nxn_cost  <= 23'h7FFFFF;
            spu_cand_nx2n_cost  <= 23'h7FFFFF;
            spu_cand_pu0_merge  <= 1'b0; spu_cand_pu0_mvp0 <= 1'b0; spu_cand_pu0_mvp1 <= 1'b0;
            spu_cand_pu0_merge_idx <= 3'd0; spu_cand_pu0_dir <= 2'd0; spu_cand_pu0_cost <= 22'h3FFFFF;
            spu_cand_pu0_mv0_x  <= 12'sd0; spu_cand_pu0_mv0_y <= 12'sd0;
            spu_cand_pu0_mv1_x  <= 12'sd0; spu_cand_pu0_mv1_y <= 12'sd0;
            spu_cand_pu0_mvd0_x <= 12'sd0; spu_cand_pu0_mvd0_y <= 12'sd0;
            spu_cand_pu0_mvd1_x <= 12'sd0; spu_cand_pu0_mvd1_y <= 12'sd0;
            spu_cand_pu1_merge  <= 1'b0; spu_cand_pu1_mvp0 <= 1'b0; spu_cand_pu1_mvp1 <= 1'b0;
            spu_cand_pu1_merge_idx <= 3'd0; spu_cand_pu1_dir <= 2'd0; spu_cand_pu1_cost <= 22'h3FFFFF;
            spu_cand_pu1_mv0_x  <= 12'sd0; spu_cand_pu1_mv0_y <= 12'sd0;
            spu_cand_pu1_mv1_x  <= 12'sd0; spu_cand_pu1_mv1_y <= 12'sd0;
            spu_cand_pu1_mvd0_x <= 12'sd0; spu_cand_pu1_mvd0_y <= 12'sd0;
            spu_cand_pu1_mvd1_x <= 12'sd0; spu_cand_pu1_mvd1_y <= 12'sd0;
            spu_best_pu0_merge  <= 1'b0; spu_best_pu0_mvp0 <= 1'b0; spu_best_pu0_mvp1 <= 1'b0;
            spu_best_pu0_merge_idx <= 3'd0; spu_best_pu0_dir <= 2'd0;
            spu_best_pu0_mv0_x  <= 12'sd0; spu_best_pu0_mv0_y <= 12'sd0;
            spu_best_pu0_mv1_x  <= 12'sd0; spu_best_pu0_mv1_y <= 12'sd0;
            spu_best_pu0_mvd0_x <= 12'sd0; spu_best_pu0_mvd0_y <= 12'sd0;
            spu_best_pu0_mvd1_x <= 12'sd0; spu_best_pu0_mvd1_y <= 12'sd0;
            spu_best_pu1_merge  <= 1'b0; spu_best_pu1_mvp0 <= 1'b0; spu_best_pu1_mvp1 <= 1'b0;
            spu_best_pu1_merge_idx <= 3'd0; spu_best_pu1_dir <= 2'd0;
            spu_best_pu1_mv0_x  <= 12'sd0; spu_best_pu1_mv0_y <= 12'sd0;
            spu_best_pu1_mv1_x  <= 12'sd0; spu_best_pu1_mv1_y <= 12'sd0;
            spu_best_pu1_mvd0_x <= 12'sd0; spu_best_pu1_mvd0_y <= 12'sd0;
            spu_best_pu1_mvd1_x <= 12'sd0; spu_best_pu1_mvd1_y <= 12'sd0;
            p2n_amvp_dir        <= 2'd0; p2n_amvp_mvp0 <= 1'b0; p2n_amvp_mvp1 <= 1'b0;
            p2n_amvp_mv0_x      <= 12'sd0; p2n_amvp_mv0_y <= 12'sd0;
            p2n_amvp_mv1_x      <= 12'sd0; p2n_amvp_mv1_y <= 12'sd0;
            p2n_amvp_mvd0_x     <= 12'sd0; p2n_amvp_mvd0_y <= 12'sd0;
            p2n_amvp_mvd1_x     <= 12'sd0; p2n_amvp_mvd1_y <= 12'sd0;
            p2n_amvp_sad        <= 22'd0; p2n_amvp_cost <= 22'h3FFFFF;
            p2n_mrg_valid       <= 1'b0; p2n_mrg_idx <= 3'd0;
            p2n_mrg_sad         <= 22'h3FFFFF; p2n_mrg_cost <= 22'h3FFFFF; p2n_mrg_dir <= 2'd0;
            p2n_mrg_mv0_x       <= 12'sd0; p2n_mrg_mv0_y <= 12'sd0;
            p2n_mrg_mv1_x       <= 12'sd0; p2n_mrg_mv1_y <= 12'sd0;
        end else if (ctu_frame_start) begin
            spu_state         <= SPU_IDLE;
            spu_active        <= 1'b0;
            spu_done_pulse    <= 1'b0;
            spu_mvp_valid_in  <= 1'b0;
            spu_pu0_shadow_en <= 1'b0;
            spu_best_part     <= 3'd0;
        end else begin
            spu_done_pulse   <= 1'b0;
            spu_mvp_valid_in <= 1'b0;

            case (spu_state)
                SPU_IDLE: begin
                    if (!bup_active && eval_inter_start) begin
                        spu_active        <= 1'b0;
                        spu_pu0_shadow_en <= 1'b0;
                        spu_pu_idx        <= 1'b0;
                        spu_best_part     <= 3'd0;
                        spu_cu_l2_r       <= rmd_pu_size_log2;
                        spu_cu_bx_r       <= cur_bx;
                        spu_cu_by_r       <= cur_by;
                        spu_cu_x_r        <= cu_x;
                        spu_cu_y_r        <= cu_y;
                        spu_ctu_x_r       <= ctu_x;
                        spu_ctu_y_r       <= ctu_y;
                        spu_cu_size_r     <= cu_size;
                        spu_slice_b_r     <= (ctu_slice_type == SLICE_B);
                        spu_state         <= SPU_2NX2N_WAIT;
                    end
                end

                SPU_2NX2N_WAIT: begin
                    if (search_done) begin
                        p2n_amvp_refs <= search_refs;
                        p2n_amvp_dir    <= search_best_inter_dir;
                        p2n_amvp_mvp0   <= search_best_mvp_flag_l0;
                        p2n_amvp_mvp1   <= search_best_mvp_flag_l1;
                        p2n_amvp_mv0_x  <= (search_best_inter_dir == 2'd1) ? 12'sd0 : search_best_mv_x;
                        p2n_amvp_mv0_y  <= (search_best_inter_dir == 2'd1) ? 12'sd0 : search_best_mv_y;
                        p2n_amvp_mv1_x  <= (search_best_inter_dir == 2'd0) ? 12'sd0 : search_best_mv_l1_x;
                        p2n_amvp_mv1_y  <= (search_best_inter_dir == 2'd0) ? 12'sd0 : search_best_mv_l1_y;
                        p2n_amvp_mvd0_x <= spu_amvp_mvd0_x_w;
                        p2n_amvp_mvd0_y <= spu_amvp_mvd0_y_w;
                        p2n_amvp_mvd1_x <= spu_amvp_mvd1_x_w;
                        p2n_amvp_mvd1_y <= spu_amvp_mvd1_y_w;
                        p2n_amvp_sad    <= search_best_sad;
                        p2n_amvp_cost   <= search_best_amvp_cost;

                        p2n_mrg_valid   <= search_best_merge_valid;
                        p2n_mrg_idx     <= search_best_merge_idx;
                        p2n_mrg_sad     <= search_best_merge_sad;
                        p2n_mrg_cost    <= search_best_merge_cost;
                        p2n_mrg_refs <= merge_refs;
                        p2n_mrg_dir     <= spu_mrg_sel_dir;
                        p2n_mrg_mv0_x   <= spu_mrg_sel_mv0_x;
                        p2n_mrg_mv0_y   <= spu_mrg_sel_mv0_y;
                        p2n_mrg_mv1_x   <= spu_mrg_sel_mv1_x;
                        p2n_mrg_mv1_y   <= spu_mrg_sel_mv1_y;

                        spu_best_part   <= 3'd0;
                        spu_best_cost   <= spu_p2n_best_cost_w;
                        if (!eff_inter_rect_en || (spu_cu_size_r == 7'd64) || spu_skip_hit_w) begin
                            spu_state <= SPU_DONE;
                        end else begin
                            spu_active         <= 1'b1;
                            spu_cand_part      <= 3'd1;
                            spu_pu_idx         <= 1'b0;
                            spu_pu0_shadow_en  <= 1'b0;
                            spu_cand_2nxn_cost <= 23'h7FFFFF;
                            spu_cand_nx2n_cost <= 23'h7FFFFF;
                            spu_state          <= SPU_MVP_TRIG;
                        end
                    end
                end

                SPU_MVP_TRIG: begin
                    spu_nbr_bx_r     <= spu_nbr_bx;
                    spu_nbr_by_r     <= spu_nbr_by;
                    spu_nbr_bw_r     <= spu_nbr_bw;
                    spu_nbr_bh_r     <= spu_nbr_bh;
                    spu_pu0_bw_r     <= spu_pu0_bw;
                    spu_pu0_bh_r     <= spu_pu0_bh;
                    spu_mask_a1_r    <= spu_mask_a1_comb;
                    spu_mask_b1_r    <= spu_mask_b1_comb;
                    spu_mvp_valid_in <= 1'b1;
                    spu_state        <= SPU_MVP_WAIT1;
                end
                SPU_MVP_WAIT1: begin
                    if (merge_s2_valid_out) spu_state <= SPU_MVP_WAIT2;
                end
                SPU_MVP_WAIT2: begin
                    spu_state <= SPU_PU_LAUNCH;
                end
                SPU_PU_LAUNCH: begin
                    spu_state <= SPU_PU_WAIT;
                end

                SPU_PU_WAIT: begin
                    if (search_done) begin
                        if (!spu_pu_idx) begin
                            spu_cand_pu0_merge     <= spu_cur_mrg_wins;
                            spu_cand_pu0_merge_idx <= spu_cur_mrg_wins ? search_best_merge_idx : 3'd0;
                            spu_cand_pu0_refs <= spu_cur_refs;
                            spu_cand_pu0_dir       <= spu_cur_mrg_wins ? spu_mrg_sel_dir       : search_best_inter_dir;
                            spu_cand_pu0_mvp0      <= (!spu_cur_mrg_wins && (search_best_inter_dir != 2'd1)) ? search_best_mvp_flag_l0 : 1'b0;
                            spu_cand_pu0_mvp1      <= (!spu_cur_mrg_wins && (search_best_inter_dir != 2'd0)) ? search_best_mvp_flag_l1 : 1'b0;
                            spu_cand_pu0_mv0_x     <= spu_cur_mrg_wins ? spu_mrg_sel_mv0_x     : ((search_best_inter_dir == 2'd1) ? 12'sd0 : search_best_mv_x);
                            spu_cand_pu0_mv0_y     <= spu_cur_mrg_wins ? spu_mrg_sel_mv0_y     : ((search_best_inter_dir == 2'd1) ? 12'sd0 : search_best_mv_y);
                            spu_cand_pu0_mv1_x     <= spu_cur_mrg_wins ? spu_mrg_sel_mv1_x     : ((search_best_inter_dir == 2'd0) ? 12'sd0 : search_best_mv_l1_x);
                            spu_cand_pu0_mv1_y     <= spu_cur_mrg_wins ? spu_mrg_sel_mv1_y     : ((search_best_inter_dir == 2'd0) ? 12'sd0 : search_best_mv_l1_y);
                            spu_cand_pu0_mvd0_x    <= spu_cur_mrg_wins ? 12'sd0 : spu_amvp_mvd0_x_w;
                            spu_cand_pu0_mvd0_y    <= spu_cur_mrg_wins ? 12'sd0 : spu_amvp_mvd0_y_w;
                            spu_cand_pu0_mvd1_x    <= spu_cur_mrg_wins ? 12'sd0 : spu_amvp_mvd1_x_w;
                            spu_cand_pu0_mvd1_y    <= spu_cur_mrg_wins ? 12'sd0 : spu_amvp_mvd1_y_w;
                            spu_cand_pu0_cost      <= spu_cur_mrg_wins ? search_best_merge_cost : search_best_amvp_cost;
                            spu_pu0_shadow_en      <= 1'b1;
                            spu_pu_idx             <= 1'b1;
                            spu_state              <= SPU_MVP_TRIG;
                        end else begin
                            spu_cand_pu1_merge     <= spu_cur_mrg_wins;
                            spu_cand_pu1_merge_idx <= spu_cur_mrg_wins ? search_best_merge_idx : 3'd0;
                            spu_cand_pu1_refs <= spu_cur_refs;
                            spu_cand_pu1_dir       <= spu_cur_mrg_wins ? spu_mrg_sel_dir       : search_best_inter_dir;
                            spu_cand_pu1_mvp0      <= (!spu_cur_mrg_wins && (search_best_inter_dir != 2'd1)) ? search_best_mvp_flag_l0 : 1'b0;
                            spu_cand_pu1_mvp1      <= (!spu_cur_mrg_wins && (search_best_inter_dir != 2'd0)) ? search_best_mvp_flag_l1 : 1'b0;
                            spu_cand_pu1_mv0_x     <= spu_cur_mrg_wins ? spu_mrg_sel_mv0_x     : ((search_best_inter_dir == 2'd1) ? 12'sd0 : search_best_mv_x);
                            spu_cand_pu1_mv0_y     <= spu_cur_mrg_wins ? spu_mrg_sel_mv0_y     : ((search_best_inter_dir == 2'd1) ? 12'sd0 : search_best_mv_y);
                            spu_cand_pu1_mv1_x     <= spu_cur_mrg_wins ? spu_mrg_sel_mv1_x     : ((search_best_inter_dir == 2'd0) ? 12'sd0 : search_best_mv_l1_x);
                            spu_cand_pu1_mv1_y     <= spu_cur_mrg_wins ? spu_mrg_sel_mv1_y     : ((search_best_inter_dir == 2'd0) ? 12'sd0 : search_best_mv_l1_y);
                            spu_cand_pu1_mvd0_x    <= spu_cur_mrg_wins ? 12'sd0 : spu_amvp_mvd0_x_w;
                            spu_cand_pu1_mvd0_y    <= spu_cur_mrg_wins ? 12'sd0 : spu_amvp_mvd0_y_w;
                            spu_cand_pu1_mvd1_x    <= spu_cur_mrg_wins ? 12'sd0 : spu_amvp_mvd1_x_w;
                            spu_cand_pu1_mvd1_y    <= spu_cur_mrg_wins ? 12'sd0 : spu_amvp_mvd1_y_w;
                            spu_cand_pu1_cost      <= spu_cur_mrg_wins ? search_best_merge_cost : search_best_amvp_cost;
                            spu_pu0_shadow_en      <= 1'b0;
                            spu_state              <= SPU_CAND_CMP;
                        end
                    end
                end

                SPU_CAND_CMP: begin
                    if (spu_cand_part == 3'd1) spu_cand_2nxn_cost <= spu_cand_total_cost;
                    if (spu_cand_part == 3'd2) spu_cand_nx2n_cost <= spu_cand_total_cost;
                    if (spu_cand_total_cost < {1'b0, spu_best_cost}) begin
                        spu_best_cost          <= spu_cand_total_cost[21:0];
                        spu_best_part          <= spu_cand_part;
                        spu_best_pu0_merge     <= spu_cand_pu0_merge;
                        spu_best_pu0_merge_idx <= spu_cand_pu0_merge_idx;
                        spu_best_pu0_refs <= spu_cand_pu0_refs;
                        spu_best_pu0_dir       <= spu_cand_pu0_dir;
                        spu_best_pu0_mvp0      <= spu_cand_pu0_mvp0;
                        spu_best_pu0_mvp1      <= spu_cand_pu0_mvp1;
                        spu_best_pu0_mv0_x     <= spu_cand_pu0_mv0_x;
                        spu_best_pu0_mv0_y     <= spu_cand_pu0_mv0_y;
                        spu_best_pu0_mv1_x     <= spu_cand_pu0_mv1_x;
                        spu_best_pu0_mv1_y     <= spu_cand_pu0_mv1_y;
                        spu_best_pu0_mvd0_x    <= spu_cand_pu0_mvd0_x;
                        spu_best_pu0_mvd0_y    <= spu_cand_pu0_mvd0_y;
                        spu_best_pu0_mvd1_x    <= spu_cand_pu0_mvd1_x;
                        spu_best_pu0_mvd1_y    <= spu_cand_pu0_mvd1_y;
                        spu_best_pu1_merge     <= spu_cand_pu1_merge;
                        spu_best_pu1_merge_idx <= spu_cand_pu1_merge_idx;
                        spu_best_pu1_refs <= spu_cand_pu1_refs;
                        spu_best_pu1_dir       <= spu_cand_pu1_dir;
                        spu_best_pu1_mvp0      <= spu_cand_pu1_mvp0;
                        spu_best_pu1_mvp1      <= spu_cand_pu1_mvp1;
                        spu_best_pu1_mv0_x     <= spu_cand_pu1_mv0_x;
                        spu_best_pu1_mv0_y     <= spu_cand_pu1_mv0_y;
                        spu_best_pu1_mv1_x     <= spu_cand_pu1_mv1_x;
                        spu_best_pu1_mv1_y     <= spu_cand_pu1_mv1_y;
                        spu_best_pu1_mvd0_x    <= spu_cand_pu1_mvd0_x;
                        spu_best_pu1_mvd0_y    <= spu_cand_pu1_mvd0_y;
                        spu_best_pu1_mvd1_x    <= spu_cand_pu1_mvd1_x;
                        spu_best_pu1_mvd1_y    <= spu_cand_pu1_mvd1_y;
                    end
                    if (spu_cand_part == 3'd1) begin
                        spu_cand_part <= 3'd2;
                        spu_pu_idx    <= 1'b0;
                        spu_state     <= SPU_MVP_TRIG;
                    end else if (spu_cand_part == 3'd2) begin
                        if (eff_inter_amp_en && (spu_cu_l2_r >= 3'd4) && spu_run_h_amp) begin
                            spu_cand_part <= 3'd4;
                            spu_pu_idx    <= 1'b0;
                            spu_state     <= SPU_MVP_TRIG;
                        end else if (eff_inter_amp_en && (spu_cu_l2_r >= 3'd4) && spu_run_v_amp) begin
                            spu_cand_part <= 3'd6;
                            spu_pu_idx    <= 1'b0;
                            spu_state     <= SPU_MVP_TRIG;
                        end else begin
                            spu_active <= 1'b0;
                            spu_state  <= SPU_DONE;
                        end
                    end else if (spu_cand_part == 3'd4) begin
                        spu_cand_part <= 3'd5;
                        spu_pu_idx    <= 1'b0;
                        spu_state     <= SPU_MVP_TRIG;
                    end else if (spu_cand_part == 3'd6) begin
                        spu_cand_part <= 3'd7;
                        spu_pu_idx    <= 1'b0;
                        spu_state     <= SPU_MVP_TRIG;
                    end else begin
                        spu_active <= 1'b0;
                        spu_state  <= SPU_DONE;
                    end
                end

                SPU_DONE: begin
                    spu_active        <= 1'b0;
                    spu_pu0_shadow_en <= 1'b0;
                    spu_done_pulse    <= 1'b1;
                    spu_state         <= SPU_IDLE;
                end

                default: spu_state <= SPU_IDLE;
            endcase
        end
    end

    // Single-port BRAM writeback & preload sequencer for above_row_mem
    wire [9:0] above_ld_addr_nxt = (({1'b0, ctu_x} + 7'd1) < {1'b0, active_ctu_cols}) ? {ctu_x + 6'd1, 4'd0} : 10'd0;
    wire [9:0] above_mem_addr_full = above_wb_active
        ? {above_wb_ctu_x, above_wb_cnt}
        : ((above_ld_cnt == 5'd16) ? above_ld_addr_nxt : {ctu_x, above_ld_cnt[3:0]});
    wire [ABOVE_MEM_BITS-1:0] above_mem_addr = above_mem_addr_full[ABOVE_MEM_BITS-1:0];
    wire [52:0] above_wb_data = {
        ctu_nbr_coded[15][above_wb_cnt],
        ctu_nbr_refs[15][above_wb_cnt],
        ctu_nbr_pred_l0[15][above_wb_cnt],
        ctu_nbr_pred_l1[15][above_wb_cnt],
        ctu_nbr_mv_x[15][above_wb_cnt],
        ctu_nbr_mv_y[15][above_wb_cnt],
        ctu_nbr_mv_l1_x[15][above_wb_cnt],
        ctu_nbr_mv_l1_y[15][above_wb_cnt]
    };

    always @(posedge clk) begin
        if (above_wb_active)
            above_row_mem[above_mem_addr] <= above_wb_data;
        above_row_rd_q <= above_row_mem[above_mem_addr];
    end

    integer ui, uj;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            above_wb_active        <= 1'b0;
            above_ld_active        <= 1'b0;
            above_cache_valid      <= 1'b0;
            above_wb_cnt           <= 4'd0;
            above_ld_cnt           <= 5'd0;
            above_wb_ctu_x         <= 6'd0;
            top_left_nbr_valid     <= 1'b0;
            top_left_nbr_refs      <= 2'd0;
            top_left_nbr_pred_l0   <= 1'b0;
            top_left_nbr_pred_l1   <= 1'b0;
            top_left_nbr_mv_x      <= 12'd0;
            top_left_nbr_mv_y      <= 12'd0;
            top_left_nbr_mv_l1_x   <= 12'd0;
            top_left_nbr_mv_l1_y   <= 12'd0;
            saved_above_br_valid   <= 1'b0;
            saved_above_br_refs    <= 2'd0;
            saved_above_br_pred_l0 <= 1'b0;
            saved_above_br_pred_l1 <= 1'b0;
            saved_above_br_mv_x    <= 12'd0;
            saved_above_br_mv_y    <= 12'd0;
            saved_above_br_mv_l1_x <= 12'd0;
            saved_above_br_mv_l1_y <= 12'd0;
            for (ui = 0; ui < 16; ui = ui + 1) begin
                left_col_valid[ui]       <= 1'b0;
                left_col_refs[ui]        <= 2'd0;
                left_col_pred_l0[ui]     <= 1'b0;
                left_col_pred_l1[ui]     <= 1'b0;
                left_col_mv_x[ui]        <= 12'd0;
                left_col_mv_y[ui]        <= 12'd0;
                left_col_mv_l1_x[ui]     <= 12'd0;
                left_col_mv_l1_y[ui]     <= 12'd0;
                cur_right_col_valid[ui]  <= 1'b0;
                cur_right_col_refs[ui]   <= 2'd0;
                cur_right_col_pred_l0[ui]<= 1'b0;
                cur_right_col_pred_l1[ui]<= 1'b0;
                cur_right_col_mv_x[ui]   <= 12'd0;
                cur_right_col_mv_y[ui]   <= 12'd0;
                cur_right_col_mv_l1_x[ui]<= 12'd0;
                cur_right_col_mv_l1_y[ui]<= 12'd0;
                for (uj = 0; uj < 16; uj = uj + 1) begin
                    ctu_nbr_coded[ui][uj]   <= 1'b0;
                    ctu_nbr_refs[ui][uj]    <= 2'd0;
                    ctu_nbr_pred_l0[ui][uj] <= 1'b0;
                    ctu_nbr_pred_l1[ui][uj] <= 1'b0;
                    ctu_nbr_mv_x[ui][uj]    <= 12'd0;
                    ctu_nbr_mv_y[ui][uj]    <= 12'd0;
                    ctu_nbr_mv_l1_x[ui][uj] <= 12'd0;
                    ctu_nbr_mv_l1_y[ui][uj] <= 12'd0;
                end
            end
            for (ui = 0; ui < 17; ui = ui + 1)
                cur_above_row[ui] <= 53'd0;
        end else begin
            if (ctu_frame_start) begin
                above_wb_active   <= 1'b0;
                above_ld_active   <= 1'b0;
                above_cache_valid <= 1'b0;
                above_wb_cnt      <= 4'd0;
                above_ld_cnt      <= 5'd0;
            end else begin
                if (ctu_valid && ctu_ready)
                    above_cache_valid <= 1'b0;

                if (ctu_done_pulse) begin
                    above_wb_active <= 1'b1;
                    above_wb_cnt    <= 4'd0;
                    above_wb_ctu_x  <= ctu_x;
                end else if (above_wb_active) begin
                    if (above_wb_cnt == 4'd15)
                        above_wb_active <= 1'b0;
                    else
                        above_wb_cnt <= above_wb_cnt + 4'd1;
                end

                if (!above_cache_valid && !above_ld_active && !above_wb_active &&
                    ctu_valid && !(ctu_valid && ctu_ready) && !ctu_done_pulse) begin
                    above_ld_active <= 1'b1;
                    above_ld_cnt    <= 5'd0;
                end else if (above_ld_active) begin
                    if (above_ld_cnt >= 5'd1 && above_ld_cnt <= 5'd16)
                        cur_above_row[above_ld_cnt - 5'd1] <= top_blocked[ctu_y] ? 53'd0 : above_row_rd_q;
                    if (above_ld_cnt == 5'd17) begin
                        cur_above_row[16] <= (top_blocked[ctu_y] || xheads[ctu_x + 6'd1] ||
                                              (({1'b0, ctu_x} + 7'd1) >= {1'b0, active_ctu_cols})) ? 53'd0 : above_row_rd_q;
                        above_ld_active   <= 1'b0;
                        above_cache_valid <= 1'b1;
                    end else begin
                        above_ld_cnt <= above_ld_cnt + 5'd1;
                    end
                end
            end

            if (ctu_begin_pulse) begin
                for (ui = 0; ui < 16; ui = ui + 1) begin
                    for (uj = 0; uj < 16; uj = uj + 1) begin
                        ctu_nbr_coded[ui][uj] <= 1'b0;
                    end
                    cur_right_col_valid[ui] <= 1'b0;
                end
                if (xheads[ctu_x]) begin
                    for (ui = 0; ui < 16; ui = ui + 1) begin
                        left_col_valid[ui] <= 1'b0;
                    end
                    top_left_nbr_valid    <= 1'b0;
                    top_left_nbr_refs     <= 2'd0;
                    top_left_nbr_pred_l0  <= 1'b0;
                    top_left_nbr_pred_l1  <= 1'b0;
                    top_left_nbr_mv_x     <= 12'd0;
                    top_left_nbr_mv_y     <= 12'd0;
                    top_left_nbr_mv_l1_x  <= 12'd0;
                    top_left_nbr_mv_l1_y  <= 12'd0;
                end else begin
                    for (ui = 0; ui < 16; ui = ui + 1) begin
                        left_col_valid[ui]   <= cur_right_col_valid[ui];
                        left_col_refs[ui]    <= cur_right_col_refs[ui];
                        left_col_pred_l0[ui] <= cur_right_col_pred_l0[ui];
                        left_col_pred_l1[ui] <= cur_right_col_pred_l1[ui];
                        left_col_mv_x[ui]    <= cur_right_col_mv_x[ui];
                        left_col_mv_y[ui]    <= cur_right_col_mv_y[ui];
                        left_col_mv_l1_x[ui] <= cur_right_col_mv_l1_x[ui];
                        left_col_mv_l1_y[ui] <= cur_right_col_mv_l1_y[ui];
                    end
                    top_left_nbr_valid    <= saved_above_br_valid;
                    top_left_nbr_refs     <= saved_above_br_refs;
                    top_left_nbr_pred_l0  <= saved_above_br_pred_l0;
                    top_left_nbr_pred_l1  <= saved_above_br_pred_l1;
                    top_left_nbr_mv_x     <= saved_above_br_mv_x;
                    top_left_nbr_mv_y     <= saved_above_br_mv_y;
                    top_left_nbr_mv_l1_x  <= saved_above_br_mv_l1_x;
                    top_left_nbr_mv_l1_y  <= saved_above_br_mv_l1_y;
                end
                if (top_blocked[ctu_y]) begin
                    saved_above_br_valid   <= 1'b0;
                    saved_above_br_refs    <= 2'd0;
                    saved_above_br_pred_l0 <= 1'b0;
                    saved_above_br_pred_l1 <= 1'b0;
                    saved_above_br_mv_x    <= 12'd0;
                    saved_above_br_mv_y    <= 12'd0;
                    saved_above_br_mv_l1_x <= 12'd0;
                    saved_above_br_mv_l1_y <= 12'd0;
                end else begin
                    {saved_above_br_valid, saved_above_br_refs,
                     saved_above_br_pred_l0, saved_above_br_pred_l1,
                     saved_above_br_mv_x, saved_above_br_mv_y,
                     saved_above_br_mv_l1_x, saved_above_br_mv_l1_y} <= cur_above_row[15];
                end
            end

            if (trigger_cu && !node_split_start) begin : nbr_wr_blk
                reg [3:0] rel_x4, rel_y4;
                reg       cell_pu1;
                reg [1:0] cell_dir;
                reg signed [11:0] cell_mv0_x, cell_mv0_y, cell_mv1_x, cell_mv1_y;
                for (ui = 0; ui < 16; ui = ui + 1) begin
                    for (uj = 0; uj < 16; uj = uj + 1) begin
                        if (({1'b0, uj[3:0]} >= {1'b0, cur_bx}) && ({1'b0, uj[3:0]} < ({1'b0, cur_bx} + cur_bs)) &&
                            ({1'b0, ui[3:0]} >= {1'b0, cur_by}) && ({1'b0, ui[3:0]} < ({1'b0, cur_by} + cur_bs))) begin
                            rel_x4 = uj[3:0] - cur_bx;
                            rel_y4 = ui[3:0] - cur_by;
                            cell_pu1 = 1'b0;
                            if (md_is_subpu) begin
                                case (md_eff_part_mode)
                                    3'd1: cell_pu1 = ({1'b0, rel_y4} >= (cur_bs >> 1));
                                    3'd2: cell_pu1 = ({1'b0, rel_x4} >= (cur_bs >> 1));
                                    3'd4: cell_pu1 = ({1'b0, rel_y4} >= (cur_bs >> 2));
                                    3'd5: cell_pu1 = ({1'b0, rel_y4} >= (cur_bs - (cur_bs >> 2)));
                                    3'd6: cell_pu1 = ({1'b0, rel_x4} >= (cur_bs >> 2));
                                    3'd7: cell_pu1 = ({1'b0, rel_x4} >= (cur_bs - (cur_bs >> 2)));
                                    default: cell_pu1 = 1'b0;
                                endcase
                            end
                            cell_dir   = cell_pu1 ? spu_best_pu1_dir   : md_cu_eff_inter_dir;
                            cell_mv0_x = cell_pu1 ? spu_best_pu1_mv0_x : md_cu_eff_mv_l0_x;
                            cell_mv0_y = cell_pu1 ? spu_best_pu1_mv0_y : md_cu_eff_mv_l0_y;
                            cell_mv1_x = cell_pu1 ? spu_best_pu1_mv1_x : md_cu_eff_mv_l1_x;
                            cell_mv1_y = cell_pu1 ? spu_best_pu1_mv1_y : md_cu_eff_mv_l1_y;

                            ctu_nbr_coded[ui][uj]   <= 1'b1;
                            ctu_nbr_refs[ui][uj]    <= cell_pu1 ? pu1_refs : md_cu_eff_refs;
                            ctu_nbr_pred_l0[ui][uj] <= !md_eff_is_intra && (cell_dir != 2'd1);
                            ctu_nbr_pred_l1[ui][uj] <= !md_eff_is_intra && (cell_dir != 2'd0);
                            ctu_nbr_mv_x[ui][uj]    <= cell_mv0_x;
                            ctu_nbr_mv_y[ui][uj]    <= cell_mv0_y;
                            ctu_nbr_mv_l1_x[ui][uj] <= cell_mv1_x;
                            ctu_nbr_mv_l1_y[ui][uj] <= cell_mv1_y;

                            if (uj[3:0] == 4'd15) begin
                                cur_right_col_valid[ui]   <= 1'b1;
                                cur_right_col_refs[ui]    <= cell_pu1 ? pu1_refs : md_cu_eff_refs;
                                cur_right_col_pred_l0[ui] <= !md_eff_is_intra && (cell_dir != 2'd1);
                                cur_right_col_pred_l1[ui] <= !md_eff_is_intra && (cell_dir != 2'd0);
                                cur_right_col_mv_x[ui]    <= cell_mv0_x;
                                cur_right_col_mv_y[ui]    <= cell_mv0_y;
                                cur_right_col_mv_l1_x[ui] <= cell_mv1_x;
                                cur_right_col_mv_l1_y[ui] <= cell_mv1_y;
                            end
                        end
                    end
                end
            end
        end
    end

    // Forward declarations for TU sequencer / Stage-2 registers used in map update
    reg [5:0]   reg_tu_x;
    reg [5:0]   reg_tu_y;
    reg [1:0]   reg_tu_comp;
    reg         res_buf_busy;
    reg         res_buf_ready;
    reg         pred_wr_bank;
    reg         tq_stage_busy;
    reg [5:0]   tq_tu_x;
    reg [5:0]   tq_tu_y;
    reg [2:0]   tq_tu_size_log2;
    reg [1:0]   tq_tu_comp;
    reg         tq_tu_is_last_in_cu;
    reg         tq_cu_skip;
    reg         tq_pred_bank;
    reg         tu_has_nonzero;
    reg         tu_final_nz_iq;
    wire        quant_cur_nz;
    wire        final_tu_nz;

    // ---- CU map update generation for deblocking filter ----
    reg         map_update_valid_r;
    reg         map_update_cbf_only_r;
    reg [5:0]   map_update_x_r, map_update_y_r;
    reg [6:0]   map_update_size_r;
    reg [1:0]   map_update_comp_r;
    reg         map_update_pred_mode_r;
    reg         map_update_cbf_r;
    reg [5:0]   map_update_qp_r;
    reg [15:0]  map_update_mvx_r, map_update_mvy_r;
    reg [15:0]  map_update_mvx_l1_r, map_update_mvy_l1_r;
    reg [3:0]   map_update_ref_l0_r, map_update_ref_l1_r;
    reg         map_update_bi_pred_r;
    reg         map_update_rect_en_r;
    reg [4:0]   map_update_w_4x4_r, map_update_h_4x4_r;
    reg         map_update_no_tu_ver_r, map_update_no_tu_hor_r;

    // Delayed 1-cycle PU1 rectangular deblock map update (zero collision w/ TQ >=30 cycles later)
    reg         map_pu1_pend;
    reg         map_pu1_no_tu_ver_r, map_pu1_no_tu_hor_r;
    reg [5:0]   map_pu1_x_r, map_pu1_y_r, map_pu1_qp_r;
    reg [4:0]   map_pu1_w4_r, map_pu1_h4_r;
    reg [15:0]  map_pu1_mvx_r, map_pu1_mvy_r, map_pu1_mvx_l1_r, map_pu1_mvy_l1_r;
    reg [3:0]   map_pu1_ref_l0_r, map_pu1_ref_l1_r;
    reg         map_pu1_bi_pred_r;

    wire [5:0] trig_deblock_qp = (eff_dqp_en && !ctu_dqp_coded) ? last_coded_qp : ctu_eff_qp;
    wire       tq_cu_coded_now = ctu_dqp_coded || rqt_cu_any_luma_cbf || rqt_cu_any_cb_cbf || rqt_cu_any_cr_cbf ||
                                 (commit_out_valid && commit_out_last && !rqt_cu_skip && final_tu_nz);
    wire [5:0] tq_deblock_qp   = (eff_dqp_en && !tq_cu_coded_now) ? last_coded_qp : rqt_cu_eff_qp;
    wire       commit_map_fire = commit_out_valid && commit_out_last && !tq_cu_skip &&
                                 !(rqt_speculative_luma && (tq_tu_comp == 2'd0));

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            map_update_valid_r     <= 1'b0;
            map_update_cbf_only_r  <= 1'b0;
            map_update_comp_r      <= 2'd0;
            map_update_cbf_r       <= 1'b0;
            map_update_x_r         <= 6'd0;
            map_update_y_r         <= 6'd0;
            map_update_size_r      <= 7'd0;
            map_update_pred_mode_r <= 1'b0;
            map_update_qp_r        <= 6'd0;
            map_update_mvx_r       <= 16'd0;
            map_update_mvy_r       <= 16'd0;
            map_update_mvx_l1_r    <= 16'd0;
            map_update_mvy_l1_r    <= 16'd0;
            map_update_ref_l0_r    <= 3'd0;
            map_update_ref_l1_r    <= 3'd0;
            map_update_bi_pred_r   <= 1'b0;
            map_update_rect_en_r   <= 1'b0;
            map_update_w_4x4_r     <= 5'd0;
            map_update_h_4x4_r     <= 5'd0;
            map_update_no_tu_ver_r <= 1'b0;
            map_update_no_tu_hor_r <= 1'b0;
            map_pu1_pend           <= 1'b0;
            map_pu1_no_tu_ver_r    <= 1'b0;
            map_pu1_no_tu_hor_r    <= 1'b0;
            map_pu1_x_r            <= 6'd0; map_pu1_y_r <= 6'd0; map_pu1_qp_r <= 6'd0;
            map_pu1_w4_r           <= 5'd0; map_pu1_h4_r <= 5'd0;
            map_pu1_mvx_r          <= 16'd0; map_pu1_mvy_r <= 16'd0;
            map_pu1_mvx_l1_r       <= 16'd0; map_pu1_mvy_l1_r <= 16'd0;
            map_pu1_ref_l0_r       <= 3'd0; map_pu1_ref_l1_r <= 3'd0;
            map_pu1_bi_pred_r      <= 1'b0;
        end else if (ctu_frame_start) begin
            map_update_valid_r     <= 1'b0;
            map_update_rect_en_r   <= 1'b0;
            map_update_no_tu_ver_r <= 1'b0;
            map_update_no_tu_hor_r <= 1'b0;
            map_pu1_pend           <= 1'b0;
        end else begin
            map_update_valid_r     <= 1'b0;
            map_update_rect_en_r   <= 1'b0;
            map_update_no_tu_ver_r <= 1'b0;
            map_update_no_tu_hor_r <= 1'b0;
            if (trigger_leaf_cu) begin : map_pu_blk
                reg [4:0] pu0_w4, pu0_h4, pu1_w4, pu1_h4;
                reg [5:0] pu1_dx, pu1_dy;
                pu0_w4 = 5'd0; pu0_h4 = 5'd0; pu1_w4 = 5'd0; pu1_h4 = 5'd0;
                pu1_dx = 6'd0; pu1_dy = 6'd0;
                if (md_is_subpu) begin
                    if (cu_size == 7'd8) begin
                        if (md_eff_part_mode == 3'd1) begin
                            pu0_w4 = 5'd2; pu0_h4 = 5'd1; pu1_dx = 6'd0; pu1_dy = 6'd4; pu1_w4 = 5'd2; pu1_h4 = 5'd1;
                        end else begin
                            pu0_w4 = 5'd1; pu0_h4 = 5'd2; pu1_dx = 6'd4; pu1_dy = 6'd0; pu1_w4 = 5'd1; pu1_h4 = 5'd2;
                        end
                    end else if (cu_size == 7'd16) begin
                        case (md_eff_part_mode)
                            3'd1: begin pu0_w4 = 5'd4; pu0_h4 = 5'd2; pu1_dx = 6'd0;  pu1_dy = 6'd8;  pu1_w4 = 5'd4; pu1_h4 = 5'd2; end
                            3'd2: begin pu0_w4 = 5'd2; pu0_h4 = 5'd4; pu1_dx = 6'd8;  pu1_dy = 6'd0;  pu1_w4 = 5'd2; pu1_h4 = 5'd4; end
                            3'd4: begin pu0_w4 = 5'd4; pu0_h4 = 5'd1; pu1_dx = 6'd0;  pu1_dy = 6'd4;  pu1_w4 = 5'd4; pu1_h4 = 5'd3; end
                            3'd5: begin pu0_w4 = 5'd4; pu0_h4 = 5'd3; pu1_dx = 6'd0;  pu1_dy = 6'd12; pu1_w4 = 5'd4; pu1_h4 = 5'd1; end
                            3'd6: begin pu0_w4 = 5'd1; pu0_h4 = 5'd4; pu1_dx = 6'd4;  pu1_dy = 6'd0;  pu1_w4 = 5'd3; pu1_h4 = 5'd4; end
                            default: begin pu0_w4 = 5'd3; pu0_h4 = 5'd4; pu1_dx = 6'd12; pu1_dy = 6'd0; pu1_w4 = 5'd1; pu1_h4 = 5'd4; end
                        endcase
                    end else begin
                        case (md_eff_part_mode)
                            3'd1: begin pu0_w4 = 5'd8; pu0_h4 = 5'd4; pu1_dx = 6'd0;  pu1_dy = 6'd16; pu1_w4 = 5'd8; pu1_h4 = 5'd4; end
                            3'd2: begin pu0_w4 = 5'd4; pu0_h4 = 5'd8; pu1_dx = 6'd16; pu1_dy = 6'd0;  pu1_w4 = 5'd4; pu1_h4 = 5'd8; end
                            3'd4: begin pu0_w4 = 5'd8; pu0_h4 = 5'd2; pu1_dx = 6'd0;  pu1_dy = 6'd8;  pu1_w4 = 5'd8; pu1_h4 = 5'd6; end
                            3'd5: begin pu0_w4 = 5'd8; pu0_h4 = 5'd6; pu1_dx = 6'd0;  pu1_dy = 6'd24; pu1_w4 = 5'd8; pu1_h4 = 5'd2; end
                            3'd6: begin pu0_w4 = 5'd2; pu0_h4 = 5'd8; pu1_dx = 6'd8;  pu1_dy = 6'd0;  pu1_w4 = 5'd6; pu1_h4 = 5'd8; end
                            default: begin pu0_w4 = 5'd6; pu0_h4 = 5'd8; pu1_dx = 6'd24; pu1_dy = 6'd0; pu1_w4 = 5'd2; pu1_h4 = 5'd8; end
                        endcase
                    end
                end
                map_update_valid_r     <= 1'b1;
                map_update_cbf_only_r  <= 1'b0;
                map_update_x_r         <= cu_x;
                map_update_y_r         <= cu_y;
                map_update_size_r      <= cu_size;
                map_update_comp_r      <= 2'd0;
                map_update_pred_mode_r <= md_eff_is_intra;
                map_update_qp_r        <= trig_deblock_qp;
                map_update_mvx_r       <= leaf_ibc ? {{2{ibc_dx[11]}},ibc_dx,2'b00} : {{4{md_cu_eff_mv_l0_x[11]}}, md_cu_eff_mv_l0_x};
                map_update_mvy_r       <= leaf_ibc ? {{2{ibc_dy[11]}},ibc_dy,2'b00} : {{4{md_cu_eff_mv_l0_y[11]}}, md_cu_eff_mv_l0_y};
                map_update_mvx_l1_r    <= {{4{md_cu_eff_mv_l1_x[11]}}, md_cu_eff_mv_l1_x};
                map_update_mvy_l1_r    <= {{4{md_cu_eff_mv_l1_y[11]}}, md_cu_eff_mv_l1_y};
                map_update_ref_l0_r    <= leaf_ibc ? 4'd9 : (md_eff_is_intra || (md_cu_eff_inter_dir != 2'd1)) ? {1'b0,ref_l0[md_cu_eff_refs[0]*3 +: 3]} : 4'b1000;
                map_update_ref_l1_r    <= (!md_eff_is_intra && (md_cu_eff_inter_dir != 2'd0)) ? {1'b0,ref_l1[md_cu_eff_refs[1]*3 +: 3]} : 4'b1000;
                map_update_bi_pred_r   <= !md_eff_is_intra && (md_cu_eff_inter_dir == 2'd2);
                map_update_cbf_r       <= 1'b0;
                map_update_rect_en_r   <= md_is_subpu;
                map_update_w_4x4_r     <= pu0_w4;
                map_update_h_4x4_r     <= pu0_h4;

                map_pu1_pend           <= md_is_subpu;
                map_pu1_no_tu_ver_r    <= md_is_subpu && ((md_eff_part_mode == 3'd2) || (md_eff_part_mode == 3'd6) || (md_eff_part_mode == 3'd7));
                map_pu1_no_tu_hor_r    <= md_is_subpu && ((md_eff_part_mode == 3'd1) || (md_eff_part_mode == 3'd4) || (md_eff_part_mode == 3'd5));
                map_pu1_x_r            <= cu_x + pu1_dx;
                map_pu1_y_r            <= cu_y + pu1_dy;
                map_pu1_w4_r           <= pu1_w4;
                map_pu1_h4_r           <= pu1_h4;
                map_pu1_qp_r           <= trig_deblock_qp;
                map_pu1_mvx_r          <= {{4{spu_best_pu1_mv0_x[11]}}, spu_best_pu1_mv0_x};
                map_pu1_mvy_r          <= {{4{spu_best_pu1_mv0_y[11]}}, spu_best_pu1_mv0_y};
                map_pu1_mvx_l1_r       <= {{4{spu_best_pu1_mv1_x[11]}}, spu_best_pu1_mv1_x};
                map_pu1_mvy_l1_r       <= {{4{spu_best_pu1_mv1_y[11]}}, spu_best_pu1_mv1_y};
                map_pu1_ref_l0_r       <= (spu_best_pu1_dir != 2'd1) ? {1'b0,ref_l0[spu_best_pu1_refs[0]*3 +: 3]} : 4'b1000;
                map_pu1_ref_l1_r       <= (spu_best_pu1_dir != 2'd0) ? {1'b0,ref_l1[spu_best_pu1_refs[1]*3 +: 3]} : 4'b1000;
                map_pu1_bi_pred_r      <= (spu_best_pu1_dir == 2'd2);
            end else if (map_pu1_pend) begin
                map_pu1_pend           <= 1'b0;
                map_update_valid_r     <= 1'b1;
                map_update_cbf_only_r  <= 1'b0;
                map_update_x_r         <= map_pu1_x_r;
                map_update_y_r         <= map_pu1_y_r;
                map_update_size_r      <= 7'd32;
                map_update_comp_r      <= 2'd0;
                map_update_pred_mode_r <= 1'b0;
                map_update_qp_r        <= map_pu1_qp_r;
                map_update_mvx_r       <= map_pu1_mvx_r;
                map_update_mvy_r       <= map_pu1_mvy_r;
                map_update_mvx_l1_r    <= map_pu1_mvx_l1_r;
                map_update_mvy_l1_r    <= map_pu1_mvy_l1_r;
                map_update_ref_l0_r    <= map_pu1_ref_l0_r;
                map_update_ref_l1_r    <= map_pu1_ref_l1_r;
                map_update_bi_pred_r   <= map_pu1_bi_pred_r;
                map_update_cbf_r       <= 1'b0;
                map_update_rect_en_r   <= 1'b1;
                map_update_w_4x4_r     <= map_pu1_w4_r;
                map_update_h_4x4_r     <= map_pu1_h4_r;
                map_update_no_tu_ver_r <= map_pu1_no_tu_ver_r;
                map_update_no_tu_hor_r <= map_pu1_no_tu_hor_r;
            end else if (rqt_map_update_valid) begin
                map_update_valid_r     <= 1'b1;
                map_update_cbf_only_r  <= rqt_map_update_cbf_only;
                map_update_x_r         <= rqt_map_update_x;
                map_update_y_r         <= rqt_map_update_y;
                map_update_size_r      <= rqt_map_update_size;
                map_update_comp_r      <= rqt_map_update_comp;
                map_update_pred_mode_r <= latched_cu_is_intra;
                map_update_qp_r        <= rqt_map_update_qp;
                map_update_mvx_r       <= {{4{latched_cu_mv_x[11]}}, latched_cu_mv_x};
                map_update_mvy_r       <= {{4{latched_cu_mv_y[11]}}, latched_cu_mv_y};
                map_update_mvx_l1_r    <= {{4{latched_cu_mv_l1_x[11]}}, latched_cu_mv_l1_x};
                map_update_mvy_l1_r    <= {{4{latched_cu_mv_l1_y[11]}}, latched_cu_mv_l1_y};
                map_update_ref_l0_r    <= (latched_cu_is_intra || (latched_cu_inter_dir != 2'd1)) ? {1'b0,ref_l0[latched_cu_refs[0]*3 +: 3]} : 4'b1000;
                map_update_ref_l1_r    <= (!latched_cu_is_intra && (latched_cu_inter_dir != 2'd0)) ? {1'b0,ref_l1[latched_cu_refs[1]*3 +: 3]} : 4'b1000;
                map_update_bi_pred_r   <= !latched_cu_is_intra && (latched_cu_inter_dir == 2'd2);
                map_update_cbf_r       <= rqt_map_update_cbf;
            end else if (commit_map_fire) begin
                map_update_valid_r     <= 1'b1;
                map_update_cbf_only_r  <= 1'b1;
                map_update_x_r         <= tq_tu_x;
                map_update_y_r         <= tq_tu_y;
                map_update_size_r      <= {4'd0, 3'd1} << dct_out_tu_size_log2;
                map_update_comp_r      <= tq_tu_comp;
                map_update_pred_mode_r <= latched_cu_is_intra;
                map_update_qp_r        <= tq_deblock_qp;
                map_update_mvx_r       <= {{4{latched_cu_mv_x[11]}}, latched_cu_mv_x};
                map_update_mvy_r       <= {{4{latched_cu_mv_y[11]}}, latched_cu_mv_y};
                map_update_mvx_l1_r    <= {{4{latched_cu_mv_l1_x[11]}}, latched_cu_mv_l1_x};
                map_update_mvy_l1_r    <= {{4{latched_cu_mv_l1_y[11]}}, latched_cu_mv_l1_y};
                map_update_ref_l0_r    <= (latched_cu_is_intra || (latched_cu_inter_dir != 2'd1)) ? {1'b0,ref_l0[latched_cu_refs[0]*3 +: 3]} : 4'b1000;
                map_update_ref_l1_r    <= (!latched_cu_is_intra && (latched_cu_inter_dir != 2'd0)) ? {1'b0,ref_l1[latched_cu_refs[1]*3 +: 3]} : 4'b1000;
                map_update_bi_pred_r   <= !latched_cu_is_intra && (latched_cu_inter_dir == 2'd2);
                map_update_cbf_r       <= final_tu_nz;
            end
        end
    end

    // Forward declarations for RMD outputs & shared MPM / lambda (used in mode_decision + intra_rmd)
    wire        rmd_done;
    wire [5:0]  rmd_best_mode;
    wire [31:0] rmd_best_cost;
    wire        md_intra_cost_valid;
    wire [31:0] md_intra_rd_cost;
    wire [5:0]  md_intra_best_mode;
    wire        eval_intra_start;
    reg  [5:0]  cu_mpm_cand0, cu_mpm_cand1, cu_mpm_cand2;

    // inter_pred_top returns 20-bit full-CU area-normalized 8-bit SAD; shift << 2 to match 10-bit SATD / split_threshold
    wire        spu_wins_md      = (spu_best_part != 3'd0);
    wire [31:0] md_inter_rd_cost = spu_wins_md ? {8'd0, spu_best_cost, 2'b00} : {8'd0, p2n_amvp_sad, 2'b00};

    mode_decision #(
        .FAST_EARLY_CU_SPLIT(FAST_EARLY_CU_SPLIT)
    ) u_mode_decision (
        .clk              (clk),
        .rst_n            (rst_n),
        .split_valid      (split_valid),
        .split_flag       (split_flag),
        .split_ready      (split_ready),
        .pu_valid         (cu_valid),
        .pu_size          (cu_size), // 7 bit
        .pu_depth         (cu_depth[1:0]),
        .slice_type       (ctu_slice_type),
        .qp               (ctu_eff_qp),
        .poc              (ctu_poc),
        .intra_cost_valid (md_intra_cost_valid),
        .intra_rd_cost    (md_intra_rd_cost),
        .intra_best_mode  (md_intra_best_mode),
        .mpm_cand0        (cu_mpm_cand0),
        .mpm_cand1        (cu_mpm_cand1),
        .mpm_cand2        (cu_mpm_cand2),
        .inter_cost_valid (!bup_active && spu_done_pulse),
        .inter_rd_cost    (md_inter_rd_cost),
        .inter_best_mv_x  (spu_wins_md ? spu_best_pu0_mv0_x : p2n_amvp_mv0_x),
        .inter_best_mv_y  (spu_wins_md ? spu_best_pu0_mv0_y : p2n_amvp_mv0_y),
        
        // With currPic, temporal MC can legitimately return no candidates.
        // Do not let the legacy SAD fallback resurrect a rejected 2Nx2N
        // merge using the last sub-PU's neighbour query.
        .merge_cand_valid    (ibc_enabled ? 5'b0 : merge_valid_bus),
        .merge_cand_mv_x_flat (merge_mv_x_flat),
        .merge_cand_mv_y_flat (merge_mv_y_flat),
        .mc_merge_valid       (!spu_wins_md && p2n_mrg_valid),
        .mc_merge_idx_in      (p2n_mrg_idx),
        .mc_merge_sad_in      (merge_sad_scaled),
        .inter_subpu_active   (spu_wins_md),
        
        .rate_cost_valid  (1'b0),
        .est_bit_rate     (32'd0),
        .eval_intra_start (eval_intra_start),
        .eval_inter_start (eval_inter_request),
        .mode_valid       (md_mode_valid),
        .best_rd_cost     (md_best_rd_cost),
        .best_is_intra    (md_best_is_intra),
        .best_intra_mode  (md_best_intra_mode),
        .best_inter_mv_x  (md_best_inter_mv_x_raw),
        .best_inter_mv_y  (md_best_inter_mv_y_raw),
        .best_merge_flag  (md_best_merge_flag),
        .best_merge_idx   (md_best_merge_idx),
        .best_skip_flag   (md_best_skip_flag),
        .lambda_motion_q8_out (md_lambda_motion_q8),
        .tree_mode_en     (eff_bup_rdo_en || bup_cu64_skip_win),
        .tree_split_flag  (cu_tree_split),
        .cu64_skip_en_in  (bup_cu64_skip_win),
        .cu64_merge_idx_in(bup_cu64_best_idx),
        .lambda_mode_q8_out(md_lambda_mode_q8)
    );

    //-------------------------------------------------------------------------
    // Two-Pass Bottom-Up Multi-Depth CU RDO & 64x64 Inter Skip FSM
    //-------------------------------------------------------------------------
    localparam [4:0]
        BUP_IDLE        = 5'd0,
        BUP_AQ_W1       = 5'd1,
        BUP_AQ_W2       = 5'd2,
        BUP_64_MVP_W1   = 5'd3,
        BUP_64_MVP_W2   = 5'd4,
        BUP_64_LAUNCH   = 5'd5,
        BUP_64_WAIT     = 5'd6,
        BUP_Q_START     = 5'd8,
        BUP_S_START     = 5'd9,
        BUP_K_START     = 5'd10,
        BUP_Q_DECIDE    = 5'd11,
        BUP_S_DECIDE    = 5'd12,
        BUP_NODE_MVP_W1 = 5'd13,
        BUP_NODE_MVP_W2 = 5'd14,
        BUP_NODE_LAUNCH = 5'd15,
        BUP_COMMIT      = 5'd16,
        BUP_NODE_WAIT   = 5'd17,
        BUP_NODE_RET    = 5'd18,
        BUP_D0_DECIDE   = 5'd19,
        BUP_64_DECIDE   = 5'd22,
        BUP_NODE_CMP    = 5'd23,
        BUP_K_NEXT      = 5'd24,
        BUP_S_NEXT      = 5'd25;

    reg        bup_in_bounds_64, bup_run_rdo_r, bup_run_64_r, bup_is_i_r;
    reg [6:0]  bup_eff_w_r, bup_eff_h_r;
    reg [1:0]  bup_q, bup_s, bup_k, bup_eval_level;
    reg        bup_cu64_valid;
    reg [31:0] bup_cu64_best_sad10, bup_cu64_best_cost;
    reg [31:0] bup_d0_sum, bup_d1_sum, bup_d2_sum, bup_cur32_cost, bup_cur16_cost;
    reg [31:0] bup_node_win_cost_r, bup_d2_split_cost_r, bup_d1_split_cost_r;
    reg        bup_rmd_done_flag, bup_inter_done_flag, bup_node_skip_hit_r;
    reg [31:0] bup_node_intra_r, bup_node_inter_r;

    // Registered lambda & penalty tables latched once per CTU in BUP_AQ_W2 (180 MHz closure)
    reg [9:0]  bup_lam_1b_r;
    reg [11:0] bup_lam_4b_r;
    reg [17:0] bup_split_pen_d2_r, bup_split_pen_d1_r, bup_node32_prune_r, bup_q_prune_cost_r;
    reg [16:0] bup_split_pen_d0_r, bup_s_prune_cost_r;
    reg [18:0] bup_cu64_skip_th_r;
    reg [15:0] bup_node16_prune_r;

    wire [5:0] bup_qx = {bup_q[0], 5'd0};
    wire [5:0] bup_qy = {bup_q[1], 5'd0};
    wire [5:0] bup_sx = bup_qx | {1'b0, bup_s[0], 4'd0};
    wire [5:0] bup_sy = bup_qy | {1'b0, bup_s[1], 4'd0};
    wire [5:0] bup_kx = bup_sx | {2'd0, bup_k[0], 3'd0};
    wire [5:0] bup_ky = bup_sy | {2'd0, bup_k[1], 3'd0};

    wire bup_q_all_oob  = ({1'b0, bup_qx} >= bup_eff_w_r) || ({1'b0, bup_qy} >= bup_eff_h_r);
    wire bup_q_part_oob = (({1'b0, bup_qx} + 7'd32) > bup_eff_w_r) || (({1'b0, bup_qy} + 7'd32) > bup_eff_h_r);
    wire bup_s_all_oob  = ({1'b0, bup_sx} >= bup_eff_w_r) || ({1'b0, bup_sy} >= bup_eff_h_r);
    wire bup_s_part_oob = (({1'b0, bup_sx} + 7'd16) > bup_eff_w_r) || (({1'b0, bup_sy} + 7'd16) > bup_eff_h_r);
    wire bup_k_all_oob  = ({1'b0, bup_kx} >= bup_eff_w_r) || ({1'b0, bup_ky} >= bup_eff_h_r);

    wire [9:0]  bup_lam_1b          = md_lambda_motion_q8[17:8];
    wire [31:0] bup_cur_prune_th    = (bup_eval_level == 2'd2) ? {14'd0, bup_node32_prune_r} : {16'd0, bup_node16_prune_r};

    wire [21:0] bup_inter_best8_w   = (search_best_merge_valid && (search_best_merge_cost <= search_best_amvp_cost))
                                    ? search_best_merge_cost : search_best_amvp_cost;
    wire        bup_inter_skip_w    = ({8'd0, search_best_sad, 2'b00} <= bup_cur_prune_th);
    wire [31:0] bup_node_win_cost_w = (bup_is_i_r || (bup_node_intra_r <= bup_node_inter_r))
                                    ? bup_node_intra_r : bup_node_inter_r;

    integer bm;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bup_state            <= BUP_IDLE;
            bup_split_tree       <= 21'd0;
            bup_cu64_skip_win    <= 1'b0;
            bup_cu64_best_idx    <= 3'd0;
            bup_cu64_dir         <= 2'd0;
            bup_cu64_mv0_x       <= 12'sd0; bup_cu64_mv0_y <= 12'sd0;
            bup_cu64_mv1_x       <= 12'sd0; bup_cu64_mv1_y <= 12'sd0;
            bup_cu64_valid       <= 1'b0;
            bup_cu64_best_sad10  <= 32'hFFFFFFFF;
            bup_cu64_best_cost   <= 32'hFFFFFFFF;
            bup_node_x           <= 6'd0; bup_node_y <= 6'd0; bup_node_l2 <= 3'd5; bup_nbr_bw_r <= 5'd8;
            bup_mvp_mode64       <= 1'b0; bup_mvp_valid_in <= 1'b0; bup_node_latch <= 1'b0;
            bup_rmd_start        <= 1'b0; bup_inter_start <= 1'b0;
            bup_inter_merge_only <= 1'b0; bup_inter_fast <= 1'b0;
            bup_in_bounds_64     <= 1'b1; bup_run_rdo_r <= 1'b0; bup_run_64_r <= 1'b0; bup_is_i_r <= 1'b1;
            bup_eff_w_r          <= 7'd64; bup_eff_h_r <= 7'd64;
            bup_q                <= 2'd0; bup_s <= 2'd0; bup_k <= 2'd0; bup_eval_level <= 2'd0;
            bup_d0_sum           <= 32'd0; bup_d1_sum <= 32'd0; bup_d2_sum <= 32'd0; bup_cur32_cost <= 32'd0; bup_cur16_cost <= 32'd0;
            bup_node_win_cost_r  <= 32'hFFFFFFFF; bup_d2_split_cost_r <= 32'd0; bup_d1_split_cost_r <= 32'd0;
            bup_rmd_done_flag    <= 1'b0; bup_inter_done_flag <= 1'b0; bup_node_skip_hit_r <= 1'b0;
            bup_node_intra_r     <= 32'hFFFFFFFF; bup_node_inter_r <= 32'hFFFFFFFF;
            bup_lam_1b_r         <= 10'd30; bup_lam_4b_r <= 12'd120;
            bup_split_pen_d2_r   <= 18'd0; bup_split_pen_d1_r <= 18'd0; bup_split_pen_d0_r <= 17'd0;
            bup_node32_prune_r   <= 18'd0; bup_node16_prune_r <= 16'd0; bup_cu64_skip_th_r <= 19'd0;
            bup_q_prune_cost_r   <= 18'd0; bup_s_prune_cost_r <= 17'd0;
        end else if (ctu_frame_start) begin
            bup_state            <= BUP_IDLE;
            bup_split_tree       <= 21'd0;
            bup_cu64_skip_win    <= 1'b0;
            bup_cu64_valid       <= 1'b0;
            bup_mvp_mode64       <= 1'b0; bup_mvp_valid_in <= 1'b0; bup_node_latch <= 1'b0;
            bup_rmd_start        <= 1'b0; bup_inter_start <= 1'b0;
            bup_inter_merge_only <= 1'b0; bup_inter_fast <= 1'b0;
            bup_rmd_done_flag    <= 1'b0; bup_inter_done_flag <= 1'b0; bup_node_skip_hit_r <= 1'b0;
        end else begin
            bup_mvp_valid_in <= 1'b0;
            bup_node_latch   <= 1'b0;
            bup_rmd_start    <= 1'b0;
            bup_inter_start  <= 1'b0;

            case (bup_state)
                BUP_IDLE: begin
                    if (bup_start_pulse) begin
                        bup_split_tree    <= 21'd0;
                        bup_cu64_skip_win <= 1'b0;
                        bup_cu64_valid    <= 1'b0;
                        bup_in_bounds_64  <= ctu_in_bounds_64;
                        bup_eff_w_r       <= ctu_eff_w_top;
                        bup_eff_h_r       <= ctu_eff_h_top;
                        bup_run_rdo_r     <= eff_bup_rdo_en;
                        bup_run_64_r      <= eff_cu64_skip_en && (ctu_slice_type != SLICE_I) && ctu_in_bounds_64;
                        bup_is_i_r        <= (ctu_slice_type == SLICE_I);
                        bup_mvp_mode64    <= 1'b0;
                        bup_d0_sum        <= 32'd0;
                        bup_state         <= BUP_AQ_W1;
                    end
                end

                BUP_AQ_W1: bup_state <= BUP_AQ_W2;

                BUP_AQ_W2: begin : bup_aq_w2_blk
                    reg [31:0] aq_p2, aq_p1;
                    aq_p2 = bup_is_i_r
                            ? (({22'd0, bup_lam_1b} << 6) + ({22'd0, bup_lam_1b} << 4))
                            : (({22'd0, bup_lam_1b} << 4) + ({22'd0, bup_lam_1b} << 3));
                    aq_p1 = bup_is_i_r
                            ? ({22'd0, bup_lam_1b} << 7)
                            : ({22'd0, bup_lam_1b} << 5);
                    bup_lam_1b_r       <= bup_lam_1b;
                    bup_lam_4b_r       <= {bup_lam_1b, 2'b00};
                    bup_split_pen_d2_r <= aq_p2[17:0];
                    bup_split_pen_d1_r <= aq_p1[17:0];
                    bup_split_pen_d0_r <= {bup_lam_1b, 5'd0};
                    bup_cu64_skip_th_r <= {1'b0, md_lambda_motion_q8} + {2'b00, md_lambda_motion_q8[17:1]};
                    bup_node32_prune_r <= md_lambda_motion_q8;
                    bup_node16_prune_r <= md_lambda_motion_q8[17:2];
                    bup_q_prune_cost_r <= bup_is_i_r ? (aq_p1[17:0] + {1'b0, aq_p1[17:1]}) : aq_p1[17:0];
                    bup_s_prune_cost_r <= bup_is_i_r ? (aq_p2[16:0] + {1'b0, aq_p2[16:1]}) : aq_p2[16:0];
                    if (bup_run_64_r) begin
                        bup_mvp_mode64   <= 1'b1;
                        bup_mvp_valid_in <= 1'b1;
                        bup_state        <= BUP_64_MVP_W1;
                    end else begin
                        bup_q      <= 2'd0;
                        bup_d0_sum <= 32'd0;
                        bup_state  <= BUP_Q_START;
                    end
                end

                BUP_64_MVP_W1: if (merge_s2_valid_out) bup_state <= BUP_64_MVP_W2;

                BUP_64_MVP_W2: begin
                    bup_node_x           <= 6'd0;
                    bup_node_y           <= 6'd0;
                    bup_node_l2          <= 3'd6;
                    bup_nbr_bw_r         <= 5'd16;
                    bup_node_latch       <= 1'b1;
                    bup_inter_merge_only <= 1'b0;
                    bup_inter_fast       <= 1'b1;
                    bup_state            <= BUP_64_LAUNCH;
                end

                BUP_64_LAUNCH: begin
                    bup_inter_start <= 1'b1;
                    bup_state       <= BUP_64_WAIT;
                end

                BUP_64_WAIT: begin
                    if (!bup_inter_start && search_done) begin
                        bup_cu64_valid      <= 1'b1;
                        bup_cu64_best_idx   <= search_best_merge_idx;
                        bup_cu64_best_sad10 <= search_best_merge_valid ? {8'd0, search_best_merge_sad, 2'b00} : 32'hFFFFFFFF;
                        bup_cu64_best_cost  <= {8'd0, bup_inter_best8_w, 2'b00};
                        bup_state           <= BUP_64_DECIDE;
                    end
                end

                BUP_64_DECIDE: begin
                    bup_mvp_mode64 <= 1'b0;
                    bup_cu64_refs <= {merge_ref_l1_s2_flat[4*bup_cu64_best_idx],merge_ref_l0_s2_flat[4*bup_cu64_best_idx]};
                    bup_cu64_dir   <= merge_dir_s2_flat     [bup_cu64_best_idx*2  +: 2];
                    bup_cu64_mv0_x <= merge_mv_l0_x_s2_flat [bup_cu64_best_idx*12 +: 12];
                    bup_cu64_mv0_y <= merge_mv_l0_y_s2_flat [bup_cu64_best_idx*12 +: 12];
                    bup_cu64_mv1_x <= merge_mv_l1_x_s2_flat [bup_cu64_best_idx*12 +: 12];
                    bup_cu64_mv1_y <= merge_mv_l1_y_s2_flat [bup_cu64_best_idx*12 +: 12];
                    if (!bup_run_rdo_r) begin
                        if (bup_cu64_valid && (bup_cu64_best_sad10 <= {13'd0, bup_cu64_skip_th_r})) begin
                            bup_cu64_skip_win <= 1'b1;
                            bup_split_tree    <= 21'd0;
                        end else begin
                            bup_cu64_skip_win <= 1'b0;
                            bup_split_tree    <= 21'd1;
                        end
                        bup_state <= BUP_COMMIT;
                    end else if (bup_cu64_valid && (bup_cu64_best_sad10 <= {14'd0, bup_cu64_skip_th_r[18:1]})) begin
                        bup_cu64_skip_win <= 1'b1;
                        bup_split_tree    <= 21'd0;
                        bup_state         <= BUP_COMMIT;
                    end else begin
                        bup_q      <= 2'd0;
                        bup_d0_sum <= 32'd0;
                        bup_state  <= BUP_Q_START;
                    end
                end

                BUP_Q_START: begin
                    if (bup_q_all_oob) begin
                        if (bup_q < 2'd3) bup_q <= bup_q + 2'd1;
                        else              bup_state <= BUP_D0_DECIDE;
                    end else if (bup_q_part_oob) begin
                        bup_split_tree[1 + bup_q] <= 1'b1;
                        bup_s      <= 2'd0;
                        bup_d1_sum <= 32'd0;
                        bup_state  <= BUP_S_START;
                    end else begin
                        bup_eval_level   <= 2'd2;
                        bup_node_x       <= bup_qx;
                        bup_node_y       <= bup_qy;
                        bup_node_l2      <= 3'd5;
                        bup_nbr_bw_r     <= 5'd8;
                        bup_node_latch   <= 1'b1;
                        bup_mvp_valid_in <= !bup_is_i_r;
                        bup_state        <= bup_is_i_r ? BUP_NODE_MVP_W2 : BUP_NODE_MVP_W1;
                    end
                end

                BUP_S_START: begin
                    if (bup_s_all_oob) begin
                        if (bup_s < 2'd3) begin
                            bup_s <= bup_s + 2'd1;
                        end else begin
                            bup_d1_split_cost_r <= bup_d1_sum + {14'd0, bup_split_pen_d1_r};
                            bup_state           <= BUP_Q_DECIDE;
                        end
                    end else if (bup_s_part_oob) begin
                        bup_split_tree[5 + {bup_q, bup_s}] <= 1'b1;
                        bup_k      <= 2'd0;
                        bup_d2_sum <= 32'd0;
                        bup_state  <= BUP_K_START;
                    end else begin
                        bup_eval_level   <= 2'd1;
                        bup_node_x       <= bup_sx;
                        bup_node_y       <= bup_sy;
                        bup_node_l2      <= 3'd4;
                        bup_nbr_bw_r     <= 5'd4;
                        bup_node_latch   <= 1'b1;
                        bup_mvp_valid_in <= !bup_is_i_r;
                        bup_state        <= bup_is_i_r ? BUP_NODE_MVP_W2 : BUP_NODE_MVP_W1;
                    end
                end

                BUP_K_START: begin
                    if (bup_k_all_oob) begin
                        if (bup_k < 2'd3) begin
                            bup_k <= bup_k + 2'd1;
                        end else begin
                            bup_d2_split_cost_r <= bup_d2_sum + {14'd0, bup_split_pen_d2_r};
                            bup_state           <= BUP_S_DECIDE;
                        end
                    end else begin
                        bup_eval_level   <= 2'd0;
                        bup_node_x       <= bup_kx;
                        bup_node_y       <= bup_ky;
                        bup_node_l2      <= 3'd3;
                        bup_nbr_bw_r     <= 5'd2;
                        bup_node_latch   <= 1'b1;
                        bup_mvp_valid_in <= !bup_is_i_r;
                        bup_state        <= bup_is_i_r ? BUP_NODE_MVP_W2 : BUP_NODE_MVP_W1;
                    end
                end

                BUP_Q_DECIDE: begin : bup_d1_bellman_blk
                    reg        d1_split_win;
                    reg [31:0] q_win_cost;
                    d1_split_win = bup_q_part_oob || (bup_d1_split_cost_r < bup_cur32_cost);
                    q_win_cost   = bup_q_part_oob ? bup_d1_sum : (d1_split_win ? bup_d1_split_cost_r : bup_cur32_cost);
                    bup_split_tree[1 + bup_q] <= d1_split_win;
                    bup_d0_sum <= bup_d0_sum + q_win_cost;
                    if (bup_q < 2'd3) begin
                        bup_q     <= bup_q + 2'd1;
                        bup_state <= BUP_Q_START;
                    end else begin
                        bup_state <= BUP_D0_DECIDE;
                    end
                end

                BUP_NODE_MVP_W1: if (merge_s2_valid_out) bup_state <= BUP_NODE_MVP_W2;
                BUP_NODE_MVP_W2: bup_state <= BUP_NODE_LAUNCH;

                BUP_NODE_LAUNCH: begin
                    bup_rmd_start        <= 1'b1;
                    bup_inter_start      <= !bup_is_i_r;
                    bup_inter_merge_only <= 1'b0;
                    bup_inter_fast       <= 1'b1;
                    bup_rmd_done_flag    <= 1'b0;
                    bup_inter_done_flag  <= bup_is_i_r;
                    bup_node_skip_hit_r  <= 1'b0;
                    bup_node_intra_r     <= 32'hFFFFFFFF;
                    bup_node_inter_r     <= 32'hFFFFFFFF;
                    bup_state            <= BUP_NODE_WAIT;
                end

                BUP_NODE_WAIT: begin : bup_node_wait_blk
                    reg next_rmd_done, next_int_done;
                    next_rmd_done = bup_rmd_done_flag;
                    next_int_done = bup_inter_done_flag;
                    if (!bup_rmd_start && rmd_done && !bup_rmd_done_flag) begin
                        next_rmd_done     = 1'b1;
                        bup_rmd_done_flag <= 1'b1;
                        bup_node_intra_r  <= rmd_best_cost + {20'd0, bup_lam_4b_r};
                    end
                    if (!bup_inter_start && search_done && !bup_inter_done_flag) begin
                        next_int_done       = 1'b1;
                        bup_inter_done_flag <= 1'b1;
                        bup_node_inter_r    <= {8'd0, bup_inter_best8_w, 2'b00};
                        bup_node_skip_hit_r <= bup_inter_skip_w;
                    end
                    if (next_rmd_done && next_int_done)
                        bup_state <= BUP_NODE_CMP;
                end

                BUP_NODE_CMP: begin
                    bup_node_win_cost_r <= bup_node_win_cost_w;
                    bup_state           <= BUP_NODE_RET;
                end

                BUP_NODE_RET: begin
                    case (bup_eval_level)
                        2'd0: begin
                            bup_d2_sum <= bup_d2_sum + bup_node_win_cost_r;
                            bup_state  <= BUP_K_NEXT;
                        end
                        2'd1: begin
                            if ((bup_node_win_cost_r <= {15'd0, bup_s_prune_cost_r}) || (!bup_is_i_r && bup_node_skip_hit_r)) begin
                                bup_split_tree[5 + {bup_q, bup_s}] <= 1'b0;
                                bup_d1_sum <= bup_d1_sum + bup_node_win_cost_r;
                                bup_state  <= BUP_S_NEXT;
                            end else begin
                                bup_cur16_cost <= bup_node_win_cost_r;
                                bup_k          <= 2'd0;
                                bup_d2_sum     <= 32'd0;
                                bup_state      <= BUP_K_START;
                            end
                        end
                        default: begin
                            if ((bup_node_win_cost_r <= {14'd0, bup_q_prune_cost_r}) || (!bup_is_i_r && bup_node_skip_hit_r)) begin
                                bup_split_tree[1 + bup_q] <= 1'b0;
                                bup_d0_sum <= bup_d0_sum + bup_node_win_cost_r;
                                if (bup_q < 2'd3) begin
                                    bup_q     <= bup_q + 2'd1;
                                    bup_state <= BUP_Q_START;
                                end else begin
                                    bup_state <= BUP_D0_DECIDE;
                                end
                            end else begin
                                bup_cur32_cost <= bup_node_win_cost_r;
                                bup_s          <= 2'd0;
                                bup_d1_sum     <= 32'd0;
                                bup_state      <= BUP_S_START;
                            end
                        end
                    endcase
                end

                BUP_K_NEXT: begin : bup_k_next_blk
                    reg [31:0] d2_cost_w;
                    d2_cost_w = bup_d2_sum + {14'd0, bup_split_pen_d2_r};
                    bup_d2_split_cost_r <= d2_cost_w;
                    if ((bup_k < 2'd3) && (bup_s_part_oob || (d2_cost_w < bup_cur16_cost))) begin
                        bup_k     <= bup_k + 2'd1;
                        bup_state <= BUP_K_START;
                    end else begin
                        bup_state <= BUP_S_DECIDE;
                    end
                end

                BUP_S_DECIDE: begin : bup_d2_bellman_blk
                    reg        d2_split_win;
                    reg [31:0] s_win_cost;
                    d2_split_win = bup_s_part_oob || (bup_d2_split_cost_r < bup_cur16_cost);
                    s_win_cost   = bup_s_part_oob ? bup_d2_sum : (d2_split_win ? bup_d2_split_cost_r : bup_cur16_cost);
                    bup_split_tree[5 + {bup_q, bup_s}] <= d2_split_win;
                    bup_d1_sum <= bup_d1_sum + s_win_cost;
                    bup_state  <= BUP_S_NEXT;
                end

                BUP_S_NEXT: begin : bup_s_next_blk
                    reg [31:0] d1_cost_w;
                    d1_cost_w = bup_d1_sum + {14'd0, bup_split_pen_d1_r};
                    bup_d1_split_cost_r <= d1_cost_w;
                    if ((bup_s < 2'd3) && (bup_q_part_oob || (d1_cost_w < bup_cur32_cost))) begin
                        bup_s     <= bup_s + 2'd1;
                        bup_state <= BUP_S_START;
                    end else begin
                        bup_state <= BUP_Q_DECIDE;
                    end
                end

                BUP_D0_DECIDE: begin : bup_d0_bellman_blk
                    reg cu64_win;
                    cu64_win = bup_run_64_r && bup_cu64_valid &&
                               (bup_cu64_best_cost  <= (bup_d0_sum + {15'd0, bup_split_pen_d0_r}));
                    bup_cu64_skip_win <= 1'b0;
                    bup_split_tree[0] <= ~cu64_win;
                    bup_state         <= BUP_COMMIT;
                end

                BUP_COMMIT: begin
                    bup_state <= BUP_IDLE;
                end

                default: bup_state <= BUP_IDLE;
            endcase
        end
    end

    //-------------------------------------------------------------------------
    // Intra Rough Mode Decision (RMD)
    //-------------------------------------------------------------------------
    wire [11:0] rmd_orig_rd_addr;
    wire [9:0]  rmd_orig_c_rd_addr;

    // Convert cu_size (pixel width: 8/16/32/64) to log2, capped at 5
    // Latched on cu_valid since cu_size goes X after cu_valid deasserts (declared above)
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rmd_pu_size_log2 <= 3'd5;
            rmd_pu_is_64     <= 1'b0;
        end else if (bup_node_latch) begin
            rmd_pu_size_log2 <= (bup_node_l2 > 3'd5) ? 3'd5 : bup_node_l2;
            rmd_pu_is_64     <= (bup_node_l2 == 3'd6);
        end else if (cu_valid) begin
            rmd_pu_is_64     <= (cu_size == 7'd64);
            case (cu_size)
                7'd8:    rmd_pu_size_log2 <= 3'd3;
                7'd16:   rmd_pu_size_log2 <= 3'd4;
                7'd32:   rmd_pu_size_log2 <= 3'd5;
                7'd64:   rmd_pu_size_log2 <= 3'd5; // cap at 5 (32x32 max TU)
                default: rmd_pu_size_log2 <= 3'd3;
            endcase
        end
    end

    // intra_rmd instance placed after ref sample pipeline declarations (see below)

    //-------------------------------------------------------------------------
    // Input Buffer & Subtractor
    //-------------------------------------------------------------------------
    // Input data path: Original pixels are stored in SRAMs and subtracted
    // from predicted pixels to produce residuals for transform/quantization.

    //-------------------------------------------------------------------------
    // Input CTU Buffer for Inter Prediction & Recon (2-Bank Ping-Pong Original Pixels)
    //-------------------------------------------------------------------------
    // Dual-bank CTU buffers allow streaming CTU k+1 via core_in_valid/core_in_ready
    // concurrently while CTU k undergoes MD, TQ, and Reconstruction.
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [PIXEL_WIDTH-1:0] orig_y_ram     [0:(`CTU_LUMA_SAMPLES*2)-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [PIXEL_WIDTH-1:0] orig_y_ram_rmd [0:(`CTU_LUMA_SAMPLES*2)-1];
    // 4 horizontal pixels packed per 40-bit word for dedicated 4-cycle 4x4 ME tile preloads
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [(PIXEL_WIDTH*4)-1:0] orig_y_ram_me [0:((`CTU_LUMA_SAMPLES*2)/4)-1];
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] orig_u_ram [0:(2<<C_ADDR_BITS)-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [PIXEL_WIDTH-1:0] orig_u_ram_rmd [0:(`CTU_CB_SAMPLES*2)-1];
    (* ram_style = C_RAM_STYLE *) reg [PIXEL_WIDTH-1:0] orig_v_ram [0:(2<<C_ADDR_BITS)-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [PIXEL_WIDTH-1:0] orig_v_ram_rmd [0:(`CTU_CR_SAMPLES*2)-1];
    reg [(PIXEL_WIDTH*3)-1:0] orig_me_pack_buf;
    reg [11:0] orig_write_ptr;
    reg        orig_wr_bank;
    reg        orig_rd_bank;
    reg [1:0]  orig_bank_full;
    reg [15:0] orig_ctus_loaded;
    reg        frame_input_active;
    reg        fe_ctu_active;
    reg [13:0] fe_recon_pix_cnt;
    reg [13:0] fe_ctu_total_pix_m1;
    reg [1:0]  fe_ctus_before_trm;
    wire       ctu_trm_pulse_w;

    wire [11:0] fe_rem_w = active_w - ({6'd0, ctu_x} << 6);
    wire [11:0] fe_rem_h = active_h - ({6'd0, ctu_y} << 6);
    wire [6:0]  fe_eff_w = (fe_rem_w >= 12'd64) ? 7'd64 : fe_rem_w[6:0];
    wire [6:0]  fe_eff_h = (fe_rem_h >= 12'd64) ? 7'd64 : fe_rem_h[6:0];
    wire [13:0] fe_eff_area_y = {7'd0, fe_eff_w} * {7'd0, fe_eff_h};
    wire [13:0] fe_chroma_samples = monochrome ? 0 :
        chroma_444 ? (fe_eff_area_y << 1) : chroma_422 ? fe_eff_area_y : (fe_eff_area_y >> 1);
    wire [13:0] next_fe_total_pix_m1 = fe_eff_area_y + fe_chroma_samples - 14'd1;

    assign rc_ctu_luma_var_w = ctu_luma_var_bank[orig_rd_bank];

    wire        rmd_ref_active_w;
    wire        rmd_use_orig_ref_w;
    wire [11:0] rmd_recon_rd_addr_w;
    wire [11:0] rmd_ram_rd_addr = (rmd_ref_active_w && rmd_use_orig_ref_w) ? rmd_recon_rd_addr_w : rmd_orig_rd_addr;
    wire [9:0]  me_orig_rd_addr;
    reg  [PIXEL_WIDTH-1:0]     rmd_orig_data;
    reg  [(PIXEL_WIDTH*4)-1:0] me_orig_rd_data;
    always @(posedge clk) begin
        rmd_orig_data   <= orig_y_ram_rmd[{orig_rd_bank, rmd_ram_rd_addr}];
        me_orig_rd_data <= orig_y_ram_me[{orig_rd_bank, me_orig_rd_addr}];
    end

    cu_bypass_pcm_policy #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_leaf_policy (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .clk(clk),.rst_n(rst_n),.load(core_in_valid && core_in_ready && (tq_enabled || pcm_enabled)),
        .wr_bank(orig_wr_bank),.rd_bank(orig_rd_bank),.wr_addr(orig_write_ptr),
        .y_in(core_in_pixel_y),.u_in(core_in_pixel_u),.v_in(core_in_pixel_v),
        // A winning zero-residual copy already preserves every sample.
        // Resolve it before committing to a raw PCM replay.
        .request(policy_enable && ibc_decided && palette_ready && leaf_cu_start && tq_cu_idle && (md_mode_valid || md_result_latched)),
        .accept(trigger_leaf_cu),.exact(exact_picture),.allow_bypass(tq_enabled),.allow_pcm(pcm_enabled && !leaf_palette && !(ibc_win && ibc_exact)),
        .x0(cu_x),.y0(cu_y),.size(cu_size),.qp(ctu_eff_qp),.lambda(md_lambda_mode_q8),
        .decided(policy_decided),.use_pcm(policy_pcm),.use_bypass(policy_bypass),
        .valid(pcm_recon),.last(pcm_last),.pel(pcm_pixel),.x(pcm_x),.y(pcm_y),.comp(pcm_comp)
    );
    wire orig_ctu_load_done = core_in_valid && core_in_ready && (orig_write_ptr == 12'd4095);

    // Pipelined 1-DSP 64x64 Luma Variance Accumulator for Variance AQ
    reg        var_acc_valid_d1;
    reg        var_acc_first_d1;
    reg        var_acc_last_d1;
    reg        var_acc_bank_d1;
    reg [PIXEL_WIDTH-1:0]  var_px_d1;
    reg [2*PIXEL_WIDTH-1:0] var_px_sq_d1;
    reg [PIXEL_WIDTH+11:0] var_sum_y;
    reg [2*PIXEL_WIDTH+12:0] var_sum_y2;
    reg        var_fin_d2;
    reg        var_done_bank_d2;
    reg [PIXEL_WIDTH-1:0]  var_mean_y_d2;
    reg [2*PIXEL_WIDTH-1:0] var_mean_y2_d2;
    reg        var_fin_d3;
    reg        var_done_bank_d3;
    reg [2*PIXEL_WIDTH-1:0] var_mean_y2_d3;
    reg [2*PIXEL_WIDTH-1:0] var_mean_sq_d3;

    wire [PIXEL_WIDTH+11:0] var_sum_y_nxt  = var_acc_first_d1 ? {12'd0, var_px_d1}    : (var_sum_y  + {12'd0, var_px_d1});
    wire [2*PIXEL_WIDTH+12:0] var_sum_y2_nxt = var_acc_first_d1 ? {13'd0, var_px_sq_d1} : (var_sum_y2 + {13'd0, var_px_sq_d1});

    // Retain the full second moment, then convert to the rate controller's
    // fixed 10-bit variance scale without truncating the 12-bit square.
    wire [2*PIXEL_WIDTH-1:0] var_raw = var_mean_y2_d3 > var_mean_sq_d3 ?
                                      var_mean_y2_d3 - var_mean_sq_d3 : 0;
    wire [19:0] var_normalized = sample_depth == 12 ? var_raw >> 4 :
                                sample_depth == 8 ? var_raw << 4 : var_raw;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            orig_write_ptr   <= 12'd0;
            var_acc_valid_d1 <= 1'b0;
            var_acc_first_d1 <= 1'b0;
            var_acc_last_d1  <= 1'b0;
            var_acc_bank_d1  <= 1'b0;
            var_px_d1        <= 10'd0;
            var_px_sq_d1     <= 20'd0;
            var_sum_y        <= 22'd0;
            var_sum_y2       <= 33'd0;
            var_fin_d2       <= 1'b0;
            var_done_bank_d2 <= 1'b0;
            var_mean_y_d2    <= 10'd0;
            var_mean_y2_d2   <= 20'd0;
            var_fin_d3       <= 1'b0;
            var_done_bank_d3 <= 1'b0;
            var_mean_y2_d3   <= 20'd0;
            var_mean_sq_d3   <= 20'd0;
        end else if (ctu_frame_start) begin
            orig_write_ptr   <= 12'd0;
            var_acc_valid_d1 <= 1'b0;
            var_acc_first_d1 <= 1'b0;
            var_acc_last_d1  <= 1'b0;
            var_fin_d2       <= 1'b0;
            var_fin_d3       <= 1'b0;
        end else begin
            if (core_in_valid && core_in_ready)
                orig_write_ptr <= orig_write_ptr + 12'd1;

            var_acc_valid_d1 <= (core_in_valid && core_in_ready);
            var_acc_first_d1 <= (core_in_valid && core_in_ready) && (orig_write_ptr == 12'd0);
            var_acc_last_d1  <= (core_in_valid && core_in_ready) && (orig_write_ptr == 12'd4095);
            var_acc_bank_d1  <= orig_wr_bank;
            var_px_d1        <= core_in_pixel_y;
            var_px_sq_d1     <= {10'd0, core_in_pixel_y} * {10'd0, core_in_pixel_y};

            if (var_acc_valid_d1) begin
                var_sum_y  <= var_sum_y_nxt;
                var_sum_y2 <= var_sum_y2_nxt;
            end
            var_fin_d2 <= var_acc_valid_d1 && var_acc_last_d1;
            if (var_acc_valid_d1 && var_acc_last_d1) begin
                var_done_bank_d2 <= var_acc_bank_d1;
                var_mean_y_d2    <= var_sum_y_nxt[PIXEL_WIDTH+11:12];
                var_mean_y2_d2   <= var_sum_y2_nxt[2*PIXEL_WIDTH+11:12];
            end

            var_fin_d3 <= var_fin_d2;
            if (var_fin_d2) begin
                var_done_bank_d3 <= var_done_bank_d2;
                var_mean_y2_d3   <= var_mean_y2_d2;
                var_mean_sq_d3   <= {10'd0, var_mean_y_d2} * {10'd0, var_mean_y_d2};
            end
        end
    end

    wire [C_ADDR_BITS-1:0] orig_c_wa = ctu_chroma_addr(
        chroma_full_height ? orig_write_ptr[11:6] : {1'b0,orig_write_ptr[11:7]},
        chroma_444 ? orig_write_ptr[5:0] : {1'b0,orig_write_ptr[5:1]});
    always @(posedge clk) begin
        if (core_in_valid && core_in_ready) begin
            orig_y_ram[{orig_wr_bank, orig_write_ptr}] <= core_in_pixel_y;
            orig_y_ram_rmd[{orig_wr_bank, orig_write_ptr}] <= core_in_pixel_y;
            case (orig_write_ptr[1:0])
                2'd0: orig_me_pack_buf[0*PIXEL_WIDTH +: PIXEL_WIDTH] <= core_in_pixel_y;
                2'd1: orig_me_pack_buf[1*PIXEL_WIDTH +: PIXEL_WIDTH] <= core_in_pixel_y;
                2'd2: orig_me_pack_buf[2*PIXEL_WIDTH +: PIXEL_WIDTH] <= core_in_pixel_y;
                2'd3: orig_y_ram_me[{orig_wr_bank, orig_write_ptr[11:2]}] <= {core_in_pixel_y, orig_me_pack_buf};
            endcase
            if (!monochrome) begin
                orig_u_ram[{orig_wr_bank,orig_c_wa}]     <= core_in_pixel_u;
                orig_u_ram_rmd[{orig_wr_bank, orig_write_ptr[11:7], orig_write_ptr[5:1]}] <= core_in_pixel_u;
                orig_v_ram[{orig_wr_bank,orig_c_wa}]     <= core_in_pixel_v;
                orig_v_ram_rmd[{orig_wr_bank, orig_write_ptr[11:7], orig_write_ptr[5:1]}] <= core_in_pixel_v;
            end
        end
    end

    wire [15:0] total_frame_ctus = {4'd0, active_total_ctus};

    // Ping-Pong original CTU bank lifecycle & frontend CTU token counter
    wire cabac_fe_ctu_ready = (fe_ctus_before_trm < 2'd2);
    assign ctu_pixels_ready = orig_bank_full[orig_rd_bank] && !fe_ctu_active && inloop_ready && cabac_fe_ctu_ready && above_cache_valid && ibc_ctu_ready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            orig_wr_bank         <= 1'b0;
            orig_rd_bank         <= 1'b0;
            orig_bank_full       <= 2'b00;
            orig_ctus_loaded     <= 16'd0;
            frame_input_active   <= 1'b0;
            fe_ctu_active        <= 1'b0;
            fe_recon_pix_cnt     <= 14'd0;
            fe_ctu_total_pix_m1  <= 14'd6143;
            fe_ctu_recon_done_d1 <= 1'b0;
            fe_ctus_before_trm   <= 2'd0;
            ctu_luma_var_bank[0] <= 20'd0;
            ctu_luma_var_bank[1] <= 20'd0;
            ctu_aq_valid_d1      <= 1'b0;
        end else if (ctu_frame_start) begin
            orig_wr_bank         <= 1'b0;
            orig_rd_bank         <= 1'b0;
            orig_bank_full       <= 2'b00;
            orig_ctus_loaded     <= 16'd0;
            frame_input_active   <= 1'b1;
            fe_ctu_active        <= 1'b0;
            fe_recon_pix_cnt     <= 14'd0;
            fe_ctu_total_pix_m1  <= 14'd6143;
            fe_ctu_recon_done_d1 <= 1'b0;
            fe_ctus_before_trm   <= 2'd0;
            ctu_aq_valid_d1      <= 1'b0;
        end else begin
            fe_ctu_recon_done_d1 <= 1'b0;
            ctu_aq_valid_d1      <= ctu_begin_pulse;

            if (orig_ctu_load_done) begin
                orig_wr_bank     <= ~orig_wr_bank;
                orig_ctus_loaded <= orig_ctus_loaded + 16'd1;
                if (orig_ctus_loaded + 16'd1 >= total_frame_ctus)
                    frame_input_active <= 1'b0;
            end

            if (var_fin_d3) begin
                if (!var_done_bank_d3) orig_bank_full[0] <= 1'b1;
                else                   orig_bank_full[1] <= 1'b1;
                ctu_luma_var_bank[var_done_bank_d3] <= var_normalized;
            end

            if (ctu_begin_pulse) begin
                fe_ctu_active       <= 1'b1;
                fe_ctu_total_pix_m1 <= next_fe_total_pix_m1;
            end

            if (inloop_in_valid) begin
                if (fe_recon_pix_cnt == fe_ctu_total_pix_m1) begin
                    fe_recon_pix_cnt     <= 14'd0;
                    fe_ctu_recon_done_d1 <= 1'b1;
                end else begin
                    fe_recon_pix_cnt <= fe_recon_pix_cnt + 14'd1;
                end
            end

            if (fe_ctu_recon_done_d1) begin
                if (!orig_rd_bank) orig_bank_full[0] <= 1'b0;
                else               orig_bank_full[1] <= 1'b0;
                orig_rd_bank  <= ~orig_rd_bank;
                fe_ctu_active <= 1'b0;
            end

            case ({ctu_begin_pulse, ctu_trm_pulse_w})
                2'b10:   fe_ctus_before_trm <= fe_ctus_before_trm + 2'd1;
                2'b01:   fe_ctus_before_trm <= fe_ctus_before_trm - 2'd1;
                default: fe_ctus_before_trm <= fe_ctus_before_trm;
            endcase
        end
    end

    // Deferred frame start: hold the start pulse until CTU 0 pixels are loaded
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            frame_start_pending <= 1'b0;
            deferred_frame_start <= 1'b0;
        end else begin
            deferred_frame_start <= 1'b0; // default: single-cycle pulse
            if (ctu_frame_start)
                frame_start_pending <= 1'b1;
            if (frame_start_pending && orig_bank_full[0]) begin
                deferred_frame_start <= 1'b1;
                frame_start_pending <= 1'b0;
            end
        end
    end

    assign orig_valid = core_in_valid;
    wire [5:0] active_pred_x = latched_cu_is_intra ? intra_out_x : inter_out_x[5:0];
    wire [5:0] active_pred_y = latched_cu_is_intra ? intra_out_y : inter_out_y[5:0];
    wire       active_pred_last = latched_cu_is_intra ? intra_out_last : inter_out_last;
    
    // TU Sequencer Registers
    reg         inter_p2s_active;
    reg         intra_ref_active;
    reg         intra_ref_s1_active;
    reg         intra_ref_active_q;
    reg [7:0]   intra_ref_idx; // 0 to 4N (max 128)
    reg         mc_data_ready;
    reg [2:0]   reg_tu_size_log2;
    reg         reg_tu_is_last_in_cu;
    reg [5:0]   reg_pu_x;
    reg [5:0]   reg_pu_y;

    reg       pred_valid_q;
    reg [PIXEL_WIDTH-1:0] pred_pixel_q;
    reg [5:0] active_pred_x_q;
    reg [5:0] active_pred_y_q;
    reg       active_pred_last_q;
    reg       md_best_is_intra_q;

    // CTU-relative address for orig RAM: TU position + prediction coordinate
    wire [5:0] orig_res_rd_x = reg_tu_x + active_pred_x[5:0];
    wire [5:0] orig_res_rd_y = reg_tu_y + active_pred_y[5:0];

    // Per-plane read address mux so Stage-2 recon_out_valid / RQT flush / speculative SSE never collides with Stage-1 reads
    wire       recon_rd_y = (recon_out_valid && (recon_out_comp == 2'd0)) || rqt_flush_out_valid;
    wire       recon_rd_u = recon_out_valid && (recon_out_comp == 2'd1);
    wire       recon_rd_v = recon_out_valid && (recon_out_comp == 2'd2);
    // Palette owns the source port only after current-picture ME has
    // finished. The retained descriptors are consumed by the syntax FE.
    wire [5:0] palette_lx=cu_x+{1'b0,palette_rd_x};
    wire [5:0] palette_ly=cu_y+{1'b0,palette_rd_y};
    wire [5:0] palette_cx=chroma_444 ? palette_lx : {1'b0,palette_lx[5:1]};
    wire [5:0] palette_cy=chroma_444 ? palette_ly : {1'b0,palette_ly[5:1]};
    wire palette_sub=palette_comp!=0 && !chroma_444;
    wire direct_recon=pcm_recon || palette_valid;
    wire [5:0] direct_x=pcm_recon ? pcm_x : {1'b0,palette_x}+
        (palette_sub ? {1'b0,latched_cu_x[5:1]} : latched_cu_x);
    wire [5:0] direct_y=pcm_recon ? pcm_y : {1'b0,palette_y}+
        (palette_sub ? {1'b0,latched_cu_y[5:1]} : latched_cu_y);
    wire [1:0] direct_comp=pcm_recon ? pcm_comp : palette_comp;
    wire [PIXEL_WIDTH-1:0] direct_pixel=pcm_recon ? pcm_pixel :
        {{(PIXEL_WIDTH-10){1'b0}},palette_pixel};
    wire [5:0] orig_y_rd_x = palette_read ? palette_lx : ibc_orig_read ? ibc_orig_x : direct_recon ? direct_x : rqt_flush_out_valid ? rqt_flush_out_x :
                             (recon_out_valid && (recon_out_comp == 2'd0)) ? recon_out_x[5:0] : orig_res_rd_x;
    wire [5:0] orig_y_rd_y = palette_read ? palette_ly : ibc_orig_read ? ibc_orig_y : direct_recon ? direct_y : rqt_flush_out_valid ? rqt_flush_out_y :
                             (recon_out_valid && (recon_out_comp == 2'd0)) ? recon_out_y[5:0] : orig_res_rd_y;
    wire [5:0] orig_u_rd_x = palette_read ? palette_cx : ibc_orig_read ? ibc_orig_x : direct_recon ? direct_x[5:0] : recon_rd_u ? recon_out_x[5:0] : orig_res_rd_x[5:0];
    wire [5:0] orig_u_rd_y = palette_read ? palette_cy : ibc_orig_read ? ibc_orig_y : direct_recon ? direct_y[5:0] : recon_rd_u ? recon_out_y[5:0] : orig_res_rd_y[5:0];
    wire [5:0] orig_v_rd_x = palette_read ? palette_cx : ibc_orig_read ? ibc_orig_x : direct_recon ? direct_x[5:0] : recon_rd_v ? recon_out_x[5:0] : orig_res_rd_x[5:0];
    wire [5:0] orig_v_rd_y = palette_read ? palette_cy : ibc_orig_read ? ibc_orig_y : direct_recon ? direct_y[5:0] : recon_rd_v ? recon_out_y[5:0] : orig_res_rd_y[5:0];

    reg [PIXEL_WIDTH-1:0] orig_y_data_q, orig_u_data_q, orig_v_data_q;
    reg [PIXEL_WIDTH-1:0] rmd_orig_u_data_q, rmd_orig_v_data_q;
    always @(posedge clk) begin
        orig_y_data_q     <= orig_y_ram[{orig_rd_bank, orig_y_rd_y, orig_y_rd_x}];
        orig_u_data_q     <= orig_u_ram[{orig_rd_bank,ctu_chroma_addr(orig_u_rd_y,orig_u_rd_x)}];
        orig_v_data_q     <= orig_v_ram[{orig_rd_bank,ctu_chroma_addr(orig_v_rd_y,orig_v_rd_x)}];
        rmd_orig_u_data_q <= orig_u_ram_rmd[{orig_rd_bank, rmd_orig_c_rd_addr}];
        rmd_orig_v_data_q <= orig_v_ram_rmd[{orig_rd_bank, rmd_orig_c_rd_addr}];
    end

    generate if (EXTENDED_PROFILE_EN) begin : palette_mode
        wire [7:0] previous_size;
        wire [127:0] reuse_flags;
        wire [5:0] entry_addr;
        wire [29:0] entry_data;
        // tq_cu_idle can assert between TUs while the preceding CU still
        // owns the reconstruction/original pair. Wait for the full tree.
        wire request=palette_leaf && palette_idle && leaf_cu_start && rqt_cu_ready &&
                     ibc_decided && (md_mode_valid || md_result_latched);
        // Apply row state once, on the first leaf, before any lookup. A
        // 64x64 leaf still crosses boundaries even though it has no trial.
        wire first=(request || (trigger_leaf_cu && cu_size==64)) &&
                   cu_x==0 && cu_y==0 && xheads[ctu_x];
        wire reset_history=top_blocked[ctu_y] || (wpp && active_ctu_cols==1);
        wire save_history=wpp && ctu_x==1 && trigger_leaf_cu && cu_is_last_in_ctu;
        wire [9:0] run_addr;
        wire [16:0] run_data;
        wire [11:0] escape_addr;
        wire [10:0] escape_data;
        reg [31:0] normal_cost;
        always @(posedge clk) if(md_mode_valid) normal_cost<=md_best_rd_cost;
        palette_cost u_cost (
            .clk(clk),.rst_n(rst_n),.decided(palette_decided),.accept(trigger_leaf_cu),
            .bypass(palette_bypass),.ten_bit(depth_code==1),.chroma(active_format[1:0]),
            .side(cu_size[5:0]),.size(palette_size),.reuse_count(palette_reuse_count),
            .runs(palette_runs),.escapes(palette_escapes),.sad(palette_sad),
            .lambda_q8({10'd0,md_lambda_motion_q8}),.normal_cost(normal_cost),
            .valid(palette_scored),.win(palette_win)
        );
        palette_trial u_trial (
            .clk(clk),.rst_n(rst_n),.start(request),
            .accept(trigger_leaf_cu),.choose(leaf_palette),.consumed(palette_done),
            .clear(ctu_frame_start || (first && reset_history)),
            .restore(first && wpp && !reset_history),.save(save_history),
            .bypass(palette_bypass),.depth_code(depth_code),.chroma_format(active_format[1:0]),
            .side(cu_size[5:0]),.qp(ctu_eff_qp),
            .cb_qp_offset(eff_total_cb_off_r),.cr_qp_offset(eff_total_cr_off_r),
            .idle(palette_idle),.decided(palette_decided),.orig_read(palette_read),
            .orig_ready(!recon_out_valid && !rqt_flush_out_valid && !pcm_recon && !ibc_orig_read),
            .orig_x(palette_rd_x),.orig_y(palette_rd_y),
            .orig_y_q(orig_y_data_q[9:0]),.orig_u_q(orig_u_data_q[9:0]),.orig_v_q(orig_v_data_q[9:0]),
            .size(palette_size),.num_reused(palette_reuse_count),
            .pred_size(previous_size),.reused(reuse_flags),
            .run_count(palette_runs),.escape_count(palette_escapes),.sad(palette_sad),
            .entry_addr(entry_addr),.entry_data(entry_data),
            .run_addr(run_addr),.run_data(run_data),.escape_addr(escape_addr),.escape_data(escape_data),
            .out_valid(palette_valid),.out_last(palette_last),
            .out_comp(palette_comp),.out_x(palette_x),.out_y(palette_y),.out_pixel(palette_pixel)
        );
        wire header_valid, header_value, header_done, body_valid, body_value, body_ep, body_done;
        wire [7:0] body_ctx;
        palette_header u_header (
            .clk(clk),.rst_n(rst_n),
            .start(cabac_state==CABAC_WAIT_CU_DONE && cabac_cu_done && cabac_palette),
            .mono(active_format[1:0]==0),.ten_bit(depth_code==1),.escapes(palette_escapes!=0),
            .pred_size(previous_size),.size(palette_size),.num_reused(palette_reuse_count),
            .reused(reuse_flags),.entry_addr(entry_addr),.entry_data(entry_data),
            .bin_ready(palette_bin_ready),.bin_valid(header_valid),
            .bin_value(header_value),.done(header_done)
        );
        // The PPS has no CU chroma QP adjustment list. Pending luma
        // delta syntax also applies to bypass CUs with escape samples.
        syntax_palette u_body (
            .clk(clk),.rst_n(rst_n),.start(header_done && !palette_simple),
            .size(palette_size),.run_count(palette_runs),.escape_count(palette_escapes),
            .log2_size(cabac_cu_l2),.ten_bit(depth_code==1),.bypass(cabac_bypass),
            .dqp_pending(cabac_cu_code_dqp),.chroma_pending(1'b0),.delta_qp(cabac_cu_dqp_val),
            .run_addr(run_addr),.run_data(run_data),.escape_addr(escape_addr),.escape_data(escape_data),
            .bin_ready(palette_bin_ready),.bin_valid(body_valid),.bin_value(body_value),
            .bin_ep(body_ep),.bin_ctx(body_ctx),.done(body_done)
        );
        assign palette_bin_valid=header_valid || body_valid;
        assign palette_bin_value=header_valid ? header_value : body_value;
        assign palette_bin_ep=header_valid || body_ep;
        assign palette_bin_ctx=body_ctx;
        assign palette_done=(header_done && palette_simple) || body_done;
    end else begin : no_palette
        assign palette_scored=0;
        assign palette_win=0;
        assign palette_bin_ep=0;
        assign palette_bin_ctx=0;
        assign palette_idle=1;
        assign palette_decided=0;
        assign palette_read=0;
        assign palette_rd_x=0;
        assign palette_rd_y=0;
        assign palette_valid=0;
        assign palette_last=0;
        assign palette_comp=0;
        assign palette_pixel=0;
        assign palette_x=0;
        assign palette_y=0;
        assign palette_size=0;
        assign palette_escapes=0;
        assign palette_runs=0;
        assign palette_sad=0;
        assign palette_reuse_count=0;
        assign palette_bin_valid=0;
        assign palette_bin_value=0;
        assign palette_done=0;
    end endgenerate

    wire [PIXEL_WIDTH-1:0] orig_pixel_q = (reg_tu_comp == 2'd0) ? orig_y_data_q :
                             (reg_tu_comp == 2'd1) ? orig_u_data_q :
                                                     orig_v_data_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pred_valid_q       <= 1'b0;
            pred_pixel_q       <= 10'd0;
            active_pred_x_q    <= 6'd0;
            active_pred_y_q    <= 6'd0;
            active_pred_last_q <= 1'b0;
            md_best_is_intra_q <= 1'b1;
        end else begin
            pred_valid_q       <= pred_valid;
            pred_pixel_q       <= pred_pixel;
            active_pred_x_q    <= active_pred_x;
            active_pred_y_q    <= active_pred_y;
            active_pred_last_q <= active_pred_last;
            md_best_is_intra_q <= latched_cu_is_intra;
        end
    end
    // Accept input pixels whenever the active input ping-pong CTU bank is free
    assign core_in_ready   = frame_input_active && !orig_bank_full[orig_wr_bank];


    //-------------------------------------------------------------------------
    // 2D Residual Subtractor & Buffer
    //-------------------------------------------------------------------------
    // We must collect streaming predictions, subtract original pixels,
    // and pack them into a 32x32 array for the DCT module.
    wire        res_sub_valid;
    wire signed [PIXEL_WIDTH:0] res_sub_data;
    wire [5:0]  res_sub_x;
    wire [5:0]  res_sub_y;

    residual_sub #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_residual_sub (
        .clk              (clk),
        .rst_n            (rst_n),
        .is_intra         (md_best_is_intra_q),
        .orig_valid       (pred_valid_q),
        .orig_pixel       (orig_pixel_q),
        .intra_pred_valid (pred_valid_q && md_best_is_intra_q),
        .intra_pred_pixel (pred_pixel_q),
        .intra_pred_x     (active_pred_x_q),
        .intra_pred_y     (active_pred_y_q),
        .inter_pred_valid (pred_valid_q && !md_best_is_intra_q),
        .inter_pred_pixel (pred_pixel_q),
        .inter_pred_x     (active_pred_x_q),
        .inter_pred_y     (active_pred_y_q),
        .res_valid        (res_sub_valid),
        .residual         (res_sub_data),
        .res_x            (res_sub_x),
        .res_y            (res_sub_y)
    );

    (* ram_style = "block" *) reg signed [15:0] residual_ram [0:1023];
    reg signed [15:0] res_ram_q0, res_ram_q1;
    reg               dct_start;
    reg               dct_start_pre;
    // A CCP trial holds the residual buffer until its corrected replay.
    // The last raw sample is still accepted on dct_start_pre.
    reg ccp_allowed;
    wire ccp_luma_cbf, ccp_valid, ccp_last;
    wire [4:0] ccp_x, ccp_y;
    wire signed [15:0] ccp_data;
    wire [3:0] ccp_alpha;
    reg [3:0] tq_ccp_alpha;
    wire ccp_forward = ccp_allowed && reg_tu_comp != 0 && ccp_luma_cbf;
    wire res_chosen_valid = ccp_forward ? ccp_valid : res_sub_valid;
    wire [4:0] res_chosen_x = ccp_forward ? ccp_x : res_sub_x[4:0];
    wire [4:0] res_chosen_y = ccp_forward ? ccp_y : res_sub_y[4:0];
    wire signed [15:0] res_chosen = ccp_forward ? ccp_data : $signed(res_sub_data);
    wire res_chosen_last = ccp_forward ? ccp_last : dct_start_pre;
    wire dct_fwd_launch = (res_chosen_last || res_buf_ready) && !tq_stage_busy && !quant_pipe_busy && !rdoq_busy && !ts_rdo_busy;

`ifndef SYNTHESIS
    integer r_idx;
    initial begin
        for (r_idx = 0; r_idx < 1024; r_idx = r_idx + 1)
            residual_ram[r_idx] = 16'sd0;
    end
`endif

    always @(posedge clk) begin
        if (!rst_n || ctu_frame_start) ccp_allowed <= 0;
        else if (trigger_leaf_cu)
            ccp_allowed <= ccp_enabled && !md_eff_skip_flag && !leaf_direct &&
                           (!md_eff_is_intra || md_eff_chroma_pred_mode == 4);
        if (dct_fwd_launch) tq_ccp_alpha <= ccp_forward ? ccp_alpha : 0;
    end
    wire [9:0] res_ram_addr_a = res_chosen_valid ? {res_chosen_y, res_chosen_x} : dct_stream_in_addr0;
    always @(posedge clk) begin
        if (res_chosen_valid) begin
            residual_ram[res_ram_addr_a] <= latched_cu_skip ? 16'sd0 : res_chosen;
        end
        res_ram_q0 <= residual_ram[res_ram_addr_a];
    end
    always @(posedge clk) begin
        res_ram_q1 <= residual_ram[dct_stream_in_addr1];
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dct_start_pre            <= 1'b0;
            dct_start                <= 1'b0;
            dct_stream_in_fwd_sel_d1 <= 1'b0;
        end else if (ctu_frame_start) begin
            dct_start_pre            <= 1'b0;
            dct_start                <= 1'b0;
            dct_stream_in_fwd_sel_d1 <= 1'b0;
        end else begin
            dct_start_pre            <= (pred_valid_q && active_pred_last_q);
            dct_start                <= dct_fwd_launch;
            dct_stream_in_fwd_sel_d1 <= dct_stream_in_fwd_sel;
        end
    end

    // synthesis translate_off
`ifndef QUIET_SIM
    always @(posedge clk) begin
        if (dct_start) begin
            $display("Time=%0t: [HEVC_TOP] DCT START! tu=(%0d,%0d), comp=%0d, size=%0d, res[0][0]=%0d, res[0][31]=%0d, res[31][0]=%0d, res[31][31]=%0d, res_mean_approx=%0d",
                     $time, tq_tu_x, tq_tu_y, tq_tu_comp, tq_tu_size_log2,
                     $signed(residual_ram[0]), $signed(residual_ram[31]),
                     $signed(residual_ram[992]), $signed(residual_ram[1023]),
                     ($signed(residual_ram[0]) + $signed(residual_ram[31]) + $signed(residual_ram[992]) + $signed(residual_ram[1023])) / 4);
        end
    end
`endif
    // synthesis translate_on

    assign dct_in_valid = dct_start;
    genvar gi, gj;

    //-------------------------------------------------------------------------
    // Prediction Pipeline
    //-------------------------------------------------------------------------

    //-------------------------------------------------------------------------
    // Prediction Pipeline multiplexer
    //-------------------------------------------------------------------------
    assign pred_valid = latched_cu_is_intra ? intra_pred_valid : inter_pred_valid;
    assign pred_pixel = latched_cu_is_intra ? intra_pred_pixel : inter_pred_pixel;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            mc_data_ready <= 1'b0;
        else if (ctu_frame_start)
            mc_data_ready <= 1'b0;
        else if (trigger_leaf_cu)
            mc_data_ready <= !md_eff_is_intra;
        else if (rqt_cu_done_pulse)
            mc_data_ready <= 1'b0;
    end
    
    // Keep mc_start pulse for mode_decision tracking while Pillar 1 mc_window_fetch serves TU MC
    assign mc_start = md_mode_valid && !md_best_is_intra;
    //-------------------------------------------------------------------------
    // TU Sequencer & Neighbor Buffer for Intra Prediction
    //-------------------------------------------------------------------------
    // CTU Neighbor Line & Column Buffers for Inter-CTU Intra Prediction
    // Duplicated single-read-port Simple Dual-Port BRAMs (ctu_sample_ram) for Intra + RMD
    localparam integer LINE_Y_BITS_I = $clog2(FRAME_WIDTH);
    localparam integer LINE_C_BITS_I = EXTENDED_PROFILE_EN ? LINE_Y_BITS_I : $clog2(FRAME_WIDTH / 2);
    localparam integer CORNER_BITS   = $clog2(CTU_COLS * 2);

    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] col_buf_y [0:255]; // four 64-sample columns
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] col_buf_u [0:(4<<C_PITCH_BITS)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] col_buf_v [0:(4<<C_PITCH_BITS)-1];

    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] ctu_corner_y_mem [0:(CTU_COLS*2)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] ctu_corner_u_mem [0:(CTU_COLS*2)-1];
    (* ram_style = "distributed" *) reg [PIXEL_WIDTH-1:0] ctu_corner_v_mem [0:(CTU_COLS*2)-1];

    reg [5:0] recon_ctu_x;
    reg [5:0] recon_ctu_y;

    // Mask raw speculative Luma recon_out_valid from CTU border buffers, pixel counter & deblock;
    // RQT_LUMA_FLUSH streams winning Luma samples once via rqt_flush_out_*.
    assign inloop_in_valid = direct_recon || (recon_out_valid && !(rqt_speculative_luma && (recon_out_comp == 2'd0))) || rqt_flush_out_valid;
    assign inloop_in_pixel = direct_recon ? direct_pixel : rqt_flush_out_valid ? rqt_flush_out_pixel : recon_out_pixel;
    assign inloop_in_x     = direct_recon ? direct_x : rqt_flush_out_valid ? rqt_flush_out_x     : recon_out_x;
    assign inloop_in_y     = direct_recon ? direct_y : rqt_flush_out_valid ? rqt_flush_out_y     : recon_out_y;
    assign inloop_in_comp  = direct_recon ? direct_comp : rqt_flush_out_valid ? 2'd0                : recon_out_comp;

    reg  [5:0] rqt_cu_ctu_x_r;
    reg  [5:0] rqt_cu_ctu_y_r;
    wire [5:0] active_inloop_ctu_x = (direct_recon || rqt_flush_out_valid) ? rqt_cu_ctu_x_r : recon_ctu_x;
    wire [5:0] active_inloop_ctu_y = (direct_recon || rqt_flush_out_valid) ? rqt_cu_ctu_y_r : recon_ctu_y;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rqt_cu_ctu_x_r <= 6'd0;
            rqt_cu_ctu_y_r <= 6'd0;
        end else if (trigger_leaf_cu) begin
            rqt_cu_ctu_x_r <= ctu_x;
            rqt_cu_ctu_y_r <= ctu_y;
        end
    end

    wire [11:0] abs_recon_x     = {6'd0, active_inloop_ctu_x, 6'd0} + {6'd0, inloop_in_x[5:0]};
    wire [11:0] abs_recon_x_chr = chroma_444 ? abs_recon_x : {7'd0, active_inloop_ctu_x, 5'd0} + {7'd0, inloop_in_x[4:0]};
    wire [11:0] abs_recon_y     = {6'd0, active_inloop_ctu_y, 6'd0} + {6'd0, inloop_in_y[5:0]};
    wire [11:0] abs_recon_y_chr = chroma_full_height ? abs_recon_y : {7'd0, active_inloop_ctu_y, 5'd0} + {7'd0, inloop_in_y[4:0]};

    // The first CTU takes 4096 accepted beats, enough to seed every
    // supported width before orig_bank_full releases the partitioner.
    // Single-address writes let Vivado infer RAM even with input stalls.
    wire seed_borders = core_in_valid && core_in_ready && orig_ctus_loaded == 0;
    wire [6:0] corner_inloop_idx_full = {active_inloop_ctu_x, active_inloop_ctu_y[0]};
    wire [CORNER_BITS-1:0] corner_wr_addr_y = seed_borders ? orig_write_ptr[CORNER_BITS-1:0] : corner_inloop_idx_full[CORNER_BITS-1:0];
    wire [CORNER_BITS-1:0] corner_wr_addr_c = seed_borders ? orig_write_ptr[CORNER_BITS-1:0] : corner_inloop_idx_full[CORNER_BITS-1:0];
    wire corner_y_we = (seed_borders && orig_write_ptr < (CTU_COLS * 2)) || (inloop_in_valid && inloop_in_comp == 2'd0 && inloop_in_x[5:0] == 6'd63 && inloop_in_y[5:0] == 6'd63);
    wire corner_u_we = (seed_borders && orig_write_ptr < (CTU_COLS * 2)) || (inloop_in_valid && inloop_in_comp == 2'd1 && inloop_in_x == chroma_last_x && inloop_in_y == chroma_last_y);
    wire corner_v_we = (seed_borders && orig_write_ptr < (CTU_COLS * 2)) || (inloop_in_valid && inloop_in_comp == 2'd2 && inloop_in_x == chroma_last_x && inloop_in_y == chroma_last_y);
    wire [LINE_Y_BITS_I-1:0] lb_y_wa = seed_borders ? orig_write_ptr[LINE_Y_BITS_I-1:0] : abs_recon_x[LINE_Y_BITS_I-1:0];
    wire [LINE_C_BITS_I-1:0] lb_c_wa = seed_borders ? orig_write_ptr[LINE_C_BITS_I-1:0] : abs_recon_x_chr[LINE_C_BITS_I-1:0];
    wire [PIXEL_WIDTH-1:0] lb_wd   = seed_borders ? mid_gray : inloop_in_pixel;
    wire       lb_y_we = (seed_borders && orig_write_ptr < FRAME_WIDTH)     || (!seed_borders && inloop_in_valid && (inloop_in_comp == 2'd0) && (inloop_in_y == 6'd63));
    wire       lb_u_we = (seed_borders && orig_write_ptr < (EXTENDED_PROFILE_EN ? FRAME_WIDTH : FRAME_WIDTH/2)) || (!seed_borders && inloop_in_valid && (inloop_in_comp == 2'd1) && (inloop_in_y == chroma_last_y));
    wire       lb_v_we = (seed_borders && orig_write_ptr < (EXTENDED_PROFILE_EN ? FRAME_WIDTH : FRAME_WIDTH/2)) || (!seed_borders && inloop_in_valid && (inloop_in_comp == 2'd2) && (inloop_in_y == chroma_last_y));
    always @(posedge clk) begin
        if (seed_borders) begin
            if (orig_write_ptr < 256) col_buf_y[orig_write_ptr[7:0]] <= mid_gray;
            if (orig_write_ptr < (4<<C_PITCH_BITS)) begin
                col_buf_u[orig_write_ptr[C_PITCH_BITS+1:0]] <= mid_gray;
                col_buf_v[orig_write_ptr[C_PITCH_BITS+1:0]] <= mid_gray;
            end
        end else if (inloop_in_valid) begin
            if (inloop_in_comp == 0) begin
                if (inloop_in_x == 63) col_buf_y[{active_inloop_ctu_x[1:0],inloop_in_y[5:0]}] <= inloop_in_pixel;
            end else if (inloop_in_comp == 1) begin
                if (inloop_in_x == chroma_last_x) col_buf_u[{active_inloop_ctu_x[1:0],inloop_in_y[C_PITCH_BITS-1:0]}] <= inloop_in_pixel;
            end else if (inloop_in_comp == 2) begin
                if (inloop_in_x == chroma_last_x) col_buf_v[{active_inloop_ctu_x[1:0],inloop_in_y[C_PITCH_BITS-1:0]}] <= inloop_in_pixel;
            end
        end
        if (corner_y_we) ctu_corner_y_mem[corner_wr_addr_y] <= seed_borders ? mid_gray : inloop_in_pixel;
        if (corner_u_we) ctu_corner_u_mem[corner_wr_addr_c] <= seed_borders ? mid_gray : inloop_in_pixel;
        if (corner_v_we) ctu_corner_v_mem[corner_wr_addr_c] <= seed_borders ? mid_gray : inloop_in_pixel;
    end

    // Broadcast one committed write to each synchronous read port. PCM
    // wins over RQT restoration on luma. Chroma has no RQT restore path.
    // Re-seed local CTU sample BRAMs on Frame 0 CTU 0 of each new sequence so
    // back-to-back no-reset encodes match power-on MID_GRAY_SAMPLE state.
    reg seq_first_ctu_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            seq_first_ctu_r <= 1'b1;
        else if (core_encode_start)
            seq_first_ctu_r <= 1'b1;
        else if (seed_borders && (orig_write_ptr == 12'd4095))
            seq_first_ctu_r <= 1'b0;
    end
    wire seed_ctu_ram = seed_borders && seq_first_ctu_r;

    wire direct_luma = direct_recon && direct_comp == 0;
    wire ctu_y_we = seed_ctu_ram || direct_luma || rqt_restore_recon_we || (recon_out_valid && recon_out_comp == 0);
    wire [11:0] ctu_y_wa = seed_ctu_ram ? orig_write_ptr :
                           direct_luma ? {direct_y,direct_x} :
                           rqt_restore_recon_we ? {rqt_restore_recon_y,rqt_restore_recon_x} :
                                                  {recon_out_y[5:0],recon_out_x[5:0]};
    wire [PIXEL_WIDTH-1:0] ctu_y_wd = seed_ctu_ram ? mid_gray :
                          direct_luma ? direct_pixel :
                          rqt_restore_recon_we ? rqt_restore_recon_pix : recon_out_pixel;
    wire seed_ctu_chr = seed_ctu_ram && (EXTENDED_PROFILE_EN || orig_write_ptr < 12'd1024);
    wire ctu_u_we = seed_ctu_chr || (direct_recon ? direct_comp == 1 : recon_out_valid && recon_out_comp == 1);
    wire ctu_v_we = seed_ctu_chr || (direct_recon ? direct_comp == 2 : recon_out_valid && recon_out_comp == 2);
    wire [C_ADDR_BITS-1:0] ctu_c_wa = seed_ctu_chr ? orig_write_ptr[C_ADDR_BITS-1:0] :
        direct_recon ? ctu_chroma_addr(direct_y,direct_x) : ctu_chroma_addr(recon_out_y,recon_out_x);
    wire [PIXEL_WIDTH-1:0] ctu_c_wd = seed_ctu_chr ? mid_gray :
                          direct_recon ? direct_pixel : recon_out_pixel;

    // HEVC ref sample layout: 4N+1 samples = corner(1) + top(2N) + left(2N)
    // ref_sample_filter expects all 4N+1 samples before producing filtered output
    wire [7:0] intra_ref_max = (8'd1 << (reg_tu_size_log2 + 2)); // 4N
    wire [7:0] intra_ref_half = (8'd1 << (reg_tu_size_log2 + 1)); // 2N (boundary between top and left)

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            intra_ref_active    <= 0;
            intra_ref_idx       <= 0;
            res_buf_busy        <= 1'b0;
            res_buf_ready       <= 1'b0;
            pred_wr_bank        <= 1'b0;
            tq_stage_busy       <= 1'b0;
            quant_pipe_busy     <= 1'b0;
            tq_tu_x             <= 6'd0;
            tq_tu_y             <= 6'd0;
            tq_tu_size_log2     <= 3'd2;
            tq_tu_comp          <= 2'd0;
            tq_tu_is_last_in_cu <= 1'b0;
            tq_cu_skip          <= 1'b0;
            tq_pred_bank        <= 1'b0;
            reg_tu_x            <= 0;
            reg_tu_y            <= 0;
            reg_tu_size_log2    <= 0;
            reg_tu_comp         <= 0;
            reg_tu_is_last_in_cu <= 0;
            reg_pu_x            <= 0;
            reg_pu_y            <= 0;
            recon_ctu_x         <= 0;
            recon_ctu_y         <= 0;
        end else if (ctu_frame_start) begin
            intra_ref_active    <= 0;
            intra_ref_idx       <= 0;
            res_buf_busy        <= 1'b0;
            res_buf_ready       <= 1'b0;
            pred_wr_bank        <= 1'b0;
            tq_stage_busy       <= 1'b0;
            quant_pipe_busy     <= 1'b0;
            tq_tu_is_last_in_cu <= 1'b0;
            tq_cu_skip          <= 1'b0;
            tq_pred_bank        <= 1'b0;
        end else begin
            // Stage 1: Prediction & residual_buffer ownership
            if (tu_valid && tu_ready_signal) begin
                res_buf_busy         <= 1'b1;
                reg_tu_x             <= tu_x;
                reg_tu_y             <= tu_y;
                reg_tu_size_log2     <= tu_size_log2;
                reg_tu_comp          <= tu_comp;
                reg_tu_is_last_in_cu <= tu_is_last_in_cu;
                reg_pu_x             <= pu_x;
                reg_pu_y             <= pu_y;
                recon_ctu_x          <= latched_cu_ctu_x;
                recon_ctu_y          <= latched_cu_ctu_y;
                if (latched_cu_is_intra) begin
                    intra_ref_active <= 1'b1;
                    intra_ref_idx    <= 8'd0;
                end
            end else begin
                if (dct_fwd_in_done) begin
                    res_buf_busy <= 1'b0;
                end
                if (intra_ref_active) begin
                    if (intra_ref_idx == intra_ref_max) begin
                        intra_ref_active <= 1'b0;
                    end else begin
                        intra_ref_idx <= intra_ref_idx + 1;
                    end
                end
            end

            // Stage 1 -> Stage 2 handoff (residual_buffer ready + pred_sram bank flip)
            if (dct_fwd_launch) begin
                res_buf_ready       <= 1'b0;
                tq_stage_busy       <= 1'b1;
                quant_pipe_busy     <= 1'b1;
                tq_tu_x             <= reg_tu_x;
                tq_tu_y             <= reg_tu_y;
                tq_tu_size_log2     <= reg_tu_size_log2;
                tq_tu_comp          <= reg_tu_comp;
                tq_tu_is_last_in_cu <= reg_tu_is_last_in_cu;
                tq_cu_skip          <= latched_cu_skip;
                tq_pred_bank        <= pred_wr_bank;
                pred_wr_bank        <= ~pred_wr_bank;
            end else begin
                if (res_chosen_last) begin
                    res_buf_ready <= 1'b1;
                end
                if (commit_out_valid && commit_out_last) begin
                    quant_pipe_busy <= 1'b0;
                end
                if (recon_out_valid && recon_out_last) begin
                    tq_stage_busy <= 1'b0;
                end
            end
        end
    end

    wire tu_stage1_free = !res_buf_busy && !res_buf_ready && !inter_p2s_active &&
                          !intra_ref_active && !intra_ref_s1_active && !intra_ref_active_q &&
                          !dct_start_pre && !dct_start;

    assign tq_cu_idle      = !res_buf_busy && !res_buf_ready && !tq_stage_busy && !quant_pipe_busy && !rdoq_busy && !ts_rdo_busy &&
                             !inter_p2s_active && !intra_ref_active && !intra_ref_s1_active && !intra_ref_active_q && !p2s_prep && !p2s_active &&
                             !idct_p2s_prep && !idct_p2s_active && !idct_active && !idct_start && !idct_start_pre &&
                             !dct_start && !dct_start_pre;
    assign tu_ready_signal = tu_stage1_free && tq_cu_idle &&
                             (latched_cu_is_intra || mc_data_ready);
    
    //-------------------------------------------------------------------------
    // Unified Z-Scan Spatial Availability Engine (ITU-T H.265 Clause 6.4.1)
    //-------------------------------------------------------------------------
    // Bit-interleaved Morton index for 4x4 blocks in 64x64 CTU
    function automatic [7:0] z_scan_idx_4x4;
        input [3:0] x_blk; // x >> 2
        input [3:0] y_blk; // y >> 2
        begin
            z_scan_idx_4x4 = {y_blk[3], x_blk[3], y_blk[2], x_blk[2], y_blk[1], x_blk[1], y_blk[0], x_blk[0]};
        end
    endfunction

    // Spatial availability for Bottom-Left check sample (x-1, y+N)
    function automatic check_bottom_left_avail;
        input [5:0] x;      // TU origin within CTU
        input [5:0] y;      // TU origin within CTU
        input [5:0] n;      // TU size (4, 8, 16, 32)
        input [11:0] pic_y; // Absolute picture row
        input [5:0] ctu_x;  // CTU col
        reg   [6:0] bl_y;
        begin
            bl_y = {1'b0, y} + {1'b0, n};
            if (pic_y + {6'd0, n} >= active_h) begin
                check_bottom_left_avail = 1'b0; // Outside picture bottom
            end else if (bl_y >= 7'd64) begin
                check_bottom_left_avail = 1'b0; // Outside current CTU bottom (not yet coded)
            end else if (x == 6'd0) begin
                check_bottom_left_avail = (!xheads[ctu_x]); // In left CTU (already coded)
            end else begin
                // Inside current CTU: available iff z-scan order is prior to current TU
                check_bottom_left_avail = (z_scan_idx_4x4((x - 6'd1) >> 2, bl_y[5:2]) < z_scan_idx_4x4(x >> 2, y >> 2));
            end
        end
    endfunction

    // Spatial availability for Top-Right check sample (x+N, y-1)
    function automatic check_top_right_avail;
        input [5:0] x;      // TU origin within CTU
        input [5:0] y;      // TU origin within CTU
        input [5:0] n;      // TU size (4, 8, 16, 32)
        input [11:0] pic_x; // Absolute picture col
        input [5:0] ctu_y;  // CTU row
        reg   [6:0] tr_x;
        begin
            tr_x = {1'b0, x} + {1'b0, n};
            if (pic_x + {6'd0, n} >= active_w ||
                (tr_x>=64 && xheads[pic_x[11:6]+6'd1])) begin
                check_top_right_avail = 1'b0; // Outside picture right
            end else if (y == 6'd0) begin
                // Top CTU boundary: available iff above CTU exists
                check_top_right_avail = (!top_blocked[ctu_y]);
            end else if (tr_x >= 7'd64) begin
                check_top_right_avail = 1'b0; // Right CTU not yet coded
            end else begin
                // Inside current CTU: available iff z-scan order is prior to current TU
                check_top_right_avail = (z_scan_idx_4x4(tr_x[5:2], (y - 6'd1) >> 2) < z_scan_idx_4x4(x >> 2, y >> 2));
            end
        end
    endfunction

    // Pre-register TU-constant availability & dimension signals on TU accept
    // to break the 26-level reg_tu_comp -> recon_y_ram -> recon_ram_q critical path.
    wire        next_is_luma_comp = (tu_comp == 2'd0);
    wire [5:0]  next_tu_n         = 6'd1 << tu_size_log2;
    wire [5:0] next_tu_avail_x = (next_is_luma_comp || chroma_444) ? tu_x : (tu_x << 1);
    wire [5:0] next_tu_avail_y = (next_is_luma_comp || chroma_full_height) ? tu_y : (tu_y << 1);
    wire [5:0] next_tu_avail_w = (next_is_luma_comp || chroma_444) ? next_tu_n : (next_tu_n << 1);
    wire [5:0] next_tu_avail_h = (next_is_luma_comp || chroma_full_height) ? next_tu_n : (next_tu_n << 1);
    wire [11:0] next_tu_pic_x     = ({6'd0, latched_cu_ctu_x, 6'd0}) + {6'd0, next_tu_avail_x};
    wire [11:0] next_tu_pic_y     = ({6'd0, latched_cu_ctu_y, 6'd0}) + {6'd0, next_tu_avail_y};
    wire        next_top_right_avail   = check_top_right_avail(next_tu_avail_x, next_tu_avail_y, next_tu_avail_w, next_tu_pic_x, latched_cu_ctu_y);
    wire        next_bottom_left_avail = check_bottom_left_avail(next_tu_avail_x, next_tu_avail_y, next_tu_avail_h, next_tu_pic_y, latched_cu_ctu_x);

    // The first extension sample may be available even when the far end
    // of the 2N reference crosses the picture edge. Repeat the last active
    // sample before filtering, including the 32x32 strong smoothing test.
    function automatic [5:0] last_intra_sample;
        input [11:0] extent;
        input [5:0] ctu_index;
        begin
            last_intra_sample = (extent[11:6] == ctu_index)
                              ? extent[5:0] - 6'd1 : 6'd63;
        end
    endfunction
    wire [5:0] tu_last_x = last_intra_sample(active_w, latched_cu_ctu_x);
    wire [5:0] tu_last_y = last_intra_sample(active_h, latched_cu_ctu_y);

    reg        reg_is_luma_comp;
    reg [5:0]  reg_tu_n;
    reg [5:0]  max_ctu_col, max_ctu_row;
    reg        reg_top_right_avail;
    reg        reg_bottom_left_avail;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            reg_is_luma_comp      <= 1'b1;
            reg_tu_n              <= 6'd4;
            max_ctu_col           <= 6'd63;
            max_ctu_row           <= 6'd63;
            reg_top_right_avail   <= 1'b0;
            reg_bottom_left_avail <= 1'b0;
        end else if (ctu_frame_start) begin
            reg_is_luma_comp      <= 1'b1;
            reg_tu_n              <= 6'd4;
            max_ctu_col           <= 6'd63;
            max_ctu_row           <= 6'd63;
            reg_top_right_avail   <= 1'b0;
            reg_bottom_left_avail <= 1'b0;
        end else if (tu_valid && tu_ready_signal) begin
            reg_is_luma_comp      <= next_is_luma_comp;
            reg_tu_n              <= next_tu_n;
            max_ctu_col           <= (next_is_luma_comp || chroma_444) ? tu_last_x : (tu_last_x >> 1);
            max_ctu_row           <= (next_is_luma_comp || chroma_full_height) ? tu_last_y : (tu_last_y >> 1);
            reg_top_right_avail   <= next_top_right_avail;
            reg_bottom_left_avail <= next_bottom_left_avail;
        end
    end

    wire       is_luma_comp      = reg_is_luma_comp;
    wire [5:0] tu_n              = reg_tu_n;
    wire       top_right_avail   = reg_top_right_avail;
    wire       bottom_left_avail = reg_bottom_left_avail;

    wire [7:0] top_idx_rel = (intra_ref_idx >= 8'd1) ? (intra_ref_idx - 8'd1) : 8'd0;
    wire [7:0] left_idx_rel = (intra_ref_idx > intra_ref_half) ? (intra_ref_idx - intra_ref_half - 8'd1) : 8'd0;

    wire [6:0] top_col_unclamped = {1'b0, reg_tu_x} + {1'b0, top_idx_rel[5:0]};
    wire top_col_use_unclamped = (top_idx_rel < {2'b0, tu_n}) || top_right_avail;
    wire [6:0] top_col_effective = top_col_use_unclamped ? top_col_unclamped : ({1'b0, reg_tu_x} + {1'b0, tu_n} - 7'd1);
    wire [5:0] top_col_clamped = (top_col_effective <= {1'b0, max_ctu_col})
                                                ? top_col_effective[5:0] : max_ctu_col;

    wire [6:0] left_row_unclamped = {1'b0, reg_tu_y} + {1'b0, left_idx_rel[5:0]};
    wire left_row_use_unclamped = (left_idx_rel < {2'b0, tu_n}) || bottom_left_avail;
    wire [6:0] left_row_effective = left_row_use_unclamped ? left_row_unclamped : ({1'b0, reg_tu_y} + {1'b0, tu_n} - 7'd1);
    wire [5:0] left_row_clamped = (left_row_effective <= {1'b0, max_ctu_row})
                                                ? left_row_effective[5:0] : max_ctu_row;

    wire [5:0] ref_calc_row = (intra_ref_idx == 0) ? (reg_tu_y - 6'd1) :
                              (intra_ref_idx <= intra_ref_half) ? (reg_tu_y - 6'd1) :
                              left_row_clamped;

    wire [5:0] ref_calc_col = (intra_ref_idx == 0) ? (reg_tu_x - 6'd1) :
                              (intra_ref_idx <= intra_ref_half) ? top_col_clamped :
                              (reg_tu_x - 6'd1);

    reg [11:0] recon_rd_addr;
    always @(*) begin
        if (is_luma_comp || EXTENDED_PROFILE_EN)
            recon_rd_addr = {ref_calc_row[5:0], ref_calc_col[5:0]};
        else
            recon_rd_addr = {2'b0, ref_calc_row[4:0], ref_calc_col[4:0]};
    end

    wire [11:0] abs_top_x_raw = (is_luma_comp || chroma_444) ? ({6'd0, latched_cu_ctu_x, 6'd0} + {5'd0, top_col_effective}) :
                                               ({7'd0, latched_cu_ctu_x, 5'd0} + {5'd0, top_col_effective});
    wire [11:0] abs_ref_top_x = is_luma_comp ? 
        ((abs_top_x_raw < active_w) ? abs_top_x_raw : (active_w - 12'd1)) :
        ((abs_top_x_raw < active_w_c) ? abs_top_x_raw : (active_w_c - 12'd1));
    wire [11:0] abs_ref_corner_x = (is_luma_comp || chroma_444) ? ({6'd0, latched_cu_ctu_x, 6'd0} + {6'd0, reg_tu_x} - 12'd1) :
                                                  ({7'd0, latched_cu_ctu_x, 5'd0} + {7'd0, reg_tu_x[4:0]} - 12'd1);
    wire [11:0] abs_ctu_corner_x = (is_luma_comp || chroma_444) ? ({6'd0, latched_cu_ctu_x, 6'd0} - 12'd1) :
                                                  ({7'd0, latched_cu_ctu_x, 5'd0} - 12'd1);

    wire top_available    = (reg_tu_y > 0) || (!top_blocked[latched_cu_ctu_y]);
    wire left_available   = (reg_tu_x > 0) || (!xheads[latched_cu_ctu_x]);
    wire corner_available = top_available && left_available;
    wire any_neighbor_available = top_available || left_available;

    //-------------------------------------------------------------------------
    // Unified 2-Stage Intra Reference Sample Fetch Pipeline
    //   Stage S0: Address, clamp, and 3-bit source decode (NO RAM reads)
    //   Stage S1: Register decoded source & addresses (breaks intra_ref_idx -> LUTRAM)
    //   Stage S2: Single selected memory read + 5:1 mux -> recon_ram_q
    //-------------------------------------------------------------------------
    localparam [2:0]
        INTRA_SRC_CONST  = 3'd0,
        INTRA_SRC_RECON  = 3'd1,
        INTRA_SRC_LINE   = 3'd2,
        INTRA_SRC_COL    = 3'd3,
        INTRA_SRC_CORNER = 3'd4;

    wire [2:0]  first_top_src = (reg_tu_y > 0) ? INTRA_SRC_RECON :
                                (!top_blocked[latched_cu_ctu_y]) ? INTRA_SRC_LINE : INTRA_SRC_CONST;
    wire [11:0] first_top_recon_addr = (is_luma_comp || EXTENDED_PROFILE_EN) ? {reg_tu_y - 6'd1, reg_tu_x}
                                                    : {2'b0, reg_tu_y[4:0] - 5'd1, reg_tu_x[4:0]};
    wire [11:0] first_top_line_x = (is_luma_comp || chroma_444)
        ? ({6'd0, latched_cu_ctu_x, 6'd0} + {6'd0, reg_tu_x})
        : ({7'd0, latched_cu_ctu_x, 5'd0} + {7'd0, reg_tu_x[4:0]});

    wire [2:0]  first_left_src = (reg_tu_x > 0) ? INTRA_SRC_RECON :
                                 (!xheads[latched_cu_ctu_x]) ? INTRA_SRC_COL : INTRA_SRC_CONST;
    wire [11:0] first_left_recon_addr = (is_luma_comp || EXTENDED_PROFILE_EN) ? {reg_tu_y, reg_tu_x - 6'd1}
                                                     : {2'b0, reg_tu_y[4:0], reg_tu_x[4:0] - 5'd1};
    wire [5:0]  first_left_col_row = (is_luma_comp || EXTENDED_PROFILE_EN) ? reg_tu_y : {1'b0, reg_tu_y[4:0]};

    reg [2:0]  s0_src_sel;
    reg [11:0] s0_recon_addr;
    reg [11:0] s0_line_x;
    reg [5:0]  s0_col_row;

    always @(*) begin
        s0_src_sel    = INTRA_SRC_CONST;
        s0_recon_addr = 12'd0;
        s0_line_x     = 12'd0;
        s0_col_row    = 6'd0;

        if (intra_ref_idx == 0) begin
            if (corner_available) begin
                if (reg_tu_x > 0 && reg_tu_y > 0) begin
                    s0_src_sel    = INTRA_SRC_RECON;
                    s0_recon_addr = recon_rd_addr;
                end else if (reg_tu_y > 0 && !xheads[latched_cu_ctu_x]) begin
                    s0_src_sel = INTRA_SRC_COL;
                    s0_col_row = (is_luma_comp || EXTENDED_PROFILE_EN) ? (reg_tu_y - 6'd1) : {1'b0, reg_tu_y[4:0] - 5'd1};
                end else if (reg_tu_x > 0 && !top_blocked[latched_cu_ctu_y]) begin
                    s0_src_sel = INTRA_SRC_LINE;
                    s0_line_x  = abs_ref_corner_x;
                end else if (!xheads[latched_cu_ctu_x] && !top_blocked[latched_cu_ctu_y]) begin
                    s0_src_sel = INTRA_SRC_CORNER;
                end else begin
                    s0_src_sel = INTRA_SRC_LINE;
                    s0_line_x  = abs_ctu_corner_x;
                end
            end else if (top_available) begin
                s0_src_sel    = first_top_src;
                s0_recon_addr = first_top_recon_addr;
                s0_line_x     = first_top_line_x;
            end else if (left_available) begin
                s0_src_sel    = first_left_src;
                s0_recon_addr = first_left_recon_addr;
                s0_col_row    = first_left_col_row;
            end
        end else if (intra_ref_idx <= intra_ref_half) begin
            // Top references
            if (top_available) begin
                if (reg_tu_y > 0) begin
                    s0_src_sel    = INTRA_SRC_RECON;
                    s0_recon_addr = recon_rd_addr;
                end else begin
                    s0_src_sel = INTRA_SRC_LINE;
                    s0_line_x  = abs_ref_top_x;
                end
            end else if (left_available) begin
                s0_src_sel    = first_left_src;
                s0_recon_addr = first_left_recon_addr;
                s0_col_row    = first_left_col_row;
            end
        end else begin
            // Left references
            if (left_available) begin
                if (reg_tu_x > 0) begin
                    s0_src_sel    = INTRA_SRC_RECON;
                    s0_recon_addr = recon_rd_addr;
                end else begin
                    s0_src_sel = INTRA_SRC_COL;
                    s0_col_row = (is_luma_comp || EXTENDED_PROFILE_EN) ? left_row_clamped : {1'b0, left_row_clamped[4:0]};
                end
            end else if (top_available) begin
                s0_src_sel    = first_top_src;
                s0_recon_addr = first_top_recon_addr;
                s0_line_x     = first_top_line_x;
            end
        end
    end

    reg [7:0]  intra_ref_s1_idx;
    reg        intra_ref_s1_last;
    reg [2:0]  intra_ref_s1_src_sel;
    reg [11:0] intra_ref_s1_recon_addr;
    reg [11:0] intra_ref_s1_line_x;
    reg [5:0]  intra_ref_s1_col_row;
    reg [1:0]  intra_ref_s1_comp;
    reg [1:0]  intra_ref_s1_col_ctu_x;
    reg [5:0]  intra_ref_s1_corner_ctu_x;
    reg        intra_ref_s1_corner_ctu_y;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            intra_ref_s1_active      <= 1'b0;
            intra_ref_s1_idx         <= 8'd0;
            intra_ref_s1_last        <= 1'b0;
            intra_ref_s1_src_sel     <= INTRA_SRC_CONST;
            intra_ref_s1_recon_addr  <= 12'd0;
            intra_ref_s1_line_x      <= 12'd0;
            intra_ref_s1_col_row     <= 6'd0;
            intra_ref_s1_comp        <= 2'd0;
            intra_ref_s1_col_ctu_x   <= 2'd0;
            intra_ref_s1_corner_ctu_x<= 6'd0;
            intra_ref_s1_corner_ctu_y<= 1'b0;
        end else if (ctu_frame_start) begin
            intra_ref_s1_active      <= 1'b0;
            intra_ref_s1_idx         <= 8'd0;
            intra_ref_s1_last        <= 1'b0;
            intra_ref_s1_src_sel     <= INTRA_SRC_CONST;
        end else begin
            intra_ref_s1_active      <= intra_ref_active;
            intra_ref_s1_idx         <= intra_ref_idx;
            intra_ref_s1_last        <= (intra_ref_idx == intra_ref_max);
            intra_ref_s1_src_sel     <= s0_src_sel;
            intra_ref_s1_recon_addr  <= s0_recon_addr;
            intra_ref_s1_line_x      <= s0_line_x;
            intra_ref_s1_col_row     <= s0_col_row;
            intra_ref_s1_comp        <= reg_tu_comp;
            intra_ref_s1_col_ctu_x   <= latched_cu_ctu_x[1:0] - 2'd1;
            intra_ref_s1_corner_ctu_x<= latched_cu_ctu_x - 6'd1;
            intra_ref_s1_corner_ctu_y<= ~latched_cu_ctu_y[0];
        end
    end

    // All reconstruction readers use one synchronous read per request.
    // Keep the source selectors aligned with the BRAM outputs.
    wire [PIXEL_WIDTH-1:0] intra_y_q, intra_u_q, intra_v_q;
    ctu_sample_ram #(12, PIXEL_WIDTH) u_intra_y(clk,ctu_y_we,ctu_y_wa,ctu_y_wd,intra_ref_s1_recon_addr,intra_y_q);
    ctu_sample_ram #(C_ADDR_BITS, PIXEL_WIDTH) u_intra_u(clk,ctu_u_we,ctu_c_wa,ctu_c_wd,intra_ref_s1_recon_addr[C_ADDR_BITS-1:0],intra_u_q);
    ctu_sample_ram #(C_ADDR_BITS, PIXEL_WIDTH) u_intra_v(clk,ctu_v_we,ctu_c_wa,ctu_c_wd,intra_ref_s1_recon_addr[C_ADDR_BITS-1:0],intra_v_q);
    reg [1:0] intra_comp_q;
    reg intra_local_q, intra_src_line_q;
    wire [PIXEL_WIDTH-1:0] intra_line_y_q, intra_line_u_q, intra_line_v_q;
    wire intra_sel_line = (intra_ref_s1_src_sel == INTRA_SRC_LINE);
    wire [LINE_Y_BITS_I-1:0] intra_line_y_raddr = (intra_sel_line && (intra_ref_s1_comp == 2'd0)) ? intra_ref_s1_line_x[LINE_Y_BITS_I-1:0] : {LINE_Y_BITS_I{1'b0}};
    wire [LINE_C_BITS_I-1:0] intra_line_c_raddr = (intra_sel_line && (intra_ref_s1_comp != 2'd0)) ? intra_ref_s1_line_x[LINE_C_BITS_I-1:0] : {LINE_C_BITS_I{1'b0}};
    ctu_sample_ram #(LINE_Y_BITS_I, PIXEL_WIDTH) u_line_buf_y_intra(clk, lb_y_we, lb_y_wa, lb_wd, intra_line_y_raddr, intra_line_y_q);
    ctu_sample_ram #(LINE_C_BITS_I, PIXEL_WIDTH) u_line_buf_u_intra(clk, lb_u_we, lb_c_wa, lb_wd, intra_line_c_raddr, intra_line_u_q);
    ctu_sample_ram #(LINE_C_BITS_I, PIXEL_WIDTH) u_line_buf_v_intra(clk, lb_v_we, lb_c_wa, lb_wd, intra_line_c_raddr, intra_line_v_q);
    wire [6:0] intra_corner_idx_full = {intra_ref_s1_corner_ctu_x, intra_ref_s1_corner_ctu_y};
    wire [CORNER_BITS-1:0] intra_corner_raddr = intra_corner_idx_full[CORNER_BITS-1:0];
    always @(posedge clk) begin
        intra_comp_q     <= intra_ref_s1_comp;
        intra_local_q    <= (intra_ref_s1_src_sel == INTRA_SRC_RECON);
        intra_src_line_q <= intra_sel_line;
    end
    reg [PIXEL_WIDTH-1:0] recon_val_s2;
    always @(*) begin
        case (intra_ref_s1_src_sel)
            INTRA_SRC_COL: begin
                recon_val_s2 = (intra_ref_s1_comp == 2'd0) ? col_buf_y[{intra_ref_s1_col_ctu_x,intra_ref_s1_col_row}] :
                               (intra_ref_s1_comp == 2'd1) ? col_buf_u[{intra_ref_s1_col_ctu_x,intra_ref_s1_col_row[C_PITCH_BITS-1:0]}] :
                                                             col_buf_v[{intra_ref_s1_col_ctu_x,intra_ref_s1_col_row[C_PITCH_BITS-1:0]}];
            end
            INTRA_SRC_CORNER: begin
                recon_val_s2 = (intra_ref_s1_comp == 2'd0) ? ctu_corner_y_mem[intra_corner_raddr] :
                               (intra_ref_s1_comp == 2'd1) ? ctu_corner_u_mem[intra_corner_raddr] :
                                                             ctu_corner_v_mem[intra_corner_raddr];
            end
            default: recon_val_s2 = mid_gray;
        endcase
    end

    reg [PIXEL_WIDTH-1:0] recon_ram_q;
    reg [7:0] intra_ref_idx_q;
    reg       intra_ref_last_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            // Reset format is Main10. A variable asynchronous value infers
            // preset and clear on the same flip-flop in the extended core.
            // Sample the runtime midpoint synchronously on frame start.
            recon_ram_q        <= 512;
            intra_ref_active_q <= 1'b0;
            intra_ref_idx_q    <= 8'd0;
            intra_ref_last_q   <= 1'b0;
        end else if (ctu_frame_start) begin
            recon_ram_q        <= mid_gray;
            intra_ref_active_q <= 1'b0;
            intra_ref_idx_q    <= 8'd0;
            intra_ref_last_q   <= 1'b0;
        end else begin
            recon_ram_q        <= recon_val_s2;
            intra_ref_active_q <= intra_ref_s1_active;
            intra_ref_idx_q    <= intra_ref_s1_idx;
            intra_ref_last_q   <= intra_ref_s1_last;
        end
    end

    wire [PIXEL_WIDTH-1:0] intra_line_q = (intra_comp_q == 2'd0) ? intra_line_y_q :
                              (intra_comp_q == 2'd1) ? intra_line_u_q : intra_line_v_q;
    wire [PIXEL_WIDTH-1:0] intra_ref_sample = intra_src_line_q ? intra_line_q :
                                  !intra_local_q   ? recon_ram_q  :
                                  intra_comp_q == 0 ? intra_y_q :
                                  intra_comp_q == 1 ? intra_u_q : intra_v_q;

    //-------------------------------------------------------------------------
    // RMD Reference Sample Feeder
    // Runs independently from TU ref loading, triggered by eval_intra_start
    //-------------------------------------------------------------------------
    wire [5:0] cu_left_intra_mode_w;
    wire [5:0] cu_above_intra_mode_w;
    wire [5:0] cu_left2_intra_mode_w;
    wire [5:0] cu_above1_intra_mode_w;

    reg        rmd_ref_active;
    reg [7:0]  rmd_ref_idx;
    reg [2:0]  nxn_state;
    reg [1:0]  nxn_k;
    wire       rmd_nxn_sub_active = (nxn_state == 3'd2) || (nxn_state == 3'd3);
    wire [2:0] rmd_eff_size_log2  = rmd_nxn_sub_active ? 3'd2 : rmd_pu_size_log2;
    wire [7:0] rmd_ref_max        = (8'd1 << (rmd_eff_size_log2 + 2)); // 4N
    wire [7:0] rmd_ref_half       = (8'd1 << (rmd_eff_size_log2 + 1)); // 2N
    wire [5:0] rmd_N              = 6'd1 << rmd_eff_size_log2;

    reg [5:0]  rmd_N_r;
    reg [5:0]  rmd_last_x, rmd_last_y;
    reg [7:0]  rmd_ref_max_r;
    reg [7:0]  rmd_ref_half_r;
    reg        rmd_top_right_avail_r;
    reg        rmd_bottom_left_avail_r;

    // RMD ref feeding uses same coordinate logic as TU ref feeding
    // but with pu_x/pu_y (CU or 4x4 sub-PU position) instead of reg_tu_x/reg_tu_y
    reg [11:0] rmd_recon_rd_addr;
    reg        rmd_recon_rd_valid;
    reg        rmd_ref_src_is_recon;
    reg        rmd_sub_start;
    reg [PIXEL_WIDTH-1:0]  rmd_recon_ram_q;
    reg        rmd_recon_rd_valid_q;
    reg        rmd_ref_active_q;
    reg [7:0]  rmd_ref_idx_q;
    reg        rmd_ref_last_q;
    reg        rmd_use_orig_ref_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rmd_ref_active <= 0;
            rmd_ref_idx <= 0;
        end else begin
            if (eval_intra_start || rmd_sub_start || bup_rmd_start) begin
                rmd_ref_active <= 1'b1;
                rmd_ref_idx <= 8'd0;
            end else if (rmd_ref_active) begin
                if (rmd_ref_idx == rmd_ref_max_r) begin
                    rmd_ref_active <= 1'b0;
                end else begin
                    rmd_ref_idx <= rmd_ref_idx + 1;
                end
            end
        end
    end

    // Latch pu_x/pu_y, ctu_x/ctu_y and 4x4 neighbor modes at cu_valid time (guaranteed valid from partitioner)
    reg [5:0] rmd_latched_pu_x, rmd_latched_pu_y;
    reg [5:0] rmd_latched_ctu_x, rmd_latched_ctu_y;
    reg [5:0] rmd_lat_left0, rmd_lat_above0, rmd_lat_left2, rmd_lat_above1;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rmd_latched_pu_x  <= 6'd0;
            rmd_latched_pu_y  <= 6'd0;
            rmd_latched_ctu_x <= 6'd0;
            rmd_latched_ctu_y <= 6'd0;
            rmd_lat_left0     <= 6'd1;
            rmd_lat_above0    <= 6'd1;
            rmd_lat_left2     <= 6'd1;
            rmd_lat_above1    <= 6'd1;
        end else if (bup_node_latch) begin
            rmd_latched_pu_x  <= bup_node_x;
            rmd_latched_pu_y  <= bup_node_y;
            rmd_latched_ctu_x <= ctu_x;
            rmd_latched_ctu_y <= ctu_y;
            rmd_lat_left0     <= cu_left_intra_mode_w;
            rmd_lat_above0    <= cu_above_intra_mode_w;
            rmd_lat_left2     <= cu_left2_intra_mode_w;
            rmd_lat_above1    <= cu_above1_intra_mode_w;
        end else if (cu_valid) begin
            rmd_latched_pu_x  <= cu_x;
            rmd_latched_pu_y  <= cu_y;
            rmd_latched_ctu_x <= ctu_x;
            rmd_latched_ctu_y <= ctu_y;
            rmd_lat_left0     <= cu_left_intra_mode_w;
            rmd_lat_above0    <= cu_above_intra_mode_w;
            rmd_lat_left2     <= cu_left2_intra_mode_w;
            rmd_lat_above1    <= cu_above1_intra_mode_w;
        end
    end

    wire [5:0] rmd_eff_pu_x = rmd_latched_pu_x + (rmd_nxn_sub_active ? {3'd0, nxn_k[0], 2'd0} : 6'd0);
    wire [5:0] rmd_eff_pu_y = rmd_latched_pu_y + (rmd_nxn_sub_active ? {3'd0, nxn_k[1], 2'd0} : 6'd0);

    wire [7:0] rmd_top_idx_rel = (rmd_ref_idx >= 8'd1) ? (rmd_ref_idx - 8'd1) : 8'd0;
    wire [7:0] rmd_left_idx_rel = (rmd_ref_idx > rmd_ref_half_r) ? (rmd_ref_idx - rmd_ref_half_r - 8'd1) : 8'd0;

    wire [11:0] rmd_avail_pic_x = ({6'd0, rmd_latched_ctu_x, 6'd0}) + {6'd0, rmd_eff_pu_x};
    wire [11:0] rmd_avail_pic_y = ({6'd0, rmd_latched_ctu_y, 6'd0}) + {6'd0, rmd_eff_pu_y};

    wire rmd_top_right_avail = check_top_right_avail(rmd_eff_pu_x, rmd_eff_pu_y, rmd_N, rmd_avail_pic_x, rmd_latched_ctu_y);
    wire rmd_bottom_left_avail = check_bottom_left_avail(rmd_eff_pu_x, rmd_eff_pu_y, rmd_N, rmd_avail_pic_y, rmd_latched_ctu_x);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rmd_N_r                 <= 6'd32;
            rmd_last_x              <= 6'd63;
            rmd_last_y              <= 6'd63;
            rmd_ref_max_r           <= 8'd128;
            rmd_ref_half_r          <= 8'd64;
            rmd_top_right_avail_r   <= 1'b0;
            rmd_bottom_left_avail_r <= 1'b0;
        end else begin
            rmd_N_r                 <= rmd_N;
            rmd_last_x              <= last_intra_sample(active_w, rmd_latched_ctu_x);
            rmd_last_y              <= last_intra_sample(active_h, rmd_latched_ctu_y);
            rmd_ref_max_r           <= rmd_ref_max;
            rmd_ref_half_r          <= rmd_ref_half;
            rmd_top_right_avail_r   <= rmd_top_right_avail;
            rmd_bottom_left_avail_r <= rmd_bottom_left_avail;
        end
    end

    wire [6:0] rmd_top_col_unclamped = {1'b0, rmd_eff_pu_x} + {1'b0, rmd_top_idx_rel[5:0]};
    wire rmd_top_col_use_unclamped = (rmd_top_idx_rel < {2'b0, rmd_N_r}) || rmd_top_right_avail_r;
    wire [6:0] rmd_top_col_effective = rmd_top_col_use_unclamped ? rmd_top_col_unclamped : ({1'b0, rmd_eff_pu_x} + {1'b0, rmd_N_r} - 7'd1);
    wire [5:0] rmd_top_col_clamped = (rmd_top_col_effective <= {1'b0, rmd_last_x})
                                                ? rmd_top_col_effective[5:0] : rmd_last_x;

    wire [6:0] rmd_left_row_unclamped = {1'b0, rmd_eff_pu_y} + {1'b0, rmd_left_idx_rel[5:0]};
    wire rmd_left_row_use_unclamped = (rmd_left_idx_rel < {2'b0, rmd_N_r}) || rmd_bottom_left_avail_r;
    wire [6:0] rmd_left_row_effective = rmd_left_row_use_unclamped ? rmd_left_row_unclamped : ({1'b0, rmd_eff_pu_y} + {1'b0, rmd_N_r} - 7'd1);
    wire [5:0] rmd_left_row_clamped = (rmd_left_row_effective <= {1'b0, rmd_last_y})
                                                ? rmd_left_row_effective[5:0] : rmd_last_y;

    wire [11:0] rmd_abs_top_x_raw = {6'd0, rmd_latched_ctu_x, 6'd0} + {5'd0, rmd_top_col_effective};
    wire [11:0] rmd_abs_ref_top_x = (rmd_abs_top_x_raw < active_w) ? rmd_abs_top_x_raw : (active_w - 12'd1);
    wire [11:0] rmd_abs_ref_corner_x = {6'd0, rmd_latched_ctu_x, 6'd0} + {6'd0, rmd_eff_pu_x} - 12'd1;
    wire [11:0] rmd_abs_ctu_corner_x = {6'd0, rmd_latched_ctu_x, 6'd0} - 12'd1;

    // RMD scores a 32x32 subsampled grid in every color format.
    // Match the last source beat written to each 2x2 luma group.
    function automatic [C_PITCH_BITS-1:0] rmd_c_row;
        input [4:0] row;
        begin
            rmd_c_row = chroma_full_height ? {row,1'b1} : {1'b0,row};
        end
    endfunction
    wire [5:0] rmd_N_c = rmd_N_r >> 1;
    wire [4:0] rmd_latched_pu_x_c = rmd_eff_pu_x[5:1];
    wire [4:0] rmd_latched_pu_y_c = rmd_eff_pu_y[5:1];

    wire [5:0] rmd_top_idx_c_rel = (rmd_ref_idx >= 8'd1) ? (rmd_ref_idx[5:0] - 6'd1) : 6'd0;
    wire [5:0] rmd_left_idx_c_rel = (rmd_ref_idx > rmd_N_r) ? (rmd_ref_idx[5:0] - rmd_N_r - 6'd1) : 6'd0;

    wire [5:0] rmd_top_col_c_unclamped = {1'b0, rmd_latched_pu_x_c} + rmd_top_idx_c_rel;
    wire rmd_top_col_c_use_unclamped = (rmd_top_idx_c_rel < rmd_N_c) || rmd_top_right_avail_r;
    wire [5:0] rmd_top_col_c_effective = rmd_top_col_c_use_unclamped ? rmd_top_col_c_unclamped : ({1'b0, rmd_latched_pu_x_c} + rmd_N_c - 6'd1);
    wire [4:0] rmd_top_col_c_clamped = (rmd_top_col_c_effective <= {1'b0, rmd_last_x[5:1]})
                                                ? rmd_top_col_c_effective[4:0] : rmd_last_x[5:1];

    wire [5:0] rmd_left_row_c_unclamped = {1'b0, rmd_latched_pu_y_c} + rmd_left_idx_c_rel;
    wire rmd_left_row_c_use_unclamped = (rmd_left_idx_c_rel < rmd_N_c) || rmd_bottom_left_avail_r;
    wire [5:0] rmd_left_row_c_effective = rmd_left_row_c_use_unclamped ? rmd_left_row_c_unclamped : ({1'b0, rmd_latched_pu_y_c} + rmd_N_c - 6'd1);
    wire [4:0] rmd_left_row_c_clamped = (rmd_left_row_c_effective <= {1'b0, rmd_last_y[5:1]})
                                                ? rmd_left_row_c_effective[4:0] : rmd_last_y[5:1];

    wire [11:0] rmd_abs_top_x_c_raw = {7'd0, rmd_latched_ctu_x, 5'd0} + {6'd0, rmd_top_col_c_effective};
    wire [11:0] rmd_abs_ref_top_x_c = (rmd_abs_top_x_c_raw < (active_w >> 1)) ? rmd_abs_top_x_c_raw : ((active_w >> 1) - 12'd1);
    wire [11:0] rmd_abs_ref_corner_x_c = {7'd0, rmd_latched_ctu_x, 5'd0} + {7'd0, rmd_latched_pu_x_c} - 12'd1;
    wire [11:0] rmd_abs_ctu_corner_x_c = {7'd0, rmd_latched_ctu_x, 5'd0} - 12'd1;

    wire rmd_top_available    = (rmd_eff_pu_y > 0) || (!top_blocked[rmd_latched_ctu_y]);
    wire rmd_left_available   = (rmd_eff_pu_x > 0) || (!xheads[rmd_latched_ctu_x]);
    wire rmd_corner_available = rmd_top_available && rmd_left_available;
    wire rmd_any_available    = rmd_top_available || rmd_left_available;

    wire [PIXEL_WIDTH-1:0] rmd_first_left_sample =
        (!xheads[rmd_latched_ctu_x]) ? col_buf_y[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_eff_pu_y}] :
        mid_gray;

    wire [PIXEL_WIDTH-1:0] rmd_first_left_sample_u =
        (!xheads[rmd_latched_ctu_x]) ? col_buf_u[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_c_row(rmd_latched_pu_y_c)}] :
        mid_gray;

    wire [PIXEL_WIDTH-1:0] rmd_first_left_sample_v =
        (!xheads[rmd_latched_ctu_x]) ? col_buf_v[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_c_row(rmd_latched_pu_y_c)}] :
        mid_gray;

    wire [6:0] rmd_corner_idx_full = {rmd_latched_ctu_x - 6'd1, ~rmd_latched_ctu_y[0]};
    wire [CORNER_BITS-1:0] rmd_corner_raddr = rmd_corner_idx_full[CORNER_BITS-1:0];

    // For in-CTU references the RMD port reads all planes in parallel.
    // Top-row BRAM reads run in lockstep with u_rmd_local_{y,u,v}.
    reg [9:0]  rmd_chroma_addr;
    reg [LINE_Y_BITS_I-1:0] rmd_line_y_addr;
    reg [LINE_C_BITS_I-1:0] rmd_line_c_addr;
    reg        rmd_line_y_sel, rmd_line_c_sel;
    reg [PIXEL_WIDTH-1:0]  rmd_recon_val_wire;
    reg [PIXEL_WIDTH-1:0]  rmd_recon_val_u_wire;
    reg [PIXEL_WIDTH-1:0]  rmd_recon_val_v_wire;
    always @(*) begin : rmd_ref_decode_blk
        reg [11:0] first_top_y_addr, first_top_c_addr;
        first_top_y_addr     = {6'd0, rmd_latched_ctu_x, 6'd0} + {6'd0, rmd_eff_pu_x};
        first_top_c_addr     = {7'd0, rmd_latched_ctu_x, 5'd0} + {7'd0, rmd_latched_pu_x_c};
        rmd_recon_rd_addr    = 12'd0;
        rmd_chroma_addr      = 10'd0;
        rmd_line_y_addr      = {LINE_Y_BITS_I{1'b0}};
        rmd_line_c_addr      = {LINE_C_BITS_I{1'b0}};
        rmd_line_y_sel       = 1'b0;
        rmd_line_c_sel       = 1'b0;
        rmd_recon_rd_valid   = rmd_any_available;
        rmd_ref_src_is_recon = 1'b0;
        rmd_recon_val_wire   = mid_gray;
        rmd_recon_val_u_wire = mid_gray;
        rmd_recon_val_v_wire = mid_gray;
        if (rmd_ref_active) begin
            if (rmd_ref_idx == 8'd0) begin
                // Corner
                if (rmd_corner_available) begin
                    if (rmd_eff_pu_x > 0 && rmd_eff_pu_y > 0) begin
                        rmd_recon_rd_addr    = {rmd_eff_pu_y - 6'd1, rmd_eff_pu_x - 6'd1};
                        rmd_ref_src_is_recon = 1'b1;
                        rmd_chroma_addr = {rmd_latched_pu_y_c - 5'd1, rmd_latched_pu_x_c - 5'd1};
                    end else if (rmd_eff_pu_y > 0 && !xheads[rmd_latched_ctu_x]) begin
                        rmd_recon_val_wire   = col_buf_y[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_eff_pu_y - 6'd1}];
                        rmd_recon_val_u_wire = col_buf_u[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_c_row(rmd_latched_pu_y_c - 5'd1)}];
                        rmd_recon_val_v_wire = col_buf_v[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_c_row(rmd_latched_pu_y_c - 5'd1)}];
                    end else if (rmd_eff_pu_x > 0 && !top_blocked[rmd_latched_ctu_y]) begin
                        rmd_line_y_addr = rmd_abs_ref_corner_x[LINE_Y_BITS_I-1:0];
                        rmd_line_c_addr = rmd_abs_ref_corner_x_c[LINE_C_BITS_I-1:0];
                        rmd_line_y_sel  = 1'b1;
                        rmd_line_c_sel  = 1'b1;
                    end else if (!xheads[rmd_latched_ctu_x] && !top_blocked[rmd_latched_ctu_y]) begin
                        rmd_recon_val_wire   = ctu_corner_y_mem[rmd_corner_raddr];
                        rmd_recon_val_u_wire = ctu_corner_u_mem[rmd_corner_raddr];
                        rmd_recon_val_v_wire = ctu_corner_v_mem[rmd_corner_raddr];
                    end else begin
                        rmd_line_y_addr = rmd_abs_ctu_corner_x[LINE_Y_BITS_I-1:0];
                        rmd_line_c_addr = rmd_abs_ctu_corner_x_c[LINE_C_BITS_I-1:0];
                        rmd_line_y_sel  = 1'b1;
                        rmd_line_c_sel  = 1'b1;
                    end
                end else if (rmd_top_available) begin
                    if (rmd_eff_pu_y > 0) begin
                        rmd_recon_rd_addr    = {rmd_eff_pu_y - 6'd1, rmd_eff_pu_x};
                        rmd_chroma_addr      = {rmd_latched_pu_y_c - 5'd1, rmd_latched_pu_x_c};
                        rmd_ref_src_is_recon = 1'b1;
                    end else if (!top_blocked[rmd_latched_ctu_y]) begin
                        rmd_line_y_addr = first_top_y_addr[LINE_Y_BITS_I-1:0];
                        rmd_line_c_addr = first_top_c_addr[LINE_C_BITS_I-1:0];
                        rmd_line_y_sel  = 1'b1;
                        rmd_line_c_sel  = 1'b1;
                    end
                end else if (rmd_left_available) begin
                    if (rmd_eff_pu_x > 0) begin
                        rmd_recon_rd_addr    = {rmd_eff_pu_y, rmd_eff_pu_x - 6'd1};
                        rmd_chroma_addr      = {rmd_latched_pu_y_c, rmd_latched_pu_x_c - 5'd1};
                        rmd_ref_src_is_recon = 1'b1;
                    end
                    rmd_recon_val_wire   = rmd_first_left_sample;
                    rmd_recon_val_u_wire = rmd_first_left_sample_u;
                    rmd_recon_val_v_wire = rmd_first_left_sample_v;
                end else begin
                    rmd_recon_val_wire = mid_gray;
                    rmd_recon_val_u_wire = mid_gray;
                    rmd_recon_val_v_wire = mid_gray;
                end
            end else if (rmd_ref_idx <= rmd_ref_half_r) begin
                // Top row
                if (rmd_top_available) begin
                    if (rmd_eff_pu_y > 0) begin
                        rmd_recon_rd_addr    = {rmd_eff_pu_y - 6'd1, rmd_top_col_clamped};
                        rmd_ref_src_is_recon = 1'b1;
                        if (rmd_ref_idx <= rmd_N_r) begin
                            rmd_chroma_addr = {rmd_latched_pu_y_c - 5'd1, rmd_top_col_c_clamped};
                        end
                    end else if (!top_blocked[rmd_latched_ctu_y]) begin
                        rmd_line_y_addr = rmd_abs_ref_top_x[LINE_Y_BITS_I-1:0];
                        rmd_line_y_sel  = 1'b1;
                        if (rmd_ref_idx <= rmd_N_r) begin
                            rmd_line_c_addr = rmd_abs_ref_top_x_c[LINE_C_BITS_I-1:0];
                            rmd_line_c_sel  = 1'b1;
                        end
                    end
                end else if (rmd_left_available) begin
                    if (rmd_eff_pu_x > 0) begin
                        rmd_recon_rd_addr    = {rmd_eff_pu_y, rmd_eff_pu_x - 6'd1};
                        rmd_chroma_addr      = {rmd_latched_pu_y_c, rmd_latched_pu_x_c - 5'd1};
                        rmd_ref_src_is_recon = 1'b1;
                    end
                    rmd_recon_val_wire = rmd_first_left_sample;
                    if (rmd_ref_idx <= rmd_N_r) begin
                        rmd_recon_val_u_wire = rmd_first_left_sample_u;
                        rmd_recon_val_v_wire = rmd_first_left_sample_v;
                    end
                end else begin
                    rmd_recon_val_wire = mid_gray;
                    rmd_recon_val_u_wire = mid_gray;
                    rmd_recon_val_v_wire = mid_gray;
                end
            end else begin
                // Left column
                if (rmd_left_available) begin
                    if (rmd_eff_pu_x > 0) begin
                        rmd_recon_rd_addr    = {rmd_left_row_clamped, rmd_eff_pu_x - 6'd1};
                        rmd_ref_src_is_recon = 1'b1;
                        if (rmd_ref_idx <= (rmd_N_r << 1)) begin
                            rmd_chroma_addr = {rmd_left_row_c_clamped, rmd_latched_pu_x_c - 5'd1};
                        end
                    end else if (!xheads[rmd_latched_ctu_x]) begin
                        rmd_recon_val_wire = col_buf_y[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_left_row_clamped}];
                        if (rmd_ref_idx <= (rmd_N_r << 1)) begin
                            rmd_recon_val_u_wire = col_buf_u[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_c_row(rmd_left_row_c_clamped)}];
                            rmd_recon_val_v_wire = col_buf_v[{rmd_latched_ctu_x[1:0] - 2'd1,rmd_c_row(rmd_left_row_c_clamped)}];
                        end
                    end
                end else if (rmd_top_available) begin
                    if (rmd_eff_pu_y > 0) begin
                        rmd_recon_rd_addr    = {rmd_eff_pu_y - 6'd1, rmd_eff_pu_x};
                        rmd_chroma_addr      = {rmd_latched_pu_y_c - 5'd1, rmd_latched_pu_x_c};
                        rmd_ref_src_is_recon = 1'b1;
                    end else if (!top_blocked[rmd_latched_ctu_y]) begin
                        rmd_line_y_addr = first_top_y_addr[LINE_Y_BITS_I-1:0];
                        rmd_line_y_sel  = 1'b1;
                        if (rmd_ref_idx <= (rmd_N_r << 1)) begin
                            rmd_line_c_addr = first_top_c_addr[LINE_C_BITS_I-1:0];
                            rmd_line_c_sel  = 1'b1;
                        end
                    end
                end else begin
                    rmd_recon_val_wire = mid_gray;
                    rmd_recon_val_u_wire = mid_gray;
                    rmd_recon_val_v_wire = mid_gray;
                end
            end
        end
    end

    wire rmd_addr_in_cu   = (rmd_recon_rd_addr[11:9] == rmd_latched_pu_y[5:3]) &&
                            (rmd_recon_rd_addr[5:3]  == rmd_latched_pu_x[5:3]);
    wire rmd_use_orig_ref = rmd_ref_src_is_recon && (bup_active || (rmd_nxn_sub_active && rmd_addr_in_cu));

    assign rmd_ref_active_w    = rmd_ref_active;
    assign rmd_use_orig_ref_w  = rmd_use_orig_ref;
    assign rmd_recon_rd_addr_w = rmd_recon_rd_addr;

    // 4B.1 Intra 8x8 PART_NxN RMD sequencer + sequential MPM & HEVC Table 8-2 Chroma mapper
    localparam [2:0]
        NXN_IDLE       = 3'd0,
        NXN_WAIT_2NX2N = 3'd1,
        NXN_SUB_LAUNCH = 3'd2,
        NXN_SUB_WAIT   = 3'd3,
        NXN_DECIDE     = 3'd4;

    reg        nxn_use_latched_chroma;
    reg [31:0] nxn_2nx2n_cost;
    reg [5:0]  nxn_2nx2n_mode;
    reg [2:0]  nxn_2nx2n_chroma_pm;
    reg [5:0]  nxn_2nx2n_chroma_dir;
    reg [31:0] nxn_cost_sum;
    reg [5:0]  nxn_mode [0:3];
    reg        nxn_win_r;
    reg [31:0] nxn_out_cost_r;
    reg [5:0]  nxn_out_mode_r;
    reg [2:0]  nxn_out_chroma_pm_r;
    reg [5:0]  nxn_out_chroma_dir_r;
    reg        nxn_done_pulse;

    wire [5:0] nxn_sub_left  = (nxn_k == 2'd0) ? rmd_lat_left0  :
                               (nxn_k == 2'd1) ? nxn_mode[0]    :
                               (nxn_k == 2'd2) ? rmd_lat_left2  : nxn_mode[2];
    wire [5:0] nxn_sub_above = (nxn_k == 2'd0) ? rmd_lat_above0 :
                               (nxn_k == 2'd1) ? rmd_lat_above1 :
                               (nxn_k == 2'd2) ? nxn_mode[0]    : nxn_mode[1];
    wire [4:0] nxn_sub_ang_off = nxn_sub_left[4:0] - 5'd2;
    reg  [5:0] nxn_sub_mpm0, nxn_sub_mpm1, nxn_sub_mpm2;
    always @(*) begin
        if (nxn_sub_left == nxn_sub_above) begin
            if (nxn_sub_left > 6'd1) begin
                nxn_sub_mpm0 = nxn_sub_left;
                nxn_sub_mpm1 = 6'd2 + {1'b0, (nxn_sub_ang_off + 5'd31)};
                nxn_sub_mpm2 = 6'd2 + {1'b0, (nxn_sub_ang_off + 5'd1)};
            end else begin
                nxn_sub_mpm0 = 6'd0;
                nxn_sub_mpm1 = 6'd1;
                nxn_sub_mpm2 = 6'd26;
            end
        end else begin
            nxn_sub_mpm0 = nxn_sub_left;
            nxn_sub_mpm1 = nxn_sub_above;
            if (nxn_sub_left != 6'd0 && nxn_sub_above != 6'd0)
                nxn_sub_mpm2 = 6'd0;
            else if (nxn_sub_left != 6'd1 && nxn_sub_above != 6'd1)
                nxn_sub_mpm2 = 6'd1;
            else
                nxn_sub_mpm2 = 6'd26;
        end
    end

    wire [5:0] nxn_m0 = nxn_mode[0];
    reg  [2:0] nxn_chroma_pm_w;
    reg  [5:0] nxn_chroma_dir_w;
    always @(*) begin
        if (nxn_2nx2n_chroma_dir == nxn_m0) begin
            nxn_chroma_pm_w  = 3'd4;
            nxn_chroma_dir_w = nxn_m0;
        end else if (nxn_2nx2n_chroma_dir == 6'd0) begin
            nxn_chroma_pm_w  = 3'd0;
            nxn_chroma_dir_w = 6'd0;
        end else if (nxn_2nx2n_chroma_dir == 6'd26) begin
            nxn_chroma_pm_w  = 3'd1;
            nxn_chroma_dir_w = 6'd26;
        end else if (nxn_2nx2n_chroma_dir == 6'd10) begin
            nxn_chroma_pm_w  = 3'd2;
            nxn_chroma_dir_w = 6'd10;
        end else if (nxn_2nx2n_chroma_dir == 6'd1) begin
            nxn_chroma_pm_w  = 3'd3;
            nxn_chroma_dir_w = 6'd1;
        end else if ((nxn_2nx2n_chroma_dir == 6'd34) &&
                     ((nxn_m0 == 6'd0) || (nxn_m0 == 6'd26) || (nxn_m0 == 6'd10) || (nxn_m0 == 6'd1))) begin
            nxn_chroma_pm_w  = (nxn_m0 == 6'd0)  ? 3'd0 :
                               (nxn_m0 == 6'd26) ? 3'd1 :
                               (nxn_m0 == 6'd10) ? 3'd2 : 3'd3;
            nxn_chroma_dir_w = 6'd34;
        end else begin
            nxn_chroma_pm_w  = 3'd4;
            nxn_chroma_dir_w = nxn_m0;
        end
    end

    wire [32:0] nxn_sum_next_w = {1'b0, nxn_cost_sum} + {1'b0, rmd_best_cost};
    wire [32:0] nxn_total_w    = {1'b0, nxn_cost_sum} + {22'd0, md_lambda_motion_q8[17:7]};
    wire [31:0] nxn_total_sat  = nxn_total_w[32] ? 32'hFFFF0000 :
                                 (nxn_total_w[31:0] >= 32'hFFFF0000) ? 32'hFFFF0000 : nxn_total_w[31:0];
    wire        nxn_win_w      = (nxn_total_sat < nxn_2nx2n_cost);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            nxn_state              <= NXN_IDLE;
            nxn_k                  <= 2'd0;
            nxn_use_latched_chroma <= 1'b0;
            nxn_2nx2n_cost         <= 32'hFFFFFFFF;
            nxn_2nx2n_mode         <= 6'd0;
            nxn_2nx2n_chroma_pm    <= 3'd4;
            nxn_2nx2n_chroma_dir   <= 6'd0;
            nxn_cost_sum           <= 32'd0;
            nxn_mode[0]            <= 6'd0;
            nxn_mode[1]            <= 6'd0;
            nxn_mode[2]            <= 6'd0;
            nxn_mode[3]            <= 6'd0;
            nxn_win_r              <= 1'b0;
            nxn_out_cost_r         <= 32'd0;
            nxn_out_mode_r         <= 6'd0;
            nxn_out_chroma_pm_r    <= 3'd4;
            nxn_out_chroma_dir_r   <= 6'd0;
            nxn_done_pulse         <= 1'b0;
            rmd_sub_start          <= 1'b0;
        end else if (ctu_frame_start) begin
            nxn_state              <= NXN_IDLE;
            nxn_k                  <= 2'd0;
            nxn_use_latched_chroma <= 1'b0;
            nxn_win_r              <= 1'b0;
            nxn_done_pulse         <= 1'b0;
            rmd_sub_start          <= 1'b0;
        end else begin
            nxn_done_pulse <= 1'b0;
            rmd_sub_start  <= 1'b0;
            case (nxn_state)
                NXN_IDLE: begin
                    if (!bup_active && eval_intra_start) begin
                        if (eff_intra_nxn_en && (rmd_pu_size_log2 == 3'd3)) begin
                            nxn_use_latched_chroma <= 1'b1;
                            nxn_win_r              <= 1'b0;
                            nxn_state              <= NXN_WAIT_2NX2N;
                        end else begin
                            nxn_use_latched_chroma <= 1'b0;
                            nxn_win_r              <= 1'b0;
                        end
                    end
                end
                NXN_WAIT_2NX2N: begin
                    if (rmd_done) begin
                        nxn_2nx2n_cost       <= rmd_best_cost;
                        nxn_2nx2n_mode       <= rmd_best_mode;
                        nxn_2nx2n_chroma_pm  <= rmd_best_chroma_pred_mode;
                        nxn_2nx2n_chroma_dir <= rmd_best_chroma_dir;
                        nxn_k                <= 2'd0;
                        nxn_cost_sum         <= 32'd0;
                        nxn_state            <= NXN_SUB_LAUNCH;
                    end
                end
                NXN_SUB_LAUNCH: begin
                    rmd_sub_start <= 1'b1;
                    nxn_state     <= NXN_SUB_WAIT;
                end
                NXN_SUB_WAIT: begin
                    if (rmd_done) begin
                        nxn_mode[nxn_k] <= rmd_best_mode;
                        nxn_cost_sum    <= nxn_sum_next_w[32] ? 32'hFFFF0000 : nxn_sum_next_w[31:0];
                        if (nxn_k < 2'd3) begin
                            nxn_k     <= nxn_k + 2'd1;
                            nxn_state <= NXN_SUB_LAUNCH;
                        end else begin
                            nxn_state <= NXN_DECIDE;
                        end
                    end
                end
                NXN_DECIDE: begin
                    nxn_win_r            <= nxn_win_w;
                    nxn_out_cost_r       <= nxn_win_w ? nxn_total_sat : nxn_2nx2n_cost;
                    nxn_out_mode_r       <= nxn_win_w ? nxn_mode[0]   : nxn_2nx2n_mode;
                    nxn_out_chroma_pm_r  <= nxn_win_w ? nxn_chroma_pm_w  : nxn_2nx2n_chroma_pm;
                    nxn_out_chroma_dir_r <= nxn_win_w ? nxn_chroma_dir_w : nxn_2nx2n_chroma_dir;
                    nxn_done_pulse       <= 1'b1;
                    nxn_state            <= NXN_IDLE;
                end
                default: nxn_state <= NXN_IDLE;
            endcase
        end
    end

    assign md_intra_cost_valid      = (!bup_active && (nxn_state == NXN_IDLE)) ? (nxn_done_pulse || (rmd_done && !nxn_use_latched_chroma)) : 1'b0;
    assign md_intra_rd_cost         = nxn_use_latched_chroma ? nxn_out_cost_r : rmd_best_cost;
    assign md_intra_best_mode       = nxn_use_latched_chroma ? nxn_out_mode_r : rmd_best_mode;
    assign rmd_eff_is_nxn           = nxn_use_latched_chroma && nxn_win_r;
    assign rmd_eff_intra_modes_nxn  = {nxn_mode[3], nxn_mode[2], nxn_mode[1], nxn_mode[0]};
    // For 4:4:4 NxN, code derived mode for each PU and use its own luma direction.
    assign rmd_eff_chroma_pred_mode = (chroma_444 && rmd_eff_is_nxn) ? 3'd4 :
                                      nxn_use_latched_chroma ? nxn_out_chroma_pm_r  : rmd_best_chroma_pred_mode;
    assign rmd_eff_chroma_dir       = nxn_use_latched_chroma ? nxn_out_chroma_dir_r : rmd_best_chroma_dir;

    // Pipeline for RMD ref samples (1-cycle SRAM latency)
    reg [PIXEL_WIDTH-1:0] rmd_recon_u_ram_q, rmd_recon_v_ram_q;
    wire [PIXEL_WIDTH-1:0] rmd_local_y_q, rmd_local_u_q, rmd_local_v_q;
    ctu_sample_ram #(12, PIXEL_WIDTH) u_rmd_local_y(clk,ctu_y_we,ctu_y_wa,ctu_y_wd,rmd_recon_rd_addr,rmd_local_y_q);
    wire [C_ADDR_BITS-1:0] rmd_local_c_addr = ctu_chroma_addr(
        chroma_full_height ? {rmd_chroma_addr[9:5],1'b1} : {1'b0,rmd_chroma_addr[9:5]},
        chroma_444 ? {rmd_chroma_addr[4:0],1'b1} : {1'b0,rmd_chroma_addr[4:0]});
    wire [LINE_C_BITS_I-1:0] rmd_line_c_native = chroma_444 ?
        {rmd_line_c_addr[LINE_C_BITS_I-2:0],1'b1} : rmd_line_c_addr;
    ctu_sample_ram #(C_ADDR_BITS, PIXEL_WIDTH) u_rmd_local_u(clk,ctu_u_we,ctu_c_wa,ctu_c_wd,rmd_local_c_addr,rmd_local_u_q);
    ctu_sample_ram #(C_ADDR_BITS, PIXEL_WIDTH) u_rmd_local_v(clk,ctu_v_we,ctu_c_wa,ctu_c_wd,rmd_local_c_addr,rmd_local_v_q);
    reg rmd_local_q, rmd_local_chroma_q;
    wire [PIXEL_WIDTH-1:0] rmd_line_y_q, rmd_line_u_q, rmd_line_v_q;
    ctu_sample_ram #(LINE_Y_BITS_I, PIXEL_WIDTH) u_line_buf_y_rmd(clk, lb_y_we, lb_y_wa, lb_wd, rmd_line_y_addr, rmd_line_y_q);
    ctu_sample_ram #(LINE_C_BITS_I, PIXEL_WIDTH) u_line_buf_u_rmd(clk, lb_u_we, lb_c_wa, lb_wd, rmd_line_c_native, rmd_line_u_q);
    ctu_sample_ram #(LINE_C_BITS_I, PIXEL_WIDTH) u_line_buf_v_rmd(clk, lb_v_we, lb_c_wa, lb_wd, rmd_line_c_native, rmd_line_v_q);
    reg       rmd_line_y_sel_q, rmd_line_c_sel_q;
    wire rmd_chroma_tap = rmd_ref_idx <= rmd_ref_half_r ?
                          rmd_ref_idx <= rmd_N_r : rmd_ref_idx <= (rmd_N_r << 1);
    always @(posedge clk) begin
        rmd_local_q        <= rmd_ref_src_is_recon;
        rmd_local_chroma_q <= rmd_ref_src_is_recon && rmd_chroma_tap;
        rmd_line_y_sel_q   <= rmd_line_y_sel;
        rmd_line_c_sel_q   <= rmd_line_c_sel;
    end
    always @(posedge clk) begin
        rmd_recon_ram_q       <= rmd_recon_val_wire;
        rmd_recon_u_ram_q     <= rmd_recon_val_u_wire;
        rmd_recon_v_ram_q     <= rmd_recon_val_v_wire;
        rmd_recon_rd_valid_q  <= rmd_recon_rd_valid;
        rmd_ref_active_q      <= rmd_ref_active;
        rmd_ref_idx_q         <= rmd_ref_idx;
        rmd_ref_last_q        <= (rmd_ref_idx == rmd_ref_max_r);
        rmd_use_orig_ref_q    <= rmd_use_orig_ref;
    end

    wire [PIXEL_WIDTH-1:0] rmd_ref_sample   = !rmd_recon_rd_valid_q ? mid_gray : rmd_use_orig_ref_q ?
                                  rmd_orig_data : rmd_local_q ? rmd_local_y_q : rmd_line_y_sel_q ? rmd_line_y_q : rmd_recon_ram_q;
    wire [PIXEL_WIDTH-1:0] rmd_ref_sample_u = !rmd_recon_rd_valid_q ? mid_gray :
                                  rmd_local_chroma_q ? rmd_local_u_q : rmd_line_c_sel_q ? rmd_line_u_q : rmd_recon_u_ram_q;
    wire [PIXEL_WIDTH-1:0] rmd_ref_sample_v = !rmd_recon_rd_valid_q ? mid_gray :
                                  rmd_local_chroma_q ? rmd_local_v_q : rmd_line_c_sel_q ? rmd_line_v_q : rmd_recon_v_ram_q;

    // Intra RMD instance (uses its own ref feeding, not TU ref feeding)
    intra_rmd #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_intra_rmd (
        .depth_code(depth_code),
        .clk                   (clk),
        .rst_n                 (rst_n),
        .start                 (eval_intra_start || rmd_sub_start || bup_rmd_start),
        .pu_x                  (rmd_eff_pu_x),
        .pu_y                  (rmd_eff_pu_y),
        .pu_size_log2          (rmd_eff_size_log2),
        .orig_rd_addr          (rmd_orig_rd_addr),
        .rmd_active            (),
        .orig_rd_data          (rmd_orig_data),
        .orig_c_rd_addr        (rmd_orig_c_rd_addr),
        .orig_u_rd_data        (rmd_orig_u_data_q),
        .orig_v_rd_data        (rmd_orig_v_data_q),
        .ref_valid             (rmd_ref_active_q),
        .ref_sample            (rmd_ref_sample),
        .ref_idx               (rmd_ref_idx_q),
        .ref_last              (rmd_ref_last_q),
        .ref_sample_u          (rmd_ref_sample_u),
        .ref_sample_v          (rmd_ref_sample_v),
        .mpm_cand0             (rmd_nxn_sub_active ? nxn_sub_mpm0 : cu_mpm_cand0),
        .mpm_cand1             (rmd_nxn_sub_active ? nxn_sub_mpm1 : cu_mpm_cand1),
        .mpm_cand2             (rmd_nxn_sub_active ? nxn_sub_mpm2 : cu_mpm_cand2),
        .lambda_motion_q8      (md_lambda_motion_q8),
        .cfg_full_35_en        (!eff_rt_fast_mode && !bup_active),
        .skip_chroma           (monochrome || rmd_nxn_sub_active || bup_active),
        .rmd_done              (rmd_done),
        .best_mode             (rmd_best_mode),
        .best_cost             (rmd_best_cost),
        .best_chroma_pred_mode (rmd_best_chroma_pred_mode),
        .best_chroma_dir       (rmd_best_chroma_dir)
    );

    //-------------------------------------------------------------------------
    // Inter Prediction Modules
    //-------------------------------------------------------------------------
    // TZ Search expects integer-pel MVP
    wire signed [11:0] mvp_x_shr = mvp_x_qp >>> 2;
    wire signed [11:0] mvp_y_shr = mvp_y_qp >>> 2;
    wire signed [9:0]  mvp_x     = mvp_x_shr[9:0];
    wire signed [9:0]  mvp_y     = mvp_y_shr[9:0];
    

    // MC uses quarter-pel units (12-bit signed, matching inter_pred_top MV_QP_W=12)
    wire signed [11:0] mc_mv_x_qp = md_best_inter_mv_x;
    wire signed [11:0] mc_mv_y_qp = md_best_inter_mv_y;

    
    // AXI read channels for Inter Pred (to Arbiter)
    wire         ip_arvalid;
    wire         ip_arready;
    wire [32:0]  ip_araddr;
    wire [7:0]   ip_arlen;
    wire [2:0]   ip_arsize;
    wire [1:0]   ip_arburst;
    wire         ip_rvalid;
    wire         ip_rready;
    wire [255:0] ip_rdata;
    wire         ip_rlast;


    wire [4*PIXEL_WIDTH-1:0] mc_pred_cb_flat;
    wire [4*PIXEL_WIDTH-1:0] mc_pred_cr_flat;

    inter_pred_top #(
        .PIXEL_WIDTH(PIXEL_WIDTH),
        .FRAME_W_Y(FRAME_WIDTH),
        .FRAME_H_Y(FRAME_HEIGHT),
        .FRAME_W_C(FRAME_WIDTH / 2),
        .FRAME_H_C(FRAME_HEIGHT / 2),
        .COST_W   (22)
    ) u_inter_pred (
        .depth_code(depth_code),
        .clk              (clk),
        .rst_n            (rst_n),
        .cache_invalidate (gop_frame_start || (alloc_valid && alloc_ready)),
        // Reference lists, weighted prediction and merge candidates
        .two_refs         (two_refs),
        .alt0             (alt0),
        .alt1             (alt1),
        .wp_active        (wp_active),
        .wp_luma          (wp_luma_table),
        .slot_alt0        (ref_l0[5:3]),
        .slot_alt1        (ref_l1[5:3]),
        .merge_ref0       (merge_ref_l0_s2_flat),
        .merge_ref1       (merge_ref_l1_s2_flat),
        .best_refs        (search_refs),
        .ref_slot_in      (ref_l0[2:0]),   // DPB slot for ref frame L0[0]
        .ref_slot_l1      (ref_l1[2:0]),   // DPB slot for ref frame L1[0]
        .inter_pred_idc   (ctu_slice_type == 2'd0 ? 2'd2 : 2'd0), // B-slice: Bi-prediction
        .search_start     (bup_inter_start || ((spu_state == SPU_IDLE) && !bup_active && eval_inter_start) || (spu_state == SPU_PU_LAUNCH)),
        .search_ready     (),
        .cu_orig_flat     ({(16*PIXEL_WIDTH){1'b0}}),
        .cu_x             (bup_active ? (({6'd0, ctu_x} << 6) + {6'd0, bup_node_x}) : (spu_active ? (({6'd0, spu_ctu_x_r} << 6) + {6'd0, spu_cu_x_r + {spu_bx_off, 2'b00}}) : (({6'd0, rmd_latched_ctu_x} << 6) + {6'd0, rmd_latched_pu_x}))),
        .cu_y             (bup_active ? (({6'd0, ctu_y} << 6) + {6'd0, bup_node_y}) : (spu_active ? (({6'd0, spu_ctu_y_r} << 6) + {6'd0, spu_cu_y_r + {spu_by_off, 2'b00}}) : (({6'd0, rmd_latched_ctu_y} << 6) + {6'd0, rmd_latched_pu_y}))),
        .mvp_x            (mvp_x),
        .mvp_y            (mvp_y),
        .search_done      (search_done),
        .best_mv_x        (search_best_mv_x_raw),
        .best_mv_y        (search_best_mv_y_raw),
        .best_sad         (search_best_sad),
        .best_inter_dir   (search_best_inter_dir),
        .best_mv_l1_x     (search_best_mv_l1_x_raw),
        .best_mv_l1_y     (search_best_mv_l1_y_raw),
        .best_mvp_flag_l0 (search_best_mvp_flag_l0),
        .best_mvp_flag_l1 (search_best_mvp_flag_l1),

        .cu_size_log2     (bup_active ? bup_node_l2 : (spu_active ? spu_cu_l2_r : (rmd_pu_is_64 ? 3'd6 : rmd_pu_size_log2))),
        .mvp_x_qp         (mvp_x_qp),
        .mvp_y_qp         (mvp_y_qp),
        .lambda_motion_q8 (search_lambda_motion_q8),
        .rt_fast_mode     (eff_rt_fast_mode || (bup_active && bup_inter_fast)),
        .orig_me_rd_addr  (me_orig_rd_addr),
        .orig_me_rd_data  (me_orig_rd_data),
        .slice_is_b       (ctu_slice_type == SLICE_B),
        .mvd_l1_zero_flag (eff_mvd_l1_zero),
        .amvp_l0_c0_x     (mvp_x_qp),
        .amvp_l0_c0_y     (mvp_y_qp),
        .amvp_l0_c1_x     (mvp_x_qp_c1),
        .amvp_l0_c1_y     (mvp_y_qp_c1),
        .amvp_l1_c0_x     (mvp_l1_x_qp_c0),
        .amvp_l1_c0_y     (mvp_l1_y_qp_c0),
        .amvp_l1_c1_x          (mvp_l1_x_qp_c1),
        .amvp_l1_c1_y          (mvp_l1_y_qp_c1),
        .merge_valid_s2_in     (merge_valid_s2_bus),
        .merge_dir_s2_flat     (merge_dir_s2_flat),
        .merge_mv_l0_x_s2_flat (merge_mv_l0_x_s2_flat),
        .merge_mv_l0_y_s2_flat (merge_mv_l0_y_s2_flat),
        .merge_mv_l1_x_s2_flat (merge_mv_l1_x_s2_flat),
        .merge_mv_l1_y_s2_flat (merge_mv_l1_y_s2_flat),
        .best_merge_valid      (search_best_merge_valid),
        .best_merge_idx        (search_best_merge_idx),
        .best_merge_sad        (search_best_merge_sad),
        .pu_rect_en            (!bup_active && spu_active),
        .pu_grid_w             (spu_grid_w),
        .pu_grid_h             (spu_grid_h),
        .pu_stride_8           (spu_cu_l2_r == 3'd5),
        .two_versions          (ibc_enabled),
        .pu_bipred_restricted  (!bup_active && spu_active && (spu_cu_l2_r == 3'd3)),
        .best_amvp_cost        (search_best_amvp_cost),
        .best_merge_cost       (search_best_merge_cost),
        .merge_only_en         (bup_active && bup_inter_merge_only),
        .tz_only_en            (bup_active && !bup_inter_merge_only && (bup_node_l2 != 3'd6)),
        .mrg_cand_sad_flat     (inter_mrg_cand_sad_flat),
        
        .mc_start         (1'b0), // Pillar 1 TDP u_mc_window_fetch handles TU prediction; keep u_mc_unit idle at top level
        .mc_ready         (),
        .mc_mv_x          (mc_mv_x_qp),
        .mc_mv_y          (mc_mv_y_qp),
        .mc_mv_l1_x       (mc_mv_x_qp),
        .mc_mv_l1_y       (mc_mv_y_qp),
        .mc_done          (mc_done),
        .mc_pred_y_flat   (mc_pred_y_flat),
        .mc_pred_cb_flat  (mc_pred_cb_flat),
        .mc_pred_cr_flat  (mc_pred_cr_flat),
        
        .axi_arvalid      (ip_arvalid),
        .axi_arready      (ip_arready),
        .axi_araddr       (ip_araddr),
        .axi_arlen        (ip_arlen),
        .axi_arsize       (ip_arsize),
        .axi_arburst      (ip_arburst),
        .axi_rvalid       (ip_rvalid),
        .axi_rready       (ip_rready),
        .axi_rdata        (ip_rdata),
        .axi_rlast        (ip_rlast),
        .active_frame_w   (active_w),
        .active_frame_h   (active_h),
        .active_cb_off    (active_cb_off),
        .active_cr_off    (active_cr_off),
        .active_slot_stride(active_slot_stride)
    );
    // =========================================================================
    // Reference Frame Store (DPB) for Inter Prediction
    // DDR is the only reconstructed-picture store.
    wire        filter_out_valid;
    wire        filter_out_ready;
    wire [PIXEL_WIDTH-1:0]  filter_out_pixel;
    wire [1:0]  filter_out_comp;
    wire [11:0] filter_out_x;
    wire [11:0] filter_out_y;

    wire [11:0] mc_rd_addr_a, mc_rd_addr_b;
    // Reference slot index from GOP controller (declared before DPB BRAM read ports)


    // Single-window 1-pass (uni / identical bi-pred) vs 2-pass (distinct L0+L1 bi-pred) MC control
    // Sub-PU straddling TUs (sequential PU0 -> PU1 rectangular windows)
    reg mc_pu_sel;
    wire [1:0] mc_refs = mc_pu_sel ? latched_cu_pu1_refs : latched_cu_refs;
    wire [2:0] ref_slot_0 = ref_l0[mc_refs[0]*3 +: 3];
    wire [2:0] ref_slot_1 = ref_l1[mc_refs[1]*3 +: 3];
    reg mc_sub_rect_en;
    reg mc_has_sub1_pending;
    reg [5:0] mc_sub_off_x, mc_sub_off_y, mc_sub_win_w, mc_sub_win_h;
    reg [5:0] mc_sub1_off_x, mc_sub1_off_y, mc_sub1_win_w, mc_sub1_win_h;

    wire [1:0]         mc_cur_dir     = mc_pu_sel ? latched_cu_pu1_inter_dir : latched_cu_inter_dir;
    wire signed [11:0] mc_cur_mv_x    = mc_pu_sel ? latched_cu_pu1_mv_x      : latched_cu_mv_x;
    wire signed [11:0] mc_cur_mv_y    = mc_pu_sel ? latched_cu_pu1_mv_y      : latched_cu_mv_y;
    wire signed [11:0] mc_cur_mv_l1_x = mc_pu_sel ? latched_cu_pu1_mv_l1_x   : latched_cu_mv_l1_x;
    wire signed [11:0] mc_cur_mv_l1_y = mc_pu_sel ? latched_cu_pu1_mv_l1_y   : latched_cu_mv_l1_y;

    wire mc_bi_same_pass = !wp_active && (mc_cur_dir == 2'd2) && (ref_slot_0 == ref_slot_1) &&
                           (mc_cur_mv_x == mc_cur_mv_l1_x) && (mc_cur_mv_y == mc_cur_mv_l1_y);
    wire mc_needs_two_pass = (mc_cur_dir == 2'd2) && !mc_bi_same_pass;
    reg  mc_pass;
    wire mc_use_l1 = (mc_cur_dir == 2'd1) || (mc_needs_two_pass && mc_pass);
    wire [2:0] mc_active_slot = mc_use_l1 ? ref_slot_1 : ref_slot_0;
    wire signed [11:0] mc_active_mv_x = mc_use_l1 ? mc_cur_mv_l1_x : mc_cur_mv_x;
    wire signed [11:0] mc_active_mv_y = mc_use_l1 ? mc_cur_mv_l1_y : mc_cur_mv_y;
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg signed [15:0] mc_bi_l0_ram [0:1023];
    reg signed [15:0] mc_bi_l0_q;

    function automatic [PIXEL_WIDTH-1:0] clip_sample;
        input signed [24:0] v;
        begin
            if (v < 25'sd0) clip_sample = 10'd0;
            else if (v > $signed({1'b0, max_pel})) clip_sample = max_pel;
            else clip_sample = v[PIXEL_WIDTH-1:0];
        end
    endfunction

    // Motion vector components in integer units and fractional phases (selected by mc_pass)
    wire signed [11:0] mv_x_int = $signed(mc_active_mv_x) >>> 2;
    wire signed [11:0] mv_y_int = $signed(mc_active_mv_y) >>> 2;
    wire [1:0] luma_frac_x = mc_active_mv_x[1:0];
    wire [1:0] luma_frac_y = mc_active_mv_y[1:0];

    // A subsampled axis has eighth-sample phases. On a full-size axis
    // use the quarter-sample displacement and even four-tap filter phases.
    wire signed [11:0] mv_xc_int = chroma_444 ? mv_x_int : ($signed(mc_active_mv_x) >>> 3);
    wire signed [11:0] mv_yc_int = chroma_full_height ? mv_y_int : ($signed(mc_active_mv_y) >>> 3);
    wire [2:0] chroma_frac_x = chroma_444 ? {luma_frac_x,1'b0} : mc_active_mv_x[2:0];
    wire [2:0] chroma_frac_y = chroma_full_height ? {luma_frac_y,1'b0} : mc_active_mv_y[2:0];

    wire [11:0] tu_abs_origin_x  = {latched_cu_ctu_x, 6'd0} + {6'd0, reg_tu_x}      + {6'd0, mc_sub_off_x};
    wire [11:0] tu_abs_origin_y  = {latched_cu_ctu_y, 6'd0} + {6'd0, reg_tu_y}      + {6'd0, mc_sub_off_y};
    wire [11:0] tu_abs_origin_cx = chroma_444 ? tu_abs_origin_x : {1'b0, latched_cu_ctu_x, 5'd0} + {7'd0, reg_tu_x[4:0]} + {6'd0, mc_sub_off_x};
    wire [11:0] tu_abs_origin_cy = chroma_full_height ? tu_abs_origin_y : {1'b0, latched_cu_ctu_y, 5'd0} + {7'd0, reg_tu_y[4:0]} + {6'd0, mc_sub_off_y};

    wire signed [12:0] luma_base_x   = $signed({1'b0, tu_abs_origin_x})  + mv_x_int;
    wire signed [12:0] luma_base_y   = $signed({1'b0, tu_abs_origin_y})  + mv_y_int;
    wire signed [12:0] chroma_base_x = $signed({1'b0, tu_abs_origin_cx}) + mv_xc_int;
    wire signed [12:0] chroma_base_y = $signed({1'b0, tu_abs_origin_cy}) + mv_yc_int;

    wire signed [12:0] mc_base_x = (reg_tu_comp == 2'd0) ? luma_base_x : chroma_base_x;
    wire signed [12:0] mc_base_y = (reg_tu_comp == 2'd0) ? luma_base_y : chroma_base_y;

    // Trigger mc_window_fetch on inter TU accept (registered base/frac prep stage cuts 180 MHz MV path)
    reg               mc_fetch_prep;
    reg               mc_fetch_start;
    reg signed [12:0] mc_base_x_r, mc_base_y_r;
    reg [2:0]         mc_frac_x_r, mc_frac_y_r;
    // Read exactly the TU rectangle plus interpolation halo from frame_store.
    // Edge replication is done by the DDR reader. Local strides are 64 / 32.
    wire mc_window_busy;
    wire [PIXEL_WIDTH-1:0] fs_sample;
    wire fs_sample_valid, fs_sample_last, fs_req_ready;
    wire hash_req, frame_committed;
    wire [11:0] hash_x, hash_y_pos;
    wire [6:0] hash_count;
    wire [1:0] hash_comp;
    wire [6:0] fetch_side = 7'd1 << reg_tu_size_log2;
    wire [6:0] fetch_pad = reg_tu_comp==0 ? 7'd7 : 7'd3;
    wire [6:0] fetch_w = (mc_sub_rect_en ? {1'b0,mc_sub_win_w} : fetch_side) + fetch_pad;
    wire [6:0] fetch_h = (mc_sub_rect_en ? {1'b0,mc_sub_win_h} : fetch_side) + fetch_pad;
    wire signed [12:0] halo = reg_tu_comp==0 ? 13'sd3 : 13'sd1;
    reg mc_req, mc_filling, mc_run;
    reg [5:0] fill_x, fill_y;
    wire [11:0] fill_addr = (EXTENDED_PROFILE_EN || reg_tu_comp==0) ? {fill_y,fill_x} : {1'b0,fill_y,fill_x[4:0]};
    (* ram_style="block" *) reg [PIXEL_WIDTH-1:0] mc_pixels [0:2559];
    reg [PIXEL_WIDTH-1:0] mc_rd_data_a, mc_rd_data_b;
    always @(posedge clk) begin
        if (mc_filling && fs_sample_valid) mc_pixels[fill_addr] <= fs_sample;
        else mc_rd_data_a <= mc_pixels[mc_rd_addr_a];
        mc_rd_data_b <= mc_pixels[mc_rd_addr_b];
    end
    wire mc_fetch_busy = mc_window_busy || mc_run || mc_req || mc_filling;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mc_req<=0; mc_filling<=0; mc_run<=0; fill_x<=0; fill_y<=0;
        end else begin
            mc_run <= 0;
            if (mc_fetch_start) mc_req<=1;
            if (mc_req && fs_req_ready && !pic_hash_active) begin
                mc_req<=0; mc_filling<=1; fill_x<=0; fill_y<=0;
            end
            if (mc_filling && fs_sample_valid) begin
                if (fs_sample_last) begin mc_filling<=0; mc_run<=1; end
                if (fill_x==fetch_w-1) begin fill_x<=0; fill_y<=fill_y+1'b1; end
                else fill_x<=fill_x+1'b1;
            end
        end
    end
    wire [2:0]  mc_frac_x = (reg_tu_comp == 2'd0) ? {1'b0, luma_frac_x} : chroma_frac_x;
    wire [2:0]  mc_frac_y = (reg_tu_comp == 2'd0) ? {1'b0, luma_frac_y} : chroma_frac_y;

    // Sliding-column window DPB fetch engine
    wire         win_valid;
    wire [64*PIXEL_WIDTH-1:0] win_flat;
    wire [5:0]   win_x;
    wire [5:0]   win_y;
    wire         win_last;

    mc_window_fetch #(
        .PW       (PIXEL_WIDTH),
        .FRAME_W_Y(64), .FRAME_H_Y(64), .ADDR_W(12),
        .FRAME_W_C(EXTENDED_PROFILE_EN ? 64 : 32),
        .FRAME_H_C(EXTENDED_PROFILE_EN ? 64 : 32)
    ) u_mc_window_fetch (
        .clk         (clk),
        .rst_n       (rst_n),
        .start       (mc_run),
        .comp        (reg_tu_comp),
        .tu_size_log2(reg_tu_size_log2),
        .rect_en     (mc_sub_rect_en),
        .win_w       (mc_sub_win_w),
        .win_h       (mc_sub_win_h),
        .base_x      (halo),
        .base_y      (halo),
        .frac_x      (mc_frac_x_r),
        .frac_y      (mc_frac_y_r),
        .rd_hold     (1'b0),
        .rd_addr_a   (mc_rd_addr_a),
        .rd_addr_b   (mc_rd_addr_b),
        .rd_data_a   (mc_rd_data_a),
        .rd_data_b   (mc_rd_data_b),
        .win_valid   (win_valid),
        .win_flat    (win_flat),
        .win_x       (win_x),
        .win_y       (win_y),
        .win_last    (win_last),
        .busy        (mc_window_busy)
    );

    // Single Shared Sub-pel Interpolation Core (time-shared between Pass 0 L0 & Pass 1 L1)
    wire               subpel_valid_l0;
    wire signed [15:0] interm_val_l0;

    subpel_interpolation_core #(
        .PIXEL_WIDTH (PIXEL_WIDTH),
        .INTERM_WIDTH(16)
    ) u_subpel_core_l0 (
        .depth_code(depth_code),
        .clk            (clk),
        .rst_n          (rst_n),
        .valid_in       (win_valid),
        .is_chroma      (reg_tu_comp != 2'd0),
        .frac_x         (mc_frac_x_r),
        .frac_y         (mc_frac_y_r),
        .win_luma_flat  (win_flat),
        .win_chroma_flat(win_flat[16*PIXEL_WIDTH-1:0]),
        .valid_out      (subpel_valid_l0),
        .interm_val     (interm_val_l0)
    );

    reg [5:0] win_x_s1, win_x_s2;
    reg [5:0] win_y_s1, win_y_s2;
    reg       win_last_s1, win_last_s2;
    reg       win_valid_s1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            win_valid_s1 <= 1'b0;
            win_last_s1  <= 1'b0;
            win_last_s2  <= 1'b0;
            win_x_s1     <= 6'd0;
            win_x_s2     <= 6'd0;
            win_y_s1     <= 6'd0;
            win_y_s2     <= 6'd0;
        end else begin
            win_valid_s1 <= win_valid;
            win_last_s1  <= win_last;
            win_last_s2  <= win_last_s1;
            win_x_s1     <= win_x;
            win_x_s2     <= win_x_s1;
            win_y_s1     <= win_y;
            win_y_s2     <= win_y_s1;
        end
    end

    always @(posedge clk) begin
        if (subpel_valid_l0 && mc_needs_two_pass && !mc_pass) begin
            mc_bi_l0_ram[{win_y_s2[4:0], win_x_s2[4:0]}] <= interm_val_l0;
        end
        mc_bi_l0_q <= mc_bi_l0_ram[{win_y_s1[4:0], win_x_s1[4:0]}];
    end

    // Reference selection stays fixed while the interpolation pipeline drains.
    // Capture the final blend controls with the window to leave the output
    // cycle for the weighting DSPs, clipping and prediction RAM input.
    wire [15:0] mc_l0_tap = pred_weight[mc_refs[0]][16*reg_tu_comp +: 16];
    wire [15:0] mc_l1_tap = pred_weight[2+mc_refs[1]][16*reg_tu_comp +: 16];
    wire [32:0] mc_weights = {mc_needs_two_pass,
                              mc_cur_dir==1 ? mc_l1_tap : mc_l0_tap, mc_l1_tap};
    wire mc_blend_bi;
    wire [15:0] mc_tap0, mc_tap1;
    generate if (EXTENDED_PROFILE_EN) begin : prepare_weights
        reg [32:0] selected;
        always @(posedge clk) if (win_valid) selected <= mc_weights;
        assign {mc_blend_bi,mc_tap0,mc_tap1} = selected;
`ifndef SYNTHESIS
        always @(posedge clk) if (rst_n && subpel_valid_l0 && selected !== mc_weights)
            $fatal(1, "MC reference selection changed during interpolation");
`endif
    end else begin : direct_weights
        assign {mc_blend_bi,mc_tap0,mc_tap1} = mc_weights;
    end endgenerate

    wire [PIXEL_WIDTH-1:0] weighted_pixel;
    wp_blend #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_wp_final(
        .depth_code(depth_code),
        .pred0(mc_blend_bi ? mc_bi_l0_q : interm_val_l0),.pred1(interm_val_l0),
        .tap0(mc_tap0),.tap1(mc_tap1),.bi(mc_blend_bi),.pixel(weighted_pixel));
    wire [PIXEL_WIDTH-1:0] pred_inter_val = wp_active ? weighted_pixel : (mc_blend_bi && mc_pass)
        ? clip_sample(($signed({{9{mc_bi_l0_q[15]}}, mc_bi_l0_q}) + $signed({{9{interm_val_l0[15]}}, interm_val_l0}) + (mc_round <<< 1)) >>> (headroom + 1))
        : clip_sample(($signed({{9{interm_val_l0[15]}}, interm_val_l0}) + mc_round) >>> headroom);

    assign inter_pred_valid = latched_ibc ? ibc_out_valid : subpel_valid_l0 && !(mc_needs_two_pass && !mc_pass);
    assign inter_pred_pixel = latched_ibc ? {{(PIXEL_WIDTH-10){1'b0}},ibc_out_pixel} : pred_inter_val;
    assign inter_out_x      = latched_ibc ? {5'd0,ibc_out_x} : {4'd0, win_x_s2 + mc_sub_off_x};
    assign inter_out_y      = latched_ibc ? {5'd0,ibc_out_y} : {4'd0, win_y_s2 + mc_sub_off_y};
    assign inter_out_last   = latched_ibc ? ibc_out_last : win_last_s2 && !mc_has_sub1_pending;

    // Combinatorial sub-PU partition split check on incoming tu_x/tu_y/tu_comp/tu_size_log2
    wire [6:0] mc_tu_n_w     = (7'd1 << tu_size_log2);
    wire [5:0] mc_tu_rel_x_w = (tu_comp == 2'd0 || chroma_444) ? (tu_x - latched_cu_x) : (tu_x - {1'b0, latched_cu_x[5:1]});
    wire [5:0] mc_tu_rel_y_w = (tu_comp == 2'd0 || chroma_full_height) ? (tu_y - latched_cu_y) : (tu_y - {1'b0, latched_cu_y[5:1]});
    wire       mc_is_h_split = (latched_cu_part_mode == 3'd1) || (latched_cu_part_mode == 3'd4) || (latched_cu_part_mode == 3'd5);
    wire [5:0] mc_split_luma = (latched_cu_part_mode == 3'd4 || latched_cu_part_mode == 3'd6) ? {2'b00, latched_cu_size[6:2]} :
                               (latched_cu_part_mode == 3'd5 || latched_cu_part_mode == 3'd7) ? ({2'b00, latched_cu_size[6:2]} + {1'b0, latched_cu_size[6:1]}) :
                                                                                                latched_cu_size[6:1];
    wire [6:0] mc_split_comp = {1'b0, (tu_comp == 2'd0 || chroma_444 || (mc_is_h_split && chroma_422)) ? mc_split_luma : {1'b0, mc_split_luma[5:1]}};
    wire [6:0] mc_tu_rel_p_w = {1'b0, mc_is_h_split ? mc_tu_rel_y_w : mc_tu_rel_x_w};
    wire [6:0] mc_tu_end_p_w = mc_tu_rel_p_w + mc_tu_n_w;
    wire       mc_in_pu0_w   = (latched_cu_part_mode == 3'd0) || (mc_tu_end_p_w <= mc_split_comp);
    wire       mc_in_pu1_w   = (latched_cu_part_mode != 3'd0) && (mc_tu_rel_p_w >= mc_split_comp);
    wire [5:0] mc_sub0_span  = mc_split_comp[5:0] - (mc_is_h_split ? mc_tu_rel_y_w : mc_tu_rel_x_w);
    wire [5:0] mc_sub1_span  = mc_tu_end_p_w[5:0] - mc_split_comp[5:0];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mc_pass             <= 1'b0;
            mc_fetch_prep       <= 1'b0;
            mc_fetch_start      <= 1'b0;
            mc_base_x_r         <= 13'sd0;
            mc_base_y_r         <= 13'sd0;
            mc_frac_x_r         <= 3'd0;
            mc_frac_y_r         <= 3'd0;
            inter_p2s_active    <= 1'b0;
            mc_pu_sel           <= 1'b0;
            mc_sub_rect_en      <= 1'b0;
            mc_has_sub1_pending <= 1'b0;
            mc_sub_off_x        <= 6'd0;
            mc_sub_off_y        <= 6'd0;
            mc_sub_win_w        <= 6'd0;
            mc_sub_win_h        <= 6'd0;
            mc_sub1_off_x       <= 6'd0;
            mc_sub1_off_y       <= 6'd0;
            mc_sub1_win_w       <= 6'd0;
            mc_sub1_win_h       <= 6'd0;
        end else begin
            mc_fetch_prep  <= 1'b0;
            mc_fetch_start <= mc_fetch_prep;
            if (mc_fetch_prep) begin
                mc_base_x_r <= mc_base_x;
                mc_base_y_r <= mc_base_y;
                mc_frac_x_r <= mc_frac_x;
                mc_frac_y_r <= mc_frac_y;
            end
            if (latched_ibc) begin
                if (tu_valid && tu_ready_signal) inter_p2s_active<=1'b1;
                else if (ibc_out_valid && ibc_out_last) inter_p2s_active<=1'b0;
            end else if (tu_valid && tu_ready_signal && !latched_cu_is_intra) begin
                mc_pass          <= 1'b0;
                mc_fetch_prep    <= 1'b1;
                inter_p2s_active <= 1'b1;
                if (mc_in_pu0_w) begin
                    mc_pu_sel           <= 1'b0;
                    mc_sub_rect_en      <= 1'b0;
                    mc_has_sub1_pending <= 1'b0;
                    mc_sub_off_x        <= 6'd0;
                    mc_sub_off_y        <= 6'd0;
                    mc_sub_win_w        <= 6'd0;
                    mc_sub_win_h        <= 6'd0;
                end else if (mc_in_pu1_w) begin
                    mc_pu_sel           <= 1'b1;
                    mc_sub_rect_en      <= 1'b0;
                    mc_has_sub1_pending <= 1'b0;
                    mc_sub_off_x        <= 6'd0;
                    mc_sub_off_y        <= 6'd0;
                    mc_sub_win_w        <= 6'd0;
                    mc_sub_win_h        <= 6'd0;
                end else begin
                    mc_pu_sel           <= 1'b0;
                    mc_sub_rect_en      <= 1'b1;
                    mc_has_sub1_pending <= 1'b1;
                    mc_sub_off_x        <= 6'd0;
                    mc_sub_off_y        <= 6'd0;
                    mc_sub_win_w        <= mc_is_h_split ? mc_tu_n_w[5:0] : mc_sub0_span;
                    mc_sub_win_h        <= mc_is_h_split ? mc_sub0_span   : mc_tu_n_w[5:0];
                    mc_sub1_off_x       <= mc_is_h_split ? 6'd0           : mc_sub0_span;
                    mc_sub1_off_y       <= mc_is_h_split ? mc_sub0_span   : 6'd0;
                    mc_sub1_win_w       <= mc_is_h_split ? mc_tu_n_w[5:0] : mc_sub1_span;
                    mc_sub1_win_h       <= mc_is_h_split ? mc_sub1_span   : mc_tu_n_w[5:0];
                end
            end else if (subpel_valid_l0 && win_last_s2 && mc_needs_two_pass && !mc_pass) begin
                mc_pass        <= 1'b1;
                mc_fetch_prep  <= 1'b1;
            end else if (subpel_valid_l0 && win_last_s2 && !(mc_needs_two_pass && !mc_pass) && mc_has_sub1_pending) begin
                mc_pu_sel           <= 1'b1;
                mc_pass             <= 1'b0;
                mc_sub_off_x        <= mc_sub1_off_x;
                mc_sub_off_y        <= mc_sub1_off_y;
                mc_sub_win_w        <= mc_sub1_win_w;
                mc_sub_win_h        <= mc_sub1_win_h;
                mc_has_sub1_pending <= 1'b0;
                mc_fetch_prep       <= 1'b1;
            end else if (!mc_fetch_prep && !mc_fetch_start && !mc_fetch_busy && !win_valid && !win_valid_s1 && !subpel_valid_l0 &&
                         !(mc_needs_two_pass && !mc_pass) && !mc_has_sub1_pending) begin
                inter_p2s_active <= 1'b0;
            end
        end
    end

    wire        intra_out_valid;
    wire [PIXEL_WIDTH-1:0]  intra_out_pixel;
    // intra_out_x, etc moved to top
    wire        intra_out_ready;

    // 4:2:2 maps the signaled direction before both prediction and MDCS.
    function automatic [5:0] chroma_angle_422;
        input [5:0] mode;
        begin
            case (mode)
                6'd0: chroma_angle_422 = 6'd0;
                6'd1: chroma_angle_422 = 6'd1;
                6'd2,6'd3,6'd4,6'd5: chroma_angle_422 = 6'd2;
                6'd6: chroma_angle_422 = 6'd3;
                6'd7: chroma_angle_422 = 6'd5;
                6'd8: chroma_angle_422 = 6'd7;
                6'd9: chroma_angle_422 = 6'd8;
                6'd10: chroma_angle_422 = 6'd10;
                6'd11: chroma_angle_422 = 6'd12;
                6'd12: chroma_angle_422 = 6'd13;
                6'd13: chroma_angle_422 = 6'd15;
                6'd14: chroma_angle_422 = 6'd17;
                6'd15: chroma_angle_422 = 6'd18;
                6'd16: chroma_angle_422 = 6'd19;
                6'd17: chroma_angle_422 = 6'd20;
                6'd18: chroma_angle_422 = 6'd21;
                6'd19: chroma_angle_422 = 6'd22;
                6'd20,6'd21: chroma_angle_422 = 6'd23;
                6'd22,6'd23: chroma_angle_422 = 6'd24;
                6'd24,6'd25: chroma_angle_422 = 6'd25;
                6'd26: chroma_angle_422 = 6'd26;
                6'd27,6'd28: chroma_angle_422 = 6'd27;
                6'd29,6'd30: chroma_angle_422 = 6'd28;
                6'd31,6'd32: chroma_angle_422 = 6'd29;
                6'd33: chroma_angle_422 = 6'd30;
                6'd34: chroma_angle_422 = 6'd31;
                default: chroma_angle_422 = 6'd1;
            endcase
        end
    endfunction
    wire [5:0] chroma_intra_mode = chroma_422 ? chroma_angle_422(latched_cu_chroma_dir) : latched_cu_chroma_dir;
    wire nxn_chroma_dm = chroma_444 && latched_cu_is_nxn;
    wire [1:0] active_tu_nxn_k = {reg_tu_y[2], reg_tu_x[2]};
    wire [5:0] active_tu_intra_mode = (reg_tu_comp != 2'd0 && !nxn_chroma_dm) ? chroma_intra_mode :
                                      latched_cu_is_nxn   ? latched_cu_intra_modes_nxn[active_tu_nxn_k*6 +: 6] :
                                                            latched_cu_intra_mode;

    wire [1:0] rdpcm_candidate;
    reg [1:0] tq_rdpcm;
    rdpcm_select u_rdpcm_select (
        .clk(clk), .valid(res_chosen_valid), .enabled(rdpcm_enabled),
        .intra(latched_cu_is_intra), .angle(active_tu_intra_mode),
        .sample(res_chosen), .x(res_chosen_x), .y(res_chosen_y),
        .mode(rdpcm_candidate)
    );
    always @(posedge clk) begin
        if (dct_start) tq_rdpcm <= rdpcm_candidate;
    end
    wire [1:0] rdpcm_applied = (latched_bypass || ts_win_is_ts) ? tq_rdpcm : 2'd0;

    intra_pred_top #(.PIXEL_WIDTH(PIXEL_WIDTH)) u_intra_pred (
        .depth_code(depth_code),
        .clk              (clk),
        .rst_n            (rst_n),
        .pu_size_log2     (reg_tu_size_log2),
        .intra_mode       (active_tu_intra_mode), // Derived from Mode Decision
        .is_luma          (reg_tu_comp == 2'd0),
        .disable_angular_edge(rdpcm_enabled && latched_bypass),
        .chroma_444(chroma_444),
        
        .ref_valid        (intra_ref_active_q),
        .ref_ready        (),
        .ref_sample       (intra_ref_sample),
        .ref_idx          (intra_ref_idx_q),
        .ref_last         (intra_ref_last_q),
        
        .out_valid        (intra_out_valid),
        .out_ready        (intra_out_ready),
        .out_pixel        (intra_out_pixel),
        .out_x            (intra_out_x),
        .out_y            (intra_out_y),
        .out_last         (intra_out_last)
    );

    assign intra_pred_valid = intra_out_valid;
    assign intra_pred_pixel = intra_out_pixel;

    //-------------------------------------------------------------------------
    // Transform & Quantization (Unified Forward & Inverse Transform Engine)
    //-------------------------------------------------------------------------
    wire shared_xform_out_valid;
    wire shared_xform_out_fwd_inv_n;

    dct_top #(
        .STREAM_IO (1),
        .FOLD_TRANSPOSE (EXTENDED_PROFILE_EN)
    ) u_dct_top (
        .depth_code(depth_code),
        .clk                (clk),
        .rst_n              (rst_n),
        .fwd_inv_n          (!idct_start),
        .tu_size_log2       (idct_start ? dct_out_tu_size_log2 : tq_tu_size_log2),
        .is_dst7            (idct_start ? ((dct_out_tu_size_log2 == 3'd2) && latched_cu_is_intra && (tq_tu_comp == 2'd0))
                                        : ((tq_tu_size_log2 == 3'd2)     && latched_cu_is_intra && (tq_tu_comp == 2'd0))),
        .tq_bypass(latched_bypass),
        .rdpcm_mode(idct_start ? rdpcm_applied : latched_bypass ? rdpcm_candidate : 2'd0),
        .is_ts              (idct_start ? (ts_win_is_ts && (dct_out_tu_size_log2 == 3'd2)) : ts_pass1_dct_start),
        .in_valid           (dct_in_valid | ts_pass1_dct_start | idct_start),
        .in_ready           (),  // streaming pipeline, never stalls
        .in_data            (16384'd0),
        .out_valid          (shared_xform_out_valid),
        .out_ready          (1'b1),  // downstream scanner always ready (streaming)
        .out_data           (),
        .out_tu_size_log2   (dct_out_tu_size_log2),
        .out_fwd_inv_n      (shared_xform_out_fwd_inv_n),
        .fwd_in_done        (dct_fwd_in_done),
        .stream_in_addr0    (dct_stream_in_addr0),
        .stream_in_addr1    (dct_stream_in_addr1),
        .stream_in_fwd_sel  (dct_stream_in_fwd_sel),
        .stream_in_data0    (dct_stream_in_data0),
        .stream_in_data1    (dct_stream_in_data1),
        .stream_out_rd_en0  (dct_stream_out_rd_en0),
        .stream_out_rd_en1  (dct_stream_out_rd_en1),
        .stream_out_rd_addr0(dct_stream_out_rd_addr0),
        .stream_out_rd_addr1(dct_stream_out_rd_addr1),
        .stream_out_rd_data0(dct_stream_out_rd_data0),
        .stream_out_rd_data1(dct_stream_out_rd_data1)
    );

    assign dct_out_valid         = shared_xform_out_valid &&  shared_xform_out_fwd_inv_n;
    assign idct_out_valid        = shared_xform_out_valid && !shared_xform_out_fwd_inv_n;
    assign idct_out_tu_size_log2 = dct_out_tu_size_log2;

    //-------------------------------------------------------------------------
    // Dual-Lane Parallel-to-Serial (P2S) Scanner (2 coeffs/cycle, Reverse CG Order)
    // Emits CGs from max_cg down to 0 (within-CG sub-index 0,2,...,14 asc)
    //-------------------------------------------------------------------------
    // p2s_prep & p2s_active declared above (forward declarations)
    reg  [5:0] p2s_cg;
    reg  [3:0] p2s_sub;

    wire [4:0] p2s_x0, p2s_y0;
    wire [4:0] p2s_x1, p2s_y1;

    // Derive scan_mode from intra mode per HEVC spec (diagonal=0, horiz=1, vert=2)
    // MDCS applies to Intra TUs: 4x4 and 8x8 for Luma, and 4x4 for Chroma (4:2:0 format) per Clause 7.4.9.11
    wire tu_mdcs_eligible = latched_cu_is_intra &&
                            (((tq_tu_comp == 2'd0 || chroma_444) && dct_out_tu_size_log2 <= 3'd3) ||
                             (tq_tu_comp != 2'd0 && dct_out_tu_size_log2 == 3'd2));

    wire [1:0] mdcs_nxn_k = {tq_tu_y[2], tq_tu_x[2]};
    wire [5:0] mdcs_pred_mode_intra = (tq_tu_comp != 2'd0 && !nxn_chroma_dm) ? chroma_intra_mode :
                                      latched_cu_is_nxn   ? latched_cu_intra_modes_nxn[mdcs_nxn_k*6 +: 6] :
                                                            latched_cu_intra_mode;

    wire [1:0] scan_mode = (tu_mdcs_eligible && mdcs_pred_mode_intra >= 6'd6  && mdcs_pred_mode_intra <= 6'd14) ? 2'd2 :
                           (tu_mdcs_eligible && mdcs_pred_mode_intra >= 6'd22 && mdcs_pred_mode_intra <= 6'd30) ? 2'd1 : 2'd0;
    assign tq_scan_mode_w = scan_mode;

    wire [5:0] p2s_max_cg_w = (dct_out_tu_size_log2 == 3'd2) ? 6'd0  :
                              (dct_out_tu_size_log2 == 3'd3) ? 6'd3  :
                              (dct_out_tu_size_log2 == 3'd4) ? 6'd15 : 6'd63;
    wire [5:0] p2s_look_cg  = p2s_prep ? p2s_cg  : ((p2s_sub == 4'd14) ? (p2s_cg - 6'd1) : p2s_cg);
    wire [3:0] p2s_look_sub = p2s_prep ? 4'd0    : ((p2s_sub == 4'd14) ? 4'd0            : (p2s_sub + 4'd2));
    wire [9:0] p2s_cur_idx  = {p2s_cg, p2s_sub};
    wire [9:0]  p2s_even_scan_idx = {p2s_look_cg, p2s_look_sub};
    wire [9:0]  p2s_odd_scan_idx = {p2s_look_cg, p2s_look_sub | 4'd1};
    wire       p2s_cur_last = (p2s_cg == 6'd0) && (p2s_sub == 4'd14);

    address_generator u_addr_gen_e (
        .tu_size_log2 (dct_out_tu_size_log2),
        .scan_mode    (scan_mode),
        .scan_idx     (p2s_even_scan_idx), // Look ahead 1 cycle for next even coeff
        .addr_x       (p2s_x0),
        .addr_y       (p2s_y0)
    );

    address_generator u_addr_gen_o (
        .tu_size_log2 (dct_out_tu_size_log2),
        .scan_mode    (scan_mode),
        .scan_idx     (p2s_odd_scan_idx), // Look ahead 1 cycle for next odd coeff
        .addr_x       (p2s_x1),
        .addr_y       (p2s_y1)
    );

    wire fwd_quant_in_ready_0;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p2s_prep   <= 1'b0;
            p2s_active <= 1'b0;
            p2s_cg     <= 6'd0;
            p2s_sub    <= 4'd0;
        end else if (ctu_frame_start) begin
            p2s_prep   <= 1'b0;
            p2s_active <= 1'b0;
            p2s_cg     <= 6'd0;
            p2s_sub    <= 4'd0;
        end else begin
            if (dct_out_valid) begin
                p2s_prep   <= 1'b1;
                p2s_active <= 1'b0;
                p2s_cg     <= p2s_max_cg_w;
                p2s_sub    <= 4'd0;
            end else if (p2s_prep) begin
                p2s_prep   <= 1'b0;
                p2s_active <= 1'b1;
            end else if (p2s_active && fwd_quant_in_ready_0) begin
                if (p2s_cur_last) begin
                    p2s_active <= 1'b0;
                end else begin
                    if (p2s_sub == 4'd14) begin
                        p2s_cg  <= p2s_cg - 6'd1;
                        p2s_sub <= 4'd0;
                    end else begin
                        p2s_sub <= p2s_sub + 4'd2;
                    end
                end
            end
        end
    end

    // Use raster coordinates for scaling even when MDCS changes the scan.
    // The forward tap follows the same registered read as the DCT sample.
    wire [8:0] rdoq_emit_pair, inv_lookup_pair;
    reg [7:0] inv_weight0, inv_weight1;
    wire [9:0] weight_addr[0:3];
    wire [7:0] weight[0:3];
    wire [4:0] weight_x[0:3],weight_y[0:3];
    assign weight_x[0]=p2s_x0; assign weight_y[0]=p2s_y0;
    assign weight_x[1]=p2s_x1; assign weight_y[1]=p2s_y1;
    genvar wq;
    generate for (wq=0;wq<4;wq=wq+1) begin : gen_scale
        if (wq>=2) begin : commit_lookup
            address_generator u_commit_addr(.tu_size_log2(dct_out_tu_size_log2),
                .scan_mode(scan_mode),.scan_idx({inv_lookup_pair,(wq==3)}),
                .addr_x(weight_x[wq]),.addr_y(weight_y[wq]));
        end
        scaling_list_lookup u_weight(
            .mode(sl_mode),.log2_size(dct_out_tu_size_log2),.intra(latched_cu_is_intra),.comp(tq_tu_comp),
            .x(weight_x[wq]),.y(weight_y[wq]),.addr(weight_addr[wq]),
            .data(sl_mem[weight_addr[wq]]),.weight(weight[wq]));
    end endgenerate
    reg [7:0] fwd_weight0,fwd_weight1;
    always @(posedge clk) if (p2s_prep || (p2s_active && fwd_quant_in_ready_0)) begin
        fwd_weight0<=weight[0];
        fwd_weight1<=weight[1];
    end
    fwd_quant #(.PREPARE_TU_SCALE(1)) u_fwd_quant_0 (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .scaling_en(|sl_mode),.weight(fwd_weight0),
        .clk              (clk),
        .rst_n            (rst_n),
        .qp               (rqt_cu_eff_qp),
        .tu_comp          (tq_tu_comp),
        .cb_qp_offset     (eff_total_cb_off_r),
        .cr_qp_offset     (eff_total_cr_off_r),
        .tu_size_log2     (dct_out_tu_size_log2),
        .is_intra         (latched_cu_is_intra),
        .in_valid         (p2s_active),
        .in_ready         (fwd_quant_in_ready_0),
        .tq_bypass(latched_bypass),
        .in_coeff         (dct_stream_out_rd_data0),
        .in_scan_idx      (p2s_cur_idx),
        .in_last          (p2s_cur_last),
        .out_valid        (quant_out_valid_0),
        .out_ready        (rdoq_in_ready),
        .out_level        (quant_out_level_0),
        .out_scan_idx     (quant_out_scan_idx_0),
        .out_last         (quant_out_last_0),
        .out_cbf          (),
        .out_q_floor      (quant_out_q_floor_0),
        .out_frac_q8      (quant_out_frac_q8_0),
        .out_sign         (quant_out_sign_0)
    );

    fwd_quant #(.PREPARE_TU_SCALE(1)) u_fwd_quant_1 (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .scaling_en(|sl_mode),.weight(fwd_weight1),
        .clk              (clk),
        .rst_n            (rst_n),
        .qp               (rqt_cu_eff_qp),
        .tu_comp          (tq_tu_comp),
        .cb_qp_offset     (eff_total_cb_off_r),
        .cr_qp_offset     (eff_total_cr_off_r),
        .tu_size_log2     (dct_out_tu_size_log2),
        .is_intra         (latched_cu_is_intra),
        .in_valid         (p2s_active),
        .in_ready         (),
        .tq_bypass(latched_bypass),
        .in_coeff         (dct_stream_out_rd_data1),
        .in_scan_idx      (p2s_cur_idx | 10'd1),
        .in_last          (p2s_cur_last),
        .out_valid        (quant_out_valid_1),
        .out_ready        (rdoq_in_ready),
        .out_level        (quant_out_level_1),
        .out_scan_idx     (quant_out_scan_idx_1),
        .out_last         (),
        .out_cbf          (),
        .out_q_floor      (quant_out_q_floor_1),
        .out_frac_q8      (quant_out_frac_q8_1),
        .out_sign         (quant_out_sign_1)
    );

    //-------------------------------------------------------------------------
    // CG RDOQ + Sign Data Hiding (SDH) Post-Quantization Engine
    //-------------------------------------------------------------------------
    rdoq_sdh_cg u_rdoq_sdh_cg (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .clk              (clk),
        .rst_n            (rst_n),
        .tu_start         (dct_out_valid),
        .slice_type       (ctu_slice_type),
        .tu_comp          (tq_tu_comp),
        .tu_size_log2     (dct_out_tu_size_log2),
        .qp               (rqt_cu_eff_qp),
        .cb_qp_offset     (eff_total_cb_off_r),
        .cr_qp_offset     (eff_total_cr_off_r),
        .is_intra         (latched_cu_is_intra),
        .rdoq_en          (eff_rdoq_en && !latched_bypass),
        .sdh_en           (eff_sdh_en && !latched_bypass),
        .in_valid         (quant_out_valid_0),
        .in_ready         (rdoq_in_ready),
        .in_scan_idx_0    (quant_out_scan_idx_0),
        .in_last          (quant_out_last_0),
        .in_level_0       (quant_out_level_0),
        .in_level_1       (quant_out_level_1),
        .in_q_floor_0     (quant_out_q_floor_0),
        .in_frac_q8_0     (quant_out_frac_q8_0),
        .in_sign_0        (quant_out_sign_0),
        .in_q_floor_1     (quant_out_q_floor_1),
        .in_frac_q8_1     (quant_out_frac_q8_1),
        .in_sign_1        (quant_out_sign_1),
        .out_valid        (rdoq_out_valid),
        .out_ready        (1'b1),
        .out_scan_idx_0   (rdoq_out_scan_idx_0),
        .out_scan_idx_1   (rdoq_out_scan_idx_1),
        .out_last         (rdoq_out_last),
        .out_level_0      (rdoq_out_level_0),
        .out_level_1      (rdoq_out_level_1),
        .out_tu_force_zero(rdoq_out_tu_force_zero),
        .out_tu_rd_cost   (rdoq_out_tu_rd_cost),
        .out_tu_est_bits_q2(rdoq_out_tu_est_bits_q2),
        .emit_pair_idx    (rdoq_emit_pair),
        .busy             (rdoq_busy)
    );

    //-------------------------------------------------------------------------
    // 2-Pass 4x4 Transform Skip vs DCT/DST RDO Arbitrator
    //-------------------------------------------------------------------------
    localparam [1:0]
        TS_IDLE      = 2'd0,
        TS_PASS0_DCT = 2'd1,
        TS_PASS1_TS  = 2'd2,
        TS_COMMIT    = 2'd3;

    reg signed [15:0] ts_pass0_lvl [0:15];
    reg signed [15:0] ts_pass1_lvl [0:15];
    reg               ts_pass0_has_nz;
    reg               ts_pass1_has_nz;
    reg               ts_pass0_nz;
    reg               ts_pass0_force_zero;
    reg        [31:0] ts_pass0_cost;
    reg        [15:0] ts_pass0_bits_q2;
    reg        [15:0] ts_pass1_bits_q2;
    reg               ts_win_force_zero;
    reg        [2:0]  ts_commit_ptr;

    // A directional skip candidate uses reconstructed deltas, so SDH and
    // independent level edits cannot be applied after the feedback loop.
    wire directional_skip = rdpcm_enabled && (tq_rdpcm != 0);
    wire skip_trial_start = ts_rdo_state == TS_PASS0_DCT && rdoq_out_valid &&
                            rdoq_out_last && directional_skip;
    wire [3:0] skip_pos;
    wire [9:0] skip_weight_addr;
    wire [7:0] skip_weight;
    wire signed [15:0] skip_level;
    wire skip_level_valid, skip_trial_done;
    scaling_list_lookup u_skip_weight (
        .mode(sl_mode), .log2_size(3'd2), .intra(latched_cu_is_intra), .comp(tq_tu_comp),
        .x({3'd0,skip_pos[1:0]}), .y({3'd0,skip_pos[3:2]}), .addr(skip_weight_addr),
        .data(sl_mem[skip_weight_addr]), .weight(skip_weight)
    );
    rdpcm_skip u_rdpcm_skip (
        .clk(clk), .rst_n(rst_n && !ctu_frame_start), .start(skip_trial_start),
        .vertical(tq_rdpcm[1]),
        .load(rdpcm_enabled && res_chosen_valid && reg_tu_size_log2 == 2),
        .x(res_chosen_x[1:0]), .y(res_chosen_y[1:0]), .residual(res_chosen),
        .depth_code(depth_code), .chroma_format(active_format[1:0]), .comp(tq_tu_comp),
        .qp(rqt_cu_eff_qp), .cb_offset(eff_total_cb_off_r), .cr_offset(eff_total_cr_off_r),
        .scaling(|sl_mode), .weight(skip_weight), .pos(skip_pos),
        .valid(skip_level_valid), .level(skip_level), .done(skip_trial_done)
    );
    // Map each raster result into the scan order used by the commit FIFO.
    localparam [63:0] DIAG_SCAN_INDEX = 64'hfda6_eb73_c841_9520;
    wire [3:0] skip_scan = scan_mode == 1 ? skip_pos :
                           scan_mode == 2 ? {skip_pos[1:0],skip_pos[3:2]} :
                           DIAG_SCAN_INDEX[skip_pos*4 +: 4];

    // Compare the two sets of levels using a common magnitude proxy. Charge
    // the explicit inter flag and direction, and leave an all-zero winner alone.
    function automatic [15:0] level_cost(input signed [15:0] level);
        level_cost = level == 0 ? 16'd0 : (level[15] ? -level : level) + 16'd1;
    endfunction
    reg [19:0] transformed_cost, directional_cost;
    reg [4:0] skip_nonzero;
    always @(posedge clk) begin
        if (dct_fwd_launch) begin
            transformed_cost <= 0;
            directional_cost <= 0;
            skip_nonzero <= 0;
        end else begin
            if (ts_rdo_state == TS_PASS0_DCT && rdoq_out_valid)
                transformed_cost <= transformed_cost + level_cost(rdoq_out_level_0) +
                                    level_cost(rdoq_out_level_1);
            if (skip_level_valid) begin
                directional_cost <= directional_cost + level_cost(skip_level);
                if (skip_level != 0) skip_nonzero <= skip_nonzero + 1'b1;
            end
        end
    end
    wire prefer_directional = ts_pass0_nz && |skip_nonzero &&
                              (directional_cost + (latched_cu_is_intra ? 0 : 2) < transformed_cost);

    wire       cur_tu_try_ts = eff_ts_en && !latched_bypass && !latched_cu_skip && (reg_tu_size_log2 == 3'd2);
    wire [31:0] ts_flag_bias = eff_rdoq_en
                             ? ((ctu_slice_type == SLICE_I) ? 32'd58 :
                                (ctu_slice_type == SLICE_P) ? 32'd69 : 32'd86)
                             : 32'd0;
    wire       ts_cur_nz     = (rdoq_out_level_0 != 16'sd0) || (rdoq_out_level_1 != 16'sd0);
    wire       ts_p1_nz_fin  = (ts_pass1_has_nz || ts_cur_nz) && !rdoq_out_tu_force_zero;
    wire [31:0] ts_p1_cost_b = rdoq_out_tu_rd_cost + ts_flag_bias;
    wire       ts_choose_p1  = ts_p1_nz_fin && (ts_p1_cost_b < ts_pass0_cost);

    // Pre-read the inverse scaling list in parallel with the RDOQ
    // output register. Both lanes are always ready. Transform-skip replay
    // starts at pair zero and advances once per TS_COMMIT cycle.
    assign inv_lookup_pair = ts_rdo_state==TS_IDLE ? rdoq_emit_pair :
                             ts_rdo_state==TS_COMMIT ? {6'd0,ts_commit_ptr+3'd1} : 9'd0;
    always @(posedge clk) begin
        inv_weight0 <= weight[2];
        inv_weight1 <= weight[3];
    end
    // synthesis translate_off
    reg [8:0] inv_lookup_pair_q;
    always @(posedge clk) begin
        inv_lookup_pair_q <= inv_lookup_pair;
        if (rst_n && commit_out_valid &&
            ({inv_lookup_pair_q,1'b0} !== commit_out_scan_idx_0 ||
             {inv_lookup_pair_q,1'b1} !== commit_out_scan_idx_1))
            $fatal(1,"Inverse scaling list address misaligned with level pair");
    end
    // synthesis translate_on

    assign commit_out_valid         = (ts_rdo_state == TS_IDLE) ? rdoq_out_valid         : (ts_rdo_state == TS_COMMIT);
    assign commit_out_scan_idx_0    = (ts_rdo_state == TS_IDLE) ? rdoq_out_scan_idx_0    : {6'd0, ts_commit_ptr, 1'b0};
    assign commit_out_scan_idx_1    = (ts_rdo_state == TS_IDLE) ? rdoq_out_scan_idx_1    : {6'd0, ts_commit_ptr, 1'b1};
    assign commit_out_last          = (ts_rdo_state == TS_IDLE) ? rdoq_out_last          : (ts_commit_ptr == 3'd7);
    assign commit_out_level_0       = (ts_rdo_state == TS_IDLE) ? rdoq_out_level_0       : (ts_win_is_ts ? ts_pass1_lvl[{ts_commit_ptr, 1'b0}] : ts_pass0_lvl[{ts_commit_ptr, 1'b0}]);
    assign commit_out_level_1       = (ts_rdo_state == TS_IDLE) ? rdoq_out_level_1       : (ts_win_is_ts ? ts_pass1_lvl[{ts_commit_ptr, 1'b1}] : ts_pass0_lvl[{ts_commit_ptr, 1'b1}]);
    assign commit_out_tu_force_zero = (ts_rdo_state == TS_IDLE) ? rdoq_out_tu_force_zero : ((ts_commit_ptr == 3'd7) && ts_win_force_zero);
    assign commit_tu_est_bits_q2    = (ts_rdo_state == TS_IDLE) ? rdoq_out_tu_est_bits_q2 : (ts_win_is_ts ? (ts_pass1_bits_q2 + 16'd4) : (ts_pass0_bits_q2 + 16'd4));

    integer ts_i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ts_rdo_state        <= TS_IDLE;
            ts_pass1_dct_start  <= 1'b0;
            ts_win_is_ts        <= 1'b0;
            ts_pass0_has_nz     <= 1'b0;
            ts_pass1_has_nz     <= 1'b0;
            ts_pass0_nz         <= 1'b0;
            ts_pass0_force_zero <= 1'b0;
            ts_pass0_cost       <= 32'h8000_0000;
            ts_pass0_bits_q2    <= 16'd0;
            ts_pass1_bits_q2    <= 16'd0;
            ts_win_force_zero   <= 1'b0;
            ts_commit_ptr       <= 3'd0;
            for (ts_i = 0; ts_i < 16; ts_i = ts_i + 1) begin
                ts_pass0_lvl[ts_i] <= 16'sd0;
                ts_pass1_lvl[ts_i] <= 16'sd0;
            end
        end else if (ctu_frame_start) begin
            ts_rdo_state       <= TS_IDLE;
            ts_pass1_dct_start <= 1'b0;
            ts_win_is_ts       <= 1'b0;
            ts_pass0_has_nz    <= 1'b0;
            ts_pass1_has_nz    <= 1'b0;
            ts_pass0_bits_q2   <= 16'd0;
            ts_pass1_bits_q2   <= 16'd0;
            ts_commit_ptr      <= 3'd0;
        end else begin
            ts_pass1_dct_start <= 1'b0;
            case (ts_rdo_state)
                TS_IDLE: begin
                    if (dct_fwd_launch) begin
                        ts_win_is_ts <= 1'b0;
                        if (cur_tu_try_ts) begin
                            ts_rdo_state        <= TS_PASS0_DCT;
                            ts_pass0_has_nz     <= 1'b0;
                            ts_pass0_force_zero <= 1'b0;
                            ts_pass0_cost       <= 32'h8000_0000;
                        end
                    end
                end
                TS_PASS0_DCT: begin
                    if (rdoq_out_valid) begin
                        ts_pass0_lvl[{rdoq_out_scan_idx_0[3:1], 1'b0}] <= rdoq_out_level_0;
                        ts_pass0_lvl[{rdoq_out_scan_idx_0[3:1], 1'b1}] <= rdoq_out_level_1;
                        if (ts_cur_nz) ts_pass0_has_nz <= 1'b1;
                        if (rdoq_out_last) begin
                            ts_pass0_force_zero <= rdoq_out_tu_force_zero;
                            ts_pass0_nz         <= (ts_pass0_has_nz || ts_cur_nz) && !rdoq_out_tu_force_zero;
                            ts_pass0_cost       <= rdoq_out_tu_rd_cost;
                            ts_pass0_bits_q2    <= rdoq_out_tu_est_bits_q2;
                            ts_pass1_has_nz     <= 1'b0;
                            ts_pass1_dct_start  <= !directional_skip;
                            ts_rdo_state        <= TS_PASS1_TS;
                        end
                    end
                end
                TS_PASS1_TS: begin
                    if (directional_skip) begin
                        if (skip_level_valid) ts_pass1_lvl[skip_scan] <= skip_level;
                        if (skip_trial_done) begin
                            ts_win_is_ts <= prefer_directional;
                            ts_win_force_zero <= !prefer_directional && ts_pass0_force_zero;
                            ts_pass1_bits_q2 <= {9'd0,skip_nonzero,2'd0} + (latched_cu_is_intra ? 16'd0 : 16'd8);
                            ts_commit_ptr <= 0;
                            ts_rdo_state <= TS_COMMIT;
                        end
                    end else if (rdoq_out_valid) begin
                        ts_pass1_lvl[{rdoq_out_scan_idx_0[3:1], 1'b0}] <= rdoq_out_level_0;
                        ts_pass1_lvl[{rdoq_out_scan_idx_0[3:1], 1'b1}] <= rdoq_out_level_1;
                        if (ts_cur_nz) ts_pass1_has_nz <= 1'b1;
                        if (rdoq_out_last) begin
                            ts_win_is_ts      <= ts_choose_p1;
                            ts_win_force_zero <= ts_choose_p1 ? rdoq_out_tu_force_zero : ts_pass0_force_zero;
                            ts_pass1_bits_q2  <= rdoq_out_tu_est_bits_q2;
                            ts_commit_ptr     <= 3'd0;
                            ts_rdo_state      <= TS_COMMIT;
                        end
                    end
                end
                TS_COMMIT: begin
                    if (ts_commit_ptr == 3'd7) begin
                        ts_rdo_state <= TS_IDLE;
                    end else begin
                        ts_commit_ptr <= ts_commit_ptr + 3'd1;
                    end
                end
            endcase
        end
    end

    //-------------------------------------------------------------------------
    // Dual-Lane Reconstruction Loop
    //-------------------------------------------------------------------------
    wire [9:0] inv_quant_out_scan_idx_0;
    wire       inv_quant_out_last_0;
    wire [9:0] inv_quant_out_scan_idx_1;

    inv_quant #(.PREPARE_TU_SCALE(1)) u_inv_quant_0 (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .scaling_en(|sl_mode),.weight(inv_weight0),
        .clk              (clk),
        .rst_n            (rst_n),
        .qp               (ctu_eff_qp_r),
        .tu_comp          (tq_tu_comp),
        .cb_qp_offset     (eff_total_cb_off_r),
        .cr_qp_offset     (eff_total_cr_off_r),
        .tu_size_log2     (dct_out_tu_size_log2),
        .in_valid         (commit_out_valid),
        .in_ready         (),
        .tq_bypass(latched_bypass),
        .in_level         (commit_out_level_0),
        .in_scan_idx      (commit_out_scan_idx_0),
        .in_last          (commit_out_last),
        .out_valid        (inv_quant_out_valid_0),
        .out_ready        (1'b1),
        .out_coeff        (inv_quant_out_coeff_0),
        .out_scan_idx     (inv_quant_out_scan_idx_0),
        .out_last         (inv_quant_out_last_0)
    );

    inv_quant #(.PREPARE_TU_SCALE(1)) u_inv_quant_1 (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .scaling_en(|sl_mode),.weight(inv_weight1),
        .clk              (clk),
        .rst_n            (rst_n),
        .qp               (ctu_eff_qp_r),
        .tu_comp          (tq_tu_comp),
        .cb_qp_offset     (eff_total_cb_off_r),
        .cr_qp_offset     (eff_total_cr_off_r),
        .tu_size_log2     (dct_out_tu_size_log2),
        .in_valid         (commit_out_valid),
        .in_ready         (),
        .tq_bypass(latched_bypass),
        .in_level         (commit_out_level_1),
        .in_scan_idx      (commit_out_scan_idx_1),
        .in_last          (commit_out_last),
        .out_valid        (inv_quant_out_valid_1),
        .out_ready        (1'b1),
        .out_coeff        (inv_quant_out_coeff_1),
        .out_scan_idx     (inv_quant_out_scan_idx_1),
        .out_last         ()
    );

    //-------------------------------------------------------------------------
    // Dual-Lane Serial-to-Parallel (S2P) BRAM Buffer (1x TDP RAMB18E2)
    //-------------------------------------------------------------------------
    (* ram_style = "block" *) reg signed [15:0] s2p_ram [0:1023];
    reg signed [15:0] s2p_ram_q0, s2p_ram_q1;
    reg               idct_start_pending;
    reg               idct_zero_bypass;

    wire [4:0] s2p_x0, s2p_y0;
    wire [4:0] s2p_x1, s2p_y1;
    address_generator u_s2p_addr_gen_0 (
        .tu_size_log2 (dct_out_tu_size_log2),
        .scan_mode    (scan_mode),
        .scan_idx     (inv_quant_out_scan_idx_0),
        .addr_x       (s2p_x0),
        .addr_y       (s2p_y0)
    );
    address_generator u_s2p_addr_gen_1 (
        .tu_size_log2 (dct_out_tu_size_log2),
        .scan_mode    (scan_mode),
        .scan_idx     (inv_quant_out_scan_idx_1),
        .addr_x       (s2p_x1),
        .addr_y       (s2p_y1)
    );

    // Bypass IDCT on zero-CBF TUs across ALL 3 components (Y, Cb, Cr) or skipped CUs
    wire tu_zero_cbf_bypass = inv_quant_out_valid_0 && inv_quant_out_last_0 &&
                              (tq_cu_skip || !tu_final_nz_iq);

`ifndef SYNTHESIS
    integer s_idx;
    initial begin
        for (s_idx = 0; s_idx < 1024; s_idx = s_idx + 1)
            s2p_ram[s_idx] = 16'sd0;
    end
`endif

    wire [9:0] s2p_ram_addr_a = inv_quant_out_valid_0 ? {s2p_y0, s2p_x0} : dct_stream_in_addr0;
    wire [9:0] s2p_ram_addr_b = inv_quant_out_valid_1 ? {s2p_y1, s2p_x1} : dct_stream_in_addr1;
    always @(posedge clk) begin
        if (inv_quant_out_valid_0) s2p_ram[s2p_ram_addr_a] <= $signed(inv_quant_out_coeff_0);
        s2p_ram_q0 <= s2p_ram[s2p_ram_addr_a];
    end
    always @(posedge clk) begin
        if (inv_quant_out_valid_1) s2p_ram[s2p_ram_addr_b] <= $signed(inv_quant_out_coeff_1);
        s2p_ram_q1 <= s2p_ram[s2p_ram_addr_b];
    end

    assign dct_stream_in_data0 = dct_stream_in_fwd_sel_d1 ? res_ram_q0 : s2p_ram_q0;
    assign dct_stream_in_data1 = dct_stream_in_fwd_sel_d1 ? res_ram_q1 : s2p_ram_q1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            idct_start_pre <= 1'b0;
            idct_start <= 1'b0;
            idct_start_pending <= 1'b0;
        end else begin
            // Trigger IDCT pipeline when the last coefficient is placed (bypass IDCT on zero-CBF Y/Cb/Cr or skipped CUs)
            idct_start <= idct_start_pre;

            if (inv_quant_out_valid_0 && inv_quant_out_last_0 && !tu_zero_cbf_bypass) begin
                if (!idct_p2s_active && !idct_p2s_prep) begin
                    idct_start_pre <= 1'b1;
                end else begin
                    idct_start_pending <= 1'b1;
                end
            end else if (idct_start_pending && !idct_p2s_active && !idct_p2s_prep) begin
                idct_start_pre <= 1'b1;
                idct_start_pending <= 1'b0;
            end else begin
                idct_start_pre <= 1'b0;
            end
        end
    end

    //-------------------------------------------------------------------------
    // Parallel to Serial (P2S) Raster Scanner for Recon
    //-------------------------------------------------------------------------
    // idct_p2s_active & idct_p2s_prep declared above (forward declarations)
    reg [9:0]  idct_p2s_idx;
    reg [9:0]  idct_p2s_max;
    reg [2:0]  idct_p2s_log2;
    wire signed [15:0] idct_p2s_coeff_w = idct_zero_bypass ? 16'sd0 : dct_stream_out_rd_data0;
    wire signed [15:0] ccp_reconstructed;
    wire signed [15:0] recon_residual = ccp_enabled && |tq_ccp_alpha ?
                                               ccp_reconstructed : idct_p2s_coeff_w;
    assign residual_data = recon_residual;
    
    wire [4:0] idct_p2s_x = (idct_p2s_log2 == 2) ? idct_p2s_idx[1:0] :
                            (idct_p2s_log2 == 3) ? idct_p2s_idx[2:0] :
                            (idct_p2s_log2 == 4) ? idct_p2s_idx[3:0] :
                            idct_p2s_idx[4:0];

    wire [4:0] idct_p2s_y = (idct_p2s_log2 == 2) ? idct_p2s_idx[3:2] :
                            (idct_p2s_log2 == 3) ? idct_p2s_idx[5:3] :
                            (idct_p2s_log2 == 4) ? idct_p2s_idx[7:4] :
                            idct_p2s_idx[9:5];

    wire [9:0] idct_p2s_idx_next = idct_p2s_idx + 1;
    assign idct_p2s_x_next = (idct_p2s_log2 == 2) ? idct_p2s_idx_next[1:0] :
                             (idct_p2s_log2 == 3) ? idct_p2s_idx_next[2:0] :
                             (idct_p2s_log2 == 4) ? idct_p2s_idx_next[3:0] :
                             idct_p2s_idx_next[4:0];
    assign idct_p2s_y_next = (idct_p2s_log2 == 2) ? idct_p2s_idx_next[3:2] :
                             (idct_p2s_log2 == 3) ? idct_p2s_idx_next[5:3] :
                             (idct_p2s_log2 == 4) ? idct_p2s_idx_next[7:4] :
                             idct_p2s_idx_next[9:5];

    wire       idct_p2s_ready;

    wire p2s_rd_en_w  = p2s_prep || (p2s_active && fwd_quant_in_ready_0 && !p2s_cur_last);
    wire idct_rd_en_w = idct_p2s_prep || (idct_p2s_active && !idct_zero_bypass && idct_p2s_ready && (idct_p2s_idx != idct_p2s_max));
    assign dct_stream_out_rd_en0   = p2s_rd_en_w || idct_rd_en_w;
    assign dct_stream_out_rd_en1   = p2s_rd_en_w;
    assign dct_stream_out_rd_addr0 = p2s_rd_en_w ? {p2s_y0, p2s_x0}
                                                 : (idct_p2s_prep ? 10'd0 : {idct_p2s_y_next, idct_p2s_x_next});
    assign dct_stream_out_rd_addr1 = {p2s_y1, p2s_x1};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            idct_p2s_prep    <= 1'b0;
            idct_p2s_active  <= 1'b0;
            idct_zero_bypass <= 1'b0;
            idct_p2s_idx     <= 10'd0;
            idct_p2s_max     <= 10'd0;
            idct_p2s_log2    <= 3'd0;
        end else if (ctu_frame_start) begin
            idct_p2s_prep    <= 1'b0;
            idct_p2s_active  <= 1'b0;
            idct_zero_bypass <= 1'b0;
        end else begin
            if (idct_out_valid) begin // Triggered when IDCT finishes; fetch [0][0] from out_buf_ram
                idct_p2s_prep    <= 1'b1;
                idct_p2s_active  <= 1'b0;
                idct_zero_bypass <= 1'b0;
                idct_p2s_idx     <= 10'd0;
                idct_p2s_max     <= (10'd1 << (idct_out_tu_size_log2 * 2)) - 10'd1;
                idct_p2s_log2    <= idct_out_tu_size_log2;
            end else if (idct_p2s_prep) begin
                idct_p2s_prep    <= 1'b0;
                idct_p2s_active  <= 1'b1;
            end else if (tu_zero_cbf_bypass) begin // Zero-CBF Y/Cb/Cr or skipped CU: skip IDCT pass
                idct_p2s_prep    <= 1'b0;
                idct_p2s_active  <= 1'b1;
                idct_zero_bypass <= 1'b1;
                idct_p2s_idx     <= 10'd0;
                idct_p2s_max     <= (10'd1 << (dct_out_tu_size_log2 * 2)) - 10'd1;
                idct_p2s_log2    <= dct_out_tu_size_log2;
            end else if (idct_p2s_active && idct_p2s_ready) begin
                if (idct_p2s_idx == idct_p2s_max) begin
                    idct_p2s_active  <= 1'b0;
                    idct_zero_bypass <= 1'b0;
                end else begin
                    idct_p2s_idx   <= idct_p2s_idx + 10'd1;
                end
            end
        end
    end

    // Break the weighted-prediction path at the RAM input on both wrappers.
    // The bank and address travel with the pixel while the residual is in flight.
    recon_unit #(.PIXEL_WIDTH(PIXEL_WIDTH),
                 .REGISTER_PRED_WR(1)) u_recon_unit (
        .depth_code(depth_code),
        .clk              (clk),
        .rst_n            (rst_n),
        .comp             (tq_tu_comp), // Fixed: Automatically routes reconstruction to active Stage-2 color plane
        .pred_valid       (pred_valid),
        .pred_ready       (intra_out_ready),
        .pred_pixel       (pred_pixel),
        .pred_x           ({1'b0, active_pred_x[4:0]}),
        .pred_y           ({pred_wr_bank, active_pred_y[4:0]}), // Banked 2x32x32 pred_sram
        .pred_last        (active_pred_last),

        .res_valid        (idct_p2s_active),
        .res_ready        (idct_p2s_ready),
        .res_coeff        (recon_residual),
        .res_x_pu         ({1'b0, idct_p2s_x}),
        .res_y_pu         ({tq_pred_bank, idct_p2s_y}),
        .res_x_ctu        (tq_tu_x + {1'b0, idct_p2s_x}),  // CTU-relative for output positioning
        .res_y_ctu        (tq_tu_y + {1'b0, idct_p2s_y}),
        .res_last         (idct_p2s_idx == idct_p2s_max),
        
        .out_valid        (recon_out_valid),
        .out_ready        (1'b1),
        .out_pixel        (recon_out_pixel),
        .out_x            (recon_out_x),
        .out_y            (recon_out_y),
        .out_last         (recon_out_last),
        .out_comp         (recon_out_comp)
    );

    //-------------------------------------------------------------------------
    // In-loop Filters & Memory Management
    //-------------------------------------------------------------------------

    // SAO parameter outputs (for CABAC syntax_sao)
    wire [5:0]  sao_type_out;
    wire [5:0]  sao_eo_class_out;
    wire [74:0] sao_eo_offset_out;
    wire [14:0] sao_band_pos_out;
    wire [59:0] sao_bo_offset_out;
    wire        sao_merge_left_out;
    wire        sao_merge_up_out;

    // 2-entry SAO Stats FIFO decouples inloop S_STATS from CABAC Backend
    reg [5:0]  sao_fifo_type       [0:1];
    reg [5:0]  sao_fifo_eo_class   [0:1];
    reg [74:0] sao_fifo_eo_offset  [0:1];
    reg [14:0] sao_fifo_band_pos   [0:1];
    reg [59:0] sao_fifo_bo_offset  [0:1];
    reg        sao_fifo_merge_left [0:1];
    reg        sao_fifo_merge_up   [0:1];
    reg        sao_fifo_wr_ptr;
    reg        sao_fifo_rd_ptr;
    reg [1:0]  sao_fifo_count;

    reg [5:0]  latched_sao_type;
    reg [5:0]  latched_sao_eo_class;
    reg [74:0] latched_sao_eo_offset;
    reg [14:0] latched_sao_band_pos;
    reg [59:0] latched_sao_bo_offset;
    reg        latched_sao_merge_left;
    reg        latched_sao_merge_up;

    reg [1:0]  cabac_be_pending_cnt;
    wire       sao_fifo_push = inloop_sao_stats_done;
    // Consume exactly when the backend can launch the SAO command.
    wire       backend_launch = cabac_be_pending_cnt!=0 && !slice_trm_done && !cabac_ctx_init_busy;
    wire       sao_fifo_pop  = (((cabac_be_state == CABAC_BE_IDLE) && backend_launch && cfg_sao_enable) ||
                                (cabac_be_state == CABAC_BE_WAIT_SAO_STATS)) && (sao_fifo_count > 2'd0);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sao_fifo_wr_ptr        <= 1'b0;
            sao_fifo_rd_ptr        <= 1'b0;
            sao_fifo_count         <= 2'd0;
            sao_fifo_type[0]       <= 6'd0;  sao_fifo_type[1]       <= 6'd0;
            sao_fifo_eo_class[0]   <= 6'd0;  sao_fifo_eo_class[1]   <= 6'd0;
            sao_fifo_eo_offset[0]  <= 75'd0; sao_fifo_eo_offset[1]  <= 75'd0;
            sao_fifo_band_pos[0]   <= 15'd0; sao_fifo_band_pos[1]   <= 15'd0;
            sao_fifo_bo_offset[0]  <= 60'd0; sao_fifo_bo_offset[1]  <= 60'd0;
            sao_fifo_merge_left[0] <= 1'b0;  sao_fifo_merge_left[1] <= 1'b0;
            sao_fifo_merge_up[0]   <= 1'b0;  sao_fifo_merge_up[1]   <= 1'b0;
            latched_sao_type       <= 6'd0;
            latched_sao_eo_class   <= 6'd0;
            latched_sao_eo_offset  <= 75'd0;
            latched_sao_band_pos   <= 15'd0;
            latched_sao_bo_offset  <= 60'd0;
            latched_sao_merge_left <= 1'b0;
            latched_sao_merge_up   <= 1'b0;
        end else if (ctu_frame_start) begin
            sao_fifo_wr_ptr        <= 1'b0;
            sao_fifo_rd_ptr        <= 1'b0;
            sao_fifo_count         <= 2'd0;
            latched_sao_type       <= 6'd0;
            latched_sao_eo_class   <= 6'd0;
            latched_sao_eo_offset  <= 75'd0;
            latched_sao_band_pos   <= 15'd0;
            latched_sao_bo_offset  <= 60'd0;
            latched_sao_merge_left <= 1'b0;
            latched_sao_merge_up   <= 1'b0;
        end else begin
            if (sao_fifo_push) begin
                sao_fifo_type[sao_fifo_wr_ptr]       <= sao_type_out;
                sao_fifo_eo_class[sao_fifo_wr_ptr]   <= sao_eo_class_out;
                sao_fifo_eo_offset[sao_fifo_wr_ptr]  <= sao_eo_offset_out;
                sao_fifo_band_pos[sao_fifo_wr_ptr]   <= sao_band_pos_out;
                sao_fifo_bo_offset[sao_fifo_wr_ptr]  <= sao_bo_offset_out;
                sao_fifo_merge_left[sao_fifo_wr_ptr] <= sao_merge_left_out;
                sao_fifo_merge_up[sao_fifo_wr_ptr]   <= sao_merge_up_out;
                sao_fifo_wr_ptr                      <= ~sao_fifo_wr_ptr;
            end
            if (sao_fifo_pop) begin
                latched_sao_type       <= sao_fifo_type[sao_fifo_rd_ptr];
                latched_sao_eo_class   <= sao_fifo_eo_class[sao_fifo_rd_ptr];
                latched_sao_eo_offset  <= sao_fifo_eo_offset[sao_fifo_rd_ptr];
                latched_sao_band_pos   <= sao_fifo_band_pos[sao_fifo_rd_ptr];
                latched_sao_bo_offset  <= sao_fifo_bo_offset[sao_fifo_rd_ptr];
                latched_sao_merge_left <= sao_fifo_merge_left[sao_fifo_rd_ptr];
                latched_sao_merge_up   <= sao_fifo_merge_up[sao_fifo_rd_ptr];
                sao_fifo_rd_ptr        <= ~sao_fifo_rd_ptr;
            end
            case ({sao_fifo_push, sao_fifo_pop})
                2'b10:   sao_fifo_count <= sao_fifo_count + 2'd1;
                2'b01:   sao_fifo_count <= sao_fifo_count - 2'd1;
                default: sao_fifo_count <= sao_fifo_count;
            endcase
        end
    end

    //-------------------------------------------------------------------------
    // Frame Completion Synchronization (actual logic)
    // Wait for BOTH cabac_flush_done AND inloop filter dump done
    //-------------------------------------------------------------------------
    reg cabac_finished;
    reg recon_finished;
    reg recon_finished_d1;
    reg recon_finished_d2;
    reg slice_done_seen;
    reg [15:0] inloop_ctus_done_count;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cabac_finished         <= 1'b0;
            recon_finished         <= 1'b0;
            recon_finished_d1      <= 1'b0;
            recon_finished_d2      <= 1'b0;
            slice_done_seen        <= 1'b0;
            inloop_ctus_done_count <= 16'd0;
        end else if (ctu_frame_start) begin
            cabac_finished         <= 1'b0;
            recon_finished         <= 1'b0;
            recon_finished_d1      <= 1'b0;
            recon_finished_d2      <= 1'b0;
            slice_done_seen        <= 1'b0;
            inloop_ctus_done_count <= 16'd0;
        end else begin
            recon_finished_d1 <= recon_finished;
            recon_finished_d2 <= recon_finished_d1;
            if ((framed ? stage_done : cabac_flush_done) && !more_segments) cabac_finished  <= 1'b1;
            if (slice_frame_done) slice_done_seen <= 1'b1;
            if (inloop_ctu_done) begin
                inloop_ctus_done_count <= inloop_ctus_done_count + 16'd1;
                if (inloop_ctus_done_count + 16'd1 >= total_frame_ctus) begin
                    recon_finished <= 1'b1;
                end
            end
        end
    end

    pic_hash_calc #(
        .PIXEL_WIDTH(PIXEL_WIDTH),.FRAME_WIDTH(FRAME_WIDTH),.FRAME_HEIGHT(FRAME_HEIGHT)) u_pic_hash_calc (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .clk(clk), .rst_n(rst_n), .frame_clear(gop_frame_start),
        .start(eff_sei_hash_enable && recon_finished && frame_committed),
        .active(pic_hash_active), .request(hash_req), .ready(fs_req_ready),
        .x(hash_x), .y(hash_y_pos), .comp(hash_comp), .count(hash_count),
        .valid(fs_sample_valid), .last(fs_sample_last), .pixel(fs_sample),
        .hash_valid         (pic_hash_valid),
        .hash_y             (pic_hash_y),
        .hash_cb            (pic_hash_cb),
        .hash_cr            (pic_hash_cr),
        .active_width       (active_w),
        .active_height      (active_h)
    );

    wire combined_frame_done = ibc_idle && cabac_finished && recon_finished && frame_committed && ((pcm_enabled || tq_enabled || segmented || framed) ? (slice_done_seen && nal_writer_ready) : (!eff_sei_hash_enable || slice_done_seen));
    reg  combined_frame_done_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) combined_frame_done_d <= 1'b0;
        else combined_frame_done_d <= combined_frame_done;
    end
    
    // synthesis translate_off
    always @(posedge clk) begin
        if (rst_n && combined_frame_done && !combined_frame_done_d)
            $display("Time=%0t: [HEVC_TOP] sync_frame_done_pulse asserted! cabac_finished=%b, recon_finished=%b", $time, cabac_finished, recon_finished);
`ifndef QUIET_SIM
        if (rst_n && ctu_frame_done)
            $display("Time=%0t: [HEVC_TOP] ctu_frame_done asserted from ctu_raster_scan", $time);
        if (rst_n && inloop_ctu_done)
            $display("Time=%0t: [HEVC_TOP] inloop_ctu_done asserted from inloop_filters", $time);
`endif
    end
    // synthesis translate_on
    assign sync_frame_done_pulse = combined_frame_done && !combined_frame_done_d;
    assign frame_done            = sync_frame_done_pulse;

    // synthesis translate_off
    always @(posedge clk) begin
        if (recon_out_valid) begin
            /* $display("# [%0t] RECON: comp=%0d x=%0d y=%0d pred=%0d, res=%0d, out=%0d",
                     $time, recon_out_comp, recon_out_x, recon_out_y,
                     u_recon_unit.pred_read_data, residual_data, recon_out_pixel); */
        end
    end
    // synthesis translate_on

    reg inloop_in_valid_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) inloop_in_valid_d <= 1'b0;
        else inloop_in_valid_d <= inloop_in_valid;
    end

    // Compute CU size_log2 from cu_size for map_update
    wire [2:0] map_update_size_log2_w = (map_update_size_r >= 7'd64) ? 3'd6 :
                                         (map_update_size_r >= 7'd32) ? 3'd5 :
                                         (map_update_size_r >= 7'd16) ? 3'd4 :
                                         (map_update_size_r >= 7'd8)  ? 3'd3 : 3'd2;

    decoder_inloop_filters #(
        .PIXEL_WIDTH(PIXEL_WIDTH),
        .FRAME_WIDTH      (FRAME_WIDTH),
        .FRAME_HEIGHT     (FRAME_HEIGHT)
    ) u_inloop_filters (
        .depth_code(depth_code),
        .monochrome(monochrome),.chroma_format(active_format[1:0]),
        .slice_heads      (top_blocked),.xheads(xheads),.yheads(yheads),
        .clk              (clk),
        .rst_n            (rst_n),
        .ctu_x            (ctu_x),
        .ctu_y            (ctu_y),
        .ctu_addr         (ctu_addr),
        .frame_width_px   (frame_width_px),
        .frame_height_px  (frame_height_px),
        .in_valid         (inloop_in_valid),
        .in_pixel         (inloop_in_pixel),
        .in_x             (inloop_in_x),
        .in_y             (inloop_in_y),
        .in_comp          (inloop_in_comp),
        .orig_in_valid    (inloop_in_valid_d),
        .orig_in_y        (orig_y_data_q),
        .orig_in_u        (orig_u_data_q),
        .orig_in_v        (orig_v_data_q),
        .sao_enable       (cfg_sao_enable),
        .ctu_qp           (ctu_eff_qp),
        .sao_stats_done   (inloop_sao_stats_done),
        .map_protected(latched_bypass || latched_pcm), .map_palette(latched_palette),
        .map_update_valid (map_update_valid_r),
        .map_update_cbf_only(map_update_cbf_only_r),
        .map_update_x     (map_update_x_r),
        .map_update_y     (map_update_y_r),
        .map_update_size_log2(map_update_size_log2_w),
        .map_update_comp  (map_update_comp_r),
        .map_update_cbf   (map_update_cbf_r),
        .map_update_pred_mode(map_update_pred_mode_r),
        .map_update_qp    (map_update_qp_r),
        .map_update_mvx      (map_update_mvx_r),
        .map_update_mvy      (map_update_mvy_r),
        .map_update_mvx_l1   (map_update_mvx_l1_r),
        .map_update_mvy_l1   (map_update_mvy_l1_r),
        .map_update_ref_l0   (map_update_ref_l0_r),
        .map_update_ref_l1   (map_update_ref_l1_r),
        .map_update_bi_pred  (map_update_bi_pred_r),
        .map_update_rect_en   (map_update_rect_en_r),
        .map_update_w_4x4     (map_update_w_4x4_r),
        .map_update_h_4x4     (map_update_h_4x4_r),
        .map_update_no_tu_ver (map_update_no_tu_ver_r),
        .map_update_no_tu_hor (map_update_no_tu_hor_r),
        .beta_offset_div2    (eff_db_ctrl_en ? eff_db_beta_offset_div2 : 4'sd0),
        .tc_offset_div2      (eff_db_ctrl_en ? eff_db_tc_offset_div2   : 4'sd0),
        .pps_cb_qp_offset    (eff_pps_cb_off_r),
        .pps_cr_qp_offset    (eff_pps_cr_off_r),
        .out_valid        (filter_out_valid),
        .out_ready        (filter_out_ready),
        .out_pixel        (filter_out_pixel),
        .out_comp         (filter_out_comp),
        .out_abs_x        (filter_out_x),
        .out_abs_y        (filter_out_y),
        .out_sao_type       (sao_type_out),
        .out_eo_class       (sao_eo_class_out),
        .out_eo_offset      (sao_eo_offset_out),
        .out_band_pos       (sao_band_pos_out),
        .out_bo_offset      (sao_bo_offset_out),
        .out_sao_merge_left (sao_merge_left_out),
        .out_sao_merge_up   (sao_merge_up_out),
        .inloop_ctu_done    (inloop_ctu_done),
        .inloop_ready       (inloop_ready),
        .active_ctu_cols    (active_ctu_cols),
        .active_ctu_rows    (active_ctu_rows),
        .seq_clear          (core_encode_start)
    );

    wire  dpb_axi_awvalid;
    wire  dpb_axi_awready;
    wire [32:0] dpb_axi_awaddr;
    wire [7:0] dpb_axi_awlen;
    wire [2:0] dpb_axi_awsize;
    wire [1:0] dpb_axi_awburst;
    wire  dpb_axi_wvalid;
    wire  dpb_axi_wready;
    wire [255:0] dpb_axi_wdata;
    wire [31:0] dpb_axi_wstrb;
    wire  dpb_axi_wlast;
    wire  dpb_axi_bvalid;
    wire  dpb_axi_bready;
    wire  dpb_axi_arvalid;
    wire  dpb_axi_arready;
    wire [32:0] dpb_axi_araddr;
    wire [7:0] dpb_axi_arlen;
    wire [2:0] dpb_axi_arsize;
    wire [1:0] dpb_axi_arburst;
    wire  dpb_axi_rvalid;
    wire  dpb_axi_rready;
    wire [255:0] dpb_axi_rdata;
    wire  dpb_axi_rlast;

    // Display-order capture runs only between pictures. Replay reads share
    // the DPB master at burst boundaries with both search and reconstruction.
    wire capturing,src_awvalid,src_wvalid,src_bready;
    wire [32:0] src_awaddr,src_araddr;
    wire [255:0] src_wdata,src_rdata;
    wire src_arvalid,src_arready,src_rvalid,src_rready;
    wire spool_awvalid,spool_wvalid,spool_bready,spool_arvalid,spool_arready,spool_rvalid,spool_rready;
    wire [32:0] spool_awaddr,spool_araddr;
    wire [255:0] spool_wdata,spool_rdata;

    // Preserve the AW and W owner from the first VALID through B, even
    // under independent channel stalls. Alternate owners at responses.
    reg wr_locked,wr_owner,prefer_spool;
    wire normal_aw=capturing ? src_awvalid : dpb_axi_awvalid;
    wire normal_w=capturing ? src_wvalid : dpb_axi_wvalid;
    wire spool_sel=wr_locked ? wr_owner :
        ((spool_awvalid || spool_wvalid) && (prefer_spool || !(normal_aw || normal_w)));
    always @(posedge clk) begin
        if(!rst_n) begin wr_locked<=0; wr_owner<=0; prefer_spool<=0; end
        else if(axi_bvalid && axi_bready) begin
            wr_locked<=0; prefer_spool<=!spool_sel;
        end else if(axi_awvalid || axi_wvalid) begin
            wr_locked<=1; wr_owner<=spool_sel;
        end
    end
    assign axi_awvalid=spool_sel ? spool_awvalid : normal_aw;
    assign dpb_axi_awready=!spool_sel && !capturing && axi_awready;
    assign axi_awaddr=spool_sel ? spool_awaddr : capturing ? src_awaddr : dpb_axi_awaddr;
    assign axi_awlen=spool_sel || capturing ? 0 : dpb_axi_awlen;
    assign axi_awsize=spool_sel || capturing ? 5 : dpb_axi_awsize;
    assign axi_awburst=spool_sel || capturing ? 1 : dpb_axi_awburst;
    assign axi_wvalid=spool_sel ? spool_wvalid : normal_w;
    assign dpb_axi_wready=!spool_sel && !capturing && axi_wready;
    assign axi_wdata=spool_sel ? spool_wdata : capturing ? src_wdata : dpb_axi_wdata;
    assign axi_wstrb=spool_sel || capturing ? 32'hffffffff : dpb_axi_wstrb;
    assign axi_wlast=spool_sel || capturing ? 1 : dpb_axi_wlast;
    assign dpb_axi_bvalid=!spool_sel && !capturing && axi_bvalid;
    assign axi_bready=spool_sel ? spool_bready : capturing ? src_bready : dpb_axi_bready;
    // The segment scratch and the IBC surface are disjoint single-beat
    // clients. Each gets a turn at the existing spool port. The outer
    // arbitration still protects the DPB, replay and capture paths.
    wire seg_awvalid,seg_awready,seg_wvalid,seg_wready,seg_bvalid,seg_bready;
    wire seg_arvalid,seg_arready,seg_rvalid,seg_rready;
    wire [32:0] seg_awaddr,seg_araddr;
    wire [255:0] seg_wdata,word_rdata;
    wire ibc_awvalid,ibc_awready,ibc_wvalid,ibc_wready,ibc_bvalid,ibc_bready;
    wire ibc_arvalid,ibc_arready,ibc_rvalid,ibc_rready;
    wire [32:0] ibc_awaddr,ibc_araddr;
    wire [255:0] ibc_wdata;
    wire ibc_req_valid,ibc_rsp_valid,ibc_rsp_ready,ibc_rsp_local;
    wire ibc_match;
    wire [8:0] ibc_candidate_x,ibc_candidate_y;

    axi_word_arbiter u_word_arb (
        .clk(clk),.rst_n(rst_n),
        .p_awvalid({ibc_awvalid,seg_awvalid}),.p_awready({ibc_awready,seg_awready}),
        .p_awaddr({ibc_awaddr,seg_awaddr}),
        .p_wvalid({ibc_wvalid,seg_wvalid}),.p_wready({ibc_wready,seg_wready}),
        .p_wdata({ibc_wdata,seg_wdata}),
        .p_bvalid({ibc_bvalid,seg_bvalid}),.p_bready({ibc_bready,seg_bready}),
        .p_arvalid({ibc_arvalid,seg_arvalid}),.p_arready({ibc_arready,seg_arready}),
        .p_araddr({ibc_araddr,seg_araddr}),
        .p_rvalid({ibc_rvalid,seg_rvalid}),.p_rready({ibc_rready,seg_rready}),.p_rdata(word_rdata),
        .awvalid(spool_awvalid),.awready(spool_sel && axi_awready),.awaddr(spool_awaddr),
        .wvalid(spool_wvalid),.wready(spool_sel && axi_wready),.wdata(spool_wdata),
        .bvalid(spool_sel && axi_bvalid),.bready(spool_bready),
        .arvalid(spool_arvalid),.arready(spool_arready),.araddr(spool_araddr),
        .rvalid(spool_rvalid),.rready(spool_rready),.rdata(spool_rdata)
    );

    generate if (EXTENDED_PROFILE_EN) begin : current_picture
        wire ready,query,result_valid,hit,req_ready;
        wire [8:0] ref_x,ref_y;
        wire [11:0] req_ctu;
        wire [3:0] req_x,req_y;
        wire [159:0] rsp_data;
        wire bank_ready;
        assign ibc_ctu_ready = !ibc_enabled || (bank_ready && ready);

        // Retain the first four original luma samples of each 8x8 for
        // hash lookup. Bank lifetime follows the existing source CTUs.
        (* ram_style = "distributed" *) reg [39:0] anchors [0:127];
        wire [6:0] anchor_index = {orig_rd_bank,cu_y[5:3],cu_x[5:3]};
        wire [39:0] original = anchors[anchor_index];
        always @(posedge clk) begin
            if (ibc_enabled && core_in_valid && core_in_ready &&
                orig_write_ptr[8:6] == 0 && orig_write_ptr[2:0] == 3)
                anchors[{orig_wr_bank,orig_write_ptr[11:9],orig_write_ptr[5:3]}] <=
                    {core_in_pixel_y[9:0],orig_me_pack_buf[2*PIXEL_WIDTH+:10],
                     orig_me_pack_buf[PIXEL_WIDTH+:10],orig_me_pack_buf[9:0]};
        end

        ibc_directory u_directory (
            .clk(clk),.rst_n(rst_n),.enable(ibc_enabled),.frame_start(ctu_frame_start),
            .ctu_start(ctu_begin_pulse),.scope_start(xheads[ctu_x] && top_blocked[ctu_y]),
            .ctu_x(ctu_x),.ctu_y(ctu_y),.chroma(active_format[1:0]),
            .pixel_valid(inloop_in_valid),.pixel_comp(inloop_in_comp),
            .pixel_x(inloop_in_x[5:0]),.pixel_y(inloop_in_y[5:0]),.pixel(inloop_in_pixel[9:0]),
            .ready(ready),.query(query),.query_samples(original),.result_valid(result_valid),
            .hit(hit),.ref_x(ref_x),.ref_y(ref_y)
        );

        // The probe hands the surface port to the PU trial only after
        // its response is consumed. Ownership holds through CU acceptance.
        wire probe_done,probe_req,probe_ready,trial_req,trial_ready;
        wire [11:0] probe_ctu,trial_ctu;
        wire [3:0] probe_x,probe_y,trial_x,trial_y;
        wire [1:0] trial_comp;
        assign ibc_req_valid=probe_done ? trial_req : probe_req;
        assign ibc_rsp_ready=probe_done ? trial_ready : probe_ready;
        assign req_ctu=probe_done ? trial_ctu : probe_ctu;
        assign req_x=probe_done ? trial_x : probe_x;
        assign req_y=probe_done ? trial_y : probe_y;

        wire predictor_ready;
        wire signed [15:0] pred_x,pred_y;
        ibc_amvp u_ibc_amvp (
            .clk(clk),.rst_n(rst_n),.start(ibc_query_pipe[2]),
            .l0(query_l0),.l1(query_l1),.idx0(query_idx0),.idx1(query_idx1),
            .x0(query_x0),.y0(query_y0),.x1(query_x1),.y1(query_y1),
            .ref_long(ref_long),.temporal_enable(use_tmvp && ctu_slice_type!=SLICE_I),
            .no_backward(no_backward),.col_from_l0(col_from_l0),
            .col_br(mf_br),.col_ctr(mf_ctr),.col_poc(pic_order[col_slot]),
            .valid(predictor_ready),.pred_x(pred_x),.pred_y(pred_y)
        );
        reg [31:0] normal_cost;
        always @(posedge clk) if(md_mode_valid) normal_cost<=md_best_rd_cost;

        ibc_trial u_trial (
            .clk(clk),.rst_n(rst_n),.enable(ibc_enabled),
            .request(probe_done),.accept(trigger_leaf_cu),
            .x({ctu_x,cu_x[5:0]}),.y({ctu_y,cu_y[5:0]}),
            .width(active_w),.height(active_h),.cols(active_ctu_cols),.size(cu_size),
            .xheads(xheads),.yheads(top_blocked),.chroma(active_format[1:0]),.ten_bit(depth_code==1),
            .match(ibc_match),.candidate_x(ibc_candidate_x),.candidate_y(ibc_candidate_y),
            .query(ibc_mv_request),.pred_valid(predictor_ready),.pred_x(pred_x),.pred_y(pred_y),
            .lambda_q8(md_lambda_mode_q8),.normal_cost(normal_cost),
            .decided(ibc_decided),.win(ibc_win),.exact_copy(ibc_exact),.dx(ibc_dx),.dy(ibc_dy),
            .mvd_x(ibc_mvd_x),.mvd_y(ibc_mvd_y),
            .req_valid(trial_req),.req_ready(req_ready && probe_done),.req_ctu(trial_ctu),
            .req_comp(trial_comp),.req_x(trial_x),.req_y(trial_y),
            .rsp_valid(ibc_rsp_valid && probe_done),.rsp_ready(trial_ready),.rsp_data(rsp_data),
            .orig_read(ibc_orig_read),.orig_x(ibc_orig_x),.orig_y(ibc_orig_y),
            .orig_y_q(orig_y_data_q[9:0]),.orig_u_q(orig_u_data_q[9:0]),.orig_v_q(orig_v_data_q[9:0]),
            .tu_start(tu_valid && tu_ready_signal && latched_ibc),.tu_comp(tu_comp),
            .tu_x(mc_tu_rel_x_w[4:0]),.tu_y(mc_tu_rel_y_w[4:0]),.tu_log2(tu_size_log2),
            .out_valid(ibc_out_valid),.out_x(ibc_out_x),.out_y(ibc_out_y),
            .out_last(ibc_out_last),.out_pixel(ibc_out_pixel)
        );

        ibc_probe u_probe (
            .clk(clk),.rst_n(rst_n),.enable(ibc_enabled),.frame_start(ctu_frame_start),
            .start(leaf_cu_start && rqt_cu_ready && (md_mode_valid || md_result_latched)),
            .accept(trigger_leaf_cu),.x({ctu_x,cu_x[5:3]}),.y({ctu_y,cu_y[5:3]}),
            .cols(active_ctu_cols),.samples(original),.done(probe_done),.match(ibc_match),
            .candidate_x(ibc_candidate_x),.candidate_y(ibc_candidate_y),
            .query(query),.ready(ready),.result_valid(result_valid),.hit(hit),
            .ref_x(ref_x),.ref_y(ref_y),
            .req_valid(probe_req),.req_ready(req_ready && !probe_done),.req_ctu(probe_ctu),
            .req_x(probe_x),.req_y(probe_y),.rsp_valid(ibc_rsp_valid && !probe_done),.rsp_ready(probe_ready),
            .rsp_data(rsp_data)
        );
        ibc_surface u_surface (
            .clk(clk),.rst_n(rst_n),.enable(ibc_enabled),.frame_start(ctu_frame_start),
            .ctu_start(ctu_begin_pulse),.seal(fe_ctu_recon_done_d1),
            .ctu_ready(bank_ready),.idle(ibc_idle),.base(active_ibc_base),
            .chroma(active_format[1:0]),.ctu_addr(ctu_addr[11:0]),.width(fe_eff_w),.height(fe_eff_h),
            .pixel_valid(inloop_in_valid),.pixel_comp(inloop_in_comp),
            .pixel_x(inloop_in_x[5:0]),.pixel_y(inloop_in_y[5:0]),.pixel(inloop_in_pixel[9:0]),
            .req_valid(ibc_req_valid),.req_ready(req_ready),.req_ctu(req_ctu),
            .req_comp(probe_done ? trial_comp : 2'd0),.req_x(req_x),.req_y(req_y),.rsp_valid(ibc_rsp_valid),
            .rsp_ready(ibc_rsp_ready),.rsp_local(ibc_rsp_local),.rsp_data(rsp_data),
            .awvalid(ibc_awvalid),.awready(ibc_awready),.awaddr(ibc_awaddr),
            .wvalid(ibc_wvalid),.wready(ibc_wready),.wdata(ibc_wdata),
            .bvalid(ibc_bvalid),.bready(ibc_bready),
            .arvalid(ibc_arvalid),.arready(ibc_arready),.araddr(ibc_araddr),
            .rvalid(ibc_rvalid),.rready(ibc_rready),.rdata(word_rdata)
        );
    end else begin : temporal_only
        assign ibc_ctu_ready = 1;
        assign ibc_idle = 1;
        assign ibc_decided = 1;
        assign ibc_win=0;
        assign ibc_exact=0;
        assign ibc_mv_request=0;
        assign ibc_orig_read=0;
        assign ibc_orig_x=0;
        assign ibc_orig_y=0;
        assign ibc_dx=0;
        assign ibc_dy=0;
        assign ibc_mvd_x=0;
        assign ibc_mvd_y=0;
        assign ibc_out_valid=0;
        assign ibc_out_x=0;
        assign ibc_out_y=0;
        assign ibc_out_pixel=0;
        assign ibc_out_last=0;
        assign ibc_match = 0;
        assign ibc_candidate_x = 0;
        assign ibc_candidate_y = 0;
        assign ibc_req_valid = 0;
        assign ibc_rsp_valid = 0;
        assign ibc_rsp_local = 0;
        assign ibc_rsp_ready = 0;
        assign ibc_awvalid = 0;
        assign ibc_awaddr = 0;
        assign ibc_wvalid = 0;
        assign ibc_wdata = 0;
        assign ibc_bready = 0;
        assign ibc_arvalid = 0;
        assign ibc_araddr = 0;
        assign ibc_rready = 0;
    end endgenerate

    wire replay_arvalid,replay_arready,replay_rvalid,replay_rready,replay_rlast;
    wire [32:0] replay_araddr;
    wire [255:0] replay_rdata;
    wire [7:0] replay_arlen;
    wire [2:0] replay_arsize;
    wire [1:0] replay_arburst;

    source_reorder #(.WIDTH(FRAME_WIDTH),.HEIGHT(FRAME_HEIGHT),
        .EXTENDED_PROFILE_EN(EXTENDED_PROFILE_EN)) u_source (
        .clk(clk),.rst_n(rst_n),.start(core_encode_start),.enable(buffered),.xheads(xheads),.yheads(yheads),
        .mean(source_mean),.request(source_request),.ready(source_ready),.poc(gop_frame_poc),.play(gop_frame_start),
        .in_valid(in_valid),.in_ready(in_ready),.pixel(source_pixel),
        .out_valid(core_in_valid),.out_ready(core_in_ready),
        .sample(replay_pixel),
        .capturing(capturing),.awvalid(src_awvalid),.awaddr(src_awaddr),.awready(!spool_sel && axi_awready),
        .wvalid(src_wvalid),.wdata(src_wdata),.wready(!spool_sel && axi_wready),.bvalid(!spool_sel && axi_bvalid),.bready(src_bready),
        .arvalid(src_arvalid),.araddr(src_araddr),.arready(src_arready),
        .rvalid(src_rvalid),.rdata(src_rdata),.rready(src_rready),
        .active_cols(active_ctu_cols),.active_rows(active_ctu_rows),
        .active_total_ctus(active_total_ctus),.active_orig_base(active_orig_base)
    );
    axi_read_arbiter u_replay_arb (
        .clk(clk),.rst_n(rst_n),
        .p0_arvalid(dpb_axi_arvalid),.p0_arready(dpb_axi_arready),.p0_araddr(dpb_axi_araddr),
        .p0_arlen(dpb_axi_arlen),.p0_arsize(dpb_axi_arsize),.p0_arburst(dpb_axi_arburst),
        .p0_rvalid(dpb_axi_rvalid),.p0_rready(dpb_axi_rready),.p0_rdata(dpb_axi_rdata),.p0_rlast(dpb_axi_rlast),
        .p1_arvalid(src_arvalid),.p1_arready(src_arready),.p1_araddr(src_araddr),
        .p1_arlen(8'd0),.p1_arsize(3'd5),.p1_arburst(2'd1),
        .p1_rvalid(src_rvalid),.p1_rready(src_rready),.p1_rdata(src_rdata),.p1_rlast(),
        .m_arvalid(replay_arvalid),.m_arready(replay_arready),.m_araddr(replay_araddr),
        .m_arlen(replay_arlen),.m_arsize(replay_arsize),.m_arburst(replay_arburst),
        .m_rvalid(replay_rvalid),.m_rready(replay_rready),.m_rdata(replay_rdata),.m_rlast(replay_rlast)
    );
    axi_read_arbiter u_stage_arb (
        .clk(clk),.rst_n(rst_n),
        .p0_arvalid(replay_arvalid),.p0_arready(replay_arready),.p0_araddr(replay_araddr),
        .p0_arlen(replay_arlen),.p0_arsize(replay_arsize),.p0_arburst(replay_arburst),
        .p0_rvalid(replay_rvalid),.p0_rready(replay_rready),.p0_rdata(replay_rdata),.p0_rlast(replay_rlast),
        .p1_arvalid(spool_arvalid),.p1_arready(spool_arready),.p1_araddr(spool_araddr),
        .p1_arlen(8'd0),.p1_arsize(3'd5),.p1_arburst(2'd1),
        .p1_rvalid(spool_rvalid),.p1_rready(spool_rready),.p1_rdata(spool_rdata),.p1_rlast(),
        .m_arvalid(axi_arvalid),.m_arready(axi_arready),.m_araddr(axi_araddr),
        .m_arlen(axi_arlen),.m_arsize(axi_arsize),.m_arburst(axi_arburst),
        .m_rvalid(axi_rvalid),.m_rready(axi_rready),.m_rdata(axi_rdata),.m_rlast(axi_rlast)
    );

    frame_store #(
        .PIXEL_WIDTH(PIXEL_WIDTH),
        .FRAME_WIDTH(FRAME_WIDTH),
        .FRAME_HEIGHT(FRAME_HEIGHT)
    ) u_frame_store (
        .chroma_format(active_format[1:0]),
        .clk              (clk),
        .rst_n            (rst_n),
        .alloc_valid      (alloc_valid),
        .alloc_ready      (alloc_ready),
        .alloc_poc        (alloc_poc),
        .alloc_slot       (alloc_slot),
        .free_valid       (free_valid),
        .free_slot        (free_slot),
        .ref_l0           (ref_l0),
        .ref_l1           (ref_l1),
        .ref_l0_count     (ref_l0_count),
        .ref_l1_count     (ref_l1_count),
        
        .wr_valid         (filter_out_valid),
        .wr_ready         (filter_out_ready),
        .wr_pixel         (filter_out_pixel),
        .wr_x             (filter_out_x),
        .wr_y             (filter_out_y),
        .wr_comp          (filter_out_comp),
        .wr_slot          (latched_wr_slot),
        .wr_last          (recon_finished && !recon_finished_d1),
        .frame_committed  (frame_committed),
        .sequence_clear   (core_encode_start),
        .rd_req_valid     (pic_hash_active ? hash_req : mc_req),
        .rd_req_ready     (fs_req_ready),
        .rd_slot          (pic_hash_active ? latched_wr_slot : mc_active_slot),
        .rd_x             (pic_hash_active ? $signed({1'b0,hash_x}) : mc_base_x_r-halo),
        .rd_y             (pic_hash_active ? $signed({1'b0,hash_y_pos}) : mc_base_y_r-halo),
        .rd_blk_w         (pic_hash_active ? hash_count : fetch_w),
        .rd_blk_h         (pic_hash_active ? 7'd1 : fetch_h),
        .rd_comp          (pic_hash_active ? hash_comp : reg_tu_comp),
        .rd_resp_valid    (fs_sample_valid),
        .rd_resp_ready    (1'b1),
        .rd_resp_pixel    (fs_sample),
        .rd_resp_last     (fs_sample_last),

        .cache_valid      (),
        .cache_pixel      (),
        .cache_x          (),
        .cache_y          (),
        .cache_comp       (),

        .axi_awvalid      (dpb_axi_awvalid),
        .axi_awready      (dpb_axi_awready),
        .axi_awaddr       (dpb_axi_awaddr),
        .axi_awlen        (dpb_axi_awlen),
        .axi_awsize       (dpb_axi_awsize),
        .axi_awburst      (dpb_axi_awburst),
        .axi_wvalid       (dpb_axi_wvalid),
        .axi_wready       (dpb_axi_wready),
        .axi_wdata        (dpb_axi_wdata),
        .axi_wstrb        (dpb_axi_wstrb),
        .axi_wlast        (dpb_axi_wlast),
        .axi_bvalid       (dpb_axi_bvalid),
        .axi_bready       (dpb_axi_bready),
        .axi_arvalid      (fs_arvalid),
        .axi_arready      (fs_arready),
        .axi_araddr       (fs_araddr),
        .axi_arlen        (fs_arlen),
        .axi_arsize       (fs_arsize),
        .axi_arburst      (fs_arburst),
        .axi_rvalid       (fs_rvalid),
        .axi_rready       (fs_rready),
        .axi_rdata        (fs_rdata),
        .axi_rlast        (fs_rlast),
        .active_frame_width (active_w),
        .active_frame_height(active_h),
        .active_cb_off      (active_cb_off),
        .active_cr_off      (active_cr_off),
        .active_slot_stride (active_slot_stride)
    );

    // fs_arvalid etc moved to top
    axi_read_arbiter u_axi_read_arbiter (
        .clk              (clk),
        .rst_n            (rst_n),
        .p0_arvalid       (ip_arvalid),
        .p0_arready       (ip_arready),
        .p0_araddr        (ip_araddr),
        .p0_arlen         (ip_arlen),
        .p0_arsize        (ip_arsize),
        .p0_arburst       (ip_arburst),
        .p0_rvalid        (ip_rvalid),
        .p0_rready        (ip_rready),
        .p0_rdata         (ip_rdata),
        .p0_rlast         (ip_rlast),
        
        .p1_arvalid       (fs_arvalid),
        .p1_arready       (fs_arready),
        .p1_araddr        (fs_araddr),
        .p1_arlen         (fs_arlen),
        .p1_arsize        (fs_arsize),
        .p1_arburst       (fs_arburst),
        .p1_rvalid        (fs_rvalid),
        .p1_rready        (fs_rready),
        .p1_rdata         (fs_rdata),
        .p1_rlast         (fs_rlast),
        
        .m_arvalid        (dpb_axi_arvalid),
        .m_arready        (dpb_axi_arready),
        .m_araddr         (dpb_axi_araddr),
        .m_arlen          (dpb_axi_arlen),
        .m_arsize         (dpb_axi_arsize),
        .m_arburst        (dpb_axi_arburst),
        .m_rvalid         (dpb_axi_rvalid),
        .m_rready         (dpb_axi_rready),
        .m_rdata          (dpb_axi_rdata),
        .m_rlast          (dpb_axi_rlast)
    );

    //-------------------------------------------------------------------------
    // Entropy & Output
    //-------------------------------------------------------------------------
    //-------------------------------------------------------------------------
    // 2-Bank Packed Coefficient Buffer (2 x 8192 x 16b) + RQT Engine
    //-------------------------------------------------------------------------
    // Within each 8192-entry CU bank b (bit[13] = b):
    //   - Luma  (bit[12] = 0):      {b, 1'b0, calc_rqt_y_offset(slot, cu_l2) | scan_idx[9:0]}   (0..4095)
    //   - Cb    (bits[12:10]=3'b100):{b, 3'b100, calc_rqt_c_offset(slot, cu_l2) | scan_idx[7:0]} (4096..5119)
    //   - Cr    (bits[12:10]=3'b101):{b, 3'b101, calc_rqt_c_offset(slot, cu_l2) | scan_idx[7:0]} (5120..6143)
    function automatic [11:0] calc_rqt_y_offset;
        input [3:0] slot;
        input [2:0] cu_l2;
        begin
            case (cu_l2)
                3'd6:    calc_rqt_y_offset = {slot, 8'd0};               // 64x64: d1 stride 1024, d2 stride 256
                3'd5:    calc_rqt_y_offset = {2'd0, slot, 6'd0};         // 32x32: d0=0, d1 stride 256, d2 stride 64
                3'd4:    calc_rqt_y_offset = {4'd0, slot, 4'd0};         // 16x16: d0=0, d1 stride 64, d2 stride 16
                default: calc_rqt_y_offset = {6'd0, slot[3:2], 4'd0};    // 8x8:   d0=0, d1 stride 16
            endcase
        end
    endfunction

    function automatic [9:0] calc_rqt_c_offset;
        input [3:0] slot;
        input [2:0] cu_l2;
        begin
            case (cu_l2)
                3'd6:    calc_rqt_c_offset = {slot, 6'd0};               // 32x32 C: d1 stride 256, d2 stride 64
                3'd5:    calc_rqt_c_offset = {2'd0, slot, 4'd0};         // 16x16 C: d0=0, d1 stride 64, d2 stride 16
                3'd4:    calc_rqt_c_offset = {4'd0, slot[3:2], 4'd0};    // 8x8 C:   d0=0, d1 stride 16 (d2 shares d1)
                default: calc_rqt_c_offset = 10'd0;                      // 4x4 C:   always at 0
            endcase
        end
    endfunction

    // Main10 I-slice pixel-domain SSE lambda: round(16 * 0.57 * 2^((qp - 12)/3))
    function automatic [16:0] get_lambda_sse_10b;
        input [5:0] q;
        reg [16:0] lut [0:51];
        begin
            lut[ 0]=17'd1;     lut[ 1]=17'd1;     lut[ 2]=17'd1;     lut[ 3]=17'd1;
            lut[ 4]=17'd1;     lut[ 5]=17'd2;     lut[ 6]=17'd2;     lut[ 7]=17'd3;
            lut[ 8]=17'd4;     lut[ 9]=17'd5;     lut[10]=17'd6;     lut[11]=17'd7;
            lut[12]=17'd9;     lut[13]=17'd11;    lut[14]=17'd14;    lut[15]=17'd18;
            lut[16]=17'd23;    lut[17]=17'd29;    lut[18]=17'd36;    lut[19]=17'd46;
            lut[20]=17'd58;    lut[21]=17'd73;    lut[22]=17'd92;    lut[23]=17'd116;
            lut[24]=17'd146;   lut[25]=17'd184;   lut[26]=17'd232;   lut[27]=17'd292;
            lut[28]=17'd368;   lut[29]=17'd463;   lut[30]=17'd584;   lut[31]=17'd735;
            lut[32]=17'd927;   lut[33]=17'd1167;  lut[34]=17'd1471;  lut[35]=17'd1853;
            lut[36]=17'd2335;  lut[37]=17'd2942;  lut[38]=17'd3706;  lut[39]=17'd4669;
            lut[40]=17'd5883;  lut[41]=17'd7412;  lut[42]=17'd9339;  lut[43]=17'd11766;
            lut[44]=17'd14825; lut[45]=17'd18678; lut[46]=17'd23533; lut[47]=17'd29649;
            lut[48]=17'd37356; lut[49]=17'd47065; lut[50]=17'd59298; lut[51]=17'd74711;
            get_lambda_sse_10b = (q > 6'd51) ? lut[51] : lut[q];
        end
    endfunction

    wire        coeff_buf_re;
    wire [11:0] coeff_buf_raddr;
    wire signed [15:0] coeff_buf_rdata;

    wire [11:0] tq_y_off_w = calc_rqt_y_offset(rqt_cur_slot, rqt_cu_l2);
    wire [9:0]  tq_c_off_w = calc_rqt_c_offset(rqt_cur_slot, rqt_cu_l2);
    wire [11:0] tq_y_waddr_lo = {1'b0, (tq_y_off_w[11:1] | {2'b00, commit_out_scan_idx_0[9:1]})};
    wire [11:0] tq_c_waddr_lo = {(tq_tu_comp == 2'd1) ? 3'b100 : 3'b101, (tq_c_off_w[9:1] | {2'b00, commit_out_scan_idx_0[7:1]})};
    wire [12:0] commit_coeff_waddr = {tq_cu_bank, ((tq_tu_comp == 2'd0) ? tq_y_waddr_lo : tq_c_waddr_lo)};

    wire        coeff_buf_we0    = (commit_out_valid && !tq_cu_skip && !rqt_cu_skip) || rqt_restore_coeff_we;
    localparam COEFF_ADDR_W = EXTENDED_PROFILE_EN ? 15 : 14;
    // Each extended plane has 4096 addresses per CU bank. For 4:2:2,
    // use separate 1024-entry regions for top and bottom squares.
    wire [11:0] tq_plane_off = (tq_tu_comp == 0 || chroma_444) ?
        tq_y_off_w : {1'b0,rqt_chroma_bottom,tq_c_off_w};
    wire [13:0] ext_waddr = rqt_restore_coeff_we ?
        {tq_cu_bank,2'b00,rqt_restore_coeff_waddr[10:0]} :
        {tq_cu_bank,tq_tu_comp,(tq_plane_off[11:1] | {2'b00,commit_out_scan_idx_0[9:1]})};
    wire [12:0] base_waddr = rqt_restore_coeff_we ? rqt_restore_coeff_waddr : commit_coeff_waddr;
    wire [COEFF_ADDR_W-2:0] coeff_buf_waddr0 = EXTENDED_PROFILE_EN ?
        ext_waddr[COEFF_ADDR_W-2:0] : {{(COEFF_ADDR_W-14){1'b0}},base_waddr};
    wire signed [15:0] coeff_buf_wdata0 = rqt_restore_coeff_we ? rqt_restore_coeff_data0 : commit_out_level_0;
    wire signed [15:0] coeff_buf_wdata1 = rqt_restore_coeff_we ? rqt_restore_coeff_data1 : commit_out_level_1;

    // CABAC_FE packed coefficient read address (forward-declared wires)
    reg         cabac_cu_coeff_bank;
    reg  [1:0]  cabac_cur_comp;
    reg  [3:0]  cabac_cur_slot;
    wire [11:0] cabac_y_off_w = calc_rqt_y_offset(cabac_cur_slot, cabac_cu_l2);
    wire [9:0]  cabac_c_off_w = calc_rqt_c_offset(cabac_cur_slot, cabac_cu_l2);
    wire [12:0] cabac_coeff_raddr_lo = (cabac_cur_comp == 2'd0)
                                     ? {1'b0, (cabac_y_off_w | {2'd0, coeff_buf_raddr[9:0]})}
                                     : {(cabac_cur_comp == 2'd1) ? 3'b100 : 3'b101, (cabac_c_off_w | {2'd0, coeff_buf_raddr[7:0]})};

    reg cabac_cur_bottom;
    wire [11:0] cabac_plane_off = (cabac_cur_comp == 0 || chroma_444) ?
        cabac_y_off_w : {1'b0,cabac_cur_bottom,cabac_c_off_w};
    wire [14:0] ext_raddr = {cabac_cu_coeff_bank,cabac_cur_comp,
        (cabac_plane_off | {2'd0,coeff_buf_raddr[9:0]})};
    wire [COEFF_ADDR_W-1:0] coeff_read_addr = EXTENDED_PROFILE_EN ?
        ext_raddr[COEFF_ADDR_W-1:0] : {{(COEFF_ADDR_W-14){1'b0}},cabac_cu_coeff_bank,cabac_coeff_raddr_lo};
    coeff_buffer #(
        .DATA_W (16),
        .DEPTH (1 << COEFF_ADDR_W),
        .ADDR_W (COEFF_ADDR_W),
        .PACK_PAIRS (EXTENDED_PROFILE_EN)
    ) u_coeff_buffer (
        .clk    (clk),
        .we0    (coeff_buf_we0),
        .waddr0 (coeff_buf_waddr0),
        .wdata0 (coeff_buf_wdata0),
        .we1    (coeff_buf_we0),
        .waddr1 (coeff_buf_waddr0),
        .wdata1 (coeff_buf_wdata1),
        .re     (coeff_buf_re),
        .raddr  (coeff_read_addr),
        .rdata  (coeff_buf_rdata)
    );

    reg [9:0]   tu_last_sig_idx;
    reg [63:0]  tq_cg_nonzero_mask;

    // A 32x32 4:4:4 chroma TU has all 64 coefficient groups, just like luma.
    wire [5:0] quant_cg_bit = commit_out_scan_idx_0[9:4];
    wire        quant_cur_nz_0    = (commit_out_level_0 != 16'sd0);
    wire        quant_cur_nz_1    = (commit_out_level_1 != 16'sd0);
    assign      quant_cur_nz      = quant_cur_nz_0 | quant_cur_nz_1;
    wire [9:0]  rdoq_beat_max_idx = quant_cur_nz_1 ? commit_out_scan_idx_1 : commit_out_scan_idx_0;
    assign      final_tu_nz       = !tq_cu_skip && !commit_out_tu_force_zero && (tu_has_nonzero | quant_cur_nz);
    wire [9:0]  final_tu_last_idx = commit_out_tu_force_zero ? 10'd0 :
                                    (!tu_has_nonzero && quant_cur_nz) ? rdoq_beat_max_idx :
                                    (quant_cur_nz && (rdoq_beat_max_idx > tu_last_sig_idx)) ? rdoq_beat_max_idx :
                                    tu_last_sig_idx;
    wire [63:0] final_tu_cg_mask  = (!tq_cu_skip && !commit_out_tu_force_zero)
                                  ? (tq_cg_nonzero_mask | (quant_cur_nz ? (64'd1 << quant_cg_bit) : 64'd0))
                                  : 64'd0;

    // 2-bank distributed LUTRAMs for leaf metadata: {cbf(1), ts(1), scan(2), last_pos(10), cg_mask(64)} = 78 bits
    // Indexed by {comp[1:0], slot[3:0]} (64 entries per bank, 0 BRAMs, 0 TQ/CABAC contention)
    (* ram_style = "distributed" *) reg [83:0] rqt_leaf_meta_ram_0 [0:(EXTENDED_PROFILE_EN ? 127 : 63)];
    (* ram_style = "distributed" *) reg [83:0] rqt_leaf_meta_ram_1 [0:(EXTENDED_PROFILE_EN ? 127 : 63)];

    // 2-level non-aliasing BRAM scratch for Luma RQT parent save/restore (d0 <= 32x32, d1 <= 16x16)
    (* ram_style = "block" *) reg signed [15:0] d0_scr_coeff_e [0:511];
    (* ram_style = "block" *) reg signed [15:0] d0_scr_coeff_o [0:511];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] d0_scr_recon [0:1023];
    (* ram_style = "block" *) reg signed [15:0] d1_scr_coeff_e [0:511];
    (* ram_style = "block" *) reg signed [15:0] d1_scr_coeff_o [0:511];
    (* ram_style = "block" *) reg [PIXEL_WIDTH-1:0] d1_scr_recon [0:1023];

    reg [83:0] d0_saved_meta;
    reg [83:0] d1_saved_meta;

    // RQT Controller FSM States
    localparam [4:0]
        RQT_IDLE               = 5'd0,
        RQT_SKIP_LAUNCH        = 5'd1,
        RQT_SKIP_WAIT          = 5'd2,
        RQT_FAST_LAUNCH        = 5'd3,
        RQT_FAST_WAIT          = 5'd4,
        RQT_LUMA_LAUNCH        = 5'd5,
        RQT_LUMA_WAIT          = 5'd6,
        RQT_LUMA_DECIDE        = 5'd7,
        RQT_RESTORE_PREP       = 5'd17,
        RQT_RESTORE_RUN        = 5'd8,
        RQT_RESTORE_TAIL       = 5'd9,
        RQT_LUMA_FLUSH_MAP_RD  = 5'd10,
        RQT_LUMA_FLUSH_MAP_EM  = 5'd11,
        RQT_LUMA_FLUSH_PIX     = 5'd12,
        RQT_LUMA_FLUSH_TAIL    = 5'd13,
        RQT_CHROMA_LAUNCH      = 5'd14,
        RQT_CHROMA_WAIT        = 5'd15,
        RQT_CU_FIN             = 5'd16,
        RQT_PCM                = 5'd21,
        RQT_NXN_LAUNCH         = 5'd18,
        RQT_NXN_WAIT           = 5'd19,
        RQT_LUMA_D0_CMP        = 5'd20;

    reg [4:0]  rqt_state;
    reg [1:0]  rqt_cu_max_depth;
    reg        rqt_cu_dqp_en;
    reg [1:0]  rqt_sub_step;       // 0=Y, 1=Cb, 2=Cr in SKIP / FAST
    reg [1:0]  rqt_skip64_q;       // 64x64 Inter Skip 4x 32x32 Y + 4x 16x16 Cb/Cr quadrant index
    reg [1:0]  rqt_d1_idx;
    reg [1:0]  rqt_d2_idx;
    reg [3:0]  rqt_walk_idx;
    reg [1:0]  rqt_chroma_comp;

    // RQT cost & rate/SSE accumulators
    reg [35:0] d0_cost;
    reg        d0_cbf;
    reg [35:0] d1_cost;
    reg        d1_cbf;
    reg [35:0] d1_cost_sum;
    reg [35:0] d2_cost_sum;
    reg [35:0] cur_tu_rd_cost;
    reg        cur_tu_cbf;

    // 2-stage pipelined 1-DSP full-precision SSE accumulator + 1-DSP lambda*bits multiplier
    reg        sse_v1, sse_v2, sse_v3;
    reg        sse_last_d1, sse_last_d2, sse_last_d3;
    reg [PIXEL_WIDTH-1:0] sse_rec_d1;
    reg signed [PIXEL_WIDTH:0]      sse_diff_d2;
    reg [2*PIXEL_WIDTH+1:0] sse_sq_d3;
    reg [35:0]             tu_sse_acc;
    reg [32:0]             cur_rate_prod;
    reg [17:0]             rqt_lambda_scaled_r;
    reg [19:0]             rqt_d0_split_pen_r;
    reg [17:0]             rqt_d1_split_pen_r;

    wire [16:0] rqt_lambda_base = get_lambda_sse_10b(rqt_cu_eff_qp);
    wire [17:0] rqt_lambda_scaled = (rqt_cu_slice_type == SLICE_I) ? {1'b0, rqt_lambda_base} :
                                    (rqt_cu_slice_type == SLICE_P) ? ({1'b0, rqt_lambda_base} + {4'd0, rqt_lambda_base[16:3]} + {5'd0, rqt_lambda_base[16:4]} + {8'd0, rqt_lambda_base[16:7]}) :
                                                                     ({1'b0, rqt_lambda_base} + {2'd0, rqt_lambda_base[16:1]});
    wire        d0_child_has_split_w = (rqt_cu_max_depth >= 2'd2) && (rqt_cu_l2 >= 3'd4);
    wire        sse_done_pulse = sse_v3 && sse_last_d3;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sse_v1              <= 1'b0;
            sse_v2              <= 1'b0;
            sse_v3              <= 1'b0;
            sse_last_d1         <= 1'b0;
            sse_last_d2         <= 1'b0;
            sse_last_d3         <= 1'b0;
            sse_rec_d1          <= {PIXEL_WIDTH{1'b0}};
            sse_diff_d2         <= 11'sd0;
            sse_sq_d3           <= 22'd0;
            tu_sse_acc          <= 36'd0;
            cur_rate_prod       <= 33'd0;
            rqt_lambda_scaled_r <= 18'd0;
            rqt_d0_split_pen_r  <= 20'd0;
            rqt_d1_split_pen_r  <= 18'd0;
        end else if (ctu_frame_start) begin
            sse_v1              <= 1'b0;
            sse_v2              <= 1'b0;
            sse_v3              <= 1'b0;
            sse_last_d1         <= 1'b0;
            sse_last_d2         <= 1'b0;
            sse_last_d3         <= 1'b0;
            tu_sse_acc          <= 36'd0;
            cur_rate_prod       <= 33'd0;
        end else begin
            sse_v1      <= (rqt_state == RQT_LUMA_WAIT) && recon_out_valid && (recon_out_comp == 2'd0);
            sse_last_d1 <= (rqt_state == RQT_LUMA_WAIT) && recon_out_valid && (recon_out_comp == 2'd0) && recon_out_last;
            sse_rec_d1  <= recon_out_pixel;

            sse_v2      <= sse_v1;
            sse_last_d2 <= sse_last_d1;
            sse_diff_d2 <= $signed({1'b0, sse_rec_d1}) - $signed({1'b0, orig_y_data_q});

            sse_v3      <= sse_v2;
            sse_last_d3 <= sse_last_d2;
            sse_sq_d3   <= $signed(sse_diff_d2) * $signed(sse_diff_d2);

            if (rqt_state == RQT_LUMA_LAUNCH) begin
                tu_sse_acc          <= 36'd0;
                rqt_lambda_scaled_r <= rqt_lambda_scaled;
                rqt_d0_split_pen_r  <= d0_child_has_split_w ? {rqt_lambda_scaled, 2'd0} : {2'd0, rqt_lambda_scaled};
                rqt_d1_split_pen_r  <= rqt_lambda_scaled;
            end else if (sse_v3) begin
                tu_sse_acc <= tu_sse_acc + sse_sq_d3;
            end

            if ((rqt_state == RQT_LUMA_WAIT) && commit_out_valid && commit_out_last) begin
                cur_rate_prod <= rqt_lambda_scaled_r * commit_tu_est_bits_q2;
            end
        end
    end

    // Live BRAM scratch write capture during speculative d0 / d1 trials (0 extra save cycles!)
    wire [5:0]  d1_off_x_w = rqt_d1_idx[0] ? ((rqt_cu_l2 == 3'd6) ? 6'd32 : (rqt_cu_l2 == 3'd5) ? 6'd16 : (rqt_cu_l2 == 3'd4) ? 6'd8 : 6'd4) : 6'd0;
    wire [5:0]  d1_off_y_w = rqt_d1_idx[1] ? ((rqt_cu_l2 == 3'd6) ? 6'd32 : (rqt_cu_l2 == 3'd5) ? 6'd16 : (rqt_cu_l2 == 3'd4) ? 6'd8 : 6'd4) : 6'd0;
    wire [5:0]  d0_rel_x_w = recon_out_x - rqt_cu_x;
    wire [5:0]  d0_rel_y_w = recon_out_y - rqt_cu_y;
    wire [5:0]  d1_rel_x_w = recon_out_x - (rqt_cu_x + d1_off_x_w);
    wire [5:0]  d1_rel_y_w = recon_out_y - (rqt_cu_y + d1_off_y_w);

    always @(posedge clk) begin
        if (rqt_speculative_luma && commit_out_valid && (tq_tu_comp == 2'd0)) begin
            if (rqt_trial_level == 2'd0) begin
                d0_scr_coeff_e[commit_out_scan_idx_0[9:1]] <= commit_out_level_0;
                d0_scr_coeff_o[commit_out_scan_idx_1[9:1]] <= commit_out_level_1;
            end else if (rqt_trial_level == 2'd1) begin
                d1_scr_coeff_e[commit_out_scan_idx_0[9:1]] <= commit_out_level_0;
                d1_scr_coeff_o[commit_out_scan_idx_1[9:1]] <= commit_out_level_1;
            end
        end
        if (rqt_speculative_luma && recon_out_valid && (recon_out_comp == 2'd0)) begin
            if (rqt_trial_level == 2'd0) begin
                d0_scr_recon[{d0_rel_y_w[4:0], d0_rel_x_w[4:0]}] <= recon_out_pixel;
            end else if (rqt_trial_level == 2'd1) begin
                d1_scr_recon[{d1_rel_y_w[4:0], d1_rel_x_w[4:0]}] <= recon_out_pixel;
            end
        end
    end

    // Synchronous restore reads from scratch BRAMs
    reg         rqt_restore_lvl; // 0 = d0, 1 = d1
    reg [10:0]  rqt_restore_idx;
    reg [10:0]  rqt_restore_max_m1;
    reg [2:0]   rqt_restore_log2;
    reg [3:0]   rqt_restore_slot_r;
    reg [5:0]   rqt_restore_base_x, rqt_restore_base_y;

    wire [4:0]  rest_rel_x = (rqt_restore_log2 == 3'd5) ? rqt_restore_idx[4:0] :
                             (rqt_restore_log2 == 3'd4) ? {1'b0, rqt_restore_idx[3:0]} :
                                                          {2'd0, rqt_restore_idx[2:0]};
    wire [4:0]  rest_rel_y = (rqt_restore_log2 == 3'd5) ? rqt_restore_idx[9:5] :
                             (rqt_restore_log2 == 3'd4) ? {1'b0, rqt_restore_idx[7:4]} :
                                                          {2'd0, rqt_restore_idx[5:3]};
    reg [PIXEL_WIDTH-1:0] scr_d0_recon_q, scr_d1_recon_q;
    reg signed [15:0]      scr_d0_coeff_eq, scr_d0_coeff_oq;
    reg signed [15:0]      scr_d1_coeff_eq, scr_d1_coeff_oq;
    reg         rqt_restore_coeff_we_r;
    reg [8:0]   rqt_restore_coeff_idx_r;
    reg [11:0]  rqt_flush_idx;
    reg [11:0]  rqt_flush_max_m1;

    always @(posedge clk) begin
        scr_d0_recon_q  <= d0_scr_recon[{rest_rel_y, rest_rel_x}];
        scr_d1_recon_q  <= d1_scr_recon[{rest_rel_y, rest_rel_x}];
        scr_d0_coeff_eq <= d0_scr_coeff_e[rqt_restore_idx[8:0]];
        scr_d0_coeff_oq <= d0_scr_coeff_o[rqt_restore_idx[8:0]];
        scr_d1_coeff_eq <= d1_scr_coeff_e[rqt_restore_idx[8:0]];
        scr_d1_coeff_oq <= d1_scr_coeff_o[rqt_restore_idx[8:0]];
    end

    assign rqt_restore_recon_pix   = rqt_restore_lvl ? scr_d1_recon_q  : scr_d0_recon_q;
    assign rqt_restore_coeff_we    = rqt_restore_coeff_we_r;
    assign rqt_restore_coeff_data0 = rqt_restore_lvl ? scr_d1_coeff_eq : scr_d0_coeff_eq;
    assign rqt_restore_coeff_data1 = rqt_restore_lvl ? scr_d1_coeff_oq : scr_d0_coeff_oq;
    wire [11:0] rqt_restore_y_off  = calc_rqt_y_offset(rqt_restore_slot_r, rqt_cu_l2);
    assign rqt_restore_coeff_waddr = {tq_cu_bank, 1'b0, (rqt_restore_y_off[11:1] | {2'd0, rqt_restore_coeff_idx_r})};

    // Flush pixel coordinates
    wire [5:0] flush_rel_x = (rqt_cu_l2 == 3'd6) ? rqt_flush_idx[5:0] :
                             (rqt_cu_l2 == 3'd5) ? {1'b0, rqt_flush_idx[4:0]} :
                             (rqt_cu_l2 == 3'd4) ? {2'd0, rqt_flush_idx[3:0]} :
                                                   {3'd0, rqt_flush_idx[2:0]};
    wire [5:0] flush_rel_y = (rqt_cu_l2 == 3'd6) ? rqt_flush_idx[11:6] :
                             (rqt_cu_l2 == 3'd5) ? {1'b0, rqt_flush_idx[9:5]} :
                             (rqt_cu_l2 == 3'd4) ? {2'd0, rqt_flush_idx[7:4]} :
                                                   {3'd0, rqt_flush_idx[5:3]};
    wire [5:0] flush_abs_x = rqt_cu_x + flush_rel_x;
    wire [5:0] flush_abs_y = rqt_cu_y + flush_rel_y;
    ctu_sample_ram #(12, PIXEL_WIDTH) u_flush_y(clk,ctu_y_we,ctu_y_wa,ctu_y_wd,
                                   {flush_abs_y,flush_abs_x},rqt_flush_out_pixel);

    // Winning Luma Flush & Chroma Walk shared coordinate decoders
    reg [3:0] fl_slot;
    reg [2:0] fl_l2;
    reg [5:0] fl_x, fl_y;
    reg [3:0] fl_next_walk;
    reg       fl_last_leaf;
    always @(*) begin
        fl_slot      = 4'd0;
        fl_l2        = rqt_cu_l2;
        fl_x         = rqt_cu_x;
        fl_y         = rqt_cu_y;
        fl_next_walk = 4'd0;
        fl_last_leaf = 1'b1;
        if (!rqt_split_mask[0]) begin
            fl_slot      = 4'd0;
            fl_l2        = rqt_cu_l2;
            fl_x         = rqt_cu_x;
            fl_y         = rqt_cu_y;
            fl_last_leaf = 1'b1;
        end else if (rqt_cu_l2 == 3'd3) begin
            fl_slot      = {rqt_walk_idx[3:2], 2'd0};
            fl_l2        = 3'd2;
            fl_x         = rqt_cu_x + (rqt_walk_idx[2] ? 6'd4 : 6'd0);
            fl_y         = rqt_cu_y + (rqt_walk_idx[3] ? 6'd4 : 6'd0);
            fl_next_walk = rqt_walk_idx + 4'd4;
            fl_last_leaf = (rqt_walk_idx[3:2] == 2'd3);
        end else if (!rqt_split_mask[1 + rqt_walk_idx[3:2]]) begin
            fl_slot      = {rqt_walk_idx[3:2], 2'd0};
            fl_l2        = rqt_cu_l2 - 3'd1;
            fl_x         = rqt_cu_x + (rqt_walk_idx[2] ? ((rqt_cu_l2 == 3'd6) ? 6'd32 : (rqt_cu_l2 == 3'd5) ? 6'd16 : 6'd8) : 6'd0);
            fl_y         = rqt_cu_y + (rqt_walk_idx[3] ? ((rqt_cu_l2 == 3'd6) ? 6'd32 : (rqt_cu_l2 == 3'd5) ? 6'd16 : 6'd8) : 6'd0);
            fl_next_walk = rqt_walk_idx + 4'd4;
            fl_last_leaf = (rqt_walk_idx[3:2] == 2'd3);
        end else begin
            fl_slot      = rqt_walk_idx;
            fl_l2        = rqt_cu_l2 - 3'd2;
            fl_x         = rqt_cu_x + (rqt_walk_idx[2] ? ((rqt_cu_l2 == 3'd6) ? 6'd32 : (rqt_cu_l2 == 3'd5) ? 6'd16 : 6'd8) : 6'd0)
                                    + (rqt_walk_idx[0] ? ((rqt_cu_l2 == 3'd6) ? 6'd16 : (rqt_cu_l2 == 3'd5) ? 6'd8  : 6'd4) : 6'd0);
            fl_y         = rqt_cu_y + (rqt_walk_idx[3] ? ((rqt_cu_l2 == 3'd6) ? 6'd32 : (rqt_cu_l2 == 3'd5) ? 6'd16 : 6'd8) : 6'd0)
                                    + (rqt_walk_idx[1] ? ((rqt_cu_l2 == 3'd6) ? 6'd16 : (rqt_cu_l2 == 3'd5) ? 6'd8  : 6'd4) : 6'd0);
            fl_next_walk = rqt_walk_idx + 4'd1;
            fl_last_leaf = (rqt_walk_idx == 4'd15);
        end
    end

    wire [4:0] cw_node;
    wire [3:0] cw_slot, cw_next_walk;
    wire [2:0] cw_l2;
    wire [5:0] cw_x, cw_y;
    wire cw_last_leaf;
    chroma_transform_walk u_chroma_walk (
        .chroma_format(active_format[1:0]), .cu_l2(rqt_cu_l2),
        .cu_x(rqt_cu_x), .cu_y(rqt_cu_y), .split_mask(rqt_split_mask),
        .walk_idx(rqt_walk_idx), .bottom(rqt_chroma_bottom),
        .node(cw_node), .slot(cw_slot), .log2_size(cw_l2),
        .x(cw_x), .y(cw_y), .next_walk(cw_next_walk), .last_leaf(cw_last_leaf)
    );
    wire rqt_last_plane = monochrome ||
        (rqt_sub_step == 2'd2 && (!chroma_422 || rqt_chroma_bottom));

    // Leaf meta LUTRAM write / read port sharing (TQ vs CABAC operate on disjoint banks!)
    wire [83:0] tq_commit_meta_word = {tq_ccp_alpha, rdpcm_applied, final_tu_nz, (ts_win_is_ts && final_tu_nz), tq_scan_mode_w, final_tu_last_idx, final_tu_cg_mask};
    wire        rqt_rest_meta_we    = (rqt_state == RQT_RESTORE_TAIL);
    wire        rqt_commit_meta_we  = commit_out_valid && commit_out_last && !tq_cu_skip && !rqt_cu_skip;
    wire        meta_we_0 = !tq_cu_bank && (rqt_rest_meta_we || rqt_commit_meta_we);
    wire        meta_we_1 =  tq_cu_bank && (rqt_rest_meta_we || rqt_commit_meta_we);
    localparam META_W = EXTENDED_PROFILE_EN ? 7 : 6;
    wire [6:0] meta_write_key = rqt_rest_meta_we ? {3'd0,rqt_restore_slot_r} :
        {rqt_chroma_bottom,tq_tu_comp,rqt_cur_slot};
    wire [META_W-1:0] meta_waddr = meta_write_key[META_W-1:0];
    wire [83:0] meta_wdata = rqt_rest_meta_we ? (rqt_restore_lvl ? d1_saved_meta : d0_saved_meta) : tq_commit_meta_word;

    wire [6:0] cabac_meta_rd_addr;
    wire [META_W-1:0] meta_rd_addr_0 = (!tq_cu_bank && (rqt_state == RQT_LUMA_FLUSH_MAP_RD)) ?
        {{(META_W-4){1'b0}},fl_slot} : cabac_meta_rd_addr[META_W-1:0];
    wire [META_W-1:0] meta_rd_addr_1 = ( tq_cu_bank && (rqt_state == RQT_LUMA_FLUSH_MAP_RD)) ?
        {{(META_W-4){1'b0}},fl_slot} : cabac_meta_rd_addr[META_W-1:0];
    wire [83:0] meta_rdata_0   = rqt_leaf_meta_ram_0[meta_rd_addr_0];
    wire [83:0] meta_rdata_1   = rqt_leaf_meta_ram_1[meta_rd_addr_1];
    reg  [83:0] rqt_flush_meta_q;

    // Forward luma reads align with residual_sub. Prefetch inverse sample
    // zero on IDCT setup or the zero-CBF shortcut, then advance on accept.
    wire ccp_first = idct_p2s_prep || tu_zero_cbf_bypass;
    wire ccp_next = idct_p2s_active && idct_p2s_ready && (idct_p2s_idx != idct_p2s_max);
    wire ccp_inv_read = (ccp_first || ccp_next) && |tq_ccp_alpha;
    wire [5:0] ccp_rd_x = ccp_inv_read ?
        tq_tu_x + (ccp_first ? 5'd0 : idct_p2s_x_next) : reg_tu_x + active_pred_x_q[4:0];
    wire [5:0] ccp_rd_y = ccp_inv_read ?
        tq_tu_y + (ccp_first ? 5'd0 : idct_p2s_y_next) : reg_tu_y + active_pred_y_q[4:0];
    wire signed [15:0] ccp_luma;
    ccp_luma_store u_ccp_luma (
        .clk(clk), .rst_n(rst_n), .start_cu(trigger_leaf_cu), .large_cu(rqt_cu_l2 == 6),
        .update((meta_we_0 || meta_we_1) && meta_write_key[5:4] == 0),
        .cbf(meta_wdata[77]), .update_slot(meta_write_key[3:0]),
        .slot(rqt_cur_slot), .available(ccp_luma_cbf),
        .wr(ccp_allowed && idct_p2s_active && idct_p2s_ready && tq_tu_comp == 0),
        .wr_x(tq_tu_x + idct_p2s_x), .wr_y(tq_tu_y + idct_p2s_y),
        .wr_log2(idct_p2s_log2), .sample(idct_p2s_coeff_w),
        .rd((ccp_forward && pred_valid_q) || ccp_inv_read),
        .rd_x(ccp_rd_x), .rd_y(ccp_rd_y), .rd_log2(reg_tu_size_log2), .luma(ccp_luma)
    );
    ccp_residual u_ccp_residual (
        .clk(clk), .rst_n(rst_n && !ctu_frame_start),
        .in_valid(ccp_forward && res_sub_valid), .in_last(dct_start_pre),
        .log2_size(reg_tu_size_log2), .x(res_sub_x[4:0]), .y(res_sub_y[4:0]),
        .luma(ccp_luma), .chroma($signed(res_sub_data)), .alpha(ccp_alpha),
        .out_x(ccp_x), .out_y(ccp_y), .out_valid(ccp_valid), .out_last(ccp_last),
        .residual(ccp_data), .decoded(idct_p2s_coeff_w), .reconstructed(ccp_reconstructed)
    );

    always @(posedge clk) begin
        if (meta_we_0) rqt_leaf_meta_ram_0[meta_waddr] <= meta_wdata;
        if (meta_we_1) rqt_leaf_meta_ram_1[meta_waddr] <= meta_wdata;
        if (rqt_state == RQT_LUMA_FLUSH_MAP_RD) begin
            rqt_flush_meta_q <= tq_cu_bank ? meta_rdata_1 : meta_rdata_0;
        end
    end

    // Bottom-up 21-node Chroma CBF OR-tree finalized at RQT_CU_FIN
    // A split parent has one flag per plane, even if its children
    // each have two. An 8x8 split in a subsampled plane keeps its own flags.
    function automatic [41:0] reduce_chroma_cbf;
        input [41:0] flags;
        input [4:0] splits;
        input [2:0] root_l2;
        input full_width;
        integer k;
        reg [41:0] tree;
        begin
            tree = flags;
            if (splits[0] && (root_l2 >= 3'd5 || (full_width && root_l2 == 3'd4))) begin
                for (k=0; k<4; k=k+1)
                    if (splits[k+1])
                        tree[k+1] = |flags[5+k*4 +: 4] || |flags[26+k*4 +: 4];
            end
            if (splits[0] && (root_l2 >= 3'd4 || full_width))
                tree[0] = |tree[4:1] || |tree[25:22];
            reduce_chroma_cbf = tree;
        end
    endfunction
    wire [41:0] rqt_cbf_cb_final_w = reduce_chroma_cbf(rqt_cbf_cb_node,rqt_split_mask,rqt_cu_l2,chroma_444);
    wire [41:0] rqt_cbf_cr_final_w = reduce_chroma_cbf(rqt_cbf_cr_node,rqt_split_mask,rqt_cu_l2,chroma_444);

    // CU finish / dQP / promoted skip control signals (single-cycle in RQT_CU_FIN)
    wire        rqt_leaf_any_cbf     = rqt_cu_any_luma_cbf | rqt_cu_any_cb_cbf | rqt_cu_any_cr_cbf;
    wire        rqt_leaf_promoted_skip = !rqt_cu_is_intra && (rqt_cu_part_mode == 3'd0) && rqt_cu_merge && !rqt_leaf_any_cbf;
    wire rqt_leaf_qp_present = latched_palette ? palette_escapes!=0 : rqt_leaf_any_cbf;
    wire rqt_leaf_emit_dqp = rqt_cu_dqp_en && !ctu_dqp_coded && rqt_leaf_qp_present;
    wire signed [6:0] rqt_leaf_dqp_val = $signed({1'b0, rqt_cu_eff_qp}) - $signed({1'b0, last_coded_qp});
    wire [5:0]  rqt_fin_deblock_qp   = (rqt_cu_dqp_en && !(ctu_dqp_coded || rqt_leaf_qp_present)) ? last_coded_qp : rqt_cu_eff_qp;

    assign rqt_cu_fin_push    = (rqt_state == RQT_CU_FIN);
    assign rqt_cu_done_pulse  = (rqt_state == RQT_CU_FIN) ||
                                ((rqt_state == RQT_SKIP_WAIT) && recon_out_valid && recon_out_last && rqt_last_plane && ((rqt_cu_size != 7'd64) || (rqt_skip64_q == 2'd3)));
    assign rqt_cu_ready       = (rqt_state == RQT_IDLE) && tq_cu_idle && (md_eff_skip_flag || !cu_bank_in_use[tq_cu_bank]);

    assign rqt_map_update_valid    = (rqt_state == RQT_LUMA_FLUSH_MAP_EM) || ((rqt_state == RQT_CU_FIN) && eff_dqp_en);
    assign rqt_map_update_cbf_only = 1'b1;
    assign rqt_map_update_x        = (rqt_state == RQT_LUMA_FLUSH_MAP_EM) ? fl_x : rqt_cu_x;
    assign rqt_map_update_y        = (rqt_state == RQT_LUMA_FLUSH_MAP_EM) ? fl_y : rqt_cu_y;
    assign rqt_map_update_size     = (rqt_state == RQT_LUMA_FLUSH_MAP_EM) ? ({4'd0, 3'd1} << fl_l2) : rqt_cu_size;
    assign rqt_map_update_comp     = (rqt_state == RQT_LUMA_FLUSH_MAP_EM) ? 2'd0 : 2'd3;
    assign rqt_map_update_cbf      = rqt_flush_meta_q[77];
    assign rqt_map_update_qp       = rqt_fin_deblock_qp;

    // RQT Split Rate Penalty & Next-Trial Launch Helpers (registered lambda cuts 180 MHz paths)
    // 1024 * 4095^2 fits the full 36-bit accumulator. Match the existing
    // QP-lambda table by converting squared error to 10-bit units only once.
    wire [35:0] sse_in_lambda_units = sample_depth == 12 ? (tu_sse_acc + 8) >> 4 :
                                      sample_depth == 8 ? tu_sse_acc << 4 : tu_sse_acc;
    wire [35:0] sse_plus_rate_w = sse_in_lambda_units + {5'd0, cur_rate_prod[32:2]};

    wire [2:0]  next_trigger_cu_l2 = (cu_size >= 7'd64) ? 3'd6 : (cu_size >= 7'd32) ? 3'd5 : (cu_size >= 7'd16) ? 3'd4 : 3'd3;
    wire [35:0] d1_sum_plus_cur_w  = d1_cost_sum + cur_tu_rd_cost;
    wire [35:0] d2_sum_plus_cur_w  = d2_cost_sum + cur_tu_rd_cost;
    wire        d2_beats_d1_w      = (d2_sum_plus_cur_w + {18'd0, rqt_d1_split_pen_r}) < d1_cost;
    wire [35:0] d1_eff_cost_w      = d2_beats_d1_w ? (d2_sum_plus_cur_w + {18'd0, rqt_d1_split_pen_r}) : d1_cost;
    wire [35:0] d1_sum_after_d2_w  = d1_cost_sum + d1_eff_cost_w;
    wire        d1_beats_d0_w      = (d1_cost_sum + {16'd0, rqt_d0_split_pen_r}) < d0_cost;

    wire [5:0]  rqt_d1_abs_x = rqt_cu_x + d1_off_x_w;
    wire [5:0]  rqt_d1_abs_y = rqt_cu_y + d1_off_y_w;
    wire [4:0]  d2_off_x_w   = rqt_d2_idx[0] ? ((rqt_cu_l2 == 3'd6) ? 5'd16 : (rqt_cu_l2 == 3'd5) ? 5'd8 : 5'd4) : 5'd0;
    wire [4:0]  d2_off_y_w   = rqt_d2_idx[1] ? ((rqt_cu_l2 == 3'd6) ? 5'd16 : (rqt_cu_l2 == 3'd5) ? 5'd8 : 5'd4) : 5'd0;

`ifndef SYNTHESIS
    reg [31:0] stat_rqt_split_cnt;
    reg [31:0] stat_dst7_cnt;
    reg [31:0] stat_luma_ts_cnt;
    reg [31:0] stat_intra_nxn_cnt;
    reg [31:0] stat_inter_rect_cnt;
    reg [31:0] stat_inter_amp_cnt;
    reg [31:0] stat_inter_8x8_rect_cnt;
    reg [31:0] stat_inter_amp16_cnt;
    reg [31:0] stat_cu64_skip_cnt;
    reg [31:0] stat_cu64_coded_cnt;
    reg [31:0] stat_cu32_cnt;
    reg [31:0] stat_cu16_cnt;
    reg [31:0] stat_cu8_cnt;
`endif

    // Quantizer metadata accumulators & Unified RQT Controller FSM
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            last_coded_qp          <= 6'd26;
            ctu_dqp_coded          <= 1'b0;
            tu_has_nonzero         <= 1'b0;
            tu_final_nz_iq         <= 1'b0;
            tu_last_sig_idx        <= 10'd0;
            tq_cg_nonzero_mask     <= 64'd0;
            rqt_state              <= RQT_IDLE;
            rqt_cur_slot           <= 4'd0;
            rqt_speculative_luma   <= 1'b0;
            rqt_trial_level        <= 2'd0;
            rqt_split_mask         <= 5'd0;
            rqt_chroma_bottom <= 1'b0;
            rqt_cbf_cb_node        <= 42'd0;
            rqt_cbf_cr_node        <= 42'd0;
            rqt_cu_any_luma_cbf    <= 1'b0;
            rqt_cu_any_cb_cbf      <= 1'b0;
            rqt_cu_any_cr_cbf      <= 1'b0;
            rqt_cu_eff_qp          <= 6'd26;
            rqt_cu_x               <= 6'd0;
            rqt_cu_y               <= 6'd0;
            rqt_cu_size            <= 7'd32;
            rqt_cu_l2              <= 3'd5;
            rqt_cu_is_intra        <= 1'b1;
            rqt_cu_skip            <= 1'b0;
            rqt_cu_merge           <= 1'b0;
            rqt_cu_part_mode       <= 3'd0;
            rqt_cu_slice_type      <= SLICE_I;
            rqt_cu_max_depth       <= 2'd2;
            rqt_cu_dqp_en          <= 1'b0;
            rqt_sub_step           <= 2'd0;
            rqt_skip64_q           <= 2'd0;
            rqt_d1_idx             <= 2'd0;
            rqt_d2_idx             <= 2'd0;
            rqt_walk_idx           <= 4'd0;
            rqt_chroma_comp        <= 2'd1;
            rqt_cur_node           <= 5'd0;
            tq_cu_bank             <= 1'b0;
            d0_cost                <= 36'd0;
            d0_cbf                 <= 1'b0;
            d1_cost                <= 36'd0;
            d1_cbf                 <= 1'b0;
            d1_cost_sum            <= 36'd0;
            d2_cost_sum            <= 36'd0;
            cur_tu_rd_cost         <= 36'd0;
            cur_tu_cbf             <= 1'b0;
            d0_saved_meta          <= 84'd0;
            d1_saved_meta          <= 84'd0;
            rqt_restore_lvl        <= 1'b0;
            rqt_restore_idx        <= 11'd0;
            rqt_restore_max_m1     <= 11'd0;
            rqt_restore_log2       <= 3'd5;
            rqt_restore_slot_r     <= 4'd0;
            rqt_restore_base_x     <= 6'd0;
            rqt_restore_base_y     <= 6'd0;
            rqt_restore_recon_we   <= 1'b0;
            rqt_restore_recon_x    <= 6'd0;
            rqt_restore_recon_y    <= 6'd0;
            rqt_restore_coeff_we_r <= 1'b0;
            rqt_restore_coeff_idx_r<= 9'd0;
            rqt_flush_idx          <= 12'd0;
            rqt_flush_max_m1       <= 12'd0;
            rqt_flush_out_valid    <= 1'b0;
            rqt_flush_out_x        <= 6'd0;
            rqt_flush_out_y        <= 6'd0;
            tu_valid               <= 1'b0;
            tu_x                   <= 6'd0;
            tu_y                   <= 6'd0;
            tu_size_log2           <= 3'd5;
            tu_is_last_in_cu       <= 1'b0;
            tu_comp                <= 2'd0;
`ifndef SYNTHESIS
            stat_rqt_split_cnt     <= 32'd0;
            stat_dst7_cnt          <= 32'd0;
            stat_luma_ts_cnt       <= 32'd0;
            stat_intra_nxn_cnt     <= 32'd0;
            stat_inter_rect_cnt    <= 32'd0;
            stat_inter_amp_cnt     <= 32'd0;
            stat_inter_8x8_rect_cnt<= 32'd0;
            stat_inter_amp16_cnt   <= 32'd0;
            stat_cu64_skip_cnt     <= 32'd0;
            stat_cu64_coded_cnt    <= 32'd0;
            stat_cu32_cnt          <= 32'd0;
            stat_cu16_cnt          <= 32'd0;
            stat_cu8_cnt           <= 32'd0;
`endif
        end else if (gop_frame_start || ctu_frame_start) begin
            last_coded_qp          <= rc_frame_qp;
            ctu_dqp_coded          <= 1'b0;
            tu_has_nonzero         <= 1'b0;
            tu_final_nz_iq         <= 1'b0;
            tu_last_sig_idx        <= 10'd0;
            tq_cg_nonzero_mask     <= 64'd0;
            rqt_state              <= RQT_IDLE;
            rqt_speculative_luma   <= 1'b0;
            tq_cu_bank             <= 1'b0;
            rqt_restore_recon_we   <= 1'b0;
            rqt_restore_coeff_we_r <= 1'b0;
            rqt_flush_out_valid    <= 1'b0;
            tu_valid               <= 1'b0;
`ifndef SYNTHESIS
            stat_rqt_split_cnt     <= 32'd0;
            stat_dst7_cnt          <= 32'd0;
            stat_luma_ts_cnt       <= 32'd0;
            stat_intra_nxn_cnt     <= 32'd0;
            stat_inter_rect_cnt    <= 32'd0;
            stat_inter_amp_cnt     <= 32'd0;
            stat_inter_8x8_rect_cnt<= 32'd0;
            stat_inter_amp16_cnt   <= 32'd0;
            stat_cu64_skip_cnt     <= 32'd0;
            stat_cu64_coded_cnt    <= 32'd0;
            stat_cu32_cnt          <= 32'd0;
            stat_cu16_cnt          <= 32'd0;
            stat_cu8_cnt           <= 32'd0;
`endif
        end else begin
            // Default single-cycle pulse resets
            rqt_restore_recon_we   <= 1'b0;
            rqt_restore_coeff_we_r <= 1'b0;
            rqt_flush_out_valid    <= 1'b0;

            if (ctu_begin_pulse) begin
                if (xheads[ctu_x] && (wpp || top_blocked[ctu_y])) last_coded_qp<=rc_frame_qp;
                ctu_dqp_coded <= 1'b0;
            end

            // Track per-TU coeff metadata across commit_out_valid stream
            if (dct_start || ((ts_rdo_state == TS_PASS1_TS) && rdoq_out_valid && rdoq_out_last)) begin
                tu_last_sig_idx    <= 10'd0;
                tu_has_nonzero     <= 1'b0;
                tq_cg_nonzero_mask <= 64'd0;
                tu_final_nz_iq     <= 1'b0;
            end else if (commit_out_valid) begin
                if (quant_cur_nz) begin
                    tu_last_sig_idx <= final_tu_last_idx;
                    tu_has_nonzero  <= 1'b1;
                    tq_cg_nonzero_mask[quant_cg_bit] <= 1'b1;
                end
                if (commit_out_last) begin
                    tu_final_nz_iq <= final_tu_nz;
                end
            end

            if (rqt_commit_meta_we) begin
                if (rqt_speculative_luma && (tq_tu_comp == 2'd0)) begin
                    cur_tu_cbf <= final_tu_nz;
                    if (rqt_trial_level == 2'd0) d0_saved_meta <= tq_commit_meta_word;
                    else if (rqt_trial_level == 2'd1) d1_saved_meta <= tq_commit_meta_word;
                end else if (tq_tu_comp == 2'd0) begin
                    rqt_cu_any_luma_cbf <= rqt_cu_any_luma_cbf | final_tu_nz;
`ifndef SYNTHESIS
                    if (rqt_cu_is_intra && (tq_tu_size_log2 == 3'd2)) stat_dst7_cnt <= stat_dst7_cnt + 32'd1;
                    if (ts_win_is_ts && final_tu_nz) stat_luma_ts_cnt <= stat_luma_ts_cnt + 32'd1;
`endif
                end else if (tq_tu_comp == 2'd1) begin
                    rqt_cbf_cb_node[chroma_node_index] <= final_tu_nz;
                    rqt_cu_any_cb_cbf             <= rqt_cu_any_cb_cbf | final_tu_nz;
                end else if (tq_tu_comp == 2'd2) begin
                    rqt_cbf_cr_node[chroma_node_index] <= final_tu_nz;
                    rqt_cu_any_cr_cbf             <= rqt_cu_any_cr_cbf | final_tu_nz;
                end
            end

            if (tu_valid && tu_ready_signal) begin
                tu_valid <= 1'b0;
            end

            case (rqt_state)
                RQT_IDLE: begin
                    rqt_speculative_luma <= 1'b0;
                    if (trigger_leaf_cu) begin
                        rqt_cu_x            <= cu_x;
                        rqt_cu_y            <= cu_y;
                        rqt_cu_size         <= cu_size;
                        rqt_cu_l2           <= next_trigger_cu_l2;
                        rqt_cu_eff_qp       <= ctu_eff_qp;
                        rqt_cu_is_intra     <= md_eff_is_intra;
                        rqt_cu_skip         <= md_eff_skip_flag;
                        rqt_cu_merge        <= md_eff_merge_flag;
                        rqt_cu_part_mode    <= md_eff_part_mode;
                        rqt_cu_slice_type   <= ctu_slice_type;
                        rqt_cu_max_depth    <= eff_rqt_max_depth;
                        rqt_cu_dqp_en       <= eff_dqp_en;
`ifndef SYNTHESIS
                        if (!md_eff_is_intra && !md_eff_skip_flag && (md_eff_part_mode != 3'd0)) begin
                            stat_inter_rect_cnt <= stat_inter_rect_cnt + 32'd1;
                            if (cu_size == 7'd8)
                                stat_inter_8x8_rect_cnt <= stat_inter_8x8_rect_cnt + 32'd1;
                            if (md_eff_part_mode >= 3'd4) begin
                                stat_inter_amp_cnt <= stat_inter_amp_cnt + 32'd1;
                                if (cu_size == 7'd16)
                                    stat_inter_amp16_cnt <= stat_inter_amp16_cnt + 32'd1;
                            end
                        end
                        case (cu_depth[1:0])
                            2'd0: begin
                                if (md_eff_skip_flag) stat_cu64_skip_cnt  <= stat_cu64_skip_cnt  + 32'd1;
                                else                  stat_cu64_coded_cnt <= stat_cu64_coded_cnt + 32'd1;
                            end
                            2'd1:    stat_cu32_cnt      <= stat_cu32_cnt      + 32'd1;
                            2'd2:    stat_cu16_cnt      <= stat_cu16_cnt      + 32'd1;
                            default: stat_cu8_cnt       <= stat_cu8_cnt       + 32'd1;
                        endcase
`endif
                        rqt_split_mask      <= 5'd0;
                        rqt_chroma_bottom <= 1'b0;
                        rqt_cbf_cb_node     <= 42'd0;
                        rqt_cbf_cr_node     <= 42'd0;
                        rqt_cu_any_luma_cbf <= 1'b0;
                        rqt_cu_any_cb_cbf   <= 1'b0;
                        rqt_cu_any_cr_cbf   <= 1'b0;
                        rqt_cur_slot        <= 4'd0;
                        rqt_cur_node        <= 5'd0;
                        if (leaf_direct) begin
                            rqt_state <= RQT_PCM;
                        end else if (md_eff_skip_flag) begin
                            rqt_sub_step <= 2'd0;
                            rqt_skip64_q <= 2'd0;
                            rqt_state    <= RQT_SKIP_LAUNCH;
                        end else if (md_eff_is_intra && md_eff_is_nxn) begin
                            rqt_split_mask <= 5'b00001;
                            rqt_d1_idx     <= 2'd0;
                            rqt_state      <= RQT_NXN_LAUNCH;
`ifndef SYNTHESIS
                            stat_intra_nxn_cnt <= stat_intra_nxn_cnt + 32'd1;
`endif
                        end else if (next_trigger_cu_l2 == 3'd6) begin
                            rqt_split_mask       <= 5'b00001;
                            rqt_speculative_luma <= 1'b1;
                            rqt_trial_level      <= 2'd1;
                            rqt_d1_idx           <= 2'd0;
                            rqt_d2_idx           <= 2'd0;
                            d1_cost_sum          <= 36'd0;
                            rqt_state            <= RQT_LUMA_LAUNCH;
                        end else if (!eff_rqt_en || (eff_rqt_max_depth == 2'd0)) begin
                            rqt_sub_step <= 2'd0;
                            rqt_state    <= RQT_FAST_LAUNCH;
                        end else begin
                            rqt_speculative_luma <= 1'b1;
                            rqt_trial_level      <= 2'd0;
                            rqt_d1_idx           <= 2'd0;
                            rqt_d2_idx           <= 2'd0;
                            rqt_state            <= RQT_LUMA_LAUNCH;
                        end
                    end
                end

                // ---- Path A: cu_skip_flag == 1 (pred + 0 reconstruction for Y/Cb/Cr, incl. 64x64 4-quadrant loop) ----
                RQT_SKIP_LAUNCH: begin : rqt_skip_launch_blk
                    reg [2:0] skip_base_l2;
                    reg [5:0] skip_tu_qx, skip_tu_qy;
                    skip_base_l2     = (rqt_cu_size == 7'd64) ? 3'd5 : rqt_cu_l2;
                    skip_tu_qx       = (rqt_cu_size == 7'd64) ? {rqt_skip64_q[0], 5'd0} : rqt_cu_x;
                    skip_tu_qy       = (rqt_cu_size == 7'd64) ? {rqt_skip64_q[1], 5'd0} : rqt_cu_y;
                    tu_comp          <= rqt_sub_step;
                    tu_size_log2 <= (rqt_sub_step == 2'd0 || chroma_444) ? skip_base_l2 : skip_base_l2 - 3'd1;
                    tu_x <= (rqt_sub_step == 2'd0 || chroma_444) ? skip_tu_qx : (skip_tu_qx >> 1);
                    tu_y <= (rqt_sub_step == 2'd0 || chroma_full_height) ?
                            (skip_tu_qy | (rqt_chroma_bottom ? (6'd1 << (skip_base_l2 - 3'd1)) : 6'd0)) :
                            (skip_tu_qy >> 1);
                    tu_is_last_in_cu <= rqt_last_plane && ((rqt_cu_size != 7'd64) || (rqt_skip64_q == 2'd3));
                    if (tu_valid && tu_ready_signal) begin
                        tu_valid  <= 1'b0;
                        rqt_state <= RQT_SKIP_WAIT;
                    end else begin
                        tu_valid  <= 1'b1;
                    end
                end
                RQT_SKIP_WAIT: begin
                    if (recon_out_valid && recon_out_last) begin
                        rqt_chroma_bottom <= 1'b0;
                        if (chroma_422 && rqt_sub_step != 0 && !rqt_chroma_bottom) begin
                            rqt_chroma_bottom <= 1'b1;
                            rqt_state <= RQT_SKIP_LAUNCH;
                        end else if (!monochrome && rqt_sub_step < 2'd2) begin
                            rqt_sub_step <= rqt_sub_step + 2'd1;
                            rqt_state    <= RQT_SKIP_LAUNCH;
                        end else if ((rqt_cu_size == 7'd64) && (rqt_skip64_q < 2'd3)) begin
                            rqt_sub_step <= 2'd0;
                            rqt_skip64_q <= rqt_skip64_q + 2'd1;
                            rqt_state    <= RQT_SKIP_LAUNCH;
                        end else begin
                            rqt_state    <= RQT_IDLE;
                        end
                    end
                end

                // ---- Path B: eff_rqt_max_depth == 0 (single-depth non-speculative Y->Cb->Cr) ----
                RQT_FAST_LAUNCH: begin
                    rqt_cur_slot     <= 4'd0;
                    rqt_cur_node     <= 5'd0;
                    tu_comp          <= rqt_sub_step;
                    tu_size_log2 <= (rqt_sub_step == 2'd0 || chroma_444) ? rqt_cu_l2 : rqt_cu_l2 - 3'd1;
                    tu_x <= (rqt_sub_step == 2'd0 || chroma_444) ? rqt_cu_x : (rqt_cu_x >> 1);
                    tu_y <= (rqt_sub_step == 2'd0 || chroma_full_height) ?
                            (rqt_cu_y | (rqt_chroma_bottom ? (6'd1 << (rqt_cu_l2 - 3'd1)) : 6'd0)) :
                            (rqt_cu_y >> 1);
                    tu_is_last_in_cu <= rqt_last_plane;
                    if (tu_valid && tu_ready_signal) begin
                        tu_valid  <= 1'b0;
                        rqt_state <= RQT_FAST_WAIT;
                    end else begin
                        tu_valid  <= 1'b1;
                    end
                end
                RQT_FAST_WAIT: begin
                    if (recon_out_valid && recon_out_last) begin
                        rqt_chroma_bottom <= 1'b0;
                        if (chroma_422 && rqt_sub_step != 0 && !rqt_chroma_bottom) begin
                            rqt_chroma_bottom <= 1'b1;
                            rqt_state <= RQT_FAST_LAUNCH;
                        end else if (!monochrome && rqt_sub_step < 2'd2) begin
                            rqt_sub_step <= rqt_sub_step + 2'd1;
                            rqt_state    <= RQT_FAST_LAUNCH;
                        end else begin
                            rqt_state    <= RQT_CU_FIN;
                        end
                    end
                end

                // ---- Path B2: Intra 8x8 PART_NxN (4x 4x4 Luma DST-VII/TS -> 4x4 Chroma) ----
                RQT_NXN_LAUNCH: begin
                    rqt_cur_slot     <= {rqt_d1_idx, 2'd0};
                    tu_comp          <= 2'd0;
                    tu_size_log2     <= 3'd2;
                    tu_x             <= rqt_cu_x + (rqt_d1_idx[0] ? 6'd4 : 6'd0);
                    tu_y             <= rqt_cu_y + (rqt_d1_idx[1] ? 6'd4 : 6'd0);
                    tu_is_last_in_cu <= 1'b0;
                    if (tu_valid && tu_ready_signal) begin
                        tu_valid  <= 1'b0;
                        rqt_state <= RQT_NXN_WAIT;
                    end else begin
                        tu_valid  <= 1'b1;
                    end
                end
                RQT_NXN_WAIT: begin
                    if (recon_out_valid && recon_out_last) begin
                        if (rqt_d1_idx < 2'd3) begin
                            rqt_d1_idx <= rqt_d1_idx + 2'd1;
                            rqt_state  <= RQT_NXN_LAUNCH;
                        end else begin
                            rqt_walk_idx    <= 4'd0;
                            rqt_chroma_comp <= 2'd1;
                            rqt_state       <= monochrome ? RQT_CU_FIN : RQT_CHROMA_LAUNCH;
                        end
                    end
                end

                // ---- Path C: Speculative Luma RQT Trials (depth 0 -> 1 -> 2) ----
                RQT_LUMA_LAUNCH: begin
                    tu_comp          <= 2'd0;
                    tu_is_last_in_cu <= 1'b0;
                    if (rqt_trial_level == 2'd0) begin
                        rqt_cur_slot <= 4'd0;
                        tu_size_log2 <= rqt_cu_l2;
                        tu_x         <= rqt_cu_x;
                        tu_y         <= rqt_cu_y;
                    end else if (rqt_trial_level == 2'd1) begin
                        rqt_cur_slot <= {rqt_d1_idx, 2'd0};
                        tu_size_log2 <= rqt_cu_l2 - 3'd1;
                        tu_x         <= rqt_d1_abs_x;
                        tu_y         <= rqt_d1_abs_y;
                    end else begin
                        rqt_cur_slot <= {rqt_d1_idx, rqt_d2_idx};
                        tu_size_log2 <= rqt_cu_l2 - 3'd2;
                        tu_x         <= rqt_d1_abs_x + {1'b0, d2_off_x_w};
                        tu_y         <= rqt_d1_abs_y + {1'b0, d2_off_y_w};
                    end
                    if (tu_valid && tu_ready_signal) begin
                        tu_valid  <= 1'b0;
                        rqt_state <= RQT_LUMA_WAIT;
                    end else begin
                        tu_valid  <= 1'b1;
                    end
                end
                RQT_LUMA_WAIT: begin
                    if (sse_done_pulse) begin
                        cur_tu_rd_cost <= sse_plus_rate_w;
                        rqt_state      <= RQT_LUMA_DECIDE;
                    end
                end
                RQT_LUMA_DECIDE: begin
                    if (rqt_trial_level == 2'd0) begin
                        d0_cost <= cur_tu_rd_cost;
                        d0_cbf  <= cur_tu_cbf;
                        if (!cur_tu_cbf) begin
                            // Early-skip: parent cbf_y == 0
                            rqt_split_mask       <= 5'd0;
                            rqt_speculative_luma <= 1'b0;
                            rqt_walk_idx         <= 4'd0;
                            rqt_state            <= RQT_LUMA_FLUSH_MAP_RD;
                        end else begin
                            rqt_trial_level <= 2'd1;
                            rqt_d1_idx      <= 2'd0;
                            d1_cost_sum     <= 36'd0;
                            rqt_state       <= RQT_LUMA_LAUNCH;
                        end
                    end else if (rqt_trial_level == 2'd1) begin
                        d1_cost <= cur_tu_rd_cost;
                        d1_cbf  <= cur_tu_cbf;
                        if ((rqt_cu_max_depth >= 2'd2) && (rqt_cu_l2 >= 3'd4) && cur_tu_cbf) begin
                            rqt_trial_level <= 2'd2;
                            rqt_d2_idx      <= 2'd0;
                            d2_cost_sum     <= 36'd0;
                            rqt_state       <= RQT_LUMA_LAUNCH;
                        end else begin
                            rqt_split_mask[1 + rqt_d1_idx] <= 1'b0;
                            d1_cost_sum <= d1_sum_plus_cur_w;
                            if (rqt_d1_idx < 2'd3) begin
                                rqt_d1_idx <= rqt_d1_idx + 2'd1;
                                rqt_state  <= RQT_LUMA_LAUNCH;
                            end else begin
                                rqt_state  <= RQT_LUMA_D0_CMP;
                            end
                        end
                    end else begin
                        // rqt_trial_level == 2'd2
                        if (rqt_d2_idx < 2'd3) begin
                            d2_cost_sum <= d2_sum_plus_cur_w;
                            rqt_d2_idx  <= rqt_d2_idx + 2'd1;
                            rqt_state   <= RQT_LUMA_LAUNCH;
                        end else if (d2_beats_d1_w) begin
                            rqt_split_mask[1 + rqt_d1_idx] <= 1'b1;
                            d1_cost_sum <= d1_sum_after_d2_w;
                            if (rqt_d1_idx < 2'd3) begin
                                rqt_trial_level <= 2'd1;
                                rqt_d1_idx      <= rqt_d1_idx + 2'd1;
                                rqt_state       <= RQT_LUMA_LAUNCH;
                            end else begin
                                rqt_state       <= RQT_LUMA_D0_CMP;
                            end
                        end else begin
                            // d1 beats its 4 d2 children -> restore d1 before continuing
                            rqt_split_mask[1 + rqt_d1_idx] <= 1'b0;
                            d1_cost_sum        <= d1_sum_after_d2_w;
                            rqt_restore_lvl    <= 1'b1;
                            rqt_restore_idx    <= 11'd0;
                            rqt_restore_log2   <= rqt_cu_l2 - 3'd1;
                            rqt_restore_max_m1 <= (11'd1 << ((rqt_cu_l2 - 3'd1) * 2)) - 11'd1;
                            rqt_restore_slot_r <= {rqt_d1_idx, 2'd0};
                            rqt_restore_base_x <= rqt_d1_abs_x;
                            rqt_restore_base_y <= rqt_d1_abs_y;
                            rqt_state          <= RQT_RESTORE_PREP;
                        end
                    end
                end
                RQT_LUMA_D0_CMP: begin
                    if ((rqt_cu_l2 == 3'd6) || d1_beats_d0_w) begin
                        rqt_split_mask[0]    <= 1'b1;
                        rqt_speculative_luma <= 1'b0;
                        rqt_walk_idx         <= 4'd0;
                        rqt_state            <= RQT_LUMA_FLUSH_MAP_RD;
                    end else begin
                        rqt_split_mask     <= 5'd0;
                        rqt_restore_lvl    <= 1'b0;
                        rqt_restore_idx    <= 11'd0;
                        rqt_restore_log2   <= rqt_cu_l2;
                        rqt_restore_max_m1 <= (11'd1 << (rqt_cu_l2 * 2)) - 11'd1;
                        rqt_restore_slot_r <= 4'd0;
                        rqt_restore_base_x <= rqt_cu_x;
                        rqt_restore_base_y <= rqt_cu_y;
                        rqt_state          <= RQT_RESTORE_PREP;
                    end
                end

                // ---- Parent Scratch Restore (1 prep cycle + 1 cycle/pixel) ----
                RQT_RESTORE_PREP: begin
                    rqt_state <= RQT_RESTORE_RUN;
                end
                RQT_RESTORE_RUN: begin
                    rqt_restore_recon_we   <= 1'b1;
                    rqt_restore_recon_x    <= rqt_restore_base_x + {1'b0, rest_rel_x};
                    rqt_restore_recon_y    <= rqt_restore_base_y + {1'b0, rest_rel_y};
                    rqt_restore_coeff_we_r <= (rqt_restore_idx <= (rqt_restore_max_m1 >> 1));
                    rqt_restore_coeff_idx_r<= rqt_restore_idx[8:0];
                    if (rqt_restore_idx == rqt_restore_max_m1) begin
                        rqt_state <= RQT_RESTORE_TAIL;
                    end else begin
                        rqt_restore_idx <= rqt_restore_idx + 11'd1;
                    end
                end
                RQT_RESTORE_TAIL: begin
                    // Last restore write completes on this posedge + meta LUTRAM restored via rqt_rest_meta_we
                    if (rqt_restore_lvl == 1'b0) begin
                        rqt_speculative_luma <= 1'b0;
                        rqt_walk_idx         <= 4'd0;
                        rqt_state            <= RQT_LUMA_FLUSH_MAP_RD;
                    end else if (rqt_d1_idx < 2'd3) begin
                        rqt_trial_level <= 2'd1;
                        rqt_d1_idx      <= rqt_d1_idx + 2'd1;
                        rqt_state       <= RQT_LUMA_LAUNCH;
                    end else begin
                        rqt_state       <= RQT_LUMA_D0_CMP;
                    end
                end

                // ---- Winning Luma Deblock Edges/CBF + Single-Pass Pixel Flush ----
                RQT_LUMA_FLUSH_MAP_RD: begin
                    rqt_state <= RQT_LUMA_FLUSH_MAP_EM;
                end
                RQT_LUMA_FLUSH_MAP_EM: begin
                    rqt_cu_any_luma_cbf <= rqt_cu_any_luma_cbf | rqt_flush_meta_q[77];
`ifndef SYNTHESIS
                    if (rqt_cu_is_intra && (fl_l2 == 3'd2)) stat_dst7_cnt <= stat_dst7_cnt + 32'd1;
                    if (rqt_flush_meta_q[76]) stat_luma_ts_cnt <= stat_luma_ts_cnt + 32'd1;
                    if (fl_last_leaf && (rqt_split_mask != 5'd0)) stat_rqt_split_cnt <= stat_rqt_split_cnt + 32'd1;
`endif
                    if (fl_last_leaf) begin
                        rqt_flush_idx    <= 12'd0;
                        rqt_flush_max_m1 <= (rqt_cu_l2 == 3'd6) ? 12'd4095 : ((12'd1 << (rqt_cu_l2 * 2)) - 12'd1);
                        rqt_state        <= RQT_LUMA_FLUSH_PIX;
                    end else begin
                        rqt_walk_idx <= fl_next_walk;
                        rqt_state    <= RQT_LUMA_FLUSH_MAP_RD;
                    end
                end
                RQT_LUMA_FLUSH_PIX: begin
                    rqt_flush_out_valid <= 1'b1;
                    rqt_flush_out_x     <= flush_abs_x;
                    rqt_flush_out_y     <= flush_abs_y;
                    if (rqt_flush_idx == rqt_flush_max_m1) begin
                        rqt_state <= RQT_LUMA_FLUSH_TAIL;
                    end else begin
                        rqt_flush_idx <= rqt_flush_idx + 12'd1;
                    end
                end
                RQT_LUMA_FLUSH_TAIL: begin
                    // 1-cycle gap so last flush pixel's orig_in_valid completes cleanly before Chroma starts
                    rqt_walk_idx    <= 4'd0;
                    rqt_chroma_comp <= 2'd1;
                    rqt_state       <= monochrome ? RQT_CU_FIN : RQT_CHROMA_LAUNCH;
                end

                // ---- Winning Chroma Leaf Walk (Cb/Cr matching winning Luma tree) ----
                RQT_CHROMA_LAUNCH: begin
                    rqt_cur_slot     <= cw_slot;
                    rqt_cur_node     <= cw_node;
                    tu_comp          <= rqt_chroma_comp;
                    tu_size_log2     <= cw_l2;
                    tu_x             <= cw_x;
                    tu_y             <= cw_y;
                    tu_is_last_in_cu <= cw_last_leaf && (rqt_chroma_comp == 2'd2) && (!chroma_422 || rqt_chroma_bottom);
                    if (tu_valid && tu_ready_signal) begin
                        tu_valid  <= 1'b0;
                        rqt_state <= RQT_CHROMA_WAIT;
                    end else begin
                        tu_valid  <= 1'b1;
                    end
                end
                RQT_CHROMA_WAIT: begin
                    if (recon_out_valid && recon_out_last) begin
                        rqt_chroma_bottom <= 1'b0;
                        if (chroma_422 && !rqt_chroma_bottom) begin
                            rqt_chroma_bottom <= 1'b1;
                            rqt_state <= RQT_CHROMA_LAUNCH;
                        end else if (rqt_chroma_comp == 2'd1) begin
                            rqt_chroma_comp <= 2'd2;
                            rqt_state       <= RQT_CHROMA_LAUNCH;
                        end else if (!cw_last_leaf) begin
                            rqt_walk_idx    <= cw_next_walk;
                            rqt_chroma_comp <= 2'd1;
                            rqt_state       <= RQT_CHROMA_LAUNCH;
                        end else begin
                            rqt_state       <= RQT_CU_FIN;
                        end
                    end
                end

                // ---- Finalize CU: dQP update, Merge-to-Skip check, cu_fifo push ----
                RQT_PCM: if (pcm_last || palette_last) rqt_state<=RQT_CU_FIN;
                RQT_CU_FIN: begin
                    if (rqt_leaf_emit_dqp) begin
                        ctu_dqp_coded <= 1'b1;
                        last_coded_qp <= rqt_cu_eff_qp;
                    end
                    if (!rqt_leaf_promoted_skip) begin
                        tq_cu_bank <= ~tq_cu_bank;
                    end
                    rqt_state <= RQT_IDLE;
                end
                default: rqt_state <= RQT_IDLE;
            endcase
        end
    end

    // =========================================================================
    // 4-Entry CU Metadata FIFO + Neighbor Skip Tracking
    // Decouples Mode Decision / Partitioner / RQT from CABAC syntax_cu/pred/coeff
    // =========================================================================
    wire [2:0] curr_cu_bx    = cu_x[5:3];
    wire [2:0] curr_cu_by    = cu_y[5:3];
    wire [3:0] curr_cu_bsize = 4'd8 >> cu_depth[1:0];

    // Pending leaf CU metadata (latched on trigger_leaf_cu for deferred push at RQT_CU_FIN)
    reg [1:0]   pend_cu_depth;
    reg [1:0]   pend_cu_split_ctx;
    reg [1:0]   pend_cu_skip_ctx;
    reg         pend_cu_merge;
    reg [2:0]   pend_cu_merge_idx;
    reg         pend_cu_is_intra;
    reg [5:0]   pend_cu_intra_mode;
    reg         pend_cu_is_nxn;
    reg [23:0]  pend_cu_nxn_modes;
    reg [2:0]   pend_cu_chroma_pm;
    reg [5:0]   pend_cu_left_intra;
    reg [5:0]   pend_cu_above_intra;
    reg [5:0]   pend_cu_left2_intra;
    reg [5:0]   pend_cu_above1_intra;
    reg signed [11:0] pend_cu_mvd_x;
    reg signed [11:0] pend_cu_mvd_y;
    reg [1:0]   pend_cu_refs;
    reg [1:0]   pend_cu_inter_dir;
    reg         pend_cu_mvp_flag_l0;
    reg         pend_cu_mvp_flag_l1;
    reg signed [11:0] pend_cu_mvd_l1_x;
    reg signed [11:0] pend_cu_mvd_l1_y;
    reg [2:0]   pend_cu_part_mode;
    reg         pend_cu_pu0_merge;
    reg [2:0]   pend_cu_pu0_merge_idx;
    reg         pend_cu_pu1_merge;
    reg [2:0]   pend_cu_pu1_merge_idx;
    reg [1:0]   pend_cu_pu1_refs;
    reg [1:0]   pend_cu_pu1_inter_dir;
    reg         pend_cu_pu1_mvp_flag_l0;
    reg         pend_cu_pu1_mvp_flag_l1;
    reg signed [11:0] pend_cu_pu1_mvd_x;
    reg signed [11:0] pend_cu_pu1_mvd_y;
    reg signed [11:0] pend_cu_pu1_mvd_l1_x;
    reg signed [11:0] pend_cu_pu1_mvd_l1_y;
    reg         pend_cu_is_last_in_ctu;
    reg [`CTU_COORD_WIDTH-1:0] pend_cu_ctu_x;
    reg [`CTU_COORD_WIDTH-1:0] pend_cu_ctu_y;
    reg [1:0]   pend_cu_slice_type;
    reg [2:0]   pend_cu_bx;
    reg [2:0]   pend_cu_by;
    reg [3:0]   pend_cu_bsize;

    // Exact 8x8-block neighbor skip tracking (HM getCtxSkipFlag)
    reg        ctu_skip_map   [0:7][0:7];
    reg        left_col_skip  [0:7];
    (* ram_style = "distributed" *) reg [7:0] above_skip_mem [0:CTU_COLS-1];
    reg        ctu_skip_shift_pending;
    reg [`CTU_COORD_WIDTH-1:0] ctu_skip_shift_ctu_x;

    wire       skip_left_avail  = (curr_cu_bx > 3'd0) || (!xheads[ctu_x]);
    wire       skip_above_avail = (curr_cu_by > 3'd0) || (!top_blocked[ctu_y]);
    wire       skip_left_val    = (curr_cu_bx > 3'd0) ? ctu_skip_map[curr_cu_bx - 3'd1][curr_cu_by]
                                : (!xheads[ctu_x])          ? left_col_skip[curr_cu_by] : 1'b0;
    wire       skip_above_val   = (curr_cu_by > 3'd0) ? ctu_skip_map[curr_cu_bx][curr_cu_by - 3'd1]
                                : (!top_blocked[ctu_y])     ? above_skip_mem[ctu_x][curr_cu_bx] : 1'b0;
    wire [1:0] cu_skip_ctx_w    = (skip_left_avail ? {1'b0, skip_left_val} : 2'd0) +
                                  (skip_above_avail ? {1'b0, skip_above_val} : 2'd0);

    wire       leaf_cu_skip_commit  = (trigger_leaf_cu && md_eff_skip_flag) || rqt_cu_fin_push;
    wire       commit_skip_val      = (trigger_leaf_cu && md_eff_skip_flag) ? 1'b1 : rqt_leaf_promoted_skip;
    wire [2:0] commit_bx            = (trigger_leaf_cu && md_eff_skip_flag) ? curr_cu_bx : pend_cu_bx;
    wire [2:0] commit_by            = (trigger_leaf_cu && md_eff_skip_flag) ? curr_cu_by : pend_cu_by;
    wire [3:0] commit_bsize         = (trigger_leaf_cu && md_eff_skip_flag) ? curr_cu_bsize : pend_cu_bsize;
    wire       commit_last_in_ctu   = (trigger_leaf_cu && md_eff_skip_flag) ? cu_is_last_in_ctu : pend_cu_is_last_in_ctu;
    wire [`CTU_COORD_WIDTH-1:0] commit_ctu_x = (trigger_leaf_cu && md_eff_skip_flag) ? ctu_x : pend_cu_ctu_x;

    integer s_init_x, s_init_y;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ctu_skip_shift_pending <= 1'b0;
            ctu_skip_shift_ctu_x   <= 0;
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1)
                for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                    ctu_skip_map[s_init_x][s_init_y] <= 1'b0;
            for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                left_col_skip[s_init_y] <= 1'b0;
        end else if (gop_frame_start) begin
            ctu_skip_shift_pending <= 1'b0;
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1)
                for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                    ctu_skip_map[s_init_x][s_init_y] <= 1'b0;
            for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                left_col_skip[s_init_y] <= 1'b0;
        end else if (ctu_skip_shift_pending) begin
            ctu_skip_shift_pending <= 1'b0;
            for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                left_col_skip[s_init_y] <= ctu_skip_map[7][s_init_y];
            above_skip_mem[ctu_skip_shift_ctu_x] <= {
                ctu_skip_map[7][7], ctu_skip_map[6][7], ctu_skip_map[5][7], ctu_skip_map[4][7],
                ctu_skip_map[3][7], ctu_skip_map[2][7], ctu_skip_map[1][7], ctu_skip_map[0][7]
            };
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1)
                for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                    ctu_skip_map[s_init_x][s_init_y] <= 1'b0;
        end else if (leaf_cu_skip_commit) begin
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1) begin
                for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1) begin
                    if (s_init_x >= commit_bx && s_init_x < commit_bx + commit_bsize &&
                        s_init_y >= commit_by && s_init_y < commit_by + commit_bsize) begin
                        ctu_skip_map[s_init_x][s_init_y] <= commit_skip_val;
                    end
                end
            end
            if (commit_last_in_ctu) begin
                ctu_skip_shift_pending <= 1'b1;
                ctu_skip_shift_ctu_x   <= commit_ctu_x;
            end
        end
    end

    // Neighbor intra mode tracking for CABAC intra MPM derivation (4x4 granularity for 4B.1 PART_NxN)
    // Standard HEVC Clause 8.4.2 / HM getIntraDirPredictor
    wire [3:0] curr_cu_bx4    = cu_x[5:2];
    wire [3:0] curr_cu_by4    = cu_y[5:2];
    wire [4:0] curr_cu_bsize4 = {curr_cu_bsize, 1'b0};

    wire [3:0] mpm_qry_bx4    = bup_active ? bup_node_x[5:2] : curr_cu_bx4;
    wire [3:0] mpm_qry_by4    = bup_active ? bup_node_y[5:2] : curr_cu_by4;

    reg [5:0] ctu_intra_mode_map [0:15][0:15];
    reg [5:0] left_col_intra_mode [0:15];

    // Inside CTU: neighbor at (mpm_qry_bx4 - 1, mpm_qry_by4)
    // Left boundary of CTU: across CTU if !xheads[ctu_x], else unavailable (DC=1)
    assign cu_left_intra_mode_w   = (mpm_qry_bx4 > 4'd0) ? ctu_intra_mode_map[mpm_qry_bx4 - 4'd1][mpm_qry_by4]
                                  : (!xheads[ctu_x])          ? left_col_intra_mode[mpm_qry_by4]
                                  : 6'd1;
    assign cu_left2_intra_mode_w  = (mpm_qry_bx4 > 4'd0) ? ctu_intra_mode_map[mpm_qry_bx4 - 4'd1][mpm_qry_by4 + 4'd1]
                                  : (!xheads[ctu_x])          ? left_col_intra_mode[mpm_qry_by4 + 4'd1]
                                  : 6'd1;

    // Inside CTU (mpm_qry_by4 > 0): neighbor at (mpm_qry_bx4, mpm_qry_by4 - 1).
    // CTU top boundary (mpm_qry_by4 == 0): above neighbor is ALWAYS unavailable (mode defaults to DC=1).
    assign cu_above_intra_mode_w  = (mpm_qry_by4 > 4'd0) ? ctu_intra_mode_map[mpm_qry_bx4][mpm_qry_by4 - 4'd1]
                                  : 6'd1;
    assign cu_above1_intra_mode_w = (mpm_qry_by4 > 4'd0) ? ctu_intra_mode_map[mpm_qry_bx4 + 4'd1][mpm_qry_by4 - 4'd1]
                                  : 6'd1;

    // Shared MPM derivation (Clause 8.4.2 / HM getIntraDirPredictor) feeding both RMD and mode_decision
    wire [4:0] mpm_ang_off = cu_left_intra_mode_w[4:0] - 5'd2;
    always @(*) begin
        if (cu_left_intra_mode_w == cu_above_intra_mode_w) begin
            if (cu_left_intra_mode_w > 6'd1) begin
                cu_mpm_cand0 = cu_left_intra_mode_w;
                cu_mpm_cand1 = 6'd2 + {1'b0, (mpm_ang_off + 5'd31)};
                cu_mpm_cand2 = 6'd2 + {1'b0, (mpm_ang_off + 5'd1)};
            end else begin
                cu_mpm_cand0 = 6'd0;
                cu_mpm_cand1 = 6'd1;
                cu_mpm_cand2 = 6'd26;
            end
        end else begin
            cu_mpm_cand0 = cu_left_intra_mode_w;
            cu_mpm_cand1 = cu_above_intra_mode_w;
            if (cu_left_intra_mode_w != 6'd0 && cu_above_intra_mode_w != 6'd0)
                cu_mpm_cand2 = 6'd0;
            else if (cu_left_intra_mode_w != 6'd1 && cu_above_intra_mode_w != 6'd1)
                cu_mpm_cand2 = 6'd1;
            else
                cu_mpm_cand2 = 6'd26;
        end
    end

    integer m_init_x, m_init_y;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (m_init_x = 0; m_init_x < 16; m_init_x = m_init_x + 1)
                for (m_init_y = 0; m_init_y < 16; m_init_y = m_init_y + 1)
                    ctu_intra_mode_map[m_init_x][m_init_y] <= 6'd1;
            for (m_init_y = 0; m_init_y < 16; m_init_y = m_init_y + 1)
                left_col_intra_mode[m_init_y] <= 6'd1;
        end else if (gop_frame_start) begin
            for (m_init_x = 0; m_init_x < 16; m_init_x = m_init_x + 1)
                for (m_init_y = 0; m_init_y < 16; m_init_y = m_init_y + 1)
                    ctu_intra_mode_map[m_init_x][m_init_y] <= 6'd1;
            for (m_init_y = 0; m_init_y < 16; m_init_y = m_init_y + 1)
                left_col_intra_mode[m_init_y] <= 6'd1;
        end else if (ctu_done_pulse) begin
            for (m_init_y = 0; m_init_y < 16; m_init_y = m_init_y + 1)
                left_col_intra_mode[m_init_y] <= ctu_intra_mode_map[15][m_init_y];
            for (m_init_x = 0; m_init_x < 16; m_init_x = m_init_x + 1)
                for (m_init_y = 0; m_init_y < 16; m_init_y = m_init_y + 1)
                    ctu_intra_mode_map[m_init_x][m_init_y] <= 6'd1;
        end else if (trigger_cu) begin
            if (leaf_cu_start) begin
                for (m_init_x = 0; m_init_x < 16; m_init_x = m_init_x + 1) begin
                    for (m_init_y = 0; m_init_y < 16; m_init_y = m_init_y + 1) begin
                        if (m_init_x >= curr_cu_bx4 && m_init_x < curr_cu_bx4 + curr_cu_bsize4 &&
                            m_init_y >= curr_cu_by4 && m_init_y < curr_cu_by4 + curr_cu_bsize4) begin
                            if (md_eff_is_intra && md_eff_is_nxn) begin
                                case ({m_init_y[0], m_init_x[0]})
                                    2'd0: ctu_intra_mode_map[m_init_x][m_init_y] <= md_eff_intra_modes_nxn[5:0];
                                    2'd1: ctu_intra_mode_map[m_init_x][m_init_y] <= md_eff_intra_modes_nxn[11:6];
                                    2'd2: ctu_intra_mode_map[m_init_x][m_init_y] <= md_eff_intra_modes_nxn[17:12];
                                    2'd3: ctu_intra_mode_map[m_init_x][m_init_y] <= md_eff_intra_modes_nxn[23:18];
                                endcase
                            end else begin
                                ctu_intra_mode_map[m_init_x][m_init_y] <= md_eff_is_intra ? md_eff_intra_mode : 6'd1;
                            end
                        end
                    end
                end
            end
        end
    end

    // CU Metadata FIFO arrays (4 entries, extended for RQT 21-node trees)
    reg         cu_fifo_is_split        [0:3];
    reg [1:0]   cu_fifo_depth           [0:3];
    reg [1:0]   cu_fifo_split_ctx       [0:3];
    reg cu_fifo_pcm[0:3],cabac_pcm;
    reg cu_fifo_palette[0:3];
    reg cu_fifo_bypass[0:3];
    reg         cu_fifo_skip            [0:3];
    reg [1:0]   cu_fifo_skip_ctx        [0:3];
    reg         cu_fifo_merge           [0:3];
    reg [2:0]   cu_fifo_merge_idx       [0:3];
    reg         cu_fifo_is_intra        [0:3];
    reg [5:0]   cu_fifo_intra_mode      [0:3];
    reg         cu_fifo_is_nxn          [0:3];
    reg [23:0]  cu_fifo_nxn_modes       [0:3];
    reg [2:0]   cu_fifo_chroma_pm       [0:3];
    reg [5:0]   cu_fifo_left_intra      [0:3];
    reg [5:0]   cu_fifo_above_intra     [0:3];
    reg [5:0]   cu_fifo_left2_intra     [0:3];
    reg [5:0]   cu_fifo_above1_intra    [0:3];
    reg signed [11:0] cu_fifo_mvd_x     [0:3];
    reg signed [11:0] cu_fifo_mvd_y     [0:3];
    reg [1:0]   cu_fifo_refs       [0:3];
    reg [1:0]   cu_fifo_inter_dir       [0:3];
    reg         cu_fifo_mvp_flag_l0     [0:3];
    reg         cu_fifo_mvp_flag_l1     [0:3];
    reg signed [11:0] cu_fifo_mvd_l1_x  [0:3];
    reg signed [11:0] cu_fifo_mvd_l1_y  [0:3];
    reg [2:0]   cu_fifo_part_mode       [0:3];
    reg         cu_fifo_pu0_merge       [0:3];
    reg [2:0]   cu_fifo_pu0_merge_idx   [0:3];
    reg         cu_fifo_pu1_merge       [0:3];
    reg [2:0]   cu_fifo_pu1_merge_idx   [0:3];
    reg [1:0]   cu_fifo_pu1_refs   [0:3];
    reg [1:0]   cu_fifo_pu1_inter_dir   [0:3];
    reg         cu_fifo_pu1_mvp_flag_l0 [0:3];
    reg         cu_fifo_pu1_mvp_flag_l1 [0:3];
    reg signed [11:0] cu_fifo_pu1_mvd_x    [0:3];
    reg signed [11:0] cu_fifo_pu1_mvd_y    [0:3];
    reg signed [11:0] cu_fifo_pu1_mvd_l1_x [0:3];
    reg signed [11:0] cu_fifo_pu1_mvd_l1_y [0:3];
    reg         cu_fifo_is_last_in_ctu  [0:3];
    reg         cu_fifo_code_dqp        [0:3];
    reg signed [6:0] cu_fifo_dqp_val    [0:3];
    reg [`CTU_COORD_WIDTH-1:0] cu_fifo_ctu_x [0:3];
    reg [`CTU_COORD_WIDTH-1:0] cu_fifo_ctu_y [0:3];
    reg [1:0]   cu_fifo_slice_type      [0:3];
    reg         cu_fifo_coeff_bank      [0:3];
    reg         cu_fifo_uses_bank       [0:3];
    reg [2:0]   cu_fifo_cu_l2           [0:3];
    reg [1:0]   cu_fifo_max_depth       [0:3];
    reg [4:0]   cu_fifo_split_mask      [0:3];
    reg [41:0]  cu_fifo_cbf_cb_node     [0:3];
    reg [41:0]  cu_fifo_cbf_cr_node     [0:3];
    reg         cu_fifo_any_cbf         [0:3];

    reg [1:0]   cu_fifo_wr_ptr;
    reg [1:0]   cu_fifo_rd_ptr;

    // Active CU registers held stable across CABAC_WAIT_CU_DONE .. CABAC_RQT_*
    reg         cabac_cu_is_split;
    reg [1:0]   cabac_cu_depth;
    reg [1:0]   cabac_cu_split_ctx;
    reg         cabac_cu_skip;
    reg [1:0]   cabac_cu_skip_ctx;
    reg         cabac_cu_merge;
    reg [2:0]   cabac_cu_merge_idx;
    reg         cabac_cu_is_intra;
    reg [5:0]   cabac_cu_intra_mode;
    reg         cabac_cu_is_nxn;
    reg [23:0]  cabac_cu_nxn_modes;
    reg [2:0]   cabac_cu_chroma_pm;
    reg [5:0]   cabac_cu_left_intra;
    reg [5:0]   cabac_cu_above_intra;
    reg [5:0]   cabac_cu_left2_intra;
    reg [5:0]   cabac_cu_above1_intra;
    reg signed [11:0] cabac_cu_mvd_x;
    reg signed [11:0] cabac_cu_mvd_y;
    reg [1:0]   cabac_cu_refs;
    reg [1:0]   cabac_cu_inter_dir;
    reg         cabac_cu_mvp_flag_l0;
    reg         cabac_cu_mvp_flag_l1;
    reg signed [11:0] cabac_cu_mvd_l1_x;
    reg signed [11:0] cabac_cu_mvd_l1_y;
    reg [2:0]   cabac_cu_part_mode;
    reg         cabac_cu_pu0_merge;
    reg [2:0]   cabac_cu_pu0_merge_idx;
    reg         cabac_cu_pu1_merge;
    reg [2:0]   cabac_cu_pu1_merge_idx;
    reg [1:0]   cabac_cu_pu1_refs;
    reg [1:0]   cabac_cu_pu1_inter_dir;
    reg         cabac_cu_pu1_mvp_flag_l0;
    reg         cabac_cu_pu1_mvp_flag_l1;
    reg signed [11:0] cabac_cu_pu1_mvd_x;
    reg signed [11:0] cabac_cu_pu1_mvd_y;
    reg signed [11:0] cabac_cu_pu1_mvd_l1_x;
    reg signed [11:0] cabac_cu_pu1_mvd_l1_y;
    reg         cabac_cu_is_last_in_ctu;
    reg [`CTU_COORD_WIDTH-1:0] cabac_cu_ctu_x;
    reg [`CTU_COORD_WIDTH-1:0] cabac_cu_ctu_y;
    reg [1:0]   cabac_cu_slice_type;
    reg         cabac_cu_uses_bank;
    reg [1:0]   cabac_cu_max_depth;
    reg [4:0]   cabac_cu_split_mask;
    reg [41:0]  cabac_cu_cbf_cb_node;
    reg [41:0]  cabac_cu_cbf_cr_node;
    reg         cabac_cu_any_cbf;

    wire        cu_fifo_push_imm = trigger_cu && (node_split_start || md_eff_skip_flag);
    wire        cu_fifo_push     = cu_fifo_push_imm || rqt_cu_fin_push;
    wire        cabac_cu_pop  = (cabac_state == CABAC_IDLE) && (cu_fifo_count > 3'd0) && !cabac_ctx_init_busy &&
                                (delay_syntax ? cabac_bin_wr_ready : ((cabac_be_state == CABAC_BE_IDLE) && (cabac_be_pending_cnt == 2'd0)));
    wire        cu_fifo_pop   = cabac_cu_pop;

    always @(posedge clk) begin
        if (cu_fifo_push_imm) cu_fifo_pcm[cu_fifo_wr_ptr]<=0;
        else if (rqt_cu_fin_push) cu_fifo_pcm[cu_fifo_wr_ptr]<=latched_pcm;
        if (cu_fifo_pop) cabac_pcm<=cu_fifo_pcm[cu_fifo_rd_ptr];
        if (cu_fifo_push_imm) cu_fifo_palette[cu_fifo_wr_ptr]<=0;
        else if (rqt_cu_fin_push) cu_fifo_palette[cu_fifo_wr_ptr]<=latched_palette;
        if (cu_fifo_pop) cabac_palette<=cu_fifo_palette[cu_fifo_rd_ptr];
        if (cu_fifo_push_imm) cu_fifo_bypass[cu_fifo_wr_ptr]<=!node_split_start && leaf_bypass;
        else if (rqt_cu_fin_push) cu_fifo_bypass[cu_fifo_wr_ptr]<=latched_bypass;
        if (cu_fifo_pop) cabac_bypass<=cu_fifo_bypass[cu_fifo_rd_ptr];
    end

    integer cf_i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cu_fifo_wr_ptr          <= 2'd0;
            cu_fifo_rd_ptr          <= 2'd0;
            cu_fifo_count           <= 3'd0;
            cabac_cu_is_split       <= 1'b0;
            cabac_cu_depth          <= 2'd0;
            cabac_cu_split_ctx      <= 2'd0;
            cabac_cu_skip           <= 1'b0;
            cabac_cu_skip_ctx       <= 2'd0;
            cabac_cu_merge          <= 1'b0;
            cabac_cu_merge_idx      <= 3'd0;
            cabac_cu_is_intra       <= 1'b1;
            cabac_cu_intra_mode     <= 6'd0;
            cabac_cu_is_nxn         <= 1'b0;
            cabac_cu_nxn_modes      <= 24'd0;
            cabac_cu_chroma_pm      <= 3'd4;
            cabac_cu_left_intra     <= 6'd1;
            cabac_cu_above_intra    <= 6'd1;
            cabac_cu_left2_intra    <= 6'd1;
            cabac_cu_above1_intra   <= 6'd1;
            cabac_cu_mvd_x          <= 12'd0;
            cabac_cu_mvd_y          <= 12'd0;
            cabac_cu_refs      <= 2'd0;
            cabac_cu_inter_dir      <= 2'd0;
            cabac_cu_mvp_flag_l0    <= 1'b0;
            cabac_cu_mvp_flag_l1    <= 1'b0;
            cabac_cu_mvd_l1_x       <= 12'd0;
            cabac_cu_mvd_l1_y       <= 12'd0;
            cabac_cu_part_mode      <= 3'd0;
            cabac_cu_pu0_merge      <= 1'b0;
            cabac_cu_pu0_merge_idx  <= 3'd0;
            cabac_cu_pu1_merge      <= 1'b0;
            cabac_cu_pu1_merge_idx  <= 3'd0;
            cabac_cu_pu1_refs  <= 2'd0;
            cabac_cu_pu1_inter_dir  <= 2'd0;
            cabac_cu_pu1_mvp_flag_l0<= 1'b0;
            cabac_cu_pu1_mvp_flag_l1<= 1'b0;
            cabac_cu_pu1_mvd_x      <= 12'sd0;
            cabac_cu_pu1_mvd_y      <= 12'sd0;
            cabac_cu_pu1_mvd_l1_x   <= 12'sd0;
            cabac_cu_pu1_mvd_l1_y   <= 12'sd0;
            cabac_cu_is_last_in_ctu <= 1'b0;
            cabac_cu_code_dqp       <= 1'b0;
            cabac_cu_dqp_val        <= 7'sd0;
            cabac_cu_ctu_x          <= 0;
            cabac_cu_ctu_y          <= 0;
            cabac_cu_slice_type     <= SLICE_I;
            cabac_cu_coeff_bank     <= 1'b0;
            cabac_cu_uses_bank      <= 1'b0;
            cabac_cu_l2             <= 3'd5;
            cabac_cu_max_depth      <= 2'd2;
            cabac_cu_split_mask     <= 5'd0;
            cabac_cu_cbf_cb_node    <= 42'd0;
            cabac_cu_cbf_cr_node    <= 42'd0;
            cabac_cu_any_cbf        <= 1'b0;
            pend_cu_depth           <= 2'd1;
            pend_cu_split_ctx       <= 2'd0;
            pend_cu_skip_ctx        <= 2'd0;
            pend_cu_merge           <= 1'b0;
            pend_cu_merge_idx       <= 3'd0;
            pend_cu_is_intra        <= 1'b1;
            pend_cu_intra_mode      <= 6'd0;
            pend_cu_is_nxn          <= 1'b0;
            pend_cu_nxn_modes       <= 24'd0;
            pend_cu_chroma_pm       <= 3'd4;
            pend_cu_left_intra      <= 6'd1;
            pend_cu_above_intra     <= 6'd1;
            pend_cu_left2_intra     <= 6'd1;
            pend_cu_above1_intra    <= 6'd1;
            pend_cu_mvd_x           <= 12'sd0;
            pend_cu_mvd_y           <= 12'sd0;
            pend_cu_refs       <= 2'd0;
            pend_cu_inter_dir       <= 2'd0;
            pend_cu_mvp_flag_l0     <= 1'b0;
            pend_cu_mvp_flag_l1     <= 1'b0;
            pend_cu_mvd_l1_x        <= 12'sd0;
            pend_cu_mvd_l1_y        <= 12'sd0;
            pend_cu_part_mode       <= 3'd0;
            pend_cu_pu0_merge       <= 1'b0;
            pend_cu_pu0_merge_idx   <= 3'd0;
            pend_cu_pu1_merge       <= 1'b0;
            pend_cu_pu1_merge_idx   <= 3'd0;
            pend_cu_pu1_refs   <= 2'd0;
            pend_cu_pu1_inter_dir   <= 2'd0;
            pend_cu_pu1_mvp_flag_l0 <= 1'b0;
            pend_cu_pu1_mvp_flag_l1 <= 1'b0;
            pend_cu_pu1_mvd_x       <= 12'sd0;
            pend_cu_pu1_mvd_y       <= 12'sd0;
            pend_cu_pu1_mvd_l1_x    <= 12'sd0;
            pend_cu_pu1_mvd_l1_y    <= 12'sd0;
            pend_cu_is_last_in_ctu  <= 1'b0;
            pend_cu_ctu_x           <= 0;
            pend_cu_ctu_y           <= 0;
            pend_cu_slice_type      <= SLICE_I;
            pend_cu_bx              <= 3'd0;
            pend_cu_by              <= 3'd0;
            pend_cu_bsize           <= 4'd1;
            for (cf_i = 0; cf_i < 4; cf_i = cf_i + 1) begin
                cu_fifo_is_split[cf_i]       <= 1'b0;
                cu_fifo_depth[cf_i]          <= 2'd0;
                cu_fifo_split_ctx[cf_i]      <= 2'd0;
                cu_fifo_skip[cf_i]           <= 1'b0;
                cu_fifo_skip_ctx[cf_i]       <= 2'd0;
                cu_fifo_merge[cf_i]          <= 1'b0;
                cu_fifo_merge_idx[cf_i]      <= 3'd0;
                cu_fifo_is_intra[cf_i]       <= 1'b1;
                cu_fifo_intra_mode[cf_i]     <= 6'd0;
                cu_fifo_is_nxn[cf_i]         <= 1'b0;
                cu_fifo_nxn_modes[cf_i]      <= 24'd0;
                cu_fifo_chroma_pm[cf_i]      <= 3'd4;
                cu_fifo_left_intra[cf_i]     <= 6'd1;
                cu_fifo_above_intra[cf_i]    <= 6'd1;
                cu_fifo_left2_intra[cf_i]    <= 6'd1;
                cu_fifo_above1_intra[cf_i]   <= 6'd1;
                cu_fifo_mvd_x[cf_i]          <= 12'd0;
                cu_fifo_mvd_y[cf_i]          <= 12'd0;
                cu_fifo_refs[cf_i]      <= 2'd0;
                cu_fifo_inter_dir[cf_i]      <= 2'd0;
                cu_fifo_mvp_flag_l0[cf_i]    <= 1'b0;
                cu_fifo_mvp_flag_l1[cf_i]    <= 1'b0;
                cu_fifo_mvd_l1_x[cf_i]       <= 12'd0;
                cu_fifo_mvd_l1_y[cf_i]       <= 12'd0;
                cu_fifo_part_mode[cf_i]      <= 3'd0;
                cu_fifo_pu0_merge[cf_i]      <= 1'b0;
                cu_fifo_pu0_merge_idx[cf_i]  <= 3'd0;
                cu_fifo_pu1_merge[cf_i]      <= 1'b0;
                cu_fifo_pu1_merge_idx[cf_i]  <= 3'd0;
                cu_fifo_pu1_refs[cf_i]  <= 2'd0;
                cu_fifo_pu1_inter_dir[cf_i]  <= 2'd0;
                cu_fifo_pu1_mvp_flag_l0[cf_i]<= 1'b0;
                cu_fifo_pu1_mvp_flag_l1[cf_i]<= 1'b0;
                cu_fifo_pu1_mvd_x[cf_i]      <= 12'sd0;
                cu_fifo_pu1_mvd_y[cf_i]      <= 12'sd0;
                cu_fifo_pu1_mvd_l1_x[cf_i]   <= 12'sd0;
                cu_fifo_pu1_mvd_l1_y[cf_i]   <= 12'sd0;
                cu_fifo_is_last_in_ctu[cf_i] <= 1'b0;
                cu_fifo_code_dqp[cf_i]       <= 1'b0;
                cu_fifo_dqp_val[cf_i]        <= 7'sd0;
                cu_fifo_ctu_x[cf_i]          <= 0;
                cu_fifo_ctu_y[cf_i]          <= 0;
                cu_fifo_slice_type[cf_i]     <= SLICE_I;
                cu_fifo_coeff_bank[cf_i]     <= 1'b0;
                cu_fifo_uses_bank[cf_i]      <= 1'b0;
                cu_fifo_cu_l2[cf_i]          <= 3'd5;
                cu_fifo_max_depth[cf_i]      <= 2'd2;
                cu_fifo_split_mask[cf_i]     <= 5'd0;
                cu_fifo_cbf_cb_node[cf_i]    <= 42'd0;
                cu_fifo_cbf_cr_node[cf_i]    <= 42'd0;
                cu_fifo_any_cbf[cf_i]        <= 1'b0;
            end
        end else if (ctu_frame_start) begin
            cu_fifo_wr_ptr          <= 2'd0;
            cu_fifo_rd_ptr          <= 2'd0;
            cu_fifo_count           <= 3'd0;
            cabac_cu_is_split       <= 1'b0;
            cabac_cu_part_mode      <= 3'd0;
            cabac_cu_is_last_in_ctu <= 1'b0;
            cabac_cu_code_dqp       <= 1'b0;
            cabac_cu_dqp_val        <= 7'sd0;
            cabac_cu_uses_bank      <= 1'b0;
            cabac_cu_any_cbf        <= 1'b0;
        end else begin
            if (trigger_leaf_cu && !md_eff_skip_flag) begin
                pend_cu_depth          <= cu_depth[1:0];
                pend_cu_split_ctx      <= cu_split_ctx;
                pend_cu_skip_ctx       <= cu_skip_ctx_w;
                pend_cu_merge          <= md_eff_merge_flag;
                pend_cu_merge_idx      <= md_eff_merge_idx;
                pend_cu_is_intra       <= md_eff_is_intra;
                pend_cu_intra_mode     <= md_eff_intra_mode;
                pend_cu_is_nxn         <= md_eff_is_nxn;
                pend_cu_nxn_modes      <= md_eff_intra_modes_nxn;
                pend_cu_chroma_pm      <= md_eff_chroma_pred_mode;
                pend_cu_left_intra     <= cu_left_intra_mode_w;
                pend_cu_above_intra    <= cu_above_intra_mode_w;
                pend_cu_left2_intra    <= cu_left2_intra_mode_w;
                pend_cu_above1_intra   <= cu_above1_intra_mode_w;
                pend_cu_mvd_x          <= md_cu_eff_mvd_l0_x;
                pend_cu_mvd_y          <= md_cu_eff_mvd_l0_y;
                pend_cu_refs      <= md_cu_eff_refs;
                pend_cu_inter_dir      <= md_cu_eff_inter_dir;
                pend_cu_mvp_flag_l0    <= md_cu_eff_mvp_l0;
                pend_cu_mvp_flag_l1    <= md_cu_eff_mvp_l1;
                pend_cu_mvd_l1_x       <= md_cu_eff_mvd_l1_x;
                pend_cu_mvd_l1_y       <= md_cu_eff_mvd_l1_y;
                pend_cu_part_mode      <= md_eff_part_mode;
                pend_cu_pu0_merge      <= md_is_subpu ? spu_best_pu0_merge     : md_eff_merge_flag;
                pend_cu_pu0_merge_idx  <= md_is_subpu ? spu_best_pu0_merge_idx : md_eff_merge_idx;
                pend_cu_pu1_merge      <= spu_best_pu1_merge;
                pend_cu_pu1_merge_idx  <= spu_best_pu1_merge_idx;
                pend_cu_pu1_refs  <= pu1_refs;
                pend_cu_pu1_inter_dir  <= spu_best_pu1_dir;
                pend_cu_pu1_mvp_flag_l0<= spu_best_pu1_mvp0;
                pend_cu_pu1_mvp_flag_l1<= spu_best_pu1_mvp1;
                pend_cu_pu1_mvd_x      <= spu_best_pu1_mvd0_x;
                pend_cu_pu1_mvd_y      <= spu_best_pu1_mvd0_y;
                pend_cu_pu1_mvd_l1_x   <= spu_best_pu1_mvd1_x;
                pend_cu_pu1_mvd_l1_y   <= spu_best_pu1_mvd1_y;
                pend_cu_is_last_in_ctu <= cu_is_last_in_ctu;
                pend_cu_ctu_x          <= ctu_x;
                pend_cu_ctu_y          <= ctu_y;
                pend_cu_slice_type     <= ibc_idr ? SLICE_P : ctu_slice_type;
                pend_cu_bx             <= curr_cu_bx;
                pend_cu_by             <= curr_cu_by;
                pend_cu_bsize          <= curr_cu_bsize;
            end
            if (cu_fifo_push_imm) begin
                cu_fifo_is_split[cu_fifo_wr_ptr]       <= node_split_start;
                cu_fifo_depth[cu_fifo_wr_ptr]          <= cu_depth[1:0];
                cu_fifo_split_ctx[cu_fifo_wr_ptr]      <= cu_split_ctx;
                cu_fifo_skip[cu_fifo_wr_ptr]           <= md_eff_skip_flag;
                cu_fifo_skip_ctx[cu_fifo_wr_ptr]       <= cu_skip_ctx_w;
                cu_fifo_merge[cu_fifo_wr_ptr]          <= md_eff_merge_flag;
                cu_fifo_merge_idx[cu_fifo_wr_ptr]      <= md_eff_merge_idx;
                cu_fifo_is_intra[cu_fifo_wr_ptr]       <= md_eff_is_intra;
                cu_fifo_intra_mode[cu_fifo_wr_ptr]     <= md_eff_intra_mode;
                cu_fifo_is_nxn[cu_fifo_wr_ptr]         <= md_eff_is_nxn;
                cu_fifo_nxn_modes[cu_fifo_wr_ptr]      <= md_eff_intra_modes_nxn;
                cu_fifo_chroma_pm[cu_fifo_wr_ptr]      <= md_eff_chroma_pred_mode;
                cu_fifo_left_intra[cu_fifo_wr_ptr]     <= cu_left_intra_mode_w;
                cu_fifo_above_intra[cu_fifo_wr_ptr]    <= cu_above_intra_mode_w;
                cu_fifo_left2_intra[cu_fifo_wr_ptr]    <= cu_left2_intra_mode_w;
                cu_fifo_above1_intra[cu_fifo_wr_ptr]   <= cu_above1_intra_mode_w;
                cu_fifo_mvd_x[cu_fifo_wr_ptr]          <= md_cu_eff_mvd_l0_x;
                cu_fifo_mvd_y[cu_fifo_wr_ptr]          <= md_cu_eff_mvd_l0_y;
                cu_fifo_refs[cu_fifo_wr_ptr]      <= md_cu_eff_refs;
                cu_fifo_inter_dir[cu_fifo_wr_ptr]      <= md_cu_eff_inter_dir;
                cu_fifo_mvp_flag_l0[cu_fifo_wr_ptr]    <= md_cu_eff_mvp_l0;
                cu_fifo_mvp_flag_l1[cu_fifo_wr_ptr]    <= md_cu_eff_mvp_l1;
                cu_fifo_mvd_l1_x[cu_fifo_wr_ptr]       <= md_cu_eff_mvd_l1_x;
                cu_fifo_mvd_l1_y[cu_fifo_wr_ptr]       <= md_cu_eff_mvd_l1_y;
                cu_fifo_part_mode[cu_fifo_wr_ptr]      <= md_eff_part_mode;
                cu_fifo_pu0_merge[cu_fifo_wr_ptr]      <= md_is_subpu ? spu_best_pu0_merge     : md_eff_merge_flag;
                cu_fifo_pu0_merge_idx[cu_fifo_wr_ptr]  <= md_is_subpu ? spu_best_pu0_merge_idx : md_eff_merge_idx;
                cu_fifo_pu1_merge[cu_fifo_wr_ptr]      <= spu_best_pu1_merge;
                cu_fifo_pu1_merge_idx[cu_fifo_wr_ptr]  <= spu_best_pu1_merge_idx;
                cu_fifo_pu1_refs[cu_fifo_wr_ptr]  <= pu1_refs;
                cu_fifo_pu1_inter_dir[cu_fifo_wr_ptr]  <= spu_best_pu1_dir;
                cu_fifo_pu1_mvp_flag_l0[cu_fifo_wr_ptr]<= spu_best_pu1_mvp0;
                cu_fifo_pu1_mvp_flag_l1[cu_fifo_wr_ptr]<= spu_best_pu1_mvp1;
                cu_fifo_pu1_mvd_x[cu_fifo_wr_ptr]      <= spu_best_pu1_mvd0_x;
                cu_fifo_pu1_mvd_y[cu_fifo_wr_ptr]      <= spu_best_pu1_mvd0_y;
                cu_fifo_pu1_mvd_l1_x[cu_fifo_wr_ptr]   <= spu_best_pu1_mvd1_x;
                cu_fifo_pu1_mvd_l1_y[cu_fifo_wr_ptr]   <= spu_best_pu1_mvd1_y;
                cu_fifo_is_last_in_ctu[cu_fifo_wr_ptr] <= leaf_cu_start && cu_is_last_in_ctu;
                cu_fifo_code_dqp[cu_fifo_wr_ptr]       <= 1'b0;
                cu_fifo_dqp_val[cu_fifo_wr_ptr]        <= 7'sd0;
                cu_fifo_ctu_x[cu_fifo_wr_ptr]          <= ctu_x;
                cu_fifo_ctu_y[cu_fifo_wr_ptr]          <= ctu_y;
                cu_fifo_slice_type[cu_fifo_wr_ptr]     <= ibc_idr ? SLICE_P : ctu_slice_type;
                cu_fifo_coeff_bank[cu_fifo_wr_ptr]     <= 1'b0;
                cu_fifo_uses_bank[cu_fifo_wr_ptr]      <= 1'b0;
                cu_fifo_cu_l2[cu_fifo_wr_ptr]          <= next_trigger_cu_l2;
                cu_fifo_max_depth[cu_fifo_wr_ptr]      <= eff_rqt_max_depth;
                cu_fifo_split_mask[cu_fifo_wr_ptr]     <= 5'd0;
                cu_fifo_cbf_cb_node[cu_fifo_wr_ptr]    <= 42'd0;
                cu_fifo_cbf_cr_node[cu_fifo_wr_ptr]    <= 42'd0;
                cu_fifo_any_cbf[cu_fifo_wr_ptr]        <= 1'b0;
                cu_fifo_wr_ptr                         <= cu_fifo_wr_ptr + 2'd1;
            end else if (rqt_cu_fin_push) begin
                cu_fifo_is_split[cu_fifo_wr_ptr]       <= 1'b0;
                cu_fifo_depth[cu_fifo_wr_ptr]          <= pend_cu_depth;
                cu_fifo_split_ctx[cu_fifo_wr_ptr]      <= pend_cu_split_ctx;
                cu_fifo_skip[cu_fifo_wr_ptr]           <= rqt_leaf_promoted_skip;
                cu_fifo_skip_ctx[cu_fifo_wr_ptr]       <= pend_cu_skip_ctx;
                cu_fifo_merge[cu_fifo_wr_ptr]          <= pend_cu_merge;
                cu_fifo_merge_idx[cu_fifo_wr_ptr]      <= pend_cu_merge_idx;
                cu_fifo_is_intra[cu_fifo_wr_ptr]       <= pend_cu_is_intra;
                cu_fifo_intra_mode[cu_fifo_wr_ptr]     <= pend_cu_intra_mode;
                cu_fifo_is_nxn[cu_fifo_wr_ptr]         <= pend_cu_is_nxn;
                cu_fifo_nxn_modes[cu_fifo_wr_ptr]      <= pend_cu_nxn_modes;
                cu_fifo_chroma_pm[cu_fifo_wr_ptr]      <= pend_cu_chroma_pm;
                cu_fifo_left_intra[cu_fifo_wr_ptr]     <= pend_cu_left_intra;
                cu_fifo_above_intra[cu_fifo_wr_ptr]    <= pend_cu_above_intra;
                cu_fifo_left2_intra[cu_fifo_wr_ptr]    <= pend_cu_left2_intra;
                cu_fifo_above1_intra[cu_fifo_wr_ptr]   <= pend_cu_above1_intra;
                cu_fifo_mvd_x[cu_fifo_wr_ptr]          <= pend_cu_mvd_x;
                cu_fifo_mvd_y[cu_fifo_wr_ptr]          <= pend_cu_mvd_y;
                cu_fifo_refs[cu_fifo_wr_ptr]      <= pend_cu_refs;
                cu_fifo_inter_dir[cu_fifo_wr_ptr]      <= pend_cu_inter_dir;
                cu_fifo_mvp_flag_l0[cu_fifo_wr_ptr]    <= pend_cu_mvp_flag_l0;
                cu_fifo_mvp_flag_l1[cu_fifo_wr_ptr]    <= pend_cu_mvp_flag_l1;
                cu_fifo_mvd_l1_x[cu_fifo_wr_ptr]       <= pend_cu_mvd_l1_x;
                cu_fifo_mvd_l1_y[cu_fifo_wr_ptr]       <= pend_cu_mvd_l1_y;
                cu_fifo_part_mode[cu_fifo_wr_ptr]      <= pend_cu_part_mode;
                cu_fifo_pu0_merge[cu_fifo_wr_ptr]      <= pend_cu_pu0_merge;
                cu_fifo_pu0_merge_idx[cu_fifo_wr_ptr]  <= pend_cu_pu0_merge_idx;
                cu_fifo_pu1_merge[cu_fifo_wr_ptr]      <= pend_cu_pu1_merge;
                cu_fifo_pu1_merge_idx[cu_fifo_wr_ptr]  <= pend_cu_pu1_merge_idx;
                cu_fifo_pu1_refs[cu_fifo_wr_ptr]  <= pend_cu_pu1_refs;
                cu_fifo_pu1_inter_dir[cu_fifo_wr_ptr]  <= pend_cu_pu1_inter_dir;
                cu_fifo_pu1_mvp_flag_l0[cu_fifo_wr_ptr]<= pend_cu_pu1_mvp_flag_l0;
                cu_fifo_pu1_mvp_flag_l1[cu_fifo_wr_ptr]<= pend_cu_pu1_mvp_flag_l1;
                cu_fifo_pu1_mvd_x[cu_fifo_wr_ptr]      <= pend_cu_pu1_mvd_x;
                cu_fifo_pu1_mvd_y[cu_fifo_wr_ptr]      <= pend_cu_pu1_mvd_y;
                cu_fifo_pu1_mvd_l1_x[cu_fifo_wr_ptr]   <= pend_cu_pu1_mvd_l1_x;
                cu_fifo_pu1_mvd_l1_y[cu_fifo_wr_ptr]   <= pend_cu_pu1_mvd_l1_y;
                cu_fifo_is_last_in_ctu[cu_fifo_wr_ptr] <= pend_cu_is_last_in_ctu;
                cu_fifo_code_dqp[cu_fifo_wr_ptr]       <= rqt_leaf_emit_dqp;
                cu_fifo_dqp_val[cu_fifo_wr_ptr]        <= rqt_leaf_emit_dqp ? rqt_leaf_dqp_val : 7'sd0;
                cu_fifo_ctu_x[cu_fifo_wr_ptr]          <= pend_cu_ctu_x;
                cu_fifo_ctu_y[cu_fifo_wr_ptr]          <= pend_cu_ctu_y;
                cu_fifo_slice_type[cu_fifo_wr_ptr]     <= pend_cu_slice_type;
                cu_fifo_coeff_bank[cu_fifo_wr_ptr]     <= tq_cu_bank;
                cu_fifo_uses_bank[cu_fifo_wr_ptr]      <= !rqt_leaf_promoted_skip;
                cu_fifo_cu_l2[cu_fifo_wr_ptr]          <= rqt_cu_l2;
                cu_fifo_max_depth[cu_fifo_wr_ptr]      <= rqt_cu_max_depth;
                cu_fifo_split_mask[cu_fifo_wr_ptr]     <= rqt_split_mask;
                cu_fifo_cbf_cb_node[cu_fifo_wr_ptr]    <= rqt_cbf_cb_final_w;
                cu_fifo_cbf_cr_node[cu_fifo_wr_ptr]    <= rqt_cbf_cr_final_w;
                cu_fifo_any_cbf[cu_fifo_wr_ptr]        <= rqt_leaf_any_cbf;
                cu_fifo_wr_ptr                         <= cu_fifo_wr_ptr + 2'd1;
            end
            if (cu_fifo_pop) begin
                cabac_cu_is_split       <= cu_fifo_is_split[cu_fifo_rd_ptr];
                cabac_cu_depth          <= cu_fifo_depth[cu_fifo_rd_ptr];
                cabac_cu_split_ctx      <= cu_fifo_split_ctx[cu_fifo_rd_ptr];
                cabac_cu_skip           <= cu_fifo_skip[cu_fifo_rd_ptr];
                cabac_cu_skip_ctx       <= cu_fifo_skip_ctx[cu_fifo_rd_ptr];
                cabac_cu_merge          <= cu_fifo_merge[cu_fifo_rd_ptr];
                cabac_cu_merge_idx      <= cu_fifo_merge_idx[cu_fifo_rd_ptr];
                cabac_cu_is_intra       <= cu_fifo_is_intra[cu_fifo_rd_ptr];
                cabac_cu_intra_mode     <= cu_fifo_intra_mode[cu_fifo_rd_ptr];
                cabac_cu_is_nxn         <= cu_fifo_is_nxn[cu_fifo_rd_ptr];
                cabac_cu_nxn_modes      <= cu_fifo_nxn_modes[cu_fifo_rd_ptr];
                cabac_cu_chroma_pm      <= cu_fifo_chroma_pm[cu_fifo_rd_ptr];
                cabac_cu_left_intra     <= cu_fifo_left_intra[cu_fifo_rd_ptr];
                cabac_cu_above_intra    <= cu_fifo_above_intra[cu_fifo_rd_ptr];
                cabac_cu_left2_intra    <= cu_fifo_left2_intra[cu_fifo_rd_ptr];
                cabac_cu_above1_intra   <= cu_fifo_above1_intra[cu_fifo_rd_ptr];
                cabac_cu_mvd_x          <= cu_fifo_mvd_x[cu_fifo_rd_ptr];
                cabac_cu_mvd_y          <= cu_fifo_mvd_y[cu_fifo_rd_ptr];
                cabac_cu_refs      <= cu_fifo_refs[cu_fifo_rd_ptr];
                cabac_cu_inter_dir      <= cu_fifo_inter_dir[cu_fifo_rd_ptr];
                cabac_cu_mvp_flag_l0    <= cu_fifo_mvp_flag_l0[cu_fifo_rd_ptr];
                cabac_cu_mvp_flag_l1    <= cu_fifo_mvp_flag_l1[cu_fifo_rd_ptr];
                cabac_cu_mvd_l1_x       <= cu_fifo_mvd_l1_x[cu_fifo_rd_ptr];
                cabac_cu_mvd_l1_y       <= cu_fifo_mvd_l1_y[cu_fifo_rd_ptr];
                cabac_cu_part_mode      <= cu_fifo_part_mode[cu_fifo_rd_ptr];
                cabac_cu_pu0_merge      <= cu_fifo_pu0_merge[cu_fifo_rd_ptr];
                cabac_cu_pu0_merge_idx  <= cu_fifo_pu0_merge_idx[cu_fifo_rd_ptr];
                cabac_cu_pu1_merge      <= cu_fifo_pu1_merge[cu_fifo_rd_ptr];
                cabac_cu_pu1_merge_idx  <= cu_fifo_pu1_merge_idx[cu_fifo_rd_ptr];
                cabac_cu_pu1_refs  <= cu_fifo_pu1_refs[cu_fifo_rd_ptr];
                cabac_cu_pu1_inter_dir  <= cu_fifo_pu1_inter_dir[cu_fifo_rd_ptr];
                cabac_cu_pu1_mvp_flag_l0<= cu_fifo_pu1_mvp_flag_l0[cu_fifo_rd_ptr];
                cabac_cu_pu1_mvp_flag_l1<= cu_fifo_pu1_mvp_flag_l1[cu_fifo_rd_ptr];
                cabac_cu_pu1_mvd_x      <= cu_fifo_pu1_mvd_x[cu_fifo_rd_ptr];
                cabac_cu_pu1_mvd_y      <= cu_fifo_pu1_mvd_y[cu_fifo_rd_ptr];
                cabac_cu_pu1_mvd_l1_x   <= cu_fifo_pu1_mvd_l1_x[cu_fifo_rd_ptr];
                cabac_cu_pu1_mvd_l1_y   <= cu_fifo_pu1_mvd_l1_y[cu_fifo_rd_ptr];
                cabac_cu_is_last_in_ctu <= cu_fifo_is_last_in_ctu[cu_fifo_rd_ptr];
                cabac_cu_code_dqp       <= cu_fifo_code_dqp[cu_fifo_rd_ptr];
                cabac_cu_dqp_val        <= cu_fifo_dqp_val[cu_fifo_rd_ptr];
                cabac_cu_ctu_x          <= cu_fifo_ctu_x[cu_fifo_rd_ptr];
                cabac_cu_ctu_y          <= cu_fifo_ctu_y[cu_fifo_rd_ptr];
                cabac_cu_slice_type     <= cu_fifo_slice_type[cu_fifo_rd_ptr];
                cabac_cu_coeff_bank     <= cu_fifo_coeff_bank[cu_fifo_rd_ptr];
                cabac_cu_uses_bank      <= cu_fifo_uses_bank[cu_fifo_rd_ptr];
                cabac_cu_l2             <= cu_fifo_cu_l2[cu_fifo_rd_ptr];
                cabac_cu_max_depth      <= cu_fifo_max_depth[cu_fifo_rd_ptr];
                cabac_cu_split_mask     <= cu_fifo_split_mask[cu_fifo_rd_ptr];
                cabac_cu_cbf_cb_node    <= cu_fifo_cbf_cb_node[cu_fifo_rd_ptr];
                cabac_cu_cbf_cr_node    <= cu_fifo_cbf_cr_node[cu_fifo_rd_ptr];
                cabac_cu_any_cbf        <= cu_fifo_any_cbf[cu_fifo_rd_ptr];
                cu_fifo_rd_ptr          <= cu_fifo_rd_ptr + 2'd1;
            end
            case ({cu_fifo_push, cu_fifo_pop})
                2'b10:   cu_fifo_count <= cu_fifo_count + 3'd1;
                2'b01:   cu_fifo_count <= cu_fifo_count - 3'd1;
                default: cu_fifo_count <= cu_fifo_count;
            endcase
        end
    end

    // =========================================================================
    // CABAC Frontend (21-Node RQT Stack Walker) & Backend Split FSMs
    // FE encodes syntax_cu/pred/coeff into active ctu_bin_ram bank;
    // BE encodes syntax_sao, drains completed ctu_bin_ram bank, emits TRM.
    // =========================================================================
    assign cabac_bin_drain_en = (cabac_be_state == CABAC_BE_DRAIN);

    // 8-entry iterative DFS stack for 21-node RQT quadtree
    reg [4:0]  rqt_stk_node     [0:7];
    reg [1:0]  rqt_stk_tr_depth [0:7];
    reg [1:0]  rqt_stk_blk_idx  [0:7];
    reg [2:0]  rqt_stk_log2     [0:7];
    reg        rqt_stk_p_cb     [0:7];
    reg        rqt_stk_p_cr     [0:7];
    reg [3:0]  rqt_stk_slot     [0:7];
    reg [3:0]  rqt_stk_ptr;

    // Registered syntax_coeff request & parameter registers
    reg        cabac_rqt_req;
    reg        cabac_rqt_dqp_pending;
    reg        cabac_cur_cbf;
    reg        cabac_cur_ts;
    reg [1:0]  cabac_cur_rdpcm;
    reg [1:0]  cabac_cur_scan_mode;
    reg [9:0]  cabac_cur_last_pos;
    reg [63:0] cabac_cur_cg_mask;
    reg [2:0]  cabac_cur_tu_l2;
    reg        cabac_cur_emit_root;
    reg        cabac_cur_hdr_only;
    reg [1:0]  cabac_cur_tr_depth;
    reg        cabac_cur_emit_split;
    reg        cabac_cur_split_val;
    reg        cabac_cur_emit_cb;
    reg        cabac_cur_emit_cr;
    reg        cabac_cur_infer_luma;
    reg        cabac_cur_valid_cbf;
    reg        cabac_cur_node_cb;
    reg        cabac_cur_node_cr;
    reg [3:0]  cabac_cur_c_slot;
    reg [2:0]  cabac_cur_chroma_l2;
    reg cabac_cur_dual, cabac_cur_cb_bottom, cabac_cur_cr_bottom;
    reg [3:0] cabac_pending_chroma;
    reg cabac_leaf_ccp;
    reg [3:0] cabac_cur_alpha;

    // Stack-top combinational decode
    wire [2:0] cabac_top_idx  = rqt_stk_ptr[2:0] - 3'd1;
    wire [4:0] cabac_top_node = rqt_stk_node[cabac_top_idx];
    wire [1:0] cabac_top_td   = rqt_stk_tr_depth[cabac_top_idx];
    wire [1:0] cabac_top_blk  = rqt_stk_blk_idx[cabac_top_idx];
    wire [2:0] cabac_top_l2   = rqt_stk_log2[cabac_top_idx];
    wire       cabac_top_pcb  = rqt_stk_p_cb[cabac_top_idx];
    wire       cabac_top_pcr  = rqt_stk_p_cr[cabac_top_idx];
    wire [3:0] cabac_top_slot = rqt_stk_slot[cabac_top_idx];

    wire       cabac_top_split      = (cabac_top_node <= 5'd4) ? cabac_cu_split_mask[cabac_top_node[2:0]] : 1'b0;
    wire       cabac_top_cb         = !monochrome && (cabac_cu_cbf_cb_node[cabac_top_node]);
    wire       cabac_top_cr         = !monochrome && (cabac_cu_cbf_cr_node[cabac_top_node]);
    wire       cabac_top_emit_split = (cabac_top_l2 > 3'd2) && (cabac_top_l2 <= 3'd5) && (cabac_top_td < cabac_cu_max_depth) &&
                                      !(cabac_cu_is_intra && cabac_cu_is_nxn && (cabac_top_td == 2'd0));
    // 4:4:4 follows the luma tree to 4x4. Subsampled chroma at
    // four 4x4 luma leaves inherits its 8x8 parent and codes at index 3.
    wire cabac_own_chroma = chroma_444 || cabac_top_l2 > 3'd2;
    wire cabac_top_emit_cb = !monochrome && cabac_own_chroma && (cabac_top_td == 0 || cabac_top_pcb);
    wire cabac_top_emit_cr = !monochrome && cabac_own_chroma && (cabac_top_td == 0 || cabac_top_pcr);
    wire cabac_top_eff_cb = !monochrome && (cabac_own_chroma ? cabac_top_cb : cabac_top_pcb);
    wire cabac_top_eff_cr = !monochrome && (cabac_own_chroma ? cabac_top_cr : cabac_top_pcr);
    wire [3:0] cabac_top_c_slot = cabac_own_chroma ? cabac_top_slot :
        (cabac_cu_l2 == 3'd3) ? 4'd0 : {cabac_top_slot[3:2],2'd0};
    wire cabac_top_need_c = !monochrome && (cabac_own_chroma || cabac_top_blk == 2'd3);
    wire cabac_top_dual = chroma_422 && cabac_own_chroma && (!cabac_top_split || cabac_top_l2 == 3'd3);
    wire [4:0] cabac_chroma_node = cabac_own_chroma ? cabac_top_node : ((cabac_top_node - 5'd1) >> 2);
    wire [5:0] cabac_lower_idx = 6'd21 + {1'b0,cabac_chroma_node};
    wire cabac_cb_bottom = chroma_422 && cabac_cu_cbf_cb_node[cabac_lower_idx];
    wire cabac_cr_bottom = chroma_422 && cabac_cu_cbf_cr_node[cabac_lower_idx];
    wire [3:0] cabac_chroma_flags = {cabac_cr_bottom,cabac_top_eff_cr,cabac_cb_bottom,cabac_top_eff_cb};

    // Visit only coded transforms, in Cb0, Cb1, Cr0, Cr1 order.
    wire [3:0] cabac_remaining = cabac_pending_chroma & (cabac_pending_chroma - 4'd1);
    wire cabac_next_bottom = !cabac_pending_chroma[0] &&
        (cabac_pending_chroma[1] || !cabac_pending_chroma[2]);
    wire [1:0] cabac_next_meta_comp = |cabac_pending_chroma[1:0] ? 2'd1 : 2'd2;
    assign cabac_meta_rd_addr = (cabac_state == CABAC_RQT_WAIT_COEFF) ?
        {cabac_next_bottom,cabac_next_meta_comp,cabac_cur_c_slot} : {3'd0,cabac_top_slot};
    wire [83:0] cabac_meta_word = cabac_cu_coeff_bank ? meta_rdata_1 : meta_rdata_0;
    wire cabac_top_ccp = ccp_enabled && cabac_meta_word[77] &&
                         (!cabac_cu_is_intra || cabac_cu_chroma_pm == 4);
    // Raw raster payload follows the same two-bank ownership as coefficients.
    localparam PCM_ADDR_BITS = EXTENDED_PROFILE_EN ? 12 : 11;
    (* ram_style="block" *) reg [PIXEL_WIDTH-1:0] pcm_store[0:(2<<PCM_ADDR_BITS)-1];
    reg [PCM_ADDR_BITS-1:0] pcm_wp,pcm_rp;
    reg [PIXEL_WIDTH-1:0] pcm_rd;
    wire pcm_fe_flag=cabac_state==CABAC_PCM_FLAG;
    wire pcm_fe_send=cabac_state==CABAC_PCM_SEND;
    wire [11:0] pcm_sample_total;
    pcm_sample_count u_pcm_samples(.chroma_format(active_format[1:0]),
        .log2_size(cabac_cu_l2), .samples(pcm_sample_total));
    wire [PCM_ADDR_BITS-1:0] pcm_last_idx = pcm_sample_total[PCM_ADDR_BITS-1:0] - 1'b1;
    wire pcm_fe_last = pcm_rp == pcm_last_idx;
    wire pcm_fe_done=pcm_fe_send && cabac_bin_wr_ready && pcm_fe_last;
    always @(posedge clk) begin
        if(trigger_leaf_cu) pcm_wp<=0;
        else if(pcm_recon) begin
            pcm_store[{tq_cu_bank,pcm_wp}]<=pcm_pixel;
            pcm_wp<=pcm_wp+1'b1;
        end
        pcm_rd<=pcm_store[{cabac_cu_coeff_bank,pcm_rp}];
        if(pcm_fe_flag) pcm_rp<=0;
        else if(pcm_fe_send && cabac_bin_wr_ready) pcm_rp<=pcm_rp+1'b1;
    end
    wire cabac_cu_finishing  = palette_done || pcm_fe_done || ((cabac_state == CABAC_WAIT_CU_DONE) && cabac_cu_done && (cabac_cu_is_split || cabac_cu_skip)) ||
                               ((cabac_state == CABAC_RQT_ROOT)     && cabac_coeff_done && !cabac_cu_any_cbf) ||
                               ((cabac_state == CABAC_RQT_WAIT_COEFF) && cabac_coeff_done && !cabac_cur_hdr_only &&
                                !(|cabac_pending_chroma) && (rqt_stk_ptr == 4'd0));

    // 2-bank coeff/meta ownership tracking (TQ allocates on RQT_CU_FIN, CABAC_FE releases on cabac_cu_finishing)
    wire cu_bank_set_en = rqt_cu_fin_push && !rqt_leaf_promoted_skip;
    wire cu_bank_clr_en = cabac_cu_finishing && cabac_cu_uses_bank;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cu_bank_in_use <= 2'b00;
        end else if (ctu_frame_start) begin
            cu_bank_in_use <= 2'b00;
        end else begin
            if (cu_bank_set_en && !tq_cu_bank) cu_bank_in_use[0] <= 1'b1;
            else if (cu_bank_clr_en && !cabac_cu_coeff_bank) cu_bank_in_use[0] <= 1'b0;

            if (cu_bank_set_en && tq_cu_bank) cu_bank_in_use[1] <= 1'b1;
            else if (cu_bank_clr_en && cabac_cu_coeff_bank) cu_bank_in_use[1] <= 1'b0;
        end
    end

    wire wire_cu_req    = cabac_cu_pop;
    wire wire_pred_req  = (cabac_state == CABAC_WAIT_PRED);
    wire wire_coeff_req = cabac_rqt_req;

    wire cabac_fe_ctu_done = cabac_cu_finishing && !cabac_cu_is_split && cabac_cu_is_last_in_ctu;

    // 2-entry CTU coordinate FIFO for syntax_sao on BE
    reg [`CTU_COORD_WIDTH-1:0] ctu_be_coord_x [0:1];
    reg [`CTU_COORD_WIDTH-1:0] ctu_be_coord_y [0:1];
    reg        ctu_be_wr_ptr;
    reg        ctu_be_rd_ptr;

    assign ctu_trm_pulse_w = (cabac_be_state == CABAC_BE_TRM_CTU) && !cabac_enc_busy;

    reg        cabac_pu_idx;
    integer stk_i;
    // Frontend FSM
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cabac_state           <= CABAC_IDLE;
            cabac_pu_idx          <= 1'b0;
            rqt_stk_ptr           <= 4'd0;
            cabac_rqt_req         <= 1'b0;
            cabac_rqt_dqp_pending <= 1'b0;
            cabac_cur_comp        <= 2'd0;
            cabac_cur_slot        <= 4'd0;
            cabac_cur_cbf         <= 1'b0;
            cabac_cur_ts          <= 1'b0;
            cabac_cur_rdpcm <= 0;
            cabac_cur_alpha <= 0;
            cabac_leaf_ccp <= 0;
            cabac_cur_scan_mode   <= 2'd0;
            cabac_cur_last_pos    <= 10'd0;
            cabac_cur_cg_mask     <= 64'd0;
            cabac_cur_tu_l2       <= 3'd5;
            cabac_cur_emit_root   <= 1'b0;
            cabac_cur_hdr_only    <= 1'b0;
            cabac_cur_tr_depth    <= 2'd0;
            cabac_cur_emit_split  <= 1'b0;
            cabac_cur_split_val   <= 1'b0;
            cabac_cur_emit_cb     <= 1'b0;
            cabac_cur_emit_cr     <= 1'b0;
            cabac_cur_infer_luma  <= 1'b0;
            cabac_cur_valid_cbf   <= 1'b0;
            cabac_cur_node_cb     <= 1'b0;
            cabac_cur_node_cr     <= 1'b0;
            cabac_cur_c_slot      <= 4'd0;
            cabac_cur_chroma_l2   <= 3'd4;
            cabac_cur_bottom <= 1'b0;
            cabac_cur_dual <= 1'b0;
            cabac_cur_cb_bottom <= 1'b0;
            cabac_cur_cr_bottom <= 1'b0;
            cabac_pending_chroma <= 4'd0;
            for (stk_i = 0; stk_i < 8; stk_i = stk_i + 1) begin
                rqt_stk_node[stk_i]     <= 5'd0;
                rqt_stk_tr_depth[stk_i] <= 2'd0;
                rqt_stk_blk_idx[stk_i]  <= 2'd0;
                rqt_stk_log2[stk_i]     <= 3'd2;
                rqt_stk_p_cb[stk_i]     <= 1'b1;
                rqt_stk_p_cr[stk_i]     <= 1'b1;
                rqt_stk_slot[stk_i]     <= 4'd0;
            end
        end else if (ctu_frame_start) begin
            cabac_state           <= CABAC_IDLE;
            cabac_pu_idx          <= 1'b0;
            rqt_stk_ptr           <= 4'd0;
            cabac_rqt_req         <= 1'b0;
            cabac_rqt_dqp_pending <= 1'b0;
        end else begin
            cabac_rqt_req <= 1'b0;
            case (cabac_state)
                CABAC_IDLE: begin
                    if (cabac_cu_pop) begin
                        cabac_pu_idx <= 1'b0;
                        cabac_state  <= CABAC_WAIT_CU_DONE;
                    end
                end
                CABAC_WAIT_CU_DONE: begin
                    if (cabac_cu_done) begin
                        if (cabac_cu_is_split || cabac_cu_skip) begin
                            cabac_state <= CABAC_IDLE;
                        end else if (cabac_palette) begin
                            cabac_state <= CABAC_PALETTE;
                        end else if (pcm_enabled && cabac_cu_is_intra && !cabac_cu_is_nxn && cabac_cu_depth!=0) begin
                            cabac_state <= CABAC_PCM_FLAG;
                        end else if (cabac_cu_merge) begin
                            cabac_rqt_dqp_pending <= cabac_cu_code_dqp;
                            rqt_stk_ptr           <= 4'd1;
                            rqt_stk_node[0]       <= 5'd0;
                            rqt_stk_tr_depth[0]   <= 2'd0;
                            rqt_stk_blk_idx[0]    <= 2'd0;
                            rqt_stk_log2[0]       <= cabac_cu_l2;
                            rqt_stk_p_cb[0]       <= 1'b1;
                            rqt_stk_p_cr[0]       <= 1'b1;
                            rqt_stk_slot[0]       <= 4'd0;
                            cabac_state           <= CABAC_RQT_NODE;
                        end else begin
                            cabac_state <= CABAC_WAIT_PRED;
                        end
                    end
                end
                CABAC_PALETTE: if(palette_done) cabac_state<=CABAC_IDLE;
                CABAC_PCM_FLAG: if(cabac_bin_wr_ready)
                    cabac_state<=cabac_pcm ? CABAC_PCM_READ : CABAC_WAIT_PRED;
                CABAC_PCM_READ: cabac_state<=CABAC_PCM_SEND;
                CABAC_PCM_SEND: if(cabac_bin_wr_ready)
                    cabac_state<=pcm_fe_last ? CABAC_IDLE : CABAC_PCM_READ;
                CABAC_WAIT_PRED: begin
                    cabac_state <= CABAC_WAIT_PRED_DONE;
                end
                CABAC_WAIT_PRED_DONE: begin
                    if (cabac_pred_done) begin
                        if (!cabac_cu_is_intra && (cabac_cu_part_mode != 3'd0) && !cabac_pu_idx) begin
                            cabac_pu_idx <= 1'b1;
                            cabac_state  <= CABAC_WAIT_PRED;
                        end else begin
                            cabac_pu_idx          <= 1'b0;
                            cabac_rqt_dqp_pending <= cabac_cu_code_dqp;
                            if (!cabac_cu_is_intra) begin
                                cabac_cur_emit_root <= 1'b1;
                                cabac_cur_hdr_only  <= 1'b0;
                                cabac_cur_cbf       <= cabac_cu_any_cbf;
                                cabac_cur_comp      <= 2'd0;
                                cabac_cur_tu_l2     <= cabac_cu_l2;
                                cabac_rqt_req       <= 1'b1;
                                cabac_state         <= CABAC_RQT_ROOT;
                            end else begin
                                rqt_stk_ptr         <= 4'd1;
                                rqt_stk_node[0]     <= 5'd0;
                                rqt_stk_tr_depth[0] <= 2'd0;
                                rqt_stk_blk_idx[0]  <= 2'd0;
                                rqt_stk_log2[0]     <= cabac_cu_l2;
                                rqt_stk_p_cb[0]     <= 1'b1;
                                rqt_stk_p_cr[0]     <= 1'b1;
                                rqt_stk_slot[0]     <= 4'd0;
                                cabac_state         <= CABAC_RQT_NODE;
                            end
                        end
                    end
                end
                CABAC_RQT_ROOT: begin
                    if (cabac_coeff_done) begin
                        if (!cabac_cu_any_cbf) begin
                            cabac_state <= CABAC_IDLE;
                        end else begin
                            rqt_stk_ptr         <= 4'd1;
                            rqt_stk_node[0]     <= 5'd0;
                            rqt_stk_tr_depth[0] <= 2'd0;
                            rqt_stk_blk_idx[0]  <= 2'd0;
                            rqt_stk_log2[0]     <= cabac_cu_l2;
                            rqt_stk_p_cb[0]     <= 1'b1;
                            rqt_stk_p_cr[0]     <= 1'b1;
                            rqt_stk_slot[0]     <= 4'd0;
                            cabac_state         <= CABAC_RQT_NODE;
                        end
                    end
                end
                CABAC_RQT_NODE: begin
                    cabac_cur_emit_root <= 1'b0;
                    cabac_cur_comp <= 2'd0;
                    cabac_cur_bottom <= 1'b0;
                    cabac_cur_dual <= cabac_top_dual;
                    cabac_cur_cb_bottom <= cabac_cb_bottom;
                    cabac_cur_cr_bottom <= cabac_cr_bottom;
                    cabac_cur_tu_l2      <= cabac_top_l2;
                    cabac_cur_tr_depth   <= cabac_top_td;
                    cabac_cur_emit_split <= cabac_top_emit_split;
                    cabac_cur_emit_cb    <= cabac_top_emit_cb;
                    cabac_cur_emit_cr    <= cabac_top_emit_cr;
                    if (cabac_top_split) begin
                        cabac_cur_hdr_only    <= 1'b1;
                        cabac_cur_split_val   <= 1'b1;
                        cabac_cur_node_cb     <= cabac_top_cb;
                        cabac_cur_node_cr     <= cabac_top_cr;
                        cabac_cur_infer_luma  <= 1'b0;
                        cabac_cur_valid_cbf   <= 1'b0;
                        cabac_pending_chroma <= 4'd0;
                        // Replace popped node with children 3, 2, 1, 0 (child 0 on top)
                        rqt_stk_ptr <= rqt_stk_ptr + 4'd3;
                        for (stk_i = 0; stk_i < 4; stk_i = stk_i + 1) begin : push_children
                            reg [1:0] ck;
                            ck = 2'd3 - stk_i[1:0];
                            rqt_stk_node[cabac_top_idx + stk_i[2:0]]     <= 5'd1 + {cabac_top_node[2:0], 2'd0} + {3'd0, ck};
                            rqt_stk_tr_depth[cabac_top_idx + stk_i[2:0]] <= cabac_top_td + 2'd1;
                            rqt_stk_blk_idx[cabac_top_idx + stk_i[2:0]]  <= ck;
                            rqt_stk_log2[cabac_top_idx + stk_i[2:0]]     <= cabac_top_l2 - 3'd1;
                            rqt_stk_p_cb[cabac_top_idx + stk_i[2:0]]     <= cabac_top_cb;
                            rqt_stk_p_cr[cabac_top_idx + stk_i[2:0]]     <= cabac_top_cr;
                            rqt_stk_slot[cabac_top_idx + stk_i[2:0]]     <= (cabac_top_td == 2'd0) ? {ck, 2'd0} : {cabac_top_slot[3:2], ck};
                        end
                    end else begin
                        rqt_stk_ptr           <= rqt_stk_ptr - 4'd1;
                        cabac_cur_hdr_only    <= 1'b0;
                        cabac_cur_split_val   <= 1'b0;
                        cabac_cur_slot        <= cabac_top_slot;
                        cabac_cur_cbf         <= cabac_meta_word[77];
                        cabac_cur_ts          <= cabac_meta_word[76];
                        cabac_cur_rdpcm <= cabac_meta_word[79:78];
                        cabac_cur_scan_mode   <= cabac_meta_word[75:74];
                        cabac_cur_last_pos    <= cabac_meta_word[73:64];
                        cabac_cur_cg_mask     <= cabac_meta_word[63:0];
                        cabac_cur_node_cb     <= cabac_top_eff_cb;
                        cabac_cur_node_cr     <= cabac_top_eff_cr;
                        cabac_cur_infer_luma <= !cabac_cu_is_intra && cabac_top_td == 0 && !(|cabac_chroma_flags);
                        cabac_cur_valid_cbf <= cabac_meta_word[77] || |cabac_chroma_flags;
                        cabac_cur_c_slot <= cabac_top_c_slot;
                        cabac_cur_chroma_l2 <= chroma_444 ? cabac_top_l2 :
                            (cabac_top_l2 > 3'd2) ? (cabac_top_l2 - 3'd1) : 3'd2;
                        // Both CCP syntax elements are required even with zero chroma CBF.
                        cabac_leaf_ccp <= cabac_top_ccp;
                        cabac_pending_chroma <= cabac_top_ccp ? 4'b0101 :
                                                cabac_top_need_c ? cabac_chroma_flags : 4'd0;
                    end
                    cabac_rqt_req <= 1'b1;
                    cabac_state   <= CABAC_RQT_WAIT_COEFF;
                end
                CABAC_RQT_WAIT_COEFF: begin
                    if (cabac_coeff_done) begin
                        if (!cabac_cur_hdr_only && (cabac_cur_comp == 2'd0) && cabac_rqt_dqp_pending && cabac_cur_valid_cbf) begin
                            cabac_rqt_dqp_pending <= 1'b0;
                        end
                        if (cabac_cur_hdr_only) begin
                            cabac_state <= CABAC_RQT_NODE;
                        end else if (|cabac_pending_chroma) begin
                            cabac_pending_chroma <= cabac_remaining;
                            cabac_cur_bottom <= cabac_next_bottom;
                            cabac_cur_comp <= cabac_next_meta_comp;
                            cabac_cur_alpha <= cabac_meta_word[83:80];
                            cabac_cur_tu_l2      <= cabac_cur_chroma_l2;
                            cabac_cur_slot       <= cabac_cur_c_slot;
                            cabac_cur_emit_split <= 1'b0;
                            cabac_cur_emit_cb    <= 1'b0;
                            cabac_cur_emit_cr    <= 1'b0;
                            cabac_cur_cbf        <= cabac_meta_word[77];
                            cabac_cur_ts         <= cabac_meta_word[76];
                            cabac_cur_rdpcm <= cabac_meta_word[79:78];
                            cabac_cur_scan_mode  <= cabac_meta_word[75:74];
                            cabac_cur_last_pos   <= cabac_meta_word[73:64];
                            cabac_cur_cg_mask    <= cabac_meta_word[63:0];
                            cabac_state          <= CABAC_RQT_NEXT_C;
                        end else if (rqt_stk_ptr > 4'd0) begin
                            cabac_state <= CABAC_RQT_NODE;
                        end else begin
                            cabac_state <= CABAC_IDLE;
                        end
                    end
                end
                CABAC_RQT_NEXT_C: begin
                    cabac_rqt_req <= 1'b1;
                    cabac_state   <= CABAC_RQT_WAIT_COEFF;
                end
                default: cabac_state <= CABAC_IDLE;
            endcase
        end
    end

    // Backend FSM & CTU coordinate/pending tracking
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cabac_be_state       <= CABAC_BE_IDLE;
            cabac_sao_req_r      <= 1'b0;
            cabac_be_pending_cnt <= 2'd0;
            ctu_be_wr_ptr        <= 1'b0;
            ctu_be_rd_ptr        <= 1'b0;
            ctu_be_coord_x[0]    <= 0; ctu_be_coord_x[1] <= 0;
            ctu_be_coord_y[0]    <= 0; ctu_be_coord_y[1] <= 0;
        end else if (ctu_frame_start) begin
            cabac_be_state       <= CABAC_BE_IDLE;
            cabac_sao_req_r      <= 1'b0;
            cabac_be_pending_cnt <= 2'd0;
            ctu_be_wr_ptr        <= 1'b0;
            ctu_be_rd_ptr        <= 1'b0;
        end else begin
            cabac_sao_req_r <= 1'b0;

            if (cabac_fe_ctu_done) begin
                ctu_be_coord_x[ctu_be_wr_ptr] <= cabac_cu_ctu_x;
                ctu_be_coord_y[ctu_be_wr_ptr] <= cabac_cu_ctu_y;
                ctu_be_wr_ptr                 <= ~ctu_be_wr_ptr;
            end
            if (ctu_trm_pulse_w) begin
                ctu_be_rd_ptr <= ~ctu_be_rd_ptr;
            end
            case ({cabac_fe_ctu_done, ctu_trm_pulse_w})
                2'b10:   cabac_be_pending_cnt <= cabac_be_pending_cnt + 2'd1;
                2'b01:   cabac_be_pending_cnt <= cabac_be_pending_cnt - 2'd1;
                default: cabac_be_pending_cnt <= cabac_be_pending_cnt;
            endcase

            case (cabac_be_state)
                CABAC_BE_IDLE: begin
                    if (backend_launch) begin
                        if (cfg_sao_enable) begin
                            if (sao_fifo_count > 2'd0) begin
                                cabac_sao_req_r <= 1'b1;
                                cabac_be_state  <= CABAC_BE_WAIT_SAO_DONE;
                            end else begin
                                cabac_be_state  <= CABAC_BE_WAIT_SAO_STATS;
                            end
                        end else begin
                            cabac_be_state <= delay_syntax ? CABAC_BE_DRAIN : CABAC_BE_TRM_CTU;
                        end
                    end
                end
                CABAC_BE_WAIT_SAO_STATS: begin
                    if (sao_fifo_count > 2'd0) begin
                        cabac_sao_req_r <= 1'b1;
                        cabac_be_state  <= CABAC_BE_WAIT_SAO_DONE;
                    end
                end
                CABAC_BE_WAIT_SAO_DONE: begin
                    if (cabac_sao_done) begin
                        cabac_be_state <= CABAC_BE_DRAIN;
                    end
                end
                CABAC_BE_DRAIN: begin
                    if (cabac_bin_drain_done && !cabac_enc_busy) begin
                        cabac_be_state <= CABAC_BE_TRM_CTU;
                    end
                end
                CABAC_BE_TRM_CTU: begin
                    if (!cabac_enc_busy) begin
                        cabac_be_state <= CABAC_BE_IDLE;
                    end
                end
                default: cabac_be_state <= CABAC_BE_IDLE;
            endcase
        end
    end
    
    //-------------------------------------------------------------------------
    // CABAC Flush Timer
    // Wait for the pipeline to empty before flushing CABAC
    //-------------------------------------------------------------------------
    reg [1:0] cabac_flush_state;
    reg [7:0] cabac_idle_timer;


    reg [15:0] cabac_ctus_encoded_count;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cabac_ctus_encoded_count <= 16'd0;
        end else if (ctu_frame_start) begin
            cabac_ctus_encoded_count <= 16'd0;
        end else if (ctu_trm_pulse_w) begin
            cabac_ctus_encoded_count <= cabac_ctus_encoded_count + 16'd1;
        end
    end

    wire [5:0] be_x=ctu_be_coord_x[ctu_be_rd_ptr];
    wire [5:0] be_y=ctu_be_coord_y[ctu_be_rd_ptr];
    wire [5:0] following_row=be_y+1'b1;
    wire last_picture_ctu=(cabac_ctus_encoded_count >= total_frame_ctus - 16'd1);
    wire end_tile;
    wire [11:0] tile_next_rs;
    tile_cursor #(.COLS(CTU_COLS),.ROWS(CTU_ROWS)) u_backend_grid(
        .clk(clk),.rst_n(rst_n),.clear(ctu_frame_start),.advance(ctu_trm_pulse_w),
        .xheads(xheads),.yheads(yheads),.tile_last(end_tile),.next_rs(tile_next_rs),
        .active_cols(active_ctu_cols),.active_rows(active_ctu_rows));
    // With tiles, both slice intervals count complete tiles in tile scan.
    reg [7:0] slice_tiles,segment_tiles;
    wire new_slice=layout_cfg[7:0]!=0 && slice_tiles==layout_cfg[7:0];
    wire new_dep=layout_cfg[15:8]!=0 && segment_tiles==layout_cfg[15:8];
    always @(posedge clk) begin
        if(!rst_n || ctu_frame_start) begin slice_tiles<=1; segment_tiles<=1; end
        else if(ctu_trm_pulse_w && end_tile) begin
            slice_tiles<=new_slice ? 1 : slice_tiles+1'b1;
            segment_tiles<=new_slice || new_dep ? 1 : segment_tiles+1'b1;
        end
    end
    wire is_last_slice_ctu=last_picture_ctu || (tiles ? end_tile && (new_slice || new_dep) :
        (segmented && be_x==(active_ctu_cols-6'd1) && segment_heads[following_row]));
    wire substream_end=(tiles ? end_tile : wpp && be_x==(active_ctu_cols-6'd1)) && !is_last_slice_ctu;
    reg subset_pending,subset_closing;
    reg snapshot_ctx;
    wire extra_termination=subset_pending && !cabac_enc_busy;
    wire subset_restart=subset_closing && cabac_flush_done;
    wire stream_restart=segment_restart || subset_restart;
    // A dependent segment at column zero synchronizes from the donor
    // CTU, even though a dependent segment normally carries its contexts.
    wire sync_row=wpp && (subset_restart || (segment_restart && next_segment_dep));
    wire restore_row=sync_row && (active_ctu_cols>6'd1);
    wire reload_ctx=(tiles && stream_restart) || (segment_restart && !next_segment_dep) || (sync_row && (active_ctu_cols==6'd1));
    always @(posedge clk) begin
        if (!rst_n || gop_frame_start) begin
            subset_pending<=0; subset_closing<=0; snapshot_ctx<=0;
        end else begin
            snapshot_ctx<=wpp && ctu_trm_pulse_w && be_x==1;
            if (ctu_trm_pulse_w && substream_end) begin
                subset_pending<=1; subset_closing<=1;
            end
            if (extra_termination) subset_pending<=0;
            if (subset_restart) subset_closing<=0;
        end
    end
    // A second sealed bank may already be pending at segment end.
    always @(posedge clk) begin
        if (!rst_n || gop_frame_start) begin
            more_segments<=0; next_segment_dep<=0; next_segment_rs<=0;
        end else if(ctu_trm_pulse_w && is_last_slice_ctu) begin
            more_segments<=!last_picture_ctu;
            next_segment_dep<=tiles ? !new_slice : !slice_heads[following_row];
            next_segment_rs<=tiles ? {4'b0,tile_next_rs} : cabac_ctus_encoded_count+1'b1;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cabac_flush_state <= 2'd0;
            cabac_idle_timer <= 8'd0;
            slice_trm_done <= 1'b0;
        end else if (ctu_frame_start || stream_restart) begin
            cabac_flush_state <= 2'd0;
            cabac_idle_timer <= 8'd0;
            slice_trm_done <= 1'b0;
        end else begin
            if (ctu_trm_pulse_w && (is_last_slice_ctu || substream_end)) begin
                slice_trm_done <= 1'b1;
            end

            if (cabac_be_state == CABAC_BE_IDLE && slice_trm_done && !subset_pending && !cabac_enc_busy) begin
                if (cabac_flush_state == 2'd0)
                    cabac_flush_state <= 2'd1;
            end

            if (cabac_flush_state == 2'd1) begin
                if (!cabac_enc_busy) begin
                    if (cabac_idle_timer == 8'd3) begin
                        cabac_flush_state <= 2'd2;
                        cabac_idle_timer  <= 8'd0;
                    end else begin
                        cabac_idle_timer  <= cabac_idle_timer + 8'd1;
                    end
                end else begin
                    cabac_idle_timer <= 8'd0;
                end
            end
        end
    end

    wire top_trm_req       = ctu_trm_pulse_w || extra_termination;
    wire top_trm_bin_val   = is_last_slice_ctu || extra_termination; // 1 for the last CTU in slice, 0 for others
    wire cabac_flush_pulse = (cabac_flush_state == 2'd1 && !cabac_enc_busy && cabac_idle_timer == 8'd3);

    // =========================================================================
    // HEVC Clause 9.3.3.1 CU Depth Map & Split Flag Context Derivation
    // Tracks CU quadtree split depth across the CTU and neighboring boundaries
    // =========================================================================
    reg [1:0] ctu_depth_map [0:7][0:7];
    reg [1:0] left_col_depth [0:7];
    (* ram_style = "distributed" *) reg [15:0] above_depth_mem [0:CTU_COLS-1];

    // Left neighbor for split_cu_flag
    wire [1:0] split_left_depth = (curr_cu_bx > 3'd0) ? ctu_depth_map[curr_cu_bx - 3'd1][curr_cu_by]
                                : (!xheads[ctu_x])          ? left_col_depth[curr_cu_by]
                                : 2'd0;
    wire split_left_avail = (curr_cu_bx > 3'd0) || (!xheads[ctu_x]);
    wire split_condL      = split_left_avail && (split_left_depth > cu_depth[1:0]);

    // Above neighbor for split_cu_flag
    wire [1:0] split_above_depth = (curr_cu_by > 3'd0) ? ctu_depth_map[curr_cu_bx][curr_cu_by - 3'd1]
                                 : (!top_blocked[ctu_y])     ? above_depth_mem[ctu_x][curr_cu_bx*2 +: 2]
                                 : 2'd0;
    wire split_above_avail = (curr_cu_by > 3'd0) || (!top_blocked[ctu_y]);
    wire split_condA       = split_above_avail && (split_above_depth > cu_depth[1:0]);

    assign cu_split_ctx = {1'b0, split_condL} + {1'b0, split_condA};

    integer d_init_x, d_init_y;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (d_init_x = 0; d_init_x < 8; d_init_x = d_init_x + 1)
                for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1)
                    ctu_depth_map[d_init_x][d_init_y] <= 2'd0;
            for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1)
                left_col_depth[d_init_y] <= 2'd0;
        end else if (gop_frame_start) begin
            for (d_init_x = 0; d_init_x < 8; d_init_x = d_init_x + 1)
                for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1)
                    ctu_depth_map[d_init_x][d_init_y] <= 2'd0;
            for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1)
                left_col_depth[d_init_y] <= 2'd0;
        end else if (ctu_done_pulse) begin
            for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1)
                left_col_depth[d_init_y] <= ctu_depth_map[7][d_init_y];
            above_depth_mem[ctu_x] <= {
                ctu_depth_map[7][7], ctu_depth_map[6][7], ctu_depth_map[5][7], ctu_depth_map[4][7],
                ctu_depth_map[3][7], ctu_depth_map[2][7], ctu_depth_map[1][7], ctu_depth_map[0][7]
            };
        end else if (trigger_cu) begin
            for (d_init_x = 0; d_init_x < 8; d_init_x = d_init_x + 1) begin
                for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1) begin
                    if (d_init_x >= curr_cu_bx && d_init_x < curr_cu_bx + curr_cu_bsize &&
                        d_init_y >= curr_cu_by && d_init_y < curr_cu_by + curr_cu_bsize) begin
                        ctu_depth_map[d_init_x][d_init_y] <= node_split_start ? (cu_depth[1:0] + 2'd1) : cu_depth[1:0];
                    end
                end
            end
        end
    end

    // synthesis translate_off
`ifndef QUIET_SIM
    always @(posedge clk) begin
        if (trigger_cu) begin
            $display("Time=%0t: [SPLIT_CTX] ctu=(%0d,%0d) cu=(%0d,%0d) depth=%0d split=%0d -> condL=%0d condA=%0d ctx=%0d",
                     $time, ctu_x, ctu_y, cu_x, cu_y, cu_depth, node_split_start, split_condL, split_condA, cu_split_ctx);
            if (leaf_cu_start) begin
                $display("Time=%0t: [INTRA_CTX] ctu=(%0d,%0d) cu=(%0d,%0d) bx=%0d by=%0d -> left_mode=%0d above_mode=%0d cur_mode=%0d is_intra=%0d",
                         $time, ctu_x, ctu_y, cu_x, cu_y, curr_cu_bx, curr_cu_by, cu_left_intra_mode_w, cu_above_intra_mode_w, md_best_intra_mode, md_best_is_intra);
            end
        end
        if (top_trm_req)       $display("Time=%0t: [HEVC_TOP] cabac_trm_pulse fired! bin=%b", $time, top_trm_bin_val);
        if (cabac_flush_pulse) $display("Time=%0t: [HEVC_TOP] cabac_flush_pulse fired!", $time);
    end
`endif
    // synthesis translate_on

    wire [1:0] cabac_in_cu_depth     = (cabac_state == CABAC_IDLE) ? cu_fifo_depth[cu_fifo_rd_ptr]       : cabac_cu_depth;
    wire       cabac_in_cu_is_split  = (cabac_state == CABAC_IDLE) ? cu_fifo_is_split[cu_fifo_rd_ptr]    : cabac_cu_is_split;
    wire [1:0] cabac_in_cu_split_ctx = (cabac_state == CABAC_IDLE) ? cu_fifo_split_ctx[cu_fifo_rd_ptr]   : cabac_cu_split_ctx;
    wire       cabac_in_cu_skip      = (cabac_state == CABAC_IDLE) ? cu_fifo_skip[cu_fifo_rd_ptr]        : cabac_cu_skip;
    wire [1:0] cabac_in_cu_skip_ctx  = (cabac_state == CABAC_IDLE) ? cu_fifo_skip_ctx[cu_fifo_rd_ptr]    : cabac_cu_skip_ctx;
    wire       cabac_in_cu_merge     = (cabac_state == CABAC_IDLE) ? cu_fifo_merge[cu_fifo_rd_ptr]       : cabac_cu_merge;
    wire [2:0] cabac_in_cu_merge_idx = (cabac_state == CABAC_IDLE) ? cu_fifo_merge_idx[cu_fifo_rd_ptr]   : cabac_cu_merge_idx;
    wire       cabac_in_cu_is_intra  = (cabac_state == CABAC_IDLE) ? cu_fifo_is_intra[cu_fifo_rd_ptr]    : cabac_cu_is_intra;
    wire [5:0] cabac_in_cu_intra_m   = (cabac_state == CABAC_IDLE) ? cu_fifo_intra_mode[cu_fifo_rd_ptr]  : cabac_cu_intra_mode;
    wire       cabac_in_cu_is_nxn    = (cabac_state == CABAC_IDLE) ? cu_fifo_is_nxn[cu_fifo_rd_ptr]      : cabac_cu_is_nxn;
    wire [23:0] cabac_in_cu_nxn_modes = (cabac_state == CABAC_IDLE) ? cu_fifo_nxn_modes[cu_fifo_rd_ptr]  : cabac_cu_nxn_modes;
    wire [2:0] cabac_in_cu_chroma_pm = (cabac_state == CABAC_IDLE) ? cu_fifo_chroma_pm[cu_fifo_rd_ptr]   : cabac_cu_chroma_pm;
    wire [5:0] cabac_in_cu_left_m    = (cabac_state == CABAC_IDLE) ? cu_fifo_left_intra[cu_fifo_rd_ptr]  : cabac_cu_left_intra;
    wire [5:0] cabac_in_cu_above_m   = (cabac_state == CABAC_IDLE) ? cu_fifo_above_intra[cu_fifo_rd_ptr] : cabac_cu_above_intra;
    wire [5:0] cabac_in_cu_left2_m   = (cabac_state == CABAC_IDLE) ? cu_fifo_left2_intra[cu_fifo_rd_ptr] : cabac_cu_left2_intra;
    wire [5:0] cabac_in_cu_above1_m  = (cabac_state == CABAC_IDLE) ? cu_fifo_above1_intra[cu_fifo_rd_ptr]: cabac_cu_above1_intra;
    wire [2:0]         cabac_in_cu_part_mode = (cabac_state == CABAC_IDLE) ? cu_fifo_part_mode[cu_fifo_rd_ptr]  : cabac_cu_part_mode;
    wire               cabac_in_pu_is_merge  = cabac_pu_idx ? cabac_cu_pu1_merge     : ((cabac_state == CABAC_IDLE) ? cu_fifo_pu0_merge[cu_fifo_rd_ptr]     : cabac_cu_pu0_merge);
    wire [2:0]         cabac_in_pu_merge_idx = cabac_pu_idx ? cabac_cu_pu1_merge_idx : ((cabac_state == CABAC_IDLE) ? cu_fifo_pu0_merge_idx[cu_fifo_rd_ptr] : cabac_cu_pu0_merge_idx);
    wire signed [11:0] cabac_in_cu_mvd_x     = cabac_pu_idx ? cabac_cu_pu1_mvd_x     : ((cabac_state == CABAC_IDLE) ? cu_fifo_mvd_x[cu_fifo_rd_ptr]         : cabac_cu_mvd_x);
    wire signed [11:0] cabac_in_cu_mvd_y     = cabac_pu_idx ? cabac_cu_pu1_mvd_y     : ((cabac_state == CABAC_IDLE) ? cu_fifo_mvd_y[cu_fifo_rd_ptr]         : cabac_cu_mvd_y);
    wire [1:0]         cabac_in_refs    = cabac_pu_idx ? cabac_cu_pu1_refs   : ((cabac_state == CABAC_IDLE) ? cu_fifo_refs[cu_fifo_rd_ptr]   : cabac_cu_refs);
    wire [1:0]         cabac_in_inter_dir    = cabac_pu_idx ? cabac_cu_pu1_inter_dir   : ((cabac_state == CABAC_IDLE) ? cu_fifo_inter_dir[cu_fifo_rd_ptr]   : cabac_cu_inter_dir);
    wire               cabac_in_mvp_flag_l0  = cabac_pu_idx ? cabac_cu_pu1_mvp_flag_l0 : ((cabac_state == CABAC_IDLE) ? cu_fifo_mvp_flag_l0[cu_fifo_rd_ptr] : cabac_cu_mvp_flag_l0);
    wire               cabac_in_mvp_flag_l1  = cabac_pu_idx ? cabac_cu_pu1_mvp_flag_l1 : ((cabac_state == CABAC_IDLE) ? cu_fifo_mvp_flag_l1[cu_fifo_rd_ptr] : cabac_cu_mvp_flag_l1);
    wire signed [11:0] cabac_in_cu_mvd_l1_x  = cabac_pu_idx ? cabac_cu_pu1_mvd_l1_x  : ((cabac_state == CABAC_IDLE) ? cu_fifo_mvd_l1_x[cu_fifo_rd_ptr]      : cabac_cu_mvd_l1_x);
    wire signed [11:0] cabac_in_cu_mvd_l1_y  = cabac_pu_idx ? cabac_cu_pu1_mvd_l1_y  : ((cabac_state == CABAC_IDLE) ? cu_fifo_mvd_l1_y[cu_fifo_rd_ptr]      : cabac_cu_mvd_l1_y);
    wire               cabac_in_cu_any_cbf   = (cabac_state == CABAC_IDLE) ? cu_fifo_any_cbf[cu_fifo_rd_ptr]     : cabac_cu_any_cbf;
    wire [1:0] cabac_in_slice_type   = (cabac_state == CABAC_IDLE) ? cu_fifo_slice_type[cu_fifo_rd_ptr]  : cabac_cu_slice_type;
    wire cabac_curr_pic=ibc_enabled && cabac_in_inter_dir==0 && cabac_in_refs[1];
    wire [2:0] curr_pic_idx=ibc_idr ? 0 : two_refs ? 2 : 1;

    cabac_enc_top #(
        .PIXEL_WIDTH(PIXEL_WIDTH),
        .CTX_ID_W(8)
    ) u_cabac_enc_top (
        .depth_code(depth_code),
        .chroma_format(active_format[1:0]),
        .ctx_init_busy    (cabac_ctx_init_busy),
        .clk              (clk),
        .rst_n            (rst_n),
        .qp_in            ({1'b0, rc_frame_qp}),
        .pcm_valid(pcm_fe_flag || pcm_fe_send),.pcm_raw(pcm_fe_send),
        .pcm_payload(pcm_fe_flag ? {7'd0,cabac_cu_depth,cabac_pcm} : pcm_rd),
        .picture_bins(picture_bins),
        .arithmetic_restart(stream_restart),.context_restart(reload_ctx),
        .snapshot(snapshot_ctx),.restore(restore_row),.subset_trm(extra_termination),
        .cabac_record_overflow(cabac_record_overflow),
        .ctu_read_limit_error(ctu_read_limit_error),
        .slice_init       (gop_frame_start),
        .slice_type       (syntax_slice_type),
        
        .cu_req           (wire_cu_req),
        .cu_done          (cabac_cu_done),
        .tq_enabled(tq_enabled),
        .tq_bypass(cabac_state==CABAC_IDLE ? cu_fifo_bypass[cu_fifo_rd_ptr] : cabac_bypass),
        .cu_is_split      (cabac_in_cu_is_split),
        .slice_is_intra   (cabac_in_slice_type == SLICE_I),
        .cu_skip          (cabac_in_cu_skip),
        .cu_depth         (cabac_in_cu_depth),
        .cu_part_mode     ((cabac_in_cu_is_intra && cabac_in_cu_is_nxn) ? 2'd3 : cabac_in_cu_part_mode[1:0]),
        .cu_part_mode_3b  ((cabac_in_cu_is_intra && cabac_in_cu_is_nxn) ? 3'd3 : (cabac_in_cu_is_intra ? 3'd0 : cabac_in_cu_part_mode)),
        .amp_enabled      (eff_inter_amp_en),
        .pu_emit_merge_flag (!cabac_in_cu_is_intra && (cabac_in_cu_part_mode != 3'd0)),
        .pu_is_merge      (cabac_in_pu_is_merge),
        .pu_merge_idx     (cabac_in_pu_merge_idx),
        .pu_bipred_restricted (!cabac_in_cu_is_intra && (cabac_in_cu_depth == 2'd3) && (cabac_in_cu_part_mode != 3'd0)),
        .cu_merge         (cabac_in_cu_merge),
        .cu_merge_idx     (cabac_in_cu_merge_idx),
        .cu_skip_ctx      (cabac_in_cu_skip_ctx),  // Skip context from left/above neighbors
        .cu_split_ctx     (cabac_in_cu_split_ctx),
        .cu_pred_intra    (cabac_in_cu_is_intra),
        .palette_enabled  (palette_enabled), .cu_palette(cabac_palette),
        .palette_bin_valid(palette_bin_valid), .palette_bin_value(palette_bin_value),
        .palette_bin_ready(palette_bin_ready),
        .palette_bin_ep(palette_bin_ep),.palette_bin_ctx(palette_bin_ctx),
        .cu_intra_mode    (cabac_in_cu_intra_m),
        .cu_chroma_pred_mode (cabac_in_cu_chroma_pm),
        .cu_left_intra_mode (cabac_in_cu_left_m),
        .cu_above_intra_mode(cabac_in_cu_above_m),
        .cu_is_intra_nxn    (cabac_in_cu_is_intra && cabac_in_cu_is_nxn),
        .cu_intra_modes_nxn (cabac_in_cu_nxn_modes),
        .cu_left2_intra_mode(cabac_in_cu_left2_m),
        .cu_above1_intra_mode(cabac_in_cu_above1_m),
        .cu_cbf           (cabac_in_cu_any_cbf),


        // Prediction syntax
        .pred_req         (wire_pred_req),
        .pred_done        (cabac_pred_done),
        .slice_is_b       (cabac_in_slice_type == SLICE_B),
        .mvd_l1_zero_flag (eff_mvd_l1_zero),
        .inter_dir        (cabac_in_inter_dir),
        .two_refs(two_refs),
        .append_current(ibc_enabled && !ibc_idr),
        .ref_idx_l0       (cabac_curr_pic ? curr_pic_idx : {2'b00,cabac_in_refs[0]}),
        .mvp_flag_l0      (cabac_in_mvp_flag_l0),
        .mvd_l0_x         (cabac_in_cu_mvd_x),
        .mvd_l0_y         (cabac_in_cu_mvd_y),
        .ref_idx_l1       ({2'b00,cabac_in_refs[1]}),
        .mvp_flag_l1      (cabac_in_mvp_flag_l1),
        .mvd_l1_x         (cabac_in_cu_mvd_l1_x),
        .mvd_l1_y         (cabac_in_cu_mvd_l1_y),

        // Coeff syntax (21-node RQT walker)
        .coeff_req           (wire_coeff_req),
        .coeff_done          (cabac_coeff_done),
        .coeff_comp          (cabac_cur_comp),
        .coeff_is_intra      (cabac_cu_is_intra),
        .coeff_tu_size_log2  (cabac_cur_tu_l2),
        .coeff_tu_cbf        (cabac_cur_cbf),
        .coeff_last_sig_pos  (cabac_cur_last_pos),
        .coeff_scan_mode     (cabac_cur_scan_mode),
        .tu_cg_mask_en       (1'b1),
        .tu_cg_nonzero_mask  (cabac_cur_cg_mask),
        .real_cbf_en         (1'b1),
        .cu_cbf_cb           (cabac_cur_node_cb),
        .cu_cbf_cr           (cabac_cur_node_cr),
        .rqt_dual_chroma     (cabac_cur_dual),
        .cu_cbf_cb_bottom    (cabac_cur_cb_bottom),
        .cu_cbf_cr_bottom    (cabac_cur_cr_bottom),
        .sdh_en              (eff_sdh_en && !cabac_bypass),
        .ts_en               (eff_ts_en && !cabac_bypass),
        .tu_ts_flag          (cabac_cur_ts),
        .ccp_present         (cabac_leaf_ccp && cabac_cur_comp != 0),
        .ccp_alpha           (cabac_cur_alpha),
        .rdpcm_enabled       (rdpcm_enabled), .rdpcm_mode(cabac_cur_rdpcm),
        .dqp_en              (eff_dqp_en),
        .cu_code_dqp         (cabac_rqt_dqp_pending),
        .cu_dqp_val          (cabac_cu_dqp_val),
        .rqt_mode_en         (1'b1),
        .rqt_emit_root_only  (cabac_cur_emit_root),
        .rqt_header_only     (cabac_cur_hdr_only),
        .rqt_tr_depth        (cabac_cur_tr_depth),
        .rqt_emit_split      (cabac_cur_emit_split),
        .rqt_split_val       (cabac_cur_split_val),
        .rqt_emit_cbf_cb     (cabac_cur_emit_cb),
        .rqt_emit_cbf_cr     (cabac_cur_emit_cr),
        .rqt_infer_cbf_luma  (cabac_cur_infer_luma),
        .rqt_valid_cbf       (cabac_cur_valid_cbf),
        .coeff_rd_en         (coeff_buf_re),
        .coeff_rd_addr       (coeff_buf_raddr),
        .coeff_rd_data       (coeff_buf_rdata),

        // SAO syntax
        .ctu_x               (xheads[be_x] ? 6'd0 : be_x),
        .ctu_y               (top_blocked[be_y] ? 6'd0 : be_y),
        .sao_req             (cabac_sao_req_r),
        .sao_done            (cabac_sao_done),
        .sao_type            (latched_sao_type),
        .sao_eo_class        (latched_sao_eo_class),
        .sao_eo_offset       (latched_sao_eo_offset),
        .sao_band_pos        (latched_sao_band_pos),
        .sao_bo_offset       (latched_sao_bo_offset),
        .sao_merge_left      (latched_sao_merge_left),
        .sao_merge_up        (latched_sao_merge_up),

        // CTU Delay / Drain
        .ctu_sao_delay_en    (delay_syntax),
        .ctu_fe_done         (cabac_fe_ctu_done),
        .ctu_bin_wr_ready    (cabac_bin_wr_ready),
        .ctu_bin_drain_en    (cabac_bin_drain_en),
        .ctu_bin_drain_done  (cabac_bin_drain_done),

        // Flush
        .trm_req          (top_trm_req),
        .trm_bin_val      (top_trm_bin_val),
        .flush_req        (cabac_flush_pulse),
        .flush_done       (cabac_flush_done),

        .byte_valid       (cabac_out_valid),
        .byte_out         (cabac_out_byte),
        .byte_ready       (framed ? stage_ready : rbsp_ready),

        .enc_busy         (cabac_enc_busy)
    );

    // Write slice payload (CABAC) to output stream
    // Or slice header (from slice_controller) to output stream.
    // nal_writer handles multiplexing RBSP from CABAC vs Header!
    segment_store #(.WIDTH(FRAME_WIDTH),.HEIGHT(FRAME_HEIGHT),
        .EXTENDED_PROFILE_EN(EXTENDED_PROFILE_EN)) u_segments (
        .clk(clk),.rst_n(rst_n),.clear(gop_frame_start || segment_restart),.enable(framed),
        .valid(cabac_out_valid),.ready(stage_ready),.data(cabac_out_byte),
        .boundary(subset_restart),.finish(cabac_flush_done && !subset_closing),
        .entries(stage_entries),.index(stage_index),.offset(stage_offset),.length_m1(stage_length_m1),
        .staged(staged),.play(stage_play),.done(stage_done),
        .out_valid(stage_valid),.out_byte(stage_byte),.out_ready(rbsp_ready),
        .awvalid(seg_awvalid),.awready(seg_awready),.awaddr(seg_awaddr),
        .wvalid(seg_wvalid),.wready(seg_wready),.wdata(seg_wdata),
        .bvalid(seg_bvalid),.bready(seg_bready),
        .arvalid(seg_arvalid),.arready(seg_arready),.araddr(seg_araddr),
        .rvalid(seg_rvalid),.rready(seg_rready),.rdata(word_rdata),
        .active_stage_base(active_stage_base),
        .active_memory_end(active_ibc_base),.segment_overflow(segment_overflow)
    );
    nal_writer u_nal_writer (
        .picture_start(gop_frame_start),.pad_final(!more_segments && (pcm_enabled || tq_enabled || segmented || framed)),
        .picture_bins(picture_bins),.raw_bits_div32(active_raw_div32),
        .clk              (clk),
        .rst_n            (rst_n),
        .nal_start        (nal_start),
        .nal_type         (nal_type),
        .temporal_id      (nal_temporal_id),
        .nal_end          (nal_end),
        .nal_ready        (nal_writer_ready),
        .rbsp_valid       (rbsp_valid | (framed ? stage_valid : cabac_out_valid)),
        .rbsp_ready       (rbsp_ready),
        .rbsp_byte        (rbsp_valid ? rbsp_byte : framed ? stage_byte : cabac_out_byte),
        .rbsp_last        (rbsp_last),
        .out_valid        (out_valid),
        .out_ready        (out_ready),
        .out_byte         (out_byte),
        .out_last_in_nal  (),
        .nal_byte_count   (),
        .total_nal_count  ()
    );

    // synthesis translate_off
    always @(posedge clk) begin
        if (rst_n && rbsp_valid && cabac_out_valid) begin
            $fatal(1, "[HEVC_TOP] RBSP collision: slice header rbsp_valid and CABAC cabac_out_valid asserted simultaneously!");
        end
        if (rst_n && leaf_cu_start && master_cu_ready && (cu_depth == 2'd0) && md_eff_is_intra) begin
            $fatal(1, "[HEVC_TOP] Intra leaf CU at depth 0 (64x64) unsupported!");
        end
        if (rst_n && cu_fifo_push && (cu_fifo_count == 3'd4) && !cu_fifo_pop) begin
            $fatal(1, "[HEVC_TOP] cu_fifo overflow!");
        end
        if (rst_n && cu_bank_set_en && cu_bank_in_use[tq_cu_bank]) begin
            $fatal(1, "[HEVC_TOP] coeff bank %0d clobber hazard!", tq_cu_bank);
        end
        if (rst_n && (rqt_stk_ptr > 4'd8)) begin
            $fatal(1, "[HEVC_TOP] CABAC RQT stack overflow!");
        end
        if (rst_n && sao_fifo_push && (sao_fifo_count == 2'd2) && !sao_fifo_pop) begin
            $fatal(1, "[HEVC_TOP] sao_stats_fifo overflow!");
        end
        if (rst_n && sync_frame_done_pulse) begin
`ifndef SYNTHESIS
            $display("Time=%0t: [TRANSFORM_TREE_STATS] rqt_split_cnt=%0d dst7_cnt=%0d luma_ts_cnt=%0d",
                     $time, stat_rqt_split_cnt, stat_dst7_cnt, stat_luma_ts_cnt);
            $display("Time=%0t: [INTRA_PARTITION_STATS] intra_nxn_cnt=%0d", $time, stat_intra_nxn_cnt);
            $display("Time=%0t: [INTER_PARTITION_STATS] inter_rect_cnt=%0d inter_amp_cnt=%0d",
                     $time, stat_inter_rect_cnt, stat_inter_amp_cnt);
            $display("Time=%0t: [CU_SIZE_STATS] cu64_skip=%0d cu32=%0d cu16=%0d cu8=%0d",
                     $time, stat_cu64_skip_cnt, stat_cu32_cnt, stat_cu16_cnt, stat_cu8_cnt);
            $display("Time=%0t: [INTER_CU_STATS] inter_8x8_rect=%0d inter_amp16=%0d cu64_coded=%0d",
                     $time, stat_inter_8x8_rect_cnt, stat_inter_amp16_cnt, stat_cu64_coded_cnt);
`endif
            if ((cu_fifo_count != 3'd0) || (cu_bank_in_use != 2'b00) || (rqt_state != RQT_IDLE) ||
                (cabac_be_pending_cnt != 2'd0) || (sao_fifo_count != 2'd0)) begin
                $fatal(1, "[HEVC_TOP] Non-empty FIFOs at sync_frame_done_pulse!");
            end
        end
        if (rst_n && mc_req && (mc_active_slot == latched_wr_slot ||
                !u_frame_store.slot_ready[mc_active_slot]))
            $fatal(1, "Read from uncommitted DPB slot %0d",mc_active_slot);
        if (rst_n && pic_hash_active && (mc_req || mc_filling))
            $fatal(1, "Hash overlaps motion compensation");
    end
    // synthesis translate_on

    // Keep track of when IDCT / reconstruction is busy
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            idct_active <= 1'b0;
        end else begin
            if (inv_quant_out_valid_0 && inv_quant_out_last_0) begin
                idct_active <= 1'b1;
            end else if (idct_p2s_active && idct_p2s_ready && idct_p2s_idx == idct_p2s_max) begin
                idct_active <= 1'b0;
            end
        end
    end

endmodule
