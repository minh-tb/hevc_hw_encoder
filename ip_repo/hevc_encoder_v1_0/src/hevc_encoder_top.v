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
    parameter        FAST_EARLY_CU_SPLIT = 0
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
    input  wire [`PIXEL_WIDTH-1:0] in_pixel_y,
    input  wire [`PIXEL_WIDTH-1:0] in_pixel_u,
    input  wire [`PIXEL_WIDTH-1:0] in_pixel_v,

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
    input  wire signed [3:0] cfg_db_beta_offset_div2,
    input  wire signed [3:0] cfg_db_tc_offset_div2,
    input  wire [11:0]  cfg_crop_right_px,
    input  wire [11:0]  cfg_crop_bottom_px,
    output wire [15:0]  status_vbv_fullness_pct
);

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
        if (`PIXEL_WIDTH != 8 && `PIXEL_WIDTH != 10) begin
            $fatal(1, "[CONFIG ERROR] PIXEL_WIDTH (%0d) unsupported! Must be 8 or 10.", `PIXEL_WIDTH);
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
    reg               idct_active;

    //-------------------------------------------------------------------------
    // 1. Top-Level Control (GOP & Slice)
    //-------------------------------------------------------------------------
    wire        gop_frame_start;
    wire [9:0]  gop_frame_poc;
    wire [1:0]  gop_frame_slice_type;
    wire [2:0]  gop_temporal_id;
    wire [5:0]  gop_nal_type;
    wire        gop_frame_done;

    wire        alloc_valid;
    wire        alloc_ready;
    wire [9:0]  alloc_poc;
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

    wire [14:0] ref_l0;
    wire [14:0] ref_l1;
    wire [2:0]  ref_l0_count;
    wire [2:0]  ref_l1_count;
    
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

    wire        pu_valid;
    wire [5:0]  pu_x;
    wire [5:0]  pu_y;
    wire        tu_ready_signal; // Explicit declaration

    wire        tu_valid;
    wire [5:0]  tu_x;
    wire [5:0]  tu_y;
    wire [2:0]  tu_size_log2;
    wire        tu_is_last_in_cu;
    wire [1:0]  tu_comp;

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
    wire [159:0] mc_pred_y_flat;

    wire        intra_pred_valid;
    wire [`PIXEL_WIDTH-1:0] intra_pred_pixel;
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
    wire [`PIXEL_WIDTH-1:0] inter_pred_pixel;
    wire        cabac_coeff_done;
    wire        cabac_cu_done;
    wire        master_cu_ready;
    // FSM States for CABAC Frontend (FE) & Backend (BE)
    localparam [3:0] CABAC_IDLE             = 4'd0;
    localparam [3:0] CABAC_WAIT_CU_DONE     = 4'd1;
    localparam [3:0] CABAC_WAIT_PRED        = 4'd2;
    localparam [3:0] CABAC_WAIT_PRED_DONE   = 4'd3;
    localparam [3:0] CABAC_WAIT_COEFF       = 4'd4;
    localparam [3:0] CABAC_WAIT_COEFF_DONE  = 4'd6;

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
    wire signed [15:0] dct_in_data [0:31][0:31];

    wire        dct_out_valid;
    wire signed [15:0] dct_out_data [0:31][0:31];
    wire [2:0]  dct_out_tu_size_log2;

    wire        quant_out_valid_0;
    wire [15:0] quant_out_level_0;
    wire [9:0]  quant_out_scan_idx_0;
    wire        quant_out_last_0;
    wire        quant_out_valid_1;
    wire [15:0] quant_out_level_1;
    wire [9:0]  quant_out_scan_idx_1;

    wire        inv_quant_out_valid_0;
    wire [15:0] inv_quant_out_coeff_0;
    wire        inv_quant_out_valid_1;
    wire [15:0] inv_quant_out_coeff_1;

    wire        idct_out_valid;
    wire [2:0]  idct_out_tu_size_log2;
    wire [16383:0] idct_in_data_flat;
    wire [4:0]  idct_p2s_x_next;
    wire [4:0]  idct_p2s_y_next;
    wire [9:0]  idct_out_x;
    wire [9:0]  idct_out_y;

    //-------------------------------------------------------------------------
    // 5. Residual Subtractor & Reconstruction
    //-------------------------------------------------------------------------
    wire        orig_valid;
    wire [`PIXEL_WIDTH-1:0] orig_pixel;
    wire        pred_valid;
    wire [`PIXEL_WIDTH-1:0] pred_pixel;
    wire [9:0]  pred_x;
    wire [9:0]  pred_y;

    wire [15:0] residual_data; // Debug: driven after idct_p2s_coeff is declared
    
    wire        recon_out_valid;
    wire [`PIXEL_WIDTH-1:0] recon_out_pixel;
    wire [5:0]  recon_out_x;
    wire [5:0]  recon_out_y;
    wire        recon_out_last;
    wire [1:0]  recon_out_comp;

    //-------------------------------------------------------------------------
    // 6. Memory & Frame Store
    //-------------------------------------------------------------------------
    wire        cache_valid;
    wire [`PIXEL_WIDTH-1:0] cache_pixel;
    wire [9:0]  cache_x;
    wire [9:0]  cache_y;
    wire [1:0]  cache_comp;

    wire        ref_req_valid;
    wire [9:0]  ref_req_x;
    wire [9:0]  ref_req_y;
    wire [1:0]  ref_req_comp;
    wire        ref_resp_valid;
    wire [`PIXEL_WIDTH-1:0] ref_resp_data;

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
    wire [`PIXEL_WIDTH-1:0] deblock_pix_wr_data;
    wire [9:0]  deblock_pix_wr_x;
    wire [9:0]  deblock_pix_wr_y;
    wire        deblock_ctu_done;

    wire        sao_pix_rd_valid;
    wire [9:0]  sao_pix_rd_x;
    wire [9:0]  sao_pix_rd_y;
    wire        sao_pix_wr_valid;
    wire [`PIXEL_WIDTH-1:0] sao_pix_wr_data;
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
        .cfg_gop_structure(cfg_gop_structure),
        .encode_start     (encode_start),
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
    assign status_vbv_fullness_pct = rc_vbv_fullness;

    // G-01 / G-02 / Phase 2 X/Z-safe configuration conditioning & Suffix SEI hash hooks
    wire        eff_aud_enable      = (cfg_aud_enable === 1'b1);
    wire        eff_vui_enable      = (cfg_vui_enable === 1'b1);
    wire        eff_sei_hash_enable = (cfg_sei_hash_enable === 1'b1);
    wire        eff_mvd_l1_zero     = (cfg_mvd_l1_zero === 1'b1);
    wire        eff_db_ctrl_en      = (cfg_db_ctrl_en === 1'b1);
    wire        eff_rt_fast_mode    = (cfg_rt_fast_mode === 1'b1);
    wire        db_beta_known       = (^cfg_db_beta_offset_div2 === 1'b0) || (^cfg_db_beta_offset_div2 === 1'b1);
    wire        db_tc_known         = (^cfg_db_tc_offset_div2   === 1'b0) || (^cfg_db_tc_offset_div2   === 1'b1);
    wire signed [3:0] eff_db_beta_offset_div2 = db_beta_known ? cfg_db_beta_offset_div2 : 4'sd0;
    wire signed [3:0] eff_db_tc_offset_div2   = db_tc_known   ? cfg_db_tc_offset_div2   : 4'sd0;
    wire        crop_r_known        = (^cfg_crop_right_px  === 1'b0) || (^cfg_crop_right_px  === 1'b1);
    wire        crop_b_known        = (^cfg_crop_bottom_px === 1'b0) || (^cfg_crop_bottom_px === 1'b1);
    wire [11:0] eff_crop_right_px   = crop_r_known ? cfg_crop_right_px  : 12'd0;
    wire [11:0] eff_crop_bottom_px  = crop_b_known ? cfg_crop_bottom_px : 12'd0;

    wire        pic_hash_active;
    wire        pic_hash_rd_slot;
    wire [23:0] pic_hash_rd_addr_y;
    wire [23:0] pic_hash_rd_addr_c;
    wire        pic_hash_valid;
    wire [31:0] pic_hash_y;
    wire [31:0] pic_hash_cb;
    wire [31:0] pic_hash_cr;

    slice_controller #(
        .FRAME_WIDTH      (FRAME_WIDTH),
        .FRAME_HEIGHT     (FRAME_HEIGHT)
    ) u_slice_controller (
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
        .pic_hash_valid     (pic_hash_valid),
        .pic_hash_y         (pic_hash_y),
        .pic_hash_cb        (pic_hash_cb),
        .pic_hash_cr        (pic_hash_cr),
        .frame_done         (slice_frame_done),
        .ctu_frame_start    (ctu_frame_start),
        .ctu_frame_done     (cabac_flush_done),
        .nal_start          (nal_start),
        .out_nal_type       (nal_type),
        .out_temporal_id    (nal_temporal_id),
        .nal_end            (nal_end),
        .nal_ready          (nal_writer_ready),
        .rbsp_valid         (rbsp_valid),
        .rbsp_ready         (rbsp_ready),
        .rbsp_byte          (rbsp_byte),
        .rbsp_last          (rbsp_last)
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
        .vbv_fullness_pct    (rc_vbv_fullness)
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
    reg p2s_active;
    reg idct_p2s_active;
    ctu_raster_scan #(
        .FRAME_WIDTH      (FRAME_WIDTH),
        .FRAME_HEIGHT     (FRAME_HEIGHT)
    ) u_ctu_raster_scan (
        .clk              (clk),
        .rst_n            (rst_n),
        .frame_start      (deferred_frame_start),
        .frame_poc        (gop_frame_poc),
        .frame_slice_type (gop_frame_slice_type),
        .frame_qp_in      (rc_frame_qp),
        .ctu_valid        (ctu_valid),
        .ctu_ready        (ctu_ready),
        .ctu_addr         (ctu_addr),
        .ctu_x            (ctu_x),
        .ctu_y            (ctu_y),
        .poc              (ctu_poc),
        .slice_type       (ctu_slice_type),
        .qp               (ctu_qp),
        .frame_width_px   (frame_width_px),
        .frame_height_px  (frame_height_px),
        .is_first_in_row  (),
        .is_last_in_row   (),
        .is_last_ctu      (is_last_ctu),
        .frame_active     (ctu_frame_active),
        .frame_done       (ctu_frame_done)
    );

    // Moved cabac_cu_ready down after cabac_state declaration
    wire pu_cu_splitter_cu_ready;
    wire leaf_cu_start = split_ready && (!split_flag || cu_depth == 2'd3);
    wire node_split_start = split_ready && split_flag && cu_depth < 2'd3;

    reg [2:0] tu_fifo_count;
    reg [1:0] tu_fifo_wr_ptr;
    reg [1:0] tu_fifo_rd_ptr;
    reg       tu_fifo_is_last [0:3];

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

    assign master_cu_ready = leaf_cu_start
                           ? (pu_cu_splitter_cu_ready && cabac_cu_ready && tq_cu_idle && (md_mode_valid || md_result_latched))
                           : node_split_start
                           ? (pu_cu_splitter_cu_ready && cabac_cu_ready && tq_cu_idle)
                           : 1'b0;
    wire trigger_cu = (leaf_cu_start || node_split_start) && master_cu_ready;
    wire trigger_leaf_cu = leaf_cu_start && master_cu_ready;

    // synthesis translate_off
`ifndef QUIET_SIM
    always @(posedge clk) begin
        if (trigger_cu)
            $display("Time=%0t: [TRIGGER_CU] leaf=%b node_split=%b cu_depth=%0d split_flag=%b cabac_ready=%b master_cu_ready=%b",
                     $time, leaf_cu_start, node_split_start, cu_depth, split_flag, cabac_cu_ready, master_cu_ready);
        // if (split_ready && !trigger_cu)
        //     $display("Time=%0t: [SPLIT_READY_BLOCKED] leaf=%b node_split=%b cu_depth=%0d split_flag=%b cabac_ready=%b cabac_state=%0d",
        //              $time, leaf_cu_start, node_split_start, cu_depth, split_flag, cabac_cu_ready, cabac_state);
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
    wire [19:0]        search_best_merge_sad;

    wire        merge_s2_valid_out;
    wire [4:0]  merge_valid_s2_bus;
    wire [9:0]  merge_dir_s2_flat;
    wire [59:0] merge_mv_l0_x_s2_flat, merge_mv_l0_y_s2_flat;
    wire [59:0] merge_mv_l1_x_s2_flat, merge_mv_l1_y_s2_flat;
    wire [19:0] merge_ref_l0_s2_flat,  merge_ref_l1_s2_flat;

    reg         md_latched_is_intra;
    reg [5:0]   md_latched_intra_mode;
    reg [2:0]   md_latched_chroma_pred_mode;
    reg [5:0]   md_latched_chroma_dir;
    reg         md_latched_skip_flag;
    reg         md_latched_merge_flag;
    reg [2:0]   md_latched_merge_idx;
    reg [11:0]  md_latched_inter_mv_x;
    reg [11:0]  md_latched_inter_mv_y;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            md_latched_is_intra   <= 1'b1;
            md_latched_intra_mode <= 6'd0;
            md_latched_chroma_pred_mode <= 3'd4;
            md_latched_chroma_dir       <= 6'd0;
            md_latched_skip_flag  <= 1'b0;
            md_latched_merge_flag <= 1'b0;
            md_latched_merge_idx  <= 3'd0;
            md_latched_inter_mv_x <= 12'd0;
            md_latched_inter_mv_y <= 12'd0;
        end else if (md_mode_valid) begin
            md_latched_is_intra   <= md_best_is_intra;
            md_latched_intra_mode <= md_best_intra_mode;
            md_latched_chroma_pred_mode <= rmd_best_chroma_pred_mode;
            md_latched_chroma_dir       <= rmd_best_chroma_dir;
            md_latched_skip_flag  <= md_best_skip_flag;
            md_latched_merge_flag <= md_best_merge_flag;
            md_latched_merge_idx  <= md_best_merge_idx;
            md_latched_inter_mv_x <= md_best_inter_mv_x;
            md_latched_inter_mv_y <= md_best_inter_mv_y;
        end
    end

    wire        md_eff_is_intra          = md_mode_valid ? md_best_is_intra          : md_latched_is_intra;
    wire [5:0]  md_eff_intra_mode        = md_mode_valid ? md_best_intra_mode        : md_latched_intra_mode;
    wire [2:0]  md_eff_chroma_pred_mode  = md_mode_valid ? rmd_best_chroma_pred_mode : md_latched_chroma_pred_mode;
    wire [5:0]  md_eff_chroma_dir        = md_mode_valid ? rmd_best_chroma_dir       : md_latched_chroma_dir;
    wire        md_eff_skip_flag         = md_mode_valid ? md_best_skip_flag         : md_latched_skip_flag;
    wire        md_eff_merge_flag        = md_mode_valid ? md_best_merge_flag        : md_latched_merge_flag;
    wire [2:0]  md_eff_merge_idx         = md_mode_valid ? md_best_merge_idx         : md_latched_merge_idx;
    wire [11:0] md_eff_inter_mv_x        = md_mode_valid ? md_best_inter_mv_x        : md_latched_inter_mv_x;
    wire [11:0] md_eff_inter_mv_y        = md_mode_valid ? md_best_inter_mv_y        : md_latched_inter_mv_y;

    wire [1:0]  s2_sel_dir  = merge_dir_s2_flat   [md_eff_merge_idx*2  +: 2];
    wire signed [11:0] s2_sel_mv0x = merge_mv_l0_x_s2_flat[md_eff_merge_idx*12 +: 12];
    wire signed [11:0] s2_sel_mv0y = merge_mv_l0_y_s2_flat[md_eff_merge_idx*12 +: 12];
    wire signed [11:0] s2_sel_mv1x = merge_mv_l1_x_s2_flat[md_eff_merge_idx*12 +: 12];
    wire signed [11:0] s2_sel_mv1y = merge_mv_l1_y_s2_flat[md_eff_merge_idx*12 +: 12];

    wire [1:0]  md_cu_eff_inter_dir = md_eff_is_intra   ? 2'd0 :
                                      md_eff_merge_flag ? s2_sel_dir :
                                                          search_best_inter_dir;
    wire signed [11:0] md_cu_eff_mv_l0_x = md_eff_is_intra   ? 12'sd0 :
                                           md_eff_merge_flag ? s2_sel_mv0x :
                                           (search_best_inter_dir == 2'd1) ? 12'sd0 : md_eff_inter_mv_x;
    wire signed [11:0] md_cu_eff_mv_l0_y = md_eff_is_intra   ? 12'sd0 :
                                           md_eff_merge_flag ? s2_sel_mv0y :
                                           (search_best_inter_dir == 2'd1) ? 12'sd0 : md_eff_inter_mv_y;
    wire signed [11:0] md_cu_eff_mv_l1_x = md_eff_is_intra   ? 12'sd0 :
                                           md_eff_merge_flag ? s2_sel_mv1x :
                                                               search_best_mv_l1_x;
    wire signed [11:0] md_cu_eff_mv_l1_y = md_eff_is_intra   ? 12'sd0 :
                                           md_eff_merge_flag ? s2_sel_mv1y :
                                                               search_best_mv_l1_y;
    wire md_cu_eff_mvp_l0 = (!md_eff_is_intra && !md_eff_merge_flag && (md_cu_eff_inter_dir != 2'd1)) ? search_best_mvp_flag_l0 : 1'b0;
    wire md_cu_eff_mvp_l1 = (!md_eff_is_intra && !md_eff_merge_flag && (md_cu_eff_inter_dir != 2'd0)) ? search_best_mvp_flag_l1 : 1'b0;
    wire signed [11:0] md_cu_eff_mvd_l0_x = $signed(md_cu_eff_mv_l0_x) - (md_cu_eff_mvp_l0 ? mvp_x_qp_c1 : mvp_x_qp);
    wire signed [11:0] md_cu_eff_mvd_l0_y = $signed(md_cu_eff_mv_l0_y) - (md_cu_eff_mvp_l0 ? mvp_y_qp_c1 : mvp_y_qp);
    wire signed [11:0] md_cu_eff_mvd_l1_x = (eff_mvd_l1_zero && (md_cu_eff_inter_dir == 2'd2)) ? 12'sd0 :
                                            ($signed(md_cu_eff_mv_l1_x) - (md_cu_eff_mvp_l1 ? mvp_l1_x_qp_c1 : mvp_l1_x_qp_c0));
    wire signed [11:0] md_cu_eff_mvd_l1_y = (eff_mvd_l1_zero && (md_cu_eff_inter_dir == 2'd2)) ? 12'sd0 :
                                            ($signed(md_cu_eff_mv_l1_y) - (md_cu_eff_mvp_l1 ? mvp_l1_y_qp_c1 : mvp_l1_y_qp_c0));

    // TQ-domain leaf CU context (updated strictly on trigger_leaf_cu)
    reg         latched_cu_is_intra;
    reg [5:0]   latched_cu_intra_mode;
    reg [5:0]   latched_cu_chroma_dir;
    reg         latched_cu_skip;
    reg         latched_cu_merge;
    reg [1:0]   latched_cu_inter_dir;
    reg signed [11:0]  latched_cu_mv_x;
    reg signed [11:0]  latched_cu_mv_y;
    reg signed [11:0]  latched_cu_mv_l1_x;
    reg signed [11:0]  latched_cu_mv_l1_y;
    reg [5:0]   latched_cu_ctu_x;
    reg [5:0]   latched_cu_ctu_y;
    
    // Forward declaration of cu_split_ctx (derived below from ctu_depth_map)
    wire [1:0]  cu_split_ctx;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            latched_cu_is_intra         <= 1'b1;
            latched_cu_intra_mode       <= 6'd0;
            latched_cu_chroma_dir       <= 6'd0;
            latched_cu_skip             <= 1'b0;
            latched_cu_merge            <= 1'b0;
            latched_cu_inter_dir        <= 2'd0;
            latched_cu_mv_x             <= 12'd0;
            latched_cu_mv_y             <= 12'd0;
            latched_cu_mv_l1_x          <= 12'd0;
            latched_cu_mv_l1_y          <= 12'd0;
            latched_cu_ctu_x            <= 6'd0;
            latched_cu_ctu_y            <= 6'd0;
        end else if (trigger_leaf_cu) begin
            latched_cu_is_intra         <= md_eff_is_intra;
            latched_cu_intra_mode       <= md_eff_intra_mode;
            latched_cu_chroma_dir       <= md_eff_chroma_dir;
            latched_cu_skip             <= md_eff_skip_flag;
            latched_cu_merge            <= md_eff_merge_flag;
            latched_cu_inter_dir        <= md_cu_eff_inter_dir;
            latched_cu_mv_x             <= md_cu_eff_mv_l0_x;
            latched_cu_mv_y             <= md_cu_eff_mv_l0_y;
            latched_cu_mv_l1_x          <= md_cu_eff_mv_l1_x;
            latched_cu_mv_l1_y          <= md_cu_eff_mv_l1_y;
            latched_cu_ctu_x            <= ctu_x;
            latched_cu_ctu_y            <= ctu_y;
        end
    end

    wire ctu_pixels_ready;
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
        .ctu_valid        (ctu_valid && ctu_pixels_ready),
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
        .split_ready      (split_ready)
    );


    pu_cu_splitter u_pu_cu_splitter (
        .clk              (clk),
        .rst_n            (rst_n),
        .cu_valid         (trigger_leaf_cu), // Starts perfectly in sync with CABAC (leaf CUs only)
        .cu_ready         (pu_cu_splitter_cu_ready),
        .cu_x             (cu_x[5:0]),
        .cu_y             (cu_y[5:0]),
        .cu_size          (cu_size),
        .cu_depth         (cu_depth[1:0]),
        .part_mode        (3'd0), // 2Nx2N
        .skip_flag        (1'b0), // Catch #3: emit TU shells for pred+0 recon on cu_skip_flag=1
        .pu_valid         (pu_valid),
        .pu_ready         (1'b1),
        .pu_x             (pu_x),
        .pu_y             (pu_y),
        .tu_split_fb_valid(1'b1),
        .tu_split_fb_flag (1'b0),
        .tu_split_fb_ready(),
        .tu_valid         (tu_valid),
        .tu_ready         (tu_ready_signal),
        .tu_x             (tu_x),
        .tu_y             (tu_y),
        .tu_size_log2     (tu_size_log2),
        .tu_comp          (tu_comp),
        .tu_is_last_in_cu (tu_is_last_in_cu)
    );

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
    wire [19:0] search_best_sad;
    
    wire [31:0] md_best_rd_cost;
    
    // -------------------------------------------------------------------------
    // Dual-List Spatial Neighbor Tracking for AMVP / Merge (D-01 + G-16)
    // -------------------------------------------------------------------------
    reg        ctu_nbr_pred_l0  [0:7][0:7];
    reg        ctu_nbr_pred_l1  [0:7][0:7];
    reg [11:0] ctu_nbr_mv_x     [0:7][0:7];
    reg [11:0] ctu_nbr_mv_y     [0:7][0:7];
    reg [11:0] ctu_nbr_mv_l1_x  [0:7][0:7];
    reg [11:0] ctu_nbr_mv_l1_y  [0:7][0:7];
    reg        ctu_nbr_coded    [0:7][0:7];

    reg        left_col_pred_l0 [0:7];
    reg        left_col_pred_l1 [0:7];
    reg [11:0] left_col_mv_x    [0:7];
    reg [11:0] left_col_mv_y    [0:7];
    reg [11:0] left_col_mv_l1_x [0:7];
    reg [11:0] left_col_mv_l1_y [0:7];
    reg        left_col_valid   [0:7];

    reg        cur_right_col_pred_l0 [0:7];
    reg        cur_right_col_pred_l1 [0:7];
    reg [11:0] cur_right_col_mv_x    [0:7];
    reg [11:0] cur_right_col_mv_y    [0:7];
    reg [11:0] cur_right_col_mv_l1_x [0:7];
    reg [11:0] cur_right_col_mv_l1_y [0:7];
    reg        cur_right_col_valid   [0:7];

    reg        above_row_pred_l0  [0:(CTU_COLS*8)-1];
    reg        above_row_pred_l1  [0:(CTU_COLS*8)-1];
    reg [11:0] above_row_mv_x     [0:(CTU_COLS*8)-1];
    reg [11:0] above_row_mv_y     [0:(CTU_COLS*8)-1];
    reg [11:0] above_row_mv_l1_x  [0:(CTU_COLS*8)-1];
    reg [11:0] above_row_mv_l1_y  [0:(CTU_COLS*8)-1];
    reg        above_row_valid    [0:(CTU_COLS*8)-1];

    reg        top_left_nbr_valid, top_left_nbr_pred_l0, top_left_nbr_pred_l1;
    reg [11:0] top_left_nbr_mv_x,  top_left_nbr_mv_y, top_left_nbr_mv_l1_x, top_left_nbr_mv_l1_y;
    reg        saved_above_br_valid, saved_above_br_pred_l0, saved_above_br_pred_l1;
    reg [11:0] saved_above_br_mv_x,  saved_above_br_mv_y, saved_above_br_mv_l1_x, saved_above_br_mv_l1_y;

    wire [2:0] cur_bx = cu_x[5:3];
    wire [2:0] cur_by = cu_y[5:3];
    wire [3:0] cur_bs = (cu_size >= 7'd64) ? 4'd8 :
                        (cu_size >= 7'd32) ? 4'd4 :
                        (cu_size >= 7'd16) ? 4'd2 : 4'd1;

    wire signed [4:0] nbr_a1_x = $signed({1'b0, cur_bx}) - 5'sd1;
    wire signed [4:0] nbr_a1_y = $signed({1'b0, cur_by}) + $signed({1'b0, cur_bs}) - 5'sd1;

    wire signed [4:0] nbr_a0_x = $signed({1'b0, cur_bx}) - 5'sd1;
    wire signed [4:0] nbr_a0_y = $signed({1'b0, cur_by}) + $signed({1'b0, cur_bs});

    wire signed [4:0] nbr_b1_x = $signed({1'b0, cur_bx}) + $signed({1'b0, cur_bs}) - 5'sd1;
    wire signed [4:0] nbr_b1_y = $signed({1'b0, cur_by}) - 5'sd1;

    wire signed [4:0] nbr_b0_x = $signed({1'b0, cur_bx}) + $signed({1'b0, cur_bs});
    wire signed [4:0] nbr_b0_y = $signed({1'b0, cur_by}) - 5'sd1;

    wire signed [4:0] nbr_b2_x = $signed({1'b0, cur_bx}) - 5'sd1;
    wire signed [4:0] nbr_b2_y = $signed({1'b0, cur_by}) - 5'sd1;

    // 50-bit packed dual-list record: {pred_l0[1b], pred_l1[1b], mv0_x[12b], mv0_y[12b], mv1_x[12b], mv1_y[12b]}
    // Generate-based continuous lookup ensures direct IEEE-1800 sensitivity to all CTU/border neighbor arrays.
    wire signed [4:0] nbr_q_x [0:4];
    wire signed [4:0] nbr_q_y [0:4];
    assign nbr_q_x[0] = nbr_a1_x; assign nbr_q_y[0] = nbr_a1_y;
    assign nbr_q_x[1] = nbr_a0_x; assign nbr_q_y[1] = nbr_a0_y;
    assign nbr_q_x[2] = nbr_b1_x; assign nbr_q_y[2] = nbr_b1_y;
    assign nbr_q_x[3] = nbr_b0_x; assign nbr_q_y[3] = nbr_b0_y;
    assign nbr_q_x[4] = nbr_b2_x; assign nbr_q_y[4] = nbr_b2_y;

    wire [8:0] nbr_above_nxt_idx = (({1'b0, ctu_x} + 7'd1) < CTU_COLS) ? {ctu_x + 6'd1, 3'd0} : 9'd0;
    wire [49:0] info_nbr [0:4];

    genvar gn_q;
    generate
        for (gn_q = 0; gn_q < 5; gn_q = gn_q + 1) begin : gen_nbr_query
            wire signed [4:0] qx = nbr_q_x[gn_q];
            wire signed [4:0] qy = nbr_q_y[gn_q];
            wire [2:0] q_qx3 = qx[2:0];
            wire [2:0] q_qy3 = qy[2:0];
            wire [8:0] q_above_cur_idx = ({1'b0, ctu_x} < CTU_COLS) ? {ctu_x, q_qx3} : 9'd0;
            wire [8:0] q_above_idx     = (qx == 5'sd8) ? nbr_above_nxt_idx : q_above_cur_idx;

            wire q_hit_above_cur = (qy < 5'sd0) && (ctu_y > 6'd0) && (qx >= 5'sd0) && (qx < 5'sd8) &&
                                   ({ctu_x, q_qx3, 3'd0} < FRAME_WIDTH) && above_row_valid[q_above_cur_idx];
            wire q_hit_above_nxt = (qy < 5'sd0) && (ctu_y > 6'd0) && (qx == 5'sd8) &&
                                   (({1'b0, ctu_x} + 7'd1) < CTU_COLS) &&
                                   ({ctu_x + 6'd1, 3'd0, 3'd0} < FRAME_WIDTH) && above_row_valid[nbr_above_nxt_idx];
            wire q_hit_tl        = (qy < 5'sd0) && (ctu_y > 6'd0) && (qx == -5'sd1) && (ctu_x > 6'd0) && top_left_nbr_valid;
            wire q_hit_left      = (qy >= 5'sd0) && (qx < 5'sd0) && (ctu_x > 6'd0) && (qy < 5'sd8) &&
                                   ({ctu_y, q_qy3, 3'd0} < FRAME_HEIGHT) && left_col_valid[q_qy3];
            wire q_hit_cur       = (qx >= 5'sd0) && (qx < 5'sd8) && (qy >= 5'sd0) && (qy < 5'sd8) &&
                                   ({ctu_x, q_qx3, 3'd0} < FRAME_WIDTH) && ({ctu_y, q_qy3, 3'd0} < FRAME_HEIGHT) &&
                                   ctu_nbr_coded[q_qy3][q_qx3];

            wire [49:0] q_rec_above = {
                above_row_pred_l0[q_above_idx], above_row_pred_l1[q_above_idx],
                above_row_mv_x[q_above_idx],    above_row_mv_y[q_above_idx],
                above_row_mv_l1_x[q_above_idx], above_row_mv_l1_y[q_above_idx]
            };
            wire [49:0] q_rec_tl = {
                top_left_nbr_pred_l0, top_left_nbr_pred_l1,
                top_left_nbr_mv_x,    top_left_nbr_mv_y,
                top_left_nbr_mv_l1_x, top_left_nbr_mv_l1_y
            };
            wire [49:0] q_rec_left = {
                left_col_pred_l0[q_qy3], left_col_pred_l1[q_qy3],
                left_col_mv_x[q_qy3],    left_col_mv_y[q_qy3],
                left_col_mv_l1_x[q_qy3], left_col_mv_l1_y[q_qy3]
            };
            wire [49:0] q_rec_cur = {
                ctu_nbr_pred_l0[q_qy3][q_qx3], ctu_nbr_pred_l1[q_qy3][q_qx3],
                ctu_nbr_mv_x[q_qy3][q_qx3],    ctu_nbr_mv_y[q_qy3][q_qx3],
                ctu_nbr_mv_l1_x[q_qy3][q_qx3], ctu_nbr_mv_l1_y[q_qy3][q_qx3]
            };

            assign info_nbr[gn_q] = (q_hit_above_cur || q_hit_above_nxt) ? q_rec_above :
                                    q_hit_tl   ? q_rec_tl   :
                                    q_hit_left ? q_rec_left :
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
    wire [4:0]  top_nbr_inter      = top_nbr_pred_l0 | top_nbr_pred_l1;
    wire [59:0] top_nbr_mv_x_bus   = {info_B2[47:36], info_B0[47:36], info_B1[47:36], info_A0[47:36], info_A1[47:36]};
    wire [59:0] top_nbr_mv_y_bus   = {info_B2[35:24], info_B0[35:24], info_B1[35:24], info_A0[35:24], info_A1[35:24]};
    wire [59:0] top_nbr_mv_l1_x_bus= {info_B2[23:12], info_B0[23:12], info_B1[23:12], info_A0[23:12], info_A1[23:12]};
    wire [59:0] top_nbr_mv_l1_y_bus= {info_B2[11:0],  info_B0[11:0],  info_B1[11:0],  info_A0[11:0],  info_A1[11:0]};

    wire [4:0]  merge_valid_bus;
    wire [59:0] merge_mv_x_flat;
    wire [59:0] merge_mv_y_flat;
    wire [19:0] merge_ref_flat;
    wire        amvp_valid_out;

    mvp_predictor #(
        .MV_W      (12),
        .RIF_W     (4),
        .N_MERGE   (5),
        .N_NBR     (5)
    ) u_mvp_predictor (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .valid_in              (cu_valid),
        .target_ref_idx        (4'd0),
        .nbr_inter             (top_nbr_inter),
        .nbr_mv_x_flat         (top_nbr_mv_x_bus),
        .nbr_mv_y_flat         (top_nbr_mv_y_bus),
        .nbr_ref_flat          (20'd0),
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
        .nbr_pred_l0           (top_nbr_pred_l0),
        .nbr_pred_l1           (top_nbr_pred_l1),
        .nbr_mv_l1_x_flat      (top_nbr_mv_l1_x_bus),
        .nbr_mv_l1_y_flat      (top_nbr_mv_l1_y_bus),
        .nbr_ref_l1_flat       (20'd0),
        .amvp_mv_l1_x_flat     (amvp_mv_l1_x_flat),
        .amvp_mv_l1_y_flat     (amvp_mv_l1_y_flat),
        .merge_valid_out       (merge_s2_valid_out),
        .merge_valid_s2        (merge_valid_s2_bus),
        .merge_dir_s2_flat     (merge_dir_s2_flat),
        .merge_mv_l0_x_s2_flat (merge_mv_l0_x_s2_flat),
        .merge_mv_l0_y_s2_flat (merge_mv_l0_y_s2_flat),
        .merge_mv_l1_x_s2_flat (merge_mv_l1_x_s2_flat),
        .merge_mv_l1_y_s2_flat (merge_mv_l1_y_s2_flat),
        .merge_ref_l0_s2_flat  (merge_ref_l0_s2_flat),
        .merge_ref_l1_s2_flat  (merge_ref_l1_s2_flat)
    );

    integer ui, uj;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            top_left_nbr_valid    <= 1'b0;
            top_left_nbr_pred_l0  <= 1'b0;
            top_left_nbr_pred_l1  <= 1'b0;
            top_left_nbr_mv_x     <= 12'd0;
            top_left_nbr_mv_y     <= 12'd0;
            top_left_nbr_mv_l1_x  <= 12'd0;
            top_left_nbr_mv_l1_y  <= 12'd0;
            saved_above_br_valid  <= 1'b0;
            saved_above_br_pred_l0<= 1'b0;
            saved_above_br_pred_l1<= 1'b0;
            saved_above_br_mv_x   <= 12'd0;
            saved_above_br_mv_y   <= 12'd0;
            saved_above_br_mv_l1_x<= 12'd0;
            saved_above_br_mv_l1_y<= 12'd0;
            for (ui = 0; ui < 8; ui = ui + 1) begin
                left_col_valid[ui]       <= 1'b0;
                left_col_pred_l0[ui]     <= 1'b0;
                left_col_pred_l1[ui]     <= 1'b0;
                left_col_mv_x[ui]        <= 12'd0;
                left_col_mv_y[ui]        <= 12'd0;
                left_col_mv_l1_x[ui]     <= 12'd0;
                left_col_mv_l1_y[ui]     <= 12'd0;
                cur_right_col_valid[ui]  <= 1'b0;
                cur_right_col_pred_l0[ui]<= 1'b0;
                cur_right_col_pred_l1[ui]<= 1'b0;
                cur_right_col_mv_x[ui]   <= 12'd0;
                cur_right_col_mv_y[ui]   <= 12'd0;
                cur_right_col_mv_l1_x[ui]<= 12'd0;
                cur_right_col_mv_l1_y[ui]<= 12'd0;
                for (uj = 0; uj < 8; uj = uj + 1) begin
                    ctu_nbr_coded[ui][uj]   <= 1'b0;
                    ctu_nbr_pred_l0[ui][uj] <= 1'b0;
                    ctu_nbr_pred_l1[ui][uj] <= 1'b0;
                    ctu_nbr_mv_x[ui][uj]    <= 12'd0;
                    ctu_nbr_mv_y[ui][uj]    <= 12'd0;
                    ctu_nbr_mv_l1_x[ui][uj] <= 12'd0;
                    ctu_nbr_mv_l1_y[ui][uj] <= 12'd0;
                end
            end
            for (ui = 0; ui < (CTU_COLS*8); ui = ui + 1) begin
                above_row_valid[ui]   <= 1'b0;
                above_row_pred_l0[ui] <= 1'b0;
                above_row_pred_l1[ui] <= 1'b0;
                above_row_mv_x[ui]    <= 12'd0;
                above_row_mv_y[ui]    <= 12'd0;
                above_row_mv_l1_x[ui] <= 12'd0;
                above_row_mv_l1_y[ui] <= 12'd0;
            end
        end else begin
            if (ctu_partitioner_accepted) begin
                for (ui = 0; ui < 8; ui = ui + 1) begin
                    for (uj = 0; uj < 8; uj = uj + 1) begin
                        ctu_nbr_coded[ui][uj] <= 1'b0;
                    end
                    cur_right_col_valid[ui] <= 1'b0;
                end
                if (ctu_x == 6'd0) begin
                    for (ui = 0; ui < 8; ui = ui + 1) begin
                        left_col_valid[ui] <= 1'b0;
                    end
                    top_left_nbr_valid    <= 1'b0;
                    top_left_nbr_pred_l0  <= 1'b0;
                    top_left_nbr_pred_l1  <= 1'b0;
                    top_left_nbr_mv_x     <= 12'd0;
                    top_left_nbr_mv_y     <= 12'd0;
                    top_left_nbr_mv_l1_x  <= 12'd0;
                    top_left_nbr_mv_l1_y  <= 12'd0;
                end else begin
                    for (ui = 0; ui < 8; ui = ui + 1) begin
                        left_col_valid[ui]   <= cur_right_col_valid[ui];
                        left_col_pred_l0[ui] <= cur_right_col_pred_l0[ui];
                        left_col_pred_l1[ui] <= cur_right_col_pred_l1[ui];
                        left_col_mv_x[ui]    <= cur_right_col_mv_x[ui];
                        left_col_mv_y[ui]    <= cur_right_col_mv_y[ui];
                        left_col_mv_l1_x[ui] <= cur_right_col_mv_l1_x[ui];
                        left_col_mv_l1_y[ui] <= cur_right_col_mv_l1_y[ui];
                    end
                    top_left_nbr_valid    <= saved_above_br_valid;
                    top_left_nbr_pred_l0  <= saved_above_br_pred_l0;
                    top_left_nbr_pred_l1  <= saved_above_br_pred_l1;
                    top_left_nbr_mv_x     <= saved_above_br_mv_x;
                    top_left_nbr_mv_y     <= saved_above_br_mv_y;
                    top_left_nbr_mv_l1_x  <= saved_above_br_mv_l1_x;
                    top_left_nbr_mv_l1_y  <= saved_above_br_mv_l1_y;
                end
                if (ctu_y == 6'd0) begin
                    saved_above_br_valid   <= 1'b0;
                    saved_above_br_pred_l0 <= 1'b0;
                    saved_above_br_pred_l1 <= 1'b0;
                    saved_above_br_mv_x    <= 12'd0;
                    saved_above_br_mv_y    <= 12'd0;
                    saved_above_br_mv_l1_x <= 12'd0;
                    saved_above_br_mv_l1_y <= 12'd0;
                end else begin
                    saved_above_br_valid   <= above_row_valid[{ctu_x, 3'd7}];
                    saved_above_br_pred_l0 <= above_row_pred_l0[{ctu_x, 3'd7}];
                    saved_above_br_pred_l1 <= above_row_pred_l1[{ctu_x, 3'd7}];
                    saved_above_br_mv_x    <= above_row_mv_x[{ctu_x, 3'd7}];
                    saved_above_br_mv_y    <= above_row_mv_y[{ctu_x, 3'd7}];
                    saved_above_br_mv_l1_x <= above_row_mv_l1_x[{ctu_x, 3'd7}];
                    saved_above_br_mv_l1_y <= above_row_mv_l1_y[{ctu_x, 3'd7}];
                end
                if (ctu_y == 6'd0 && ctu_x == 6'd0) begin
                    for (ui = 0; ui < (CTU_COLS*8); ui = ui + 1) begin
                        above_row_valid[ui] <= 1'b0;
                    end
                end
            end

            if (trigger_cu && !node_split_start) begin
                for (ui = 0; ui < 8; ui = ui + 1) begin
                    for (uj = 0; uj < 8; uj = uj + 1) begin
                        if (uj >= cur_bx && uj < (cur_bx + cur_bs) &&
                            ui >= cur_by && ui < (cur_by + cur_bs)) begin
                            ctu_nbr_coded[ui][uj]   <= 1'b1;
                            ctu_nbr_pred_l0[ui][uj] <= !md_eff_is_intra && (md_cu_eff_inter_dir != 2'd1);
                            ctu_nbr_pred_l1[ui][uj] <= !md_eff_is_intra && (md_cu_eff_inter_dir != 2'd0);
                            ctu_nbr_mv_x[ui][uj]    <= md_cu_eff_mv_l0_x;
                            ctu_nbr_mv_y[ui][uj]    <= md_cu_eff_mv_l0_y;
                            ctu_nbr_mv_l1_x[ui][uj] <= md_cu_eff_mv_l1_x;
                            ctu_nbr_mv_l1_y[ui][uj] <= md_cu_eff_mv_l1_y;

                            if (uj == 3'd7) begin
                                cur_right_col_valid[ui]   <= 1'b1;
                                cur_right_col_pred_l0[ui] <= !md_eff_is_intra && (md_cu_eff_inter_dir != 2'd1);
                                cur_right_col_pred_l1[ui] <= !md_eff_is_intra && (md_cu_eff_inter_dir != 2'd0);
                                cur_right_col_mv_x[ui]    <= md_cu_eff_mv_l0_x;
                                cur_right_col_mv_y[ui]    <= md_cu_eff_mv_l0_y;
                                cur_right_col_mv_l1_x[ui] <= md_cu_eff_mv_l1_x;
                                cur_right_col_mv_l1_y[ui] <= md_cu_eff_mv_l1_y;
                            end
                            if (ui == 3'd7) begin
                                above_row_valid[{ctu_x, uj[2:0]}]   <= 1'b1;
                                above_row_pred_l0[{ctu_x, uj[2:0]}] <= !md_eff_is_intra && (md_cu_eff_inter_dir != 2'd1);
                                above_row_pred_l1[{ctu_x, uj[2:0]}] <= !md_eff_is_intra && (md_cu_eff_inter_dir != 2'd0);
                                above_row_mv_x[{ctu_x, uj[2:0]}]    <= md_cu_eff_mv_l0_x;
                                above_row_mv_y[{ctu_x, uj[2:0]}]    <= md_cu_eff_mv_l0_y;
                                above_row_mv_l1_x[{ctu_x, uj[2:0]}] <= md_cu_eff_mv_l1_x;
                                above_row_mv_l1_y[{ctu_x, uj[2:0]}] <= md_cu_eff_mv_l1_y;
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
    reg         cu_luma_cbf;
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
    reg [2:0]   map_update_ref_l0_r, map_update_ref_l1_r;
    reg         map_update_bi_pred_r;

    reg         map_cbf_pending;
    reg [5:0]   map_cbf_pend_x, map_cbf_pend_y;
    reg [6:0]   map_cbf_pend_size;
    reg [1:0]   map_cbf_pend_comp;
    reg         map_cbf_pend_pred_mode;
    reg         map_cbf_pend_cbf;
    reg [5:0]   map_cbf_pend_qp;
    reg [15:0]  map_cbf_pend_mvx, map_cbf_pend_mvy;
    reg [15:0]  map_cbf_pend_mvx_l1, map_cbf_pend_mvy_l1;
    reg [2:0]   map_cbf_pend_ref_l0, map_cbf_pend_ref_l1;
    reg         map_cbf_pend_bi_pred;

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
            map_cbf_pending        <= 1'b0;
            map_cbf_pend_x         <= 6'd0;
            map_cbf_pend_y         <= 6'd0;
            map_cbf_pend_size      <= 7'd0;
            map_cbf_pend_comp      <= 2'd0;
            map_cbf_pend_pred_mode <= 1'b0;
            map_cbf_pend_cbf       <= 1'b0;
            map_cbf_pend_qp        <= 6'd0;
            map_cbf_pend_mvx       <= 16'd0;
            map_cbf_pend_mvy       <= 16'd0;
            map_cbf_pend_mvx_l1    <= 16'd0;
            map_cbf_pend_mvy_l1    <= 16'd0;
            map_cbf_pend_ref_l0    <= 3'd0;
            map_cbf_pend_ref_l1    <= 3'd0;
            map_cbf_pend_bi_pred   <= 1'b0;
        end else if (ctu_frame_start) begin
            map_update_valid_r     <= 1'b0;
            map_cbf_pending        <= 1'b0;
        end else begin
            map_update_valid_r <= 1'b0;
            if (md_mode_valid) begin
                map_update_valid_r     <= 1'b1;
                map_update_cbf_only_r  <= 1'b0;
                map_update_x_r         <= cu_x;
                map_update_y_r         <= cu_y;
                map_update_size_r      <= cu_size;
                map_update_comp_r      <= 2'd0;
                map_update_pred_mode_r <= md_best_is_intra;
                map_update_qp_r        <= ctu_qp;
                map_update_mvx_r       <= {{4{md_cu_eff_mv_l0_x[11]}}, md_cu_eff_mv_l0_x};
                map_update_mvy_r       <= {{4{md_cu_eff_mv_l0_y[11]}}, md_cu_eff_mv_l0_y};
                map_update_mvx_l1_r    <= {{4{md_cu_eff_mv_l1_x[11]}}, md_cu_eff_mv_l1_x};
                map_update_mvy_l1_r    <= {{4{md_cu_eff_mv_l1_y[11]}}, md_cu_eff_mv_l1_y};
                map_update_ref_l0_r    <= (md_best_is_intra || (md_cu_eff_inter_dir != 2'd1)) ? ref_l0[2:0] : 3'd7;
                map_update_ref_l1_r    <= (!md_best_is_intra && (md_cu_eff_inter_dir != 2'd0)) ? ref_l1[2:0] : 3'd7;
                map_update_bi_pred_r   <= !md_best_is_intra && (md_cu_eff_inter_dir == 2'd2);
                map_update_cbf_r       <= 1'b0;
                if (quant_out_valid_0 && quant_out_last_0) begin
                    map_cbf_pending        <= 1'b1;
                    map_cbf_pend_x         <= tq_tu_x;
                    map_cbf_pend_y         <= tq_tu_y;
                    map_cbf_pend_size      <= {4'd0, 3'd1} << dct_out_tu_size_log2;
                    map_cbf_pend_comp      <= tq_tu_comp;
                    map_cbf_pend_pred_mode <= latched_cu_is_intra;
                    map_cbf_pend_qp        <= ctu_qp;
                    map_cbf_pend_mvx       <= {{4{latched_cu_mv_x[11]}}, latched_cu_mv_x};
                    map_cbf_pend_mvy       <= {{4{latched_cu_mv_y[11]}}, latched_cu_mv_y};
                    map_cbf_pend_mvx_l1    <= {{4{latched_cu_mv_l1_x[11]}}, latched_cu_mv_l1_x};
                    map_cbf_pend_mvy_l1    <= {{4{latched_cu_mv_l1_y[11]}}, latched_cu_mv_l1_y};
                    map_cbf_pend_ref_l0    <= (latched_cu_is_intra || (latched_cu_inter_dir != 2'd1)) ? ref_l0[2:0] : 3'd7;
                    map_cbf_pend_ref_l1    <= (!latched_cu_is_intra && (latched_cu_inter_dir != 2'd0)) ? ref_l1[2:0] : 3'd7;
                    map_cbf_pend_bi_pred   <= !latched_cu_is_intra && (latched_cu_inter_dir == 2'd2);
                    map_cbf_pend_cbf       <= final_tu_nz;
                end
            end else if (map_cbf_pending) begin
                map_cbf_pending        <= 1'b0;
                map_update_valid_r     <= 1'b1;
                map_update_cbf_only_r  <= 1'b1;
                map_update_x_r         <= map_cbf_pend_x;
                map_update_y_r         <= map_cbf_pend_y;
                map_update_size_r      <= map_cbf_pend_size;
                map_update_comp_r      <= map_cbf_pend_comp;
                map_update_pred_mode_r <= map_cbf_pend_pred_mode;
                map_update_qp_r        <= map_cbf_pend_qp;
                map_update_mvx_r       <= map_cbf_pend_mvx;
                map_update_mvy_r       <= map_cbf_pend_mvy;
                map_update_mvx_l1_r    <= map_cbf_pend_mvx_l1;
                map_update_mvy_l1_r    <= map_cbf_pend_mvy_l1;
                map_update_ref_l0_r    <= map_cbf_pend_ref_l0;
                map_update_ref_l1_r    <= map_cbf_pend_ref_l1;
                map_update_bi_pred_r   <= map_cbf_pend_bi_pred;
                map_update_cbf_r       <= map_cbf_pend_cbf;
                if (quant_out_valid_0 && quant_out_last_0) begin
                    map_cbf_pending        <= 1'b1;
                    map_cbf_pend_x         <= tq_tu_x;
                    map_cbf_pend_y         <= tq_tu_y;
                    map_cbf_pend_size      <= {4'd0, 3'd1} << dct_out_tu_size_log2;
                    map_cbf_pend_comp      <= tq_tu_comp;
                    map_cbf_pend_pred_mode <= latched_cu_is_intra;
                    map_cbf_pend_qp        <= ctu_qp;
                    map_cbf_pend_mvx       <= {{4{latched_cu_mv_x[11]}}, latched_cu_mv_x};
                    map_cbf_pend_mvy       <= {{4{latched_cu_mv_y[11]}}, latched_cu_mv_y};
                    map_cbf_pend_mvx_l1    <= {{4{latched_cu_mv_l1_x[11]}}, latched_cu_mv_l1_x};
                    map_cbf_pend_mvy_l1    <= {{4{latched_cu_mv_l1_y[11]}}, latched_cu_mv_l1_y};
                    map_cbf_pend_ref_l0    <= (latched_cu_is_intra || (latched_cu_inter_dir != 2'd1)) ? ref_l0[2:0] : 3'd7;
                    map_cbf_pend_ref_l1    <= (!latched_cu_is_intra && (latched_cu_inter_dir != 2'd0)) ? ref_l1[2:0] : 3'd7;
                    map_cbf_pend_bi_pred   <= !latched_cu_is_intra && (latched_cu_inter_dir == 2'd2);
                    map_cbf_pend_cbf       <= final_tu_nz;
                end
            end else if (quant_out_valid_0 && quant_out_last_0) begin
                map_update_valid_r     <= 1'b1;
                map_update_cbf_only_r  <= 1'b1;
                map_update_x_r         <= tq_tu_x;
                map_update_y_r         <= tq_tu_y;
                map_update_size_r      <= {4'd0, 3'd1} << dct_out_tu_size_log2;
                map_update_comp_r      <= tq_tu_comp;
                map_update_pred_mode_r <= latched_cu_is_intra;
                map_update_qp_r        <= ctu_qp;
                map_update_mvx_r       <= {{4{latched_cu_mv_x[11]}}, latched_cu_mv_x};
                map_update_mvy_r       <= {{4{latched_cu_mv_y[11]}}, latched_cu_mv_y};
                map_update_mvx_l1_r    <= {{4{latched_cu_mv_l1_x[11]}}, latched_cu_mv_l1_x};
                map_update_mvy_l1_r    <= {{4{latched_cu_mv_l1_y[11]}}, latched_cu_mv_l1_y};
                map_update_ref_l0_r    <= (latched_cu_is_intra || (latched_cu_inter_dir != 2'd1)) ? ref_l0[2:0] : 3'd7;
                map_update_ref_l1_r    <= (!latched_cu_is_intra && (latched_cu_inter_dir != 2'd0)) ? ref_l1[2:0] : 3'd7;
                map_update_bi_pred_r   <= !latched_cu_is_intra && (latched_cu_inter_dir == 2'd2);
                map_update_cbf_r       <= final_tu_nz;
            end
        end
    end

    // Forward declarations for RMD outputs & shared MPM / lambda (used in mode_decision + intra_rmd)
    wire        rmd_done;
    wire [5:0]  rmd_best_mode;
    wire [31:0] rmd_best_cost;
    wire        eval_intra_start;
    wire        eval_inter_start;
    wire [17:0] md_lambda_motion_q8;
    reg  [5:0]  cu_mpm_cand0, cu_mpm_cand1, cu_mpm_cand2;

    // inter_pred_top returns 20-bit full-CU area-normalized 8-bit SAD; shift << 2 to match 10-bit SATD / split_threshold
    wire [31:0] md_inter_rd_cost = {10'd0, search_best_sad, 2'b00};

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
        .qp               (ctu_qp),
        .poc              (ctu_poc),
        .intra_cost_valid (rmd_done),
        .intra_rd_cost    (rmd_best_cost),
        .intra_best_mode  (rmd_best_mode),
        .mpm_cand0        (cu_mpm_cand0),
        .mpm_cand1        (cu_mpm_cand1),
        .mpm_cand2        (cu_mpm_cand2),
        .inter_cost_valid (search_done),      // From tz_search
        .inter_rd_cost    (md_inter_rd_cost),
        .inter_best_mv_x  (search_best_mv_x), // FME outputs 12-bit quarter-pel directly
        .inter_best_mv_y  (search_best_mv_y),
        
        .merge_cand_valid     (merge_valid_bus),
        .merge_cand_mv_x_flat (merge_mv_x_flat),
        .merge_cand_mv_y_flat (merge_mv_y_flat),
        .mc_merge_valid       (search_best_merge_valid),
        .mc_merge_idx_in      (search_best_merge_idx),
        .mc_merge_sad_in      ({10'd0, search_best_merge_sad, 2'b00}),
        
        .rate_cost_valid  (1'b0),
        .est_bit_rate     (32'd0),
        .eval_intra_start (eval_intra_start),
        .eval_inter_start (eval_inter_start),
        .mode_valid       (md_mode_valid),
        .best_rd_cost     (md_best_rd_cost),
        .best_is_intra    (md_best_is_intra),
        .best_intra_mode  (md_best_intra_mode),
        .best_inter_mv_x  (md_best_inter_mv_x_raw),
        .best_inter_mv_y  (md_best_inter_mv_y_raw),
        .best_merge_flag  (md_best_merge_flag),
        .best_merge_idx   (md_best_merge_idx),
        .best_skip_flag   (md_best_skip_flag),
        .lambda_motion_q8_out (md_lambda_motion_q8)
    );

    //-------------------------------------------------------------------------
    // Intra Rough Mode Decision (RMD)
    //-------------------------------------------------------------------------
    wire [11:0] rmd_orig_rd_addr;
    wire [9:0]  rmd_orig_c_rd_addr;

    // Convert cu_size (pixel width: 8/16/32/64) to log2, capped at 5
    // Latched on cu_valid since cu_size goes X after cu_valid deasserts
    reg [2:0] rmd_pu_size_log2;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rmd_pu_size_log2 <= 3'd5;
        end else if (cu_valid) begin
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
    // Dual-bank CTU buffers allow streaming CTU k+1 via in_valid/in_ready
    // concurrently while CTU k undergoes MD, TQ, and Reconstruction.
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [`PIXEL_WIDTH-1:0] orig_y_ram     [0:(`CTU_LUMA_SAMPLES*2)-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [`PIXEL_WIDTH-1:0] orig_y_ram_rmd [0:(`CTU_LUMA_SAMPLES*2)-1];
    // 4 horizontal pixels packed per 40-bit word for dedicated 4-cycle 4x4 ME tile preloads
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [(`PIXEL_WIDTH*4)-1:0] orig_y_ram_me [0:((`CTU_LUMA_SAMPLES*2)/4)-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [`PIXEL_WIDTH-1:0] orig_u_ram     [0:(`CTU_CB_SAMPLES*2)-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [`PIXEL_WIDTH-1:0] orig_u_ram_rmd [0:(`CTU_CB_SAMPLES*2)-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [`PIXEL_WIDTH-1:0] orig_v_ram     [0:(`CTU_CR_SAMPLES*2)-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [`PIXEL_WIDTH-1:0] orig_v_ram_rmd [0:(`CTU_CR_SAMPLES*2)-1];
    reg [(`PIXEL_WIDTH*3)-1:0] orig_me_pack_buf;
    reg [11:0] orig_write_ptr;
    reg        orig_wr_bank;
    reg        orig_rd_bank;
    reg [1:0]  orig_bank_full;
    reg [15:0] orig_ctus_loaded;
    reg        frame_input_active;
    reg        fe_ctu_active;
    reg [12:0] fe_recon_pix_cnt;
    reg [12:0] fe_ctu_total_pix_m1;
    reg [1:0]  fe_ctus_before_trm;
    wire       ctu_trm_pulse_w;

    wire [11:0] fe_rem_w = FRAME_WIDTH  - ({6'd0, ctu_x} << 6);
    wire [11:0] fe_rem_h = FRAME_HEIGHT - ({6'd0, ctu_y} << 6);
    wire [6:0]  fe_eff_w = (fe_rem_w >= 12'd64) ? 7'd64 : fe_rem_w[6:0];
    wire [6:0]  fe_eff_h = (fe_rem_h >= 12'd64) ? 7'd64 : fe_rem_h[6:0];
    wire [13:0] fe_eff_area_y = {7'd0, fe_eff_w} * {7'd0, fe_eff_h};
    wire [12:0] next_fe_total_pix_m1 = fe_eff_area_y[12:0] + fe_eff_area_y[12:1] - 13'd1;

    wire [11:0] rmd_ram_rd_addr = rmd_orig_rd_addr;
    wire [9:0]  me_orig_rd_addr;
    reg  [`PIXEL_WIDTH-1:0]     rmd_orig_data;
    reg  [(`PIXEL_WIDTH*4)-1:0] me_orig_rd_data;
    always @(posedge clk) begin
        rmd_orig_data   <= orig_y_ram_rmd[{orig_rd_bank, rmd_ram_rd_addr}];
        me_orig_rd_data <= orig_y_ram_me[{orig_rd_bank, me_orig_rd_addr}];
    end

    wire orig_ctu_load_done = in_valid && in_ready && (orig_write_ptr == 12'd4095);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            orig_write_ptr <= 12'd0;
        end else if (ctu_frame_start) begin
            orig_write_ptr <= 12'd0;
        end else if (in_valid && in_ready) begin
            orig_write_ptr <= orig_write_ptr + 12'd1;
        end
    end

    always @(posedge clk) begin
        if (in_valid && in_ready) begin
            orig_y_ram[{orig_wr_bank, orig_write_ptr}]     <= in_pixel_y;
            orig_y_ram_rmd[{orig_wr_bank, orig_write_ptr}] <= in_pixel_y;
            case (orig_write_ptr[1:0])
                2'd0: orig_me_pack_buf[0*`PIXEL_WIDTH +: `PIXEL_WIDTH] <= in_pixel_y;
                2'd1: orig_me_pack_buf[1*`PIXEL_WIDTH +: `PIXEL_WIDTH] <= in_pixel_y;
                2'd2: orig_me_pack_buf[2*`PIXEL_WIDTH +: `PIXEL_WIDTH] <= in_pixel_y;
                2'd3: orig_y_ram_me[{orig_wr_bank, orig_write_ptr[11:2]}] <= {in_pixel_y, orig_me_pack_buf};
            endcase
            orig_u_ram[{orig_wr_bank, orig_write_ptr[11:7], orig_write_ptr[5:1]}]     <= in_pixel_u;
            orig_u_ram_rmd[{orig_wr_bank, orig_write_ptr[11:7], orig_write_ptr[5:1]}] <= in_pixel_u;
            orig_v_ram[{orig_wr_bank, orig_write_ptr[11:7], orig_write_ptr[5:1]}]     <= in_pixel_v;
            orig_v_ram_rmd[{orig_wr_bank, orig_write_ptr[11:7], orig_write_ptr[5:1]}] <= in_pixel_v;
        end
    end

    localparam TOTAL_CTUS_COUNT = ((FRAME_WIDTH + `CTU_SIZE - 1) >> `CTU_SIZE_LOG2) * ((FRAME_HEIGHT + `CTU_SIZE - 1) >> `CTU_SIZE_LOG2);
    wire [15:0] total_frame_ctus = TOTAL_CTUS_COUNT;

    // Ping-Pong original CTU bank lifecycle & frontend CTU token counter
    wire cabac_fe_ctu_ready = (fe_ctus_before_trm < 2'd2);
    assign ctu_pixels_ready = orig_bank_full[orig_rd_bank] && !fe_ctu_active && inloop_ready && cabac_fe_ctu_ready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            orig_wr_bank         <= 1'b0;
            orig_rd_bank         <= 1'b0;
            orig_bank_full       <= 2'b00;
            orig_ctus_loaded     <= 16'd0;
            frame_input_active   <= 1'b0;
            fe_ctu_active        <= 1'b0;
            fe_recon_pix_cnt     <= 13'd0;
            fe_ctu_total_pix_m1  <= 13'd6143;
            fe_ctu_recon_done_d1 <= 1'b0;
            fe_ctus_before_trm   <= 2'd0;
        end else if (ctu_frame_start) begin
            orig_wr_bank         <= 1'b0;
            orig_rd_bank         <= 1'b0;
            orig_bank_full       <= 2'b00;
            orig_ctus_loaded     <= 16'd0;
            frame_input_active   <= 1'b1;
            fe_ctu_active        <= 1'b0;
            fe_recon_pix_cnt     <= 13'd0;
            fe_ctu_total_pix_m1  <= 13'd6143;
            fe_ctu_recon_done_d1 <= 1'b0;
            fe_ctus_before_trm   <= 2'd0;
        end else begin
            fe_ctu_recon_done_d1 <= 1'b0;

            if (orig_ctu_load_done) begin
                if (!orig_wr_bank) orig_bank_full[0] <= 1'b1;
                else               orig_bank_full[1] <= 1'b1;
                orig_wr_bank     <= ~orig_wr_bank;
                orig_ctus_loaded <= orig_ctus_loaded + 16'd1;
                if (orig_ctus_loaded + 16'd1 >= total_frame_ctus)
                    frame_input_active <= 1'b0;
            end

            if (ctu_partitioner_accepted) begin
                fe_ctu_active       <= 1'b1;
                fe_ctu_total_pix_m1 <= next_fe_total_pix_m1;
            end

            if (recon_out_valid) begin
                if (fe_recon_pix_cnt == fe_ctu_total_pix_m1) begin
                    fe_recon_pix_cnt     <= 13'd0;
                    fe_ctu_recon_done_d1 <= 1'b1;
                end else begin
                    fe_recon_pix_cnt <= fe_recon_pix_cnt + 13'd1;
                end
            end

            if (fe_ctu_recon_done_d1) begin
                if (!orig_rd_bank) orig_bank_full[0] <= 1'b0;
                else               orig_bank_full[1] <= 1'b0;
                orig_rd_bank  <= ~orig_rd_bank;
                fe_ctu_active <= 1'b0;
            end

            case ({ctu_partitioner_accepted, ctu_trm_pulse_w})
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

    assign orig_valid = in_valid;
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
    reg [9:0] pred_pixel_q;
    reg [5:0] active_pred_x_q;
    reg [5:0] active_pred_y_q;
    reg       active_pred_last_q;
    reg       md_best_is_intra_q;

    // CTU-relative address for orig RAM: TU position + prediction coordinate
    wire [5:0] orig_res_rd_x = reg_tu_x + active_pred_x[5:0];
    wire [5:0] orig_res_rd_y = reg_tu_y + active_pred_y[5:0];

    // Per-plane read address mux so Stage-2 recon_out_valid (in-loop orig capture) never collides with Stage-1 Inter pred orig reads
    wire       recon_rd_y = recon_out_valid && (recon_out_comp == 2'd0);
    wire       recon_rd_u = recon_out_valid && (recon_out_comp == 2'd1);
    wire       recon_rd_v = recon_out_valid && (recon_out_comp == 2'd2);
    wire [5:0] orig_y_rd_x = recon_rd_y ? recon_out_x[5:0] : orig_res_rd_x;
    wire [5:0] orig_y_rd_y = recon_rd_y ? recon_out_y[5:0] : orig_res_rd_y;
    wire [4:0] orig_u_rd_x = recon_rd_u ? recon_out_x[4:0] : orig_res_rd_x[4:0];
    wire [4:0] orig_u_rd_y = recon_rd_u ? recon_out_y[4:0] : orig_res_rd_y[4:0];
    wire [4:0] orig_v_rd_x = recon_rd_v ? recon_out_x[4:0] : orig_res_rd_x[4:0];
    wire [4:0] orig_v_rd_y = recon_rd_v ? recon_out_y[4:0] : orig_res_rd_y[4:0];

    reg [9:0] orig_y_data_q, orig_u_data_q, orig_v_data_q;
    reg [9:0] rmd_orig_u_data_q, rmd_orig_v_data_q;
    always @(posedge clk) begin
        orig_y_data_q     <= orig_y_ram[{orig_rd_bank, orig_y_rd_y, orig_y_rd_x}];
        orig_u_data_q     <= orig_u_ram[{orig_rd_bank, orig_u_rd_y, orig_u_rd_x}];
        orig_v_data_q     <= orig_v_ram[{orig_rd_bank, orig_v_rd_y, orig_v_rd_x}];
        rmd_orig_u_data_q <= orig_u_ram_rmd[{orig_rd_bank, rmd_orig_c_rd_addr}];
        rmd_orig_v_data_q <= orig_v_ram_rmd[{orig_rd_bank, rmd_orig_c_rd_addr}];
    end

    wire [9:0] orig_pixel_q = (reg_tu_comp == 2'd0) ? orig_y_data_q :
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
    assign in_ready   = frame_input_active && !orig_bank_full[orig_wr_bank];


    //-------------------------------------------------------------------------
    // 2D Residual Subtractor & Buffer
    //-------------------------------------------------------------------------
    // We must collect streaming predictions, subtract original pixels,
    // and pack them into a 32x32 array for the DCT module.
    wire        res_sub_valid;
    wire signed [10:0] res_sub_data; 
    wire [5:0]  res_sub_x;
    wire [5:0]  res_sub_y;

    residual_sub u_residual_sub (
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

    reg signed [15:0] residual_buffer [0:31][0:31];
    reg               dct_start;
    reg               dct_start_pre;
    wire              dct_fwd_launch = (dct_start_pre || res_buf_ready) && !tq_stage_busy;

`ifndef SYNTHESIS
    integer r_i, r_j;
`endif
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dct_start_pre <= 1'b0;
            dct_start     <= 1'b0;
`ifndef SYNTHESIS
            for (r_i = 0; r_i < 32; r_i = r_i + 1) begin
                for (r_j = 0; r_j < 32; r_j = r_j + 1) begin
                    residual_buffer[r_i][r_j] <= 16'd0;
                end
            end
`endif
        end else if (ctu_frame_start) begin
            dct_start_pre <= 1'b0;
            dct_start     <= 1'b0;
        end else begin
            if (res_sub_valid) begin
                residual_buffer[res_sub_y[4:0]][res_sub_x[4:0]] <= latched_cu_skip ? 16'sd0 : $signed(res_sub_data);
            end

            dct_start_pre <= (pred_valid_q && active_pred_last_q);
            dct_start     <= dct_fwd_launch;
        end
    end

    // synthesis translate_off
`ifndef QUIET_SIM
    always @(posedge clk) begin
        if (dct_start) begin
            $display("Time=%0t: [HEVC_TOP] DCT START! tu=(%0d,%0d), comp=%0d, size=%0d, res[0][0]=%0d, res[0][31]=%0d, res[31][0]=%0d, res[31][31]=%0d, res_mean_approx=%0d",
                     $time, tq_tu_x, tq_tu_y, tq_tu_comp, tq_tu_size_log2,
                     $signed(residual_buffer[0][0]), $signed(residual_buffer[0][31]),
                     $signed(residual_buffer[31][0]), $signed(residual_buffer[31][31]),
                     ($signed(residual_buffer[0][0]) + $signed(residual_buffer[0][31]) + $signed(residual_buffer[31][0]) + $signed(residual_buffer[31][31])) / 4);
        end
    end
`endif
    // synthesis translate_on

    assign dct_in_valid = dct_start;
    
    wire [16383:0] dct_in_data_flat;
    wire [16383:0] dct_out_data_flat;

    genvar gi, gj;
    generate
        for (gi = 0; gi < 32; gi = gi + 1) begin : gen_dct_in_row
            for (gj = 0; gj < 32; gj = gj + 1) begin : gen_dct_in_col
                assign dct_in_data[gi][gj] = residual_buffer[gi][gj];
                assign dct_in_data_flat[(gi*32+gj)*16 +: 16] = dct_in_data[gi][gj];
                assign dct_out_data[gi][gj] = dct_out_data_flat[(gi*32+gj)*16 +: 16];
            end
        end
    endgenerate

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
        else if (recon_out_valid && recon_out_last && tq_tu_is_last_in_cu)
            mc_data_ready <= 1'b0;
    end
    
    // Keep mc_start pulse for mode_decision tracking while Pillar 1 mc_window_fetch serves TU MC
    assign mc_start = md_mode_valid && !md_best_is_intra;
    //-------------------------------------------------------------------------
    // TU Sequencer & Neighbor Buffer for Intra Prediction
    //-------------------------------------------------------------------------
    (* ram_style = "distributed" *) reg [`PIXEL_WIDTH-1:0] recon_y_ram [0:`CTU_LUMA_SAMPLES-1]; // CTU Luma recon buffer
    (* ram_style = "distributed" *) reg [`PIXEL_WIDTH-1:0] recon_u_ram [0:`CTU_CB_SAMPLES-1];   // CTU Chroma U recon buffer
    (* ram_style = "distributed" *) reg [`PIXEL_WIDTH-1:0] recon_v_ram [0:`CTU_CR_SAMPLES-1];   // CTU Chroma V recon buffer

    // synthesis translate_off
    integer sim_recon_i;
    initial begin
        for (sim_recon_i = 0; sim_recon_i < `CTU_LUMA_SAMPLES; sim_recon_i = sim_recon_i + 1)
            recon_y_ram[sim_recon_i] = `MID_GRAY_SAMPLE;
        for (sim_recon_i = 0; sim_recon_i < `CTU_CB_SAMPLES; sim_recon_i = sim_recon_i + 1) begin
            recon_u_ram[sim_recon_i] = `MID_GRAY_SAMPLE;
            recon_v_ram[sim_recon_i] = `MID_GRAY_SAMPLE;
        end
    end
    // synthesis translate_on
    
    // CTU Neighbor Line & Column Buffers for Inter-CTU Intra Prediction
    reg [`PIXEL_WIDTH-1:0] line_buf_y  [0:FRAME_WIDTH-1];
    reg [`PIXEL_WIDTH-1:0] line_buf_u  [0:(FRAME_WIDTH/2)-1];
    reg [`PIXEL_WIDTH-1:0] line_buf_v  [0:(FRAME_WIDTH/2)-1];

    reg [`PIXEL_WIDTH-1:0] col_buf_y   [0:3][0:`CTU_SIZE-1];
    reg [`PIXEL_WIDTH-1:0] col_buf_u   [0:3][0:(`CTU_SIZE/2)-1];
    reg [`PIXEL_WIDTH-1:0] col_buf_v   [0:3][0:(`CTU_SIZE/2)-1];

    reg [`PIXEL_WIDTH-1:0] ctu_corner_y [0:CTU_COLS-1][0:1];
    reg [`PIXEL_WIDTH-1:0] ctu_corner_u [0:CTU_COLS-1][0:1];
    reg [`PIXEL_WIDTH-1:0] ctu_corner_v [0:CTU_COLS-1][0:1];

    reg [5:0] recon_ctu_x;
    reg [5:0] recon_ctu_y;

    wire [11:0] abs_recon_x     = {6'd0, recon_ctu_x, 6'd0} + {6'd0, recon_out_x[5:0]};
    wire [11:0] abs_recon_x_chr = {7'd0, recon_ctu_x, 5'd0} + {7'd0, recon_out_x[4:0]};
    wire [11:0] abs_recon_y     = {6'd0, recon_ctu_y, 6'd0} + {6'd0, recon_out_y[5:0]};
    wire [11:0] abs_recon_y_chr = {7'd0, recon_ctu_y, 5'd0} + {7'd0, recon_out_y[4:0]};

    integer l_i;
    integer cc_x, cc_y;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (l_i = 0; l_i < FRAME_WIDTH; l_i = l_i + 1) line_buf_y[l_i] <= `MID_GRAY_SAMPLE;
            for (l_i = 0; l_i < (FRAME_WIDTH/2); l_i = l_i + 1) begin
                line_buf_u[l_i] <= `MID_GRAY_SAMPLE;
                line_buf_v[l_i] <= `MID_GRAY_SAMPLE;
            end
            for (cc_x = 0; cc_x < 4; cc_x = cc_x + 1) begin
                for (l_i = 0; l_i < `CTU_SIZE; l_i = l_i + 1) col_buf_y[cc_x][l_i] <= `MID_GRAY_SAMPLE;
                for (l_i = 0; l_i < (`CTU_SIZE/2); l_i = l_i + 1) begin
                    col_buf_u[cc_x][l_i] <= `MID_GRAY_SAMPLE;
                    col_buf_v[cc_x][l_i] <= `MID_GRAY_SAMPLE;
                end
            end
            for (cc_x = 0; cc_x < CTU_COLS; cc_x = cc_x + 1) begin
                for (cc_y = 0; cc_y < 2; cc_y = cc_y + 1) begin
                    ctu_corner_y[cc_x][cc_y] <= `MID_GRAY_SAMPLE;
                    ctu_corner_u[cc_x][cc_y] <= `MID_GRAY_SAMPLE;
                    ctu_corner_v[cc_x][cc_y] <= `MID_GRAY_SAMPLE;
                end
            end
        end else if (sync_frame_done_pulse) begin
            for (l_i = 0; l_i < FRAME_WIDTH; l_i = l_i + 1) line_buf_y[l_i] <= `MID_GRAY_SAMPLE;
            for (l_i = 0; l_i < (FRAME_WIDTH/2); l_i = l_i + 1) begin
                line_buf_u[l_i] <= `MID_GRAY_SAMPLE;
                line_buf_v[l_i] <= `MID_GRAY_SAMPLE;
            end
            for (cc_x = 0; cc_x < 4; cc_x = cc_x + 1) begin
                for (l_i = 0; l_i < `CTU_SIZE; l_i = l_i + 1) col_buf_y[cc_x][l_i] <= `MID_GRAY_SAMPLE;
                for (l_i = 0; l_i < (`CTU_SIZE/2); l_i = l_i + 1) begin
                    col_buf_u[cc_x][l_i] <= `MID_GRAY_SAMPLE;
                    col_buf_v[cc_x][l_i] <= `MID_GRAY_SAMPLE;
                end
            end
            for (cc_x = 0; cc_x < CTU_COLS; cc_x = cc_x + 1) begin
                for (cc_y = 0; cc_y < 2; cc_y = cc_y + 1) begin
                    ctu_corner_y[cc_x][cc_y] <= `MID_GRAY_SAMPLE;
                    ctu_corner_u[cc_x][cc_y] <= `MID_GRAY_SAMPLE;
                    ctu_corner_v[cc_x][cc_y] <= `MID_GRAY_SAMPLE;
                end
            end
        end else if (recon_out_valid) begin
            if (recon_out_comp == 2'd0) begin
                if (recon_out_y[5:0] == 6'd63) line_buf_y[abs_recon_x] <= recon_out_pixel;
                if (recon_out_x[5:0] == 6'd63) col_buf_y[recon_ctu_x[1:0]][recon_out_y[5:0]] <= recon_out_pixel;
                if (recon_out_x[5:0] == 6'd63 && recon_out_y[5:0] == 6'd63)
                    ctu_corner_y[recon_ctu_x][recon_ctu_y[0]] <= recon_out_pixel;
            end else if (recon_out_comp == 2'd1) begin
                if (recon_out_y[4:0] == 5'd31) line_buf_u[abs_recon_x_chr] <= recon_out_pixel;
                if (recon_out_x[4:0] == 5'd31) col_buf_u[recon_ctu_x[1:0]][recon_out_y[4:0]] <= recon_out_pixel;
                if (recon_out_x[4:0] == 5'd31 && recon_out_y[4:0] == 5'd31)
                    ctu_corner_u[recon_ctu_x][recon_ctu_y[0]] <= recon_out_pixel;
            end else if (recon_out_comp == 2'd2) begin
                if (recon_out_y[4:0] == 5'd31) line_buf_v[abs_recon_x_chr] <= recon_out_pixel;
                if (recon_out_x[4:0] == 5'd31) col_buf_v[recon_ctu_x[1:0]][recon_out_y[4:0]] <= recon_out_pixel;
                if (recon_out_x[4:0] == 5'd31 && recon_out_y[4:0] == 5'd31)
                    ctu_corner_v[recon_ctu_x][recon_ctu_y[0]] <= recon_out_pixel;
            end
        end
    end

    // Pure synchronous write for CTU Reconstruction Block RAMs
    always @(posedge clk) begin
        if (recon_out_valid) begin
            if (recon_out_comp == 2'd0) begin
                recon_y_ram[{recon_out_y[5:0], recon_out_x[5:0]}] <= recon_out_pixel;
            end else if (recon_out_comp == 2'd1) begin
                recon_u_ram[{recon_out_y[4:0], recon_out_x[4:0]}] <= recon_out_pixel;
            end else if (recon_out_comp == 2'd2) begin
                recon_v_ram[{recon_out_y[4:0], recon_out_x[4:0]}] <= recon_out_pixel;
            end
        end
    end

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
                tq_tu_x             <= reg_tu_x;
                tq_tu_y             <= reg_tu_y;
                tq_tu_size_log2     <= reg_tu_size_log2;
                tq_tu_comp          <= reg_tu_comp;
                tq_tu_is_last_in_cu <= reg_tu_is_last_in_cu;
                tq_cu_skip          <= latched_cu_skip;
                tq_pred_bank        <= pred_wr_bank;
                pred_wr_bank        <= ~pred_wr_bank;
            end else begin
                if (dct_start_pre) begin
                    res_buf_ready <= 1'b1;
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
    wire tu_stage2_ok   = !tq_stage_busy || (!latched_cu_is_intra && (tu_comp != tq_tu_comp));
    wire tu_fifo_ok     = tq_stage_busy ? (tu_fifo_count < 3'd3) : (tu_fifo_count < 3'd4);

    assign tq_cu_idle      = !res_buf_busy && !res_buf_ready && !tq_stage_busy &&
                             !inter_p2s_active && !intra_ref_active && !intra_ref_s1_active && !intra_ref_active_q && !p2s_active &&
                             !idct_p2s_active && !idct_active && !idct_start && !idct_start_pre &&
                             !dct_start && !dct_start_pre;
    assign tu_ready_signal = tu_stage1_free && tu_stage2_ok && tu_fifo_ok &&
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
            if (pic_y + {6'd0, n} >= FRAME_HEIGHT) begin
                check_bottom_left_avail = 1'b0; // Outside picture bottom
            end else if (bl_y >= 7'd64) begin
                check_bottom_left_avail = 1'b0; // Outside current CTU bottom (not yet coded)
            end else if (x == 6'd0) begin
                check_bottom_left_avail = (ctu_x > 0); // In left CTU (already coded)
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
            if (pic_x + {6'd0, n} >= FRAME_WIDTH) begin
                check_top_right_avail = 1'b0; // Outside picture right
            end else if (y == 6'd0) begin
                // Top CTU boundary: available iff above CTU exists
                check_top_right_avail = (ctu_y > 0);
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
    wire [5:0]  next_tu_avail_x   = next_is_luma_comp ? tu_x : {tu_x[4:0], 1'b0};
    wire [5:0]  next_tu_avail_y   = next_is_luma_comp ? tu_y : {tu_y[4:0], 1'b0};
    wire [5:0]  next_tu_avail_n   = next_is_luma_comp ? next_tu_n : {next_tu_n[4:0], 1'b0};
    wire [11:0] next_tu_pic_x     = ({6'd0, latched_cu_ctu_x, 6'd0}) + {6'd0, next_tu_avail_x};
    wire [11:0] next_tu_pic_y     = ({6'd0, latched_cu_ctu_y, 6'd0}) + {6'd0, next_tu_avail_y};
    wire        next_top_right_avail   = check_top_right_avail(next_tu_avail_x, next_tu_avail_y, next_tu_avail_n, next_tu_pic_x, latched_cu_ctu_y);
    wire        next_bottom_left_avail = check_bottom_left_avail(next_tu_avail_x, next_tu_avail_y, next_tu_avail_n, next_tu_pic_y, latched_cu_ctu_x);

    reg        reg_is_luma_comp;
    reg [5:0]  reg_tu_n;
    reg [5:0]  reg_max_ctu_dim;
    reg        reg_top_right_avail;
    reg        reg_bottom_left_avail;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            reg_is_luma_comp      <= 1'b1;
            reg_tu_n              <= 6'd4;
            reg_max_ctu_dim       <= 6'd63;
            reg_top_right_avail   <= 1'b0;
            reg_bottom_left_avail <= 1'b0;
        end else if (ctu_frame_start) begin
            reg_is_luma_comp      <= 1'b1;
            reg_tu_n              <= 6'd4;
            reg_max_ctu_dim       <= 6'd63;
            reg_top_right_avail   <= 1'b0;
            reg_bottom_left_avail <= 1'b0;
        end else if (tu_valid && tu_ready_signal) begin
            reg_is_luma_comp      <= next_is_luma_comp;
            reg_tu_n              <= next_tu_n;
            reg_max_ctu_dim       <= next_is_luma_comp ? 6'd63 : 6'd31;
            reg_top_right_avail   <= next_top_right_avail;
            reg_bottom_left_avail <= next_bottom_left_avail;
        end
    end

    wire       is_luma_comp      = reg_is_luma_comp;
    wire [5:0] tu_n              = reg_tu_n;
    wire [5:0] max_ctu_dim       = reg_max_ctu_dim;
    wire       top_right_avail   = reg_top_right_avail;
    wire       bottom_left_avail = reg_bottom_left_avail;

    wire [7:0] top_idx_rel = (intra_ref_idx >= 8'd1) ? (intra_ref_idx - 8'd1) : 8'd0;
    wire [7:0] left_idx_rel = (intra_ref_idx > intra_ref_half) ? (intra_ref_idx - intra_ref_half - 8'd1) : 8'd0;

    wire [6:0] top_col_unclamped = {1'b0, reg_tu_x} + {1'b0, top_idx_rel[5:0]};
    wire top_col_use_unclamped = (top_idx_rel < {2'b0, tu_n}) || top_right_avail;
    wire [6:0] top_col_effective = top_col_use_unclamped ? top_col_unclamped : ({1'b0, reg_tu_x} + {1'b0, tu_n} - 7'd1);
    wire [5:0] top_col_clamped = (top_col_effective <= {1'b0, max_ctu_dim}) ? top_col_effective[5:0] : (reg_tu_x + tu_n - 6'd1);

    wire [6:0] left_row_unclamped = {1'b0, reg_tu_y} + {1'b0, left_idx_rel[5:0]};
    wire left_row_use_unclamped = (left_idx_rel < {2'b0, tu_n}) || bottom_left_avail;
    wire [6:0] left_row_effective = left_row_use_unclamped ? left_row_unclamped : ({1'b0, reg_tu_y} + {1'b0, tu_n} - 7'd1);
    wire [5:0] left_row_clamped = (left_row_effective <= {1'b0, max_ctu_dim}) ? left_row_effective[5:0] : (reg_tu_y + tu_n - 6'd1);

    wire [5:0] ref_calc_row = (intra_ref_idx == 0) ? (reg_tu_y - 6'd1) :
                              (intra_ref_idx <= intra_ref_half) ? (reg_tu_y - 6'd1) :
                              left_row_clamped;

    wire [5:0] ref_calc_col = (intra_ref_idx == 0) ? (reg_tu_x - 6'd1) :
                              (intra_ref_idx <= intra_ref_half) ? top_col_clamped :
                              (reg_tu_x - 6'd1);

    reg [11:0] recon_rd_addr;
    always @(*) begin
        if (is_luma_comp)
            recon_rd_addr = {ref_calc_row[5:0], ref_calc_col[5:0]};
        else
            recon_rd_addr = {2'b0, ref_calc_row[4:0], ref_calc_col[4:0]};
    end

    wire [11:0] abs_top_x_raw = is_luma_comp ? ({6'd0, latched_cu_ctu_x, 6'd0} + {5'd0, top_col_effective}) :
                                               ({7'd0, latched_cu_ctu_x, 5'd0} + {5'd0, top_col_effective});
    wire [11:0] abs_ref_top_x = is_luma_comp ? 
        ((abs_top_x_raw < FRAME_WIDTH) ? abs_top_x_raw : (FRAME_WIDTH - 12'd1)) :
        ((abs_top_x_raw < (FRAME_WIDTH/2)) ? abs_top_x_raw : ((FRAME_WIDTH/2) - 12'd1));
    wire [11:0] abs_ref_corner_x = is_luma_comp ? ({6'd0, latched_cu_ctu_x, 6'd0} + {6'd0, reg_tu_x} - 12'd1) :
                                                  ({7'd0, latched_cu_ctu_x, 5'd0} + {7'd0, reg_tu_x[4:0]} - 12'd1);
    wire [11:0] abs_ctu_corner_x = is_luma_comp ? ({6'd0, latched_cu_ctu_x, 6'd0} - 12'd1) :
                                                  ({7'd0, latched_cu_ctu_x, 5'd0} - 12'd1);

    wire top_available    = (reg_tu_y > 0) || (latched_cu_ctu_y > 0);
    wire left_available   = (reg_tu_x > 0) || (latched_cu_ctu_x > 0);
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
                                (latched_cu_ctu_y > 0) ? INTRA_SRC_LINE : INTRA_SRC_CONST;
    wire [11:0] first_top_recon_addr = is_luma_comp ? {reg_tu_y - 6'd1, reg_tu_x}
                                                    : {2'b0, reg_tu_y[4:0] - 5'd1, reg_tu_x[4:0]};
    wire [11:0] first_top_line_x = is_luma_comp
        ? ({6'd0, latched_cu_ctu_x, 6'd0} + {6'd0, reg_tu_x})
        : ({7'd0, latched_cu_ctu_x, 5'd0} + {7'd0, reg_tu_x[4:0]});

    wire [2:0]  first_left_src = (reg_tu_x > 0) ? INTRA_SRC_RECON :
                                 (latched_cu_ctu_x > 0) ? INTRA_SRC_COL : INTRA_SRC_CONST;
    wire [11:0] first_left_recon_addr = is_luma_comp ? {reg_tu_y, reg_tu_x - 6'd1}
                                                     : {2'b0, reg_tu_y[4:0], reg_tu_x[4:0] - 5'd1};
    wire [5:0]  first_left_col_row = is_luma_comp ? reg_tu_y : {1'b0, reg_tu_y[4:0]};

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
                end else if (reg_tu_y > 0 && latched_cu_ctu_x > 0) begin
                    s0_src_sel = INTRA_SRC_COL;
                    s0_col_row = is_luma_comp ? (reg_tu_y - 6'd1) : {1'b0, reg_tu_y[4:0] - 5'd1};
                end else if (reg_tu_x > 0 && latched_cu_ctu_y > 0) begin
                    s0_src_sel = INTRA_SRC_LINE;
                    s0_line_x  = abs_ref_corner_x;
                end else if (latched_cu_ctu_x > 0 && latched_cu_ctu_y > 0) begin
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
                    s0_col_row = is_luma_comp ? left_row_clamped : {1'b0, left_row_clamped[4:0]};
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

    reg [9:0] recon_val_s2;
    always @(*) begin
        case (intra_ref_s1_src_sel)
            INTRA_SRC_RECON: begin
                recon_val_s2 = (intra_ref_s1_comp == 2'd0) ? recon_y_ram[intra_ref_s1_recon_addr] :
                               (intra_ref_s1_comp == 2'd1) ? recon_u_ram[intra_ref_s1_recon_addr[9:0]] :
                                                             recon_v_ram[intra_ref_s1_recon_addr[9:0]];
            end
            INTRA_SRC_LINE: begin
                recon_val_s2 = (intra_ref_s1_comp == 2'd0) ? line_buf_y[intra_ref_s1_line_x] :
                               (intra_ref_s1_comp == 2'd1) ? line_buf_u[intra_ref_s1_line_x] :
                                                             line_buf_v[intra_ref_s1_line_x];
            end
            INTRA_SRC_COL: begin
                recon_val_s2 = (intra_ref_s1_comp == 2'd0) ? col_buf_y[intra_ref_s1_col_ctu_x][intra_ref_s1_col_row] :
                               (intra_ref_s1_comp == 2'd1) ? col_buf_u[intra_ref_s1_col_ctu_x][intra_ref_s1_col_row[4:0]] :
                                                             col_buf_v[intra_ref_s1_col_ctu_x][intra_ref_s1_col_row[4:0]];
            end
            INTRA_SRC_CORNER: begin
                recon_val_s2 = (intra_ref_s1_comp == 2'd0) ? ctu_corner_y[intra_ref_s1_corner_ctu_x][intra_ref_s1_corner_ctu_y] :
                               (intra_ref_s1_comp == 2'd1) ? ctu_corner_u[intra_ref_s1_corner_ctu_x][intra_ref_s1_corner_ctu_y] :
                                                             ctu_corner_v[intra_ref_s1_corner_ctu_x][intra_ref_s1_corner_ctu_y];
            end
            default: recon_val_s2 = 10'd512;
        endcase
    end

    reg [9:0] recon_ram_q;
    reg [7:0] intra_ref_idx_q;
    reg       intra_ref_last_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            recon_ram_q        <= 10'd512;
            intra_ref_active_q <= 1'b0;
            intra_ref_idx_q    <= 8'd0;
            intra_ref_last_q   <= 1'b0;
        end else if (ctu_frame_start) begin
            recon_ram_q        <= 10'd512;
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

    wire [9:0] intra_ref_sample = recon_ram_q;

    //-------------------------------------------------------------------------
    // RMD Reference Sample Feeder
    // Runs independently from TU ref loading, triggered by eval_intra_start
    //-------------------------------------------------------------------------
    reg        rmd_ref_active;
    reg [7:0]  rmd_ref_idx;
    wire [7:0] rmd_ref_max = (8'd1 << (rmd_pu_size_log2 + 2)); // 4N
    wire [7:0] rmd_ref_half = (8'd1 << (rmd_pu_size_log2 + 1)); // 2N
    wire [5:0] rmd_N = 6'd1 << rmd_pu_size_log2;

    // RMD ref feeding uses same coordinate logic as TU ref feeding
    // but with pu_x/pu_y (CU position) instead of reg_tu_x/reg_tu_y
    reg [11:0] rmd_recon_rd_addr;
    reg        rmd_recon_rd_valid;
    reg [9:0]  rmd_recon_ram_q;
    reg        rmd_recon_rd_valid_q;
    reg        rmd_ref_active_q;
    reg [7:0]  rmd_ref_idx_q;
    reg        rmd_ref_last_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rmd_ref_active <= 0;
            rmd_ref_idx <= 0;
        end else begin
            if (eval_intra_start) begin
                rmd_ref_active <= 1'b1;
                rmd_ref_idx <= 8'd0;
            end else if (rmd_ref_active) begin
                if (rmd_ref_idx == rmd_ref_max) begin
                    rmd_ref_active <= 1'b0;
                end else begin
                    rmd_ref_idx <= rmd_ref_idx + 1;
                end
            end
        end
    end

    // Latch pu_x/pu_y and ctu_x/ctu_y at cu_valid time (guaranteed valid from partitioner)
    reg [5:0] rmd_latched_pu_x, rmd_latched_pu_y;
    reg [5:0] rmd_latched_ctu_x, rmd_latched_ctu_y;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rmd_latched_pu_x  <= 6'd0;
            rmd_latched_pu_y  <= 6'd0;
            rmd_latched_ctu_x <= 6'd0;
            rmd_latched_ctu_y <= 6'd0;
        end else if (cu_valid) begin
            rmd_latched_pu_x  <= cu_x;
            rmd_latched_pu_y  <= cu_y;
            rmd_latched_ctu_x <= ctu_x;
            rmd_latched_ctu_y <= ctu_y;
        end
    end

    wire [7:0] rmd_top_idx_rel = (rmd_ref_idx >= 8'd1) ? (rmd_ref_idx - 8'd1) : 8'd0;
    wire [7:0] rmd_left_idx_rel = (rmd_ref_idx > rmd_ref_half) ? (rmd_ref_idx - rmd_ref_half - 8'd1) : 8'd0;

    wire [11:0] rmd_avail_pic_x = ({6'd0, rmd_latched_ctu_x, 6'd0}) + {6'd0, rmd_latched_pu_x};
    wire [11:0] rmd_avail_pic_y = ({6'd0, rmd_latched_ctu_y, 6'd0}) + {6'd0, rmd_latched_pu_y};

    wire rmd_top_right_avail = check_top_right_avail(rmd_latched_pu_x, rmd_latched_pu_y, rmd_N, rmd_avail_pic_x, rmd_latched_ctu_y);
    wire rmd_bottom_left_avail = check_bottom_left_avail(rmd_latched_pu_x, rmd_latched_pu_y, rmd_N, rmd_avail_pic_y, rmd_latched_ctu_x);

    wire [6:0] rmd_top_col_unclamped = {1'b0, rmd_latched_pu_x} + {1'b0, rmd_top_idx_rel[5:0]};
    wire rmd_top_col_use_unclamped = (rmd_top_idx_rel < {2'b0, rmd_N}) || rmd_top_right_avail;
    wire [6:0] rmd_top_col_effective = rmd_top_col_use_unclamped ? rmd_top_col_unclamped : ({1'b0, rmd_latched_pu_x} + {1'b0, rmd_N} - 7'd1);
    wire [5:0] rmd_top_col_clamped = (rmd_top_col_effective <= 7'd63) ? rmd_top_col_effective[5:0] : (rmd_latched_pu_x + rmd_N - 6'd1);

    wire [6:0] rmd_left_row_unclamped = {1'b0, rmd_latched_pu_y} + {1'b0, rmd_left_idx_rel[5:0]};
    wire rmd_left_row_use_unclamped = (rmd_left_idx_rel < {2'b0, rmd_N}) || rmd_bottom_left_avail;
    wire [6:0] rmd_left_row_effective = rmd_left_row_use_unclamped ? rmd_left_row_unclamped : ({1'b0, rmd_latched_pu_y} + {1'b0, rmd_N} - 7'd1);
    wire [5:0] rmd_left_row_clamped = (rmd_left_row_effective <= 7'd63) ? rmd_left_row_effective[5:0] : (rmd_latched_pu_y + rmd_N - 6'd1);

    wire [11:0] rmd_abs_top_x_raw = {6'd0, rmd_latched_ctu_x, 6'd0} + {5'd0, rmd_top_col_effective};
    wire [11:0] rmd_abs_ref_top_x = (rmd_abs_top_x_raw < FRAME_WIDTH) ? rmd_abs_top_x_raw : (FRAME_WIDTH - 12'd1);
    wire [11:0] rmd_abs_ref_corner_x = {6'd0, rmd_latched_ctu_x, 6'd0} + {6'd0, rmd_latched_pu_x} - 12'd1;
    wire [11:0] rmd_abs_ctu_corner_x = {6'd0, rmd_latched_ctu_x, 6'd0} - 12'd1;

    // Chroma RMD coordinate derivation (4:2:0 format)
    wire [5:0] rmd_N_c = rmd_N >> 1;
    wire [4:0] rmd_latched_pu_x_c = rmd_latched_pu_x[5:1];
    wire [4:0] rmd_latched_pu_y_c = rmd_latched_pu_y[5:1];

    wire [5:0] rmd_top_idx_c_rel = (rmd_ref_idx >= 8'd1) ? (rmd_ref_idx[5:0] - 6'd1) : 6'd0;
    wire [5:0] rmd_left_idx_c_rel = (rmd_ref_idx > rmd_N) ? (rmd_ref_idx[5:0] - rmd_N - 6'd1) : 6'd0;

    wire [5:0] rmd_top_col_c_unclamped = {1'b0, rmd_latched_pu_x_c} + rmd_top_idx_c_rel;
    wire rmd_top_col_c_use_unclamped = (rmd_top_idx_c_rel < rmd_N_c) || rmd_top_right_avail;
    wire [5:0] rmd_top_col_c_effective = rmd_top_col_c_use_unclamped ? rmd_top_col_c_unclamped : ({1'b0, rmd_latched_pu_x_c} + rmd_N_c - 6'd1);
    wire [4:0] rmd_top_col_c_clamped = (rmd_top_col_c_effective <= 6'd31) ? rmd_top_col_c_effective[4:0] : (rmd_latched_pu_x_c + rmd_N_c[4:0] - 5'd1);

    wire [5:0] rmd_left_row_c_unclamped = {1'b0, rmd_latched_pu_y_c} + rmd_left_idx_c_rel;
    wire rmd_left_row_c_use_unclamped = (rmd_left_idx_c_rel < rmd_N_c) || rmd_bottom_left_avail;
    wire [5:0] rmd_left_row_c_effective = rmd_left_row_c_use_unclamped ? rmd_left_row_c_unclamped : ({1'b0, rmd_latched_pu_y_c} + rmd_N_c - 6'd1);
    wire [4:0] rmd_left_row_c_clamped = (rmd_left_row_c_effective <= 6'd31) ? rmd_left_row_c_effective[4:0] : (rmd_latched_pu_y_c + rmd_N_c[4:0] - 5'd1);

    wire [11:0] rmd_abs_top_x_c_raw = {7'd0, rmd_latched_ctu_x, 5'd0} + {6'd0, rmd_top_col_c_effective};
    wire [11:0] rmd_abs_ref_top_x_c = (rmd_abs_top_x_c_raw < (FRAME_WIDTH/2)) ? rmd_abs_top_x_c_raw : ((FRAME_WIDTH/2) - 12'd1);
    wire [11:0] rmd_abs_ref_corner_x_c = {7'd0, rmd_latched_ctu_x, 5'd0} + {7'd0, rmd_latched_pu_x_c} - 12'd1;
    wire [11:0] rmd_abs_ctu_corner_x_c = {7'd0, rmd_latched_ctu_x, 5'd0} - 12'd1;

    wire rmd_top_available    = (rmd_latched_pu_y > 0) || (rmd_latched_ctu_y > 0);
    wire rmd_left_available   = (rmd_latched_pu_x > 0) || (rmd_latched_ctu_x > 0);
    wire rmd_corner_available = rmd_top_available && rmd_left_available;
    wire rmd_any_available    = rmd_top_available || rmd_left_available;

    wire [9:0] rmd_first_top_sample = 
        (rmd_latched_pu_y > 0) ? recon_y_ram[{rmd_latched_pu_y - 6'd1, rmd_latched_pu_x}] :
        (rmd_latched_ctu_y > 0) ? line_buf_y[{6'd0, rmd_latched_ctu_x, 6'd0} + {6'd0, rmd_latched_pu_x}] :
        10'd512;

    wire [9:0] rmd_first_left_sample = 
        (rmd_latched_pu_x > 0) ? recon_y_ram[{rmd_latched_pu_y, rmd_latched_pu_x - 6'd1}] :
        (rmd_latched_ctu_x > 0) ? col_buf_y[rmd_latched_ctu_x[1:0] - 2'd1][rmd_latched_pu_y] :
        10'd512;

    wire [9:0] rmd_first_top_sample_u = 
        (rmd_latched_pu_y > 0) ? recon_u_ram[{rmd_latched_pu_y_c - 5'd1, rmd_latched_pu_x_c}] :
        (rmd_latched_ctu_y > 0) ? line_buf_u[{7'd0, rmd_latched_ctu_x, 5'd0} + {7'd0, rmd_latched_pu_x_c}] :
        10'd512;
    wire [9:0] rmd_first_left_sample_u = 
        (rmd_latched_pu_x > 0) ? recon_u_ram[{rmd_latched_pu_y_c, rmd_latched_pu_x_c - 5'd1}] :
        (rmd_latched_ctu_x > 0) ? col_buf_u[rmd_latched_ctu_x[1:0] - 2'd1][rmd_latched_pu_y_c] :
        10'd512;

    wire [9:0] rmd_first_top_sample_v = 
        (rmd_latched_pu_y > 0) ? recon_v_ram[{rmd_latched_pu_y_c - 5'd1, rmd_latched_pu_x_c}] :
        (rmd_latched_ctu_y > 0) ? line_buf_v[{7'd0, rmd_latched_ctu_x, 5'd0} + {7'd0, rmd_latched_pu_x_c}] :
        10'd512;
    wire [9:0] rmd_first_left_sample_v = 
        (rmd_latched_pu_x > 0) ? recon_v_ram[{rmd_latched_pu_y_c, rmd_latched_pu_x_c - 5'd1}] :
        (rmd_latched_ctu_x > 0) ? col_buf_v[rmd_latched_ctu_x[1:0] - 2'd1][rmd_latched_pu_y_c] :
        10'd512;

    reg [9:0] rmd_recon_val_wire;
    reg [9:0] rmd_recon_val_u_wire;
    reg [9:0] rmd_recon_val_v_wire;
    always @(*) begin
        rmd_recon_rd_addr = 12'd0;
        rmd_recon_rd_valid = rmd_any_available;
        rmd_recon_val_wire = 10'd512;
        rmd_recon_val_u_wire = 10'd512;
        rmd_recon_val_v_wire = 10'd512;
        if (rmd_ref_active) begin
            if (rmd_ref_idx == 8'd0) begin
                // Corner
                if (rmd_corner_available) begin
                    if (rmd_latched_pu_x > 0 && rmd_latched_pu_y > 0) begin
                        rmd_recon_rd_addr = {rmd_latched_pu_y - 6'd1, rmd_latched_pu_x - 6'd1};
                        rmd_recon_val_wire = recon_y_ram[rmd_recon_rd_addr];
                        rmd_recon_val_u_wire = recon_u_ram[{rmd_latched_pu_y_c - 5'd1, rmd_latched_pu_x_c - 5'd1}];
                        rmd_recon_val_v_wire = recon_v_ram[{rmd_latched_pu_y_c - 5'd1, rmd_latched_pu_x_c - 5'd1}];
                    end else if (rmd_latched_pu_y > 0 && rmd_latched_ctu_x > 0) begin
                        rmd_recon_val_wire = col_buf_y[rmd_latched_ctu_x[1:0] - 2'd1][rmd_latched_pu_y - 6'd1];
                        rmd_recon_val_u_wire = col_buf_u[rmd_latched_ctu_x[1:0] - 2'd1][rmd_latched_pu_y_c - 5'd1];
                        rmd_recon_val_v_wire = col_buf_v[rmd_latched_ctu_x[1:0] - 2'd1][rmd_latched_pu_y_c - 5'd1];
                    end else if (rmd_latched_pu_x > 0 && rmd_latched_ctu_y > 0) begin
                        rmd_recon_val_wire = line_buf_y[rmd_abs_ref_corner_x];
                        rmd_recon_val_u_wire = line_buf_u[rmd_abs_ref_corner_x_c];
                        rmd_recon_val_v_wire = line_buf_v[rmd_abs_ref_corner_x_c];
                    end else if (rmd_latched_ctu_x > 0 && rmd_latched_ctu_y > 0) begin
                        rmd_recon_val_wire = ctu_corner_y[rmd_latched_ctu_x - 6'd1][~rmd_latched_ctu_y[0]];
                        rmd_recon_val_u_wire = ctu_corner_u[rmd_latched_ctu_x - 6'd1][~rmd_latched_ctu_y[0]];
                        rmd_recon_val_v_wire = ctu_corner_v[rmd_latched_ctu_x - 6'd1][~rmd_latched_ctu_y[0]];
                    end else begin
                        rmd_recon_val_wire = line_buf_y[rmd_abs_ctu_corner_x];
                        rmd_recon_val_u_wire = line_buf_u[rmd_abs_ctu_corner_x_c];
                        rmd_recon_val_v_wire = line_buf_v[rmd_abs_ctu_corner_x_c];
                    end
                end else if (rmd_top_available) begin
                    rmd_recon_val_wire = rmd_first_top_sample;
                    rmd_recon_val_u_wire = rmd_first_top_sample_u;
                    rmd_recon_val_v_wire = rmd_first_top_sample_v;
                end else if (rmd_left_available) begin
                    rmd_recon_val_wire = rmd_first_left_sample;
                    rmd_recon_val_u_wire = rmd_first_left_sample_u;
                    rmd_recon_val_v_wire = rmd_first_left_sample_v;
                end else begin
                    rmd_recon_val_wire = 10'd512;
                    rmd_recon_val_u_wire = 10'd512;
                    rmd_recon_val_v_wire = 10'd512;
                end
            end else if (rmd_ref_idx <= rmd_ref_half) begin
                // Top row
                if (rmd_top_available) begin
                    if (rmd_latched_pu_y > 0) begin
                        rmd_recon_rd_addr = {rmd_latched_pu_y - 6'd1, rmd_top_col_clamped};
                        rmd_recon_val_wire = recon_y_ram[rmd_recon_rd_addr];
                        if (rmd_ref_idx <= rmd_N) begin
                            rmd_recon_val_u_wire = recon_u_ram[{rmd_latched_pu_y_c - 5'd1, rmd_top_col_c_clamped}];
                            rmd_recon_val_v_wire = recon_v_ram[{rmd_latched_pu_y_c - 5'd1, rmd_top_col_c_clamped}];
                        end
                    end else if (rmd_latched_ctu_y > 0) begin
                        rmd_recon_val_wire = line_buf_y[rmd_abs_ref_top_x];
                        if (rmd_ref_idx <= rmd_N) begin
                            rmd_recon_val_u_wire = line_buf_u[rmd_abs_ref_top_x_c];
                            rmd_recon_val_v_wire = line_buf_v[rmd_abs_ref_top_x_c];
                        end
                    end
                end else if (rmd_left_available) begin
                    rmd_recon_val_wire = rmd_first_left_sample;
                    if (rmd_ref_idx <= rmd_N) begin
                        rmd_recon_val_u_wire = rmd_first_left_sample_u;
                        rmd_recon_val_v_wire = rmd_first_left_sample_v;
                    end
                end else begin
                    rmd_recon_val_wire = 10'd512;
                    rmd_recon_val_u_wire = 10'd512;
                    rmd_recon_val_v_wire = 10'd512;
                end
            end else begin
                // Left column
                if (rmd_left_available) begin
                    if (rmd_latched_pu_x > 0) begin
                        rmd_recon_rd_addr = {rmd_left_row_clamped, rmd_latched_pu_x - 6'd1};
                        rmd_recon_val_wire = recon_y_ram[rmd_recon_rd_addr];
                        if (rmd_ref_idx <= (rmd_N << 1)) begin
                            rmd_recon_val_u_wire = recon_u_ram[{rmd_left_row_c_clamped, rmd_latched_pu_x_c - 5'd1}];
                            rmd_recon_val_v_wire = recon_v_ram[{rmd_left_row_c_clamped, rmd_latched_pu_x_c - 5'd1}];
                        end
                    end else if (rmd_latched_ctu_x > 0) begin
                        rmd_recon_val_wire = col_buf_y[rmd_latched_ctu_x[1:0] - 2'd1][rmd_left_row_clamped];
                        if (rmd_ref_idx <= (rmd_N << 1)) begin
                            rmd_recon_val_u_wire = col_buf_u[rmd_latched_ctu_x[1:0] - 2'd1][rmd_left_row_c_clamped];
                            rmd_recon_val_v_wire = col_buf_v[rmd_latched_ctu_x[1:0] - 2'd1][rmd_left_row_c_clamped];
                        end
                    end
                end else if (rmd_top_available) begin
                    rmd_recon_val_wire = rmd_first_top_sample;
                    if (rmd_ref_idx <= (rmd_N << 1)) begin
                        rmd_recon_val_u_wire = rmd_first_top_sample_u;
                        rmd_recon_val_v_wire = rmd_first_top_sample_v;
                    end
                end else begin
                    rmd_recon_val_wire = 10'd512;
                    rmd_recon_val_u_wire = 10'd512;
                    rmd_recon_val_v_wire = 10'd512;
                end
            end
        end
    end

    // Pipeline for RMD ref samples (1-cycle SRAM latency)
    reg [9:0] rmd_recon_u_ram_q, rmd_recon_v_ram_q;
    always @(posedge clk) begin
        rmd_recon_ram_q       <= rmd_recon_val_wire;
        rmd_recon_u_ram_q     <= rmd_recon_val_u_wire;
        rmd_recon_v_ram_q     <= rmd_recon_val_v_wire;
        rmd_recon_rd_valid_q <= rmd_recon_rd_valid;
        rmd_ref_active_q     <= rmd_ref_active;
        rmd_ref_idx_q        <= rmd_ref_idx;
        rmd_ref_last_q       <= (rmd_ref_idx == rmd_ref_max);
    end

    wire [9:0] rmd_ref_sample   = rmd_recon_rd_valid_q ? rmd_recon_ram_q   : 10'd512;
    wire [9:0] rmd_ref_sample_u = rmd_recon_rd_valid_q ? rmd_recon_u_ram_q : 10'd512;
    wire [9:0] rmd_ref_sample_v = rmd_recon_rd_valid_q ? rmd_recon_v_ram_q : 10'd512;

    // Intra RMD instance (uses its own ref feeding, not TU ref feeding)
    intra_rmd u_intra_rmd (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .start                 (eval_intra_start),
        .pu_x                  (rmd_latched_pu_x),
        .pu_y                  (rmd_latched_pu_y),
        .pu_size_log2          (rmd_pu_size_log2),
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
        .mpm_cand0             (cu_mpm_cand0),
        .mpm_cand1             (cu_mpm_cand1),
        .mpm_cand2             (cu_mpm_cand2),
        .lambda_motion_q8      (md_lambda_motion_q8),
        .cfg_full_35_en        (!eff_rt_fast_mode),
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


    wire [39:0] mc_pred_cb_flat;
    wire [39:0] mc_pred_cr_flat;

    inter_pred_top #(
        .FRAME_W_Y(FRAME_WIDTH),
        .FRAME_H_Y(FRAME_HEIGHT),
        .FRAME_W_C(FRAME_WIDTH / 2),
        .FRAME_H_C(FRAME_HEIGHT / 2)
    ) u_inter_pred (
        .clk              (clk),
        .rst_n            (rst_n),
        .cache_invalidate (gop_frame_start),
        .ref_slot_in      (ref_l0[2:0]),   // DPB slot for ref frame L0[0]
        .ref_slot_l1      (ref_l1[2:0]),   // DPB slot for ref frame L1[0]
        .inter_pred_idc   (ctu_slice_type == 2'd0 ? 2'd2 : 2'd0), // B-slice: Bi-prediction
        .search_start     (eval_inter_start),
        .search_ready     (),
        .cu_orig_flat     (160'd0),
        .cu_x             (({6'd0, rmd_latched_ctu_x} << 6) + {6'd0, rmd_latched_pu_x}),
        .cu_y             (({6'd0, rmd_latched_ctu_y} << 6) + {6'd0, rmd_latched_pu_y}),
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

        .cu_size_log2     (rmd_pu_size_log2),
        .mvp_x_qp         (mvp_x_qp),
        .mvp_y_qp         (mvp_y_qp),
        .lambda_motion_q8 ({3'd0, md_lambda_motion_q8[17:3]}),
        .rt_fast_mode     (eff_rt_fast_mode),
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
        .axi_rlast        (ip_rlast)
    );
    // =========================================================================
    // Reference Frame Store (DPB) for Inter Prediction
    // Maintains reconstructed frames from previous pictures (Slot 0 and Slot 1)
    // Parameterized resolution with dense linear slot+y*stride+x addressing
    // =========================================================================
    wire        filter_out_valid;
    wire        filter_out_ready;
    wire [9:0]  filter_out_pixel;
    wire [1:0]  filter_out_comp;
    wire [11:0] filter_out_x;
    wire [11:0] filter_out_y;

    localparam integer DPB_LUMA_FRAME_SZ   = FRAME_WIDTH * FRAME_HEIGHT;
    localparam integer DPB_CHROMA_FRAME_SZ = (FRAME_WIDTH / 2) * (FRAME_HEIGHT / 2);
    localparam integer DPB_LUMA_TOTAL_SZ   = DPB_LUMA_FRAME_SZ * 2;
    localparam integer DPB_CHROMA_TOTAL_SZ = DPB_CHROMA_FRAME_SZ * 2;
    localparam integer DPB_ADDR_W          = 24;
    localparam [DPB_ADDR_W-1:0] DPB_LUMA_STRIDE_24   = DPB_LUMA_FRAME_SZ;
    localparam [DPB_ADDR_W-1:0] DPB_CHROMA_STRIDE_24 = DPB_CHROMA_FRAME_SZ;
    localparam [DPB_ADDR_W-1:0] DPB_W_Y_24           = FRAME_WIDTH;
    localparam [DPB_ADDR_W-1:0] DPB_W_C_24           = FRAME_WIDTH / 2;

    // Single-bank 2-slot DPB (True Dual-Port BRAM: Port A time-multiplexed R/W,
    // Port B shared between MC 2nd-column read and G-02 Decoded Picture Hash).
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] dpb_luma_ram_l0 [0:DPB_LUMA_TOTAL_SZ-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] dpb_cb_ram_l0   [0:DPB_CHROMA_TOTAL_SZ-1];
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg [9:0] dpb_cr_ram_l0   [0:DPB_CHROMA_TOTAL_SZ-1];

    // synthesis translate_off
    integer dpb_init_i;
    initial begin
        for (dpb_init_i = 0; dpb_init_i < DPB_LUMA_TOTAL_SZ; dpb_init_i = dpb_init_i + 1) begin
            dpb_luma_ram_l0[dpb_init_i] = 10'd512;
        end
        for (dpb_init_i = 0; dpb_init_i < DPB_CHROMA_TOTAL_SZ; dpb_init_i = dpb_init_i + 1) begin
            dpb_cb_ram_l0[dpb_init_i] = 10'd512;
            dpb_cr_ram_l0[dpb_init_i] = 10'd512;
        end
    end
    // synthesis translate_on

    reg [9:0] dpb_rd_luma_l0_a;
    reg [9:0] dpb_rd_cb_l0_a;
    reg [9:0] dpb_rd_cr_l0_a;
    reg [9:0] dpb_rd_luma_l0_b;
    reg [9:0] dpb_rd_cb_l0_b;
    reg [9:0] dpb_rd_cr_l0_b;

    wire [DPB_ADDR_W-1:0] mc_rd_addr_a;
    wire [DPB_ADDR_W-1:0] mc_rd_addr_b;
    wire [DPB_ADDR_W-1:0] mc_rd_addr_a_chr = (reg_tu_comp != 2'd0) ? mc_rd_addr_a : 24'd0;
    wire [DPB_ADDR_W-1:0] mc_rd_addr_b_chr = (reg_tu_comp != 2'd0) ? mc_rd_addr_b : 24'd0;

    // Reference slot index from GOP controller (declared before DPB BRAM read ports)
    wire [2:0] ref_slot_0 = ref_l0[2:0];
    wire [2:0] ref_slot_1 = ref_l1[2:0];

    // Single-window 1-pass (uni / identical bi-pred) vs 2-pass (distinct L0+L1 bi-pred) MC control
    wire mc_bi_same_pass = (latched_cu_inter_dir == 2'd2) && (ref_slot_0[0] == ref_slot_1[0]) &&
                           (latched_cu_mv_x == latched_cu_mv_l1_x) && (latched_cu_mv_y == latched_cu_mv_l1_y);
    wire mc_needs_two_pass = (latched_cu_inter_dir == 2'd2) && !mc_bi_same_pass;
    reg  mc_pass;
    wire mc_use_l1 = (latched_cu_inter_dir == 2'd1) || (mc_needs_two_pass && mc_pass);
    wire mc_active_slot = mc_use_l1 ? ref_slot_1[0] : ref_slot_0[0];
    wire signed [11:0] mc_active_mv_x = mc_use_l1 ? latched_cu_mv_l1_x : latched_cu_mv_x;
    wire signed [11:0] mc_active_mv_y = mc_use_l1 ? latched_cu_mv_l1_y : latched_cu_mv_y;
    (* ramstyle = "M10K, no_rw_check", ram_style = "block" *) reg signed [15:0] mc_bi_l0_ram [0:1023];
    reg signed [15:0] mc_bi_l0_q;

    // 1-cycle registered DPB write pipeline breaks the deblock->SAO->DPB BRAM critical path
    // and works with Port-A time-multiplexed R/W to eliminate DPB BRAM replication.
    reg        dpb_wr_luma_d1;
    reg        dpb_wr_cb_d1;
    reg        dpb_wr_cr_d1;
    reg        dpb_wr_slot_d1;
    reg [9:0]  dpb_wr_pixel_d1;
    reg [11:0] dpb_wr_x_d1;
    reg [11:0] dpb_wr_y_d1;

    wire dpb_wr_in_bounds = (filter_out_comp == 2'd0)
        ? ((filter_out_x < FRAME_WIDTH) && (filter_out_y < FRAME_HEIGHT))
        : ((filter_out_x < (FRAME_WIDTH / 2)) && (filter_out_y < (FRAME_HEIGHT / 2)));

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dpb_wr_luma_d1  <= 1'b0;
            dpb_wr_cb_d1    <= 1'b0;
            dpb_wr_cr_d1    <= 1'b0;
            dpb_wr_slot_d1  <= 1'b0;
            dpb_wr_pixel_d1 <= 10'd0;
            dpb_wr_x_d1     <= 12'd0;
            dpb_wr_y_d1     <= 12'd0;
        end else begin
            dpb_wr_luma_d1  <= filter_out_valid && filter_out_ready && dpb_wr_in_bounds && (filter_out_comp == 2'd0);
            dpb_wr_cb_d1    <= filter_out_valid && filter_out_ready && dpb_wr_in_bounds && (filter_out_comp == 2'd1);
            dpb_wr_cr_d1    <= filter_out_valid && filter_out_ready && dpb_wr_in_bounds && (filter_out_comp == 2'd2);
            if (filter_out_valid && filter_out_ready && dpb_wr_in_bounds) begin
                dpb_wr_slot_d1  <= latched_wr_slot[0];
                dpb_wr_pixel_d1 <= filter_out_pixel;
                dpb_wr_x_d1     <= filter_out_x;
                dpb_wr_y_d1     <= filter_out_y;
            end
        end
    end

    wire [DPB_ADDR_W-1:0] dpb_wr_luma_lin = (dpb_wr_slot_d1 ? DPB_LUMA_STRIDE_24 : 24'd0)
        + ({{(DPB_ADDR_W-12){1'b0}}, dpb_wr_y_d1} * DPB_W_Y_24)
        + {{(DPB_ADDR_W-12){1'b0}}, dpb_wr_x_d1};
    wire [DPB_ADDR_W-1:0] dpb_wr_chroma_lin = (dpb_wr_slot_d1 ? DPB_CHROMA_STRIDE_24 : 24'd0)
        + ({{(DPB_ADDR_W-12){1'b0}}, dpb_wr_y_d1} * DPB_W_C_24)
        + {{(DPB_ADDR_W-12){1'b0}}, dpb_wr_x_d1};

    // Single muxed Port-A address per DPB RAM enforces True Dual-Port (1W/R + 1R, 0 extra BRAMs)
    wire [DPB_ADDR_W-1:0] dpb_luma_addr_l0_a = dpb_wr_luma_d1
        ? dpb_wr_luma_lin
        : ((mc_active_slot ? DPB_LUMA_STRIDE_24   : 24'd0) + mc_rd_addr_a);
    wire [DPB_ADDR_W-1:0] dpb_cb_addr_l0_a = dpb_wr_cb_d1
        ? dpb_wr_chroma_lin
        : ((mc_active_slot ? DPB_CHROMA_STRIDE_24 : 24'd0) + mc_rd_addr_a_chr);
    wire [DPB_ADDR_W-1:0] dpb_cr_addr_l0_a = dpb_wr_cr_d1
        ? dpb_wr_chroma_lin
        : ((mc_active_slot ? DPB_CHROMA_STRIDE_24 : 24'd0) + mc_rd_addr_a_chr);

    // Port A: Time-multiplexed Write / Synchronous Read A (True Dual-Port BRAM)
    always @(posedge clk) begin
        if (dpb_wr_luma_d1)
            dpb_luma_ram_l0[dpb_luma_addr_l0_a] <= dpb_wr_pixel_d1;
        else
            dpb_rd_luma_l0_a <= dpb_luma_ram_l0[dpb_luma_addr_l0_a];

        if (dpb_wr_cb_d1)
            dpb_cb_ram_l0[dpb_cb_addr_l0_a] <= dpb_wr_pixel_d1;
        else
            dpb_rd_cb_l0_a <= dpb_cb_ram_l0[dpb_cb_addr_l0_a];

        if (dpb_wr_cr_d1)
            dpb_cr_ram_l0[dpb_cr_addr_l0_a] <= dpb_wr_pixel_d1;
        else
            dpb_rd_cr_l0_a <= dpb_cr_ram_l0[dpb_cr_addr_l0_a];
    end

    // Port B: Independent Synchronous Read B (0 extra BRAM tiles)
    // Shared between MC reads (active CTU phase) and G-02 Decoded Picture Hash (post-recon phase).
    wire                  dpb_b_l0_slot  = pic_hash_active ? pic_hash_rd_slot   : mc_active_slot;
    wire [DPB_ADDR_W-1:0] dpb_b_l0_y_off = pic_hash_active ? pic_hash_rd_addr_y : mc_rd_addr_b;
    wire [DPB_ADDR_W-1:0] dpb_b_l0_c_off = pic_hash_active ? pic_hash_rd_addr_c : mc_rd_addr_b_chr;

    always @(posedge clk) begin
        dpb_rd_luma_l0_b <= dpb_luma_ram_l0[(dpb_b_l0_slot  ? DPB_LUMA_STRIDE_24   : 24'd0) + dpb_b_l0_y_off];
        dpb_rd_cb_l0_b   <= dpb_cb_ram_l0  [(dpb_b_l0_slot  ? DPB_CHROMA_STRIDE_24 : 24'd0) + dpb_b_l0_c_off];
        dpb_rd_cr_l0_b   <= dpb_cr_ram_l0  [(dpb_b_l0_slot  ? DPB_CHROMA_STRIDE_24 : 24'd0) + dpb_b_l0_c_off];
    end

    function automatic [9:0] clip_bd10;
        input signed [24:0] v;
        begin
            if (v < 25'sd0) clip_bd10 = 10'd0;
            else if (v > 25'sd1023) clip_bd10 = 10'd1023;
            else clip_bd10 = v[9:0];
        end
    endfunction

    // Motion vector components in integer units and fractional phases (selected by mc_pass)
    wire signed [11:0] mv_x_int = $signed(mc_active_mv_x) >>> 2;
    wire signed [11:0] mv_y_int = $signed(mc_active_mv_y) >>> 2;
    wire [1:0] luma_frac_x = mc_active_mv_x[1:0];
    wire [1:0] luma_frac_y = mc_active_mv_y[1:0];

    // Chroma: MV in 1/8 units equals luma MV in 1/4 units (Clause 8.5.3.2.1)
    wire signed [11:0] mv_xc_int = $signed(mc_active_mv_x) >>> 3;
    wire signed [11:0] mv_yc_int = $signed(mc_active_mv_y) >>> 3;
    wire [2:0] chroma_frac_x = mc_active_mv_x[2:0];
    wire [2:0] chroma_frac_y = mc_active_mv_y[2:0];

    // TU origin coordinates in picture (general FRAME_WIDTH x FRAME_HEIGHT)
    wire [11:0] tu_abs_origin_x  = {latched_cu_ctu_x, 6'd0} + {6'd0, reg_tu_x};
    wire [11:0] tu_abs_origin_y  = {latched_cu_ctu_y, 6'd0} + {6'd0, reg_tu_y};
    wire [11:0] tu_abs_origin_cx = {1'b0, latched_cu_ctu_x, 5'd0} + {7'd0, reg_tu_x[4:0]};
    wire [11:0] tu_abs_origin_cy = {1'b0, latched_cu_ctu_y, 5'd0} + {7'd0, reg_tu_y[4:0]};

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
    wire mc_fetch_busy;
    wire [9:0]  mc_rd_data_a = (reg_tu_comp == 2'd0) ? dpb_rd_luma_l0_a :
                               (reg_tu_comp == 2'd1) ? dpb_rd_cb_l0_a   : dpb_rd_cr_l0_a;
    wire [9:0]  mc_rd_data_b = (reg_tu_comp == 2'd0) ? dpb_rd_luma_l0_b :
                               (reg_tu_comp == 2'd1) ? dpb_rd_cb_l0_b   : dpb_rd_cr_l0_b;

    wire [2:0]  mc_frac_x = (reg_tu_comp == 2'd0) ? {1'b0, luma_frac_x} : chroma_frac_x;
    wire [2:0]  mc_frac_y = (reg_tu_comp == 2'd0) ? {1'b0, luma_frac_y} : chroma_frac_y;

    // Sliding-column window DPB fetch engine
    wire         win_valid;
    wire [639:0] win_flat;
    wire [5:0]   win_x;
    wire [5:0]   win_y;
    wire         win_last;

    // Sliding-column window DPB fetch engine (stalls Stage-1 read when Port A writes same comp)
    wire mc_dpb_wr_collision = (reg_tu_comp == 2'd0) ? dpb_wr_luma_d1 :
                               (reg_tu_comp == 2'd1) ? dpb_wr_cb_d1   :
                                                       dpb_wr_cr_d1;

    mc_window_fetch #(
        .PW       (10),
        .FRAME_W_Y(FRAME_WIDTH),
        .FRAME_H_Y(FRAME_HEIGHT),
        .ADDR_W   (DPB_ADDR_W)
    ) u_mc_window_fetch (
        .clk         (clk),
        .rst_n       (rst_n),
        .start       (mc_fetch_start),
        .comp        (reg_tu_comp),
        .tu_size_log2(reg_tu_size_log2),
        .base_x      (mc_base_x_r),
        .base_y      (mc_base_y_r),
        .frac_x      (mc_frac_x_r),
        .frac_y      (mc_frac_y_r),
        .rd_hold     (mc_dpb_wr_collision),
        .rd_addr_a   (mc_rd_addr_a),
        .rd_addr_b   (mc_rd_addr_b),
        .rd_data_a   (mc_rd_data_a),
        .rd_data_b   (mc_rd_data_b),
        .win_valid   (win_valid),
        .win_flat    (win_flat),
        .win_x       (win_x),
        .win_y       (win_y),
        .win_last    (win_last),
        .busy        (mc_fetch_busy)
    );

    // Single Shared Sub-pel Interpolation Core (time-shared between Pass 0 L0 & Pass 1 L1)
    wire               subpel_valid_l0;
    wire signed [15:0] interm_val_l0;

    subpel_interpolation_core #(
        .PIXEL_WIDTH (10),
        .INTERM_WIDTH(16)
    ) u_subpel_core_l0 (
        .clk            (clk),
        .rst_n          (rst_n),
        .valid_in       (win_valid),
        .is_chroma      (reg_tu_comp != 2'd0),
        .frac_x         (mc_frac_x_r),
        .frac_y         (mc_frac_y_r),
        .win_luma_flat  (win_flat),
        .win_chroma_flat(win_flat[159:0]),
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

    wire [9:0] pred_inter_val = (mc_needs_two_pass && mc_pass)
        ? clip_bd10(({{9{mc_bi_l0_q[15]}}, mc_bi_l0_q} + {{9{interm_val_l0[15]}}, interm_val_l0} + 25'sd16) >>> 5)
        : clip_bd10(({{9{interm_val_l0[15]}}, interm_val_l0} + 25'sd8) >>> 4);

    assign inter_pred_valid = subpel_valid_l0 && !(mc_needs_two_pass && !mc_pass);
    assign inter_pred_pixel = pred_inter_val;
    assign inter_out_x      = {4'd0, win_x_s2};
    assign inter_out_y      = {4'd0, win_y_s2};
    assign inter_out_last   = win_last_s2;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mc_pass          <= 1'b0;
            mc_fetch_prep    <= 1'b0;
            mc_fetch_start   <= 1'b0;
            mc_base_x_r      <= 13'sd0;
            mc_base_y_r      <= 13'sd0;
            mc_frac_x_r      <= 3'd0;
            mc_frac_y_r      <= 3'd0;
            inter_p2s_active <= 1'b0;
        end else begin
            mc_fetch_prep  <= 1'b0;
            mc_fetch_start <= mc_fetch_prep;
            if (mc_fetch_prep) begin
                mc_base_x_r <= mc_base_x;
                mc_base_y_r <= mc_base_y;
                mc_frac_x_r <= mc_frac_x;
                mc_frac_y_r <= mc_frac_y;
            end
            if (tu_valid && tu_ready_signal && !latched_cu_is_intra) begin
                mc_pass          <= 1'b0;
                mc_fetch_prep    <= 1'b1;
                inter_p2s_active <= 1'b1;
            end else if (subpel_valid_l0 && win_last_s2 && mc_needs_two_pass && !mc_pass) begin
                mc_pass        <= 1'b1;
                mc_fetch_prep  <= 1'b1;
            end else if (!mc_fetch_prep && !mc_fetch_start && !mc_fetch_busy && !win_valid && !win_valid_s1 && !subpel_valid_l0 &&
                         !(mc_needs_two_pass && !mc_pass)) begin
                inter_p2s_active <= 1'b0;
            end
        end
    end

    wire        intra_out_valid;
    wire [9:0]  intra_out_pixel;
    // intra_out_x, etc moved to top
    wire        intra_out_ready;

    wire [5:0] active_tu_intra_mode = (reg_tu_comp == 2'd0) ? latched_cu_intra_mode : latched_cu_chroma_dir;

    intra_pred_top u_intra_pred (
        .clk              (clk),
        .rst_n            (rst_n),
        .pu_size_log2     (reg_tu_size_log2),
        .intra_mode       (active_tu_intra_mode), // Derived from Mode Decision
        .is_luma          (reg_tu_comp == 2'd0),
        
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
    wire use_idct_bus = idct_start || (!shared_xform_out_fwd_inv_n && !dct_in_valid);

    dct_top u_dct_top (
        .clk              (clk),
        .rst_n            (rst_n),
        .fwd_inv_n        (!idct_start),
        .tu_size_log2     (idct_start ? dct_out_tu_size_log2 : tq_tu_size_log2),
        .is_dst7          (idct_start ? ((dct_out_tu_size_log2 == 3'd2) && latched_cu_is_intra && (tq_tu_comp == 2'd0))
                                      : ((tq_tu_size_log2 == 3'd2)     && latched_cu_is_intra && (tq_tu_comp == 2'd0))),
        .in_valid         (dct_in_valid | idct_start),
        .in_ready         (),  // streaming pipeline, never stalls
        .in_data          (use_idct_bus ? idct_in_data_flat : dct_in_data_flat),
        .out_valid        (shared_xform_out_valid),
        .out_ready        (1'b1),  // downstream scanner always ready (streaming)
        .out_data         (dct_out_data_flat),
        .out_tu_size_log2 (dct_out_tu_size_log2),
        .out_fwd_inv_n    (shared_xform_out_fwd_inv_n),
        .fwd_in_done      (dct_fwd_in_done)
    );

    assign dct_out_valid         = shared_xform_out_valid &&  shared_xform_out_fwd_inv_n;
    assign idct_out_valid        = shared_xform_out_valid && !shared_xform_out_fwd_inv_n;
    assign idct_out_tu_size_log2 = dct_out_tu_size_log2;

    //-------------------------------------------------------------------------
    // Dual-Lane Parallel-to-Serial (P2S) Scanner (2 coeffs/cycle: even + odd)
    //-------------------------------------------------------------------------
    // p2s_active declared above (forward declaration)
    reg  [9:0] p2s_idx;
    reg  [9:0] p2s_max;
    reg signed [15:0] p2s_coeff_0;
    reg signed [15:0] p2s_coeff_1;

    wire [4:0] p2s_x0, p2s_y0;
    wire [4:0] p2s_x1, p2s_y1;

    // Shared 1,024:1 read multiplexer across Lane-0 Forward and Reconstruction P2S scanners
    wire [4:0] shared_xform_rd_y = idct_p2s_active ? idct_p2s_y_next : p2s_y0;
    wire [4:0] shared_xform_rd_x = idct_p2s_active ? idct_p2s_x_next : p2s_x0;
    wire signed [15:0] shared_xform_rd_sample = dct_out_data[shared_xform_rd_y][shared_xform_rd_x];

    // Pruned Lane-1 grid (544:1 vs 1024:1): [0:7][0:7] full (MDCS) + outer odd-diagonal cells only
    wire signed [15:0] p2s_lane1_grid [0:31][0:31];
    generate
        for (gi = 0; gi < 32; gi = gi + 1) begin : gen_l1_row
            for (gj = 0; gj < 32; gj = gj + 1) begin : gen_l1_col
                if ((gi < 8 && gj < 8) ||
                    !(((gi % 4 == 0) && (gj % 4 <= 1)) ||
                      ((gi % 4 == 1) && (gj % 4 >= 1)) ||
                      ((gi % 4 == 2) && (gj % 4 == 3)) ||
                      ((gi % 4 == 3) && (gj % 4 <= 1)))) begin : g_l1_active
                    assign p2s_lane1_grid[gi][gj] = dct_out_data[gi][gj];
                end else begin : g_l1_zero
                    assign p2s_lane1_grid[gi][gj] = 16'sd0;
                end
            end
        end
    endgenerate

    // Derive scan_mode from intra mode per HEVC spec (diagonal=0, horiz=1, vert=2)
    // MDCS applies to Intra TUs: 4x4 and 8x8 for Luma, and 4x4 for Chroma (4:2:0 format) per Clause 7.4.9.11
    wire tu_mdcs_eligible = latched_cu_is_intra &&
                            ((tq_tu_comp == 2'd0 && dct_out_tu_size_log2 <= 3'd3) ||
                             (tq_tu_comp != 2'd0 && dct_out_tu_size_log2 == 3'd2));

    wire [5:0] mdcs_pred_mode_intra = (tq_tu_comp == 2'd0) ? latched_cu_intra_mode : latched_cu_chroma_dir;

    wire [1:0] scan_mode = (tu_mdcs_eligible && mdcs_pred_mode_intra >= 6'd6  && mdcs_pred_mode_intra <= 6'd14) ? 2'd2 :
                           (tu_mdcs_eligible && mdcs_pred_mode_intra >= 6'd22 && mdcs_pred_mode_intra <= 6'd30) ? 2'd1 : 2'd0;

    address_generator u_addr_gen_e (
        .tu_size_log2 (dct_out_tu_size_log2),
        .scan_mode    (scan_mode),
        .scan_idx     (p2s_idx + 10'd2), // Look ahead 1 cycle for next even coeff
        .addr_x       (p2s_x0),
        .addr_y       (p2s_y0)
    );

    address_generator u_addr_gen_o (
        .tu_size_log2 (dct_out_tu_size_log2),
        .scan_mode    (scan_mode),
        .scan_idx     (p2s_idx + 10'd3), // Look ahead 1 cycle for next odd coeff
        .addr_x       (p2s_x1),
        .addr_y       (p2s_y1)
    );

    wire fwd_quant_in_ready_0;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            p2s_active  <= 1'b0;
            p2s_idx     <= 10'd0;
            p2s_max     <= 10'd0;
            p2s_coeff_0 <= 16'sd0;
            p2s_coeff_1 <= 16'sd0;
        end else begin
            if (dct_out_valid) begin
                p2s_active  <= 1'b1;
                p2s_idx     <= 10'd0;
                p2s_max     <= (10'd1 << (dct_out_tu_size_log2 * 2)) - 10'd2;
                p2s_coeff_0 <= dct_out_data[0][0];
                p2s_coeff_1 <= (scan_mode == 2'd1) ? dct_out_data[0][1] : dct_out_data[1][0];
            end else if (p2s_active && fwd_quant_in_ready_0) begin
                if (p2s_idx == p2s_max) begin
                    p2s_active <= 1'b0;
                end else begin
                    p2s_idx     <= p2s_idx + 10'd2;
                    p2s_coeff_0 <= shared_xform_rd_sample;
                    p2s_coeff_1 <= p2s_lane1_grid[p2s_y1][p2s_x1];
                end
            end
        end
    end

    fwd_quant u_fwd_quant_0 (
        .clk              (clk),
        .rst_n            (rst_n),
        .qp               (ctu_qp),
        .tu_comp          (tq_tu_comp),
        .tu_size_log2     (dct_out_tu_size_log2),
        .is_intra         (latched_cu_is_intra),
        .in_valid         (p2s_active),
        .in_ready         (fwd_quant_in_ready_0),
        .in_coeff         (p2s_coeff_0),
        .in_scan_idx      (p2s_idx),
        .in_last          (p2s_idx == p2s_max),
        .out_valid        (quant_out_valid_0),
        .out_ready        (1'b1),
        .out_level        (quant_out_level_0),
        .out_scan_idx     (quant_out_scan_idx_0),
        .out_last         (quant_out_last_0),
        .out_cbf          ()
    );

    fwd_quant u_fwd_quant_1 (
        .clk              (clk),
        .rst_n            (rst_n),
        .qp               (ctu_qp),
        .tu_comp          (tq_tu_comp),
        .tu_size_log2     (dct_out_tu_size_log2),
        .is_intra         (latched_cu_is_intra),
        .in_valid         (p2s_active),
        .in_ready         (),
        .in_coeff         (p2s_coeff_1),
        .in_scan_idx      (p2s_idx | 10'd1),
        .in_last          (p2s_idx == p2s_max),
        .out_valid        (quant_out_valid_1),
        .out_ready        (1'b1),
        .out_level        (quant_out_level_1),
        .out_scan_idx     (quant_out_scan_idx_1),
        .out_last         (),
        .out_cbf          ()
    );

    //-------------------------------------------------------------------------
    // Dual-Lane Reconstruction Loop
    //-------------------------------------------------------------------------
    wire [9:0] inv_quant_out_scan_idx_0;
    wire       inv_quant_out_last_0;
    wire [9:0] inv_quant_out_scan_idx_1;

    inv_quant u_inv_quant_0 (
        .clk              (clk),
        .rst_n            (rst_n),
        .qp               (ctu_qp),
        .tu_comp          (tq_tu_comp),
        .tu_size_log2     (dct_out_tu_size_log2),
        .in_valid         (quant_out_valid_0),
        .in_ready         (),
        .in_level         (quant_out_level_0),
        .in_scan_idx      (quant_out_scan_idx_0),
        .in_last          (quant_out_last_0),
        .out_valid        (inv_quant_out_valid_0),
        .out_ready        (1'b1),
        .out_coeff        (inv_quant_out_coeff_0),
        .out_scan_idx     (inv_quant_out_scan_idx_0),
        .out_last         (inv_quant_out_last_0)
    );

    inv_quant u_inv_quant_1 (
        .clk              (clk),
        .rst_n            (rst_n),
        .qp               (ctu_qp),
        .tu_comp          (tq_tu_comp),
        .tu_size_log2     (dct_out_tu_size_log2),
        .in_valid         (quant_out_valid_1),
        .in_ready         (),
        .in_level         (quant_out_level_1),
        .in_scan_idx      (quant_out_scan_idx_1),
        .in_last          (quant_out_last_0),
        .out_valid        (inv_quant_out_valid_1),
        .out_ready        (1'b1),
        .out_coeff        (inv_quant_out_coeff_1),
        .out_scan_idx     (inv_quant_out_scan_idx_1),
        .out_last         ()
    );

    //-------------------------------------------------------------------------
    // Dual-Lane Serial-to-Parallel (S2P) Split Banked Buffer (LUT-Optimized)
    //-------------------------------------------------------------------------
    reg signed [15:0] s2p_buf_8x8 [0:7][0:7];
    reg signed [15:0] s2p_buf_e   [0:31][0:31];
    reg signed [15:0] s2p_buf_o   [0:31][0:31];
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

    //-------------------------------------------------------------------------
    // Chroma Level-1 Dequantization Calculator for Nonzero DC Reconstruction
    // Implements ITU-T H.265 Section 8.4.3 (Table 8-10) and Section 8.6.2
    //-------------------------------------------------------------------------
    function automatic signed [15:0] calc_chroma_level1_dequant;
        input [5:0] qp_y;
        input [2:0] tu_sz_log2;
        reg [5:0] qp_c;
        reg [2:0] qp_mod6;
        reg [3:0] qp_div6;
        reg [6:0] iqs;
        reg [4:0] cqp_per;
        reg signed [6:0] tr_shift;
        reg signed [6:0] sh_full;
        reg [4:0] r_shift;
        reg [4:0] l_shift;
        reg signed [31:0] prod;
        reg signed [31:0] val_unclipped;
        begin
            // ITU-T H.265 Table 8-10 Chroma QP Mapping
            if      (qp_y < 6'd30)  qp_c = qp_y;
            else if (qp_y == 6'd30) qp_c = 6'd29;
            else if (qp_y == 6'd31) qp_c = 6'd30;
            else if (qp_y == 6'd32) qp_c = 6'd31;
            else if (qp_y == 6'd33) qp_c = 6'd32;
            else if (qp_y == 6'd34 || qp_y == 6'd35) qp_c = 6'd33;
            else if (qp_y == 6'd36 || qp_y == 6'd37) qp_c = 6'd34;
            else if (qp_y == 6'd38 || qp_y == 6'd39) qp_c = 6'd35;
            else if (qp_y == 6'd40 || qp_y == 6'd41) qp_c = 6'd36;
            else if (qp_y == 6'd42 || qp_y == 6'd43) qp_c = 6'd37;
            else                    qp_c = qp_y - 6'd6;

            qp_mod6 = (qp_c >= 6'd48) ? (qp_c - 6'd48) :
                      (qp_c >= 6'd42) ? (qp_c - 6'd42) :
                      (qp_c >= 6'd36) ? (qp_c - 6'd36) :
                      (qp_c >= 6'd30) ? (qp_c - 6'd30) :
                      (qp_c >= 6'd24) ? (qp_c - 6'd24) :
                      (qp_c >= 6'd18) ? (qp_c - 6'd18) :
                      (qp_c >= 6'd12) ? (qp_c - 6'd12) :
                      (qp_c >= 6'd6)  ? (qp_c - 6'd6)  : qp_c[2:0];

            qp_div6 = (qp_c >= 6'd48) ? 4'd8 :
                      (qp_c >= 6'd42) ? 4'd7 :
                      (qp_c >= 6'd36) ? 4'd6 :
                      (qp_c >= 6'd30) ? 4'd5 :
                      (qp_c >= 6'd24) ? 4'd4 :
                      (qp_c >= 6'd18) ? 4'd3 :
                      (qp_c >= 6'd12) ? 4'd2 :
                      (qp_c >= 6'd6)  ? 4'd1 : 4'd0;

            case (qp_mod6)
                3'd0: iqs = 7'd40;
                3'd1: iqs = 7'd45;
                3'd2: iqs = 7'd51;
                3'd3: iqs = 7'd57;
                3'd4: iqs = 7'd64;
                3'd5: iqs = 7'd72;
                default: iqs = 7'd40;
            endcase

            cqp_per  = qp_div6 + 5'd2; // BIT_DEPTH_ADJ = 2 for Main10
            tr_shift = 7'sd5 - $signed({4'b0, tu_sz_log2}); // 15 - 10 - log2
            sh_full  = 7'sd6 - $signed({2'b0, cqp_per}) - tr_shift;
            prod     = $signed({25'd0, iqs});

            if (sh_full > 0) begin
                r_shift       = sh_full[4:0];
                val_unclipped = (prod + $signed(32'd1 << (r_shift - 5'd1))) >>> r_shift;
            end else begin
                l_shift       = (-sh_full);
                val_unclipped = prod <<< l_shift;
            end

            if (val_unclipped > 32'sd32767)       calc_chroma_level1_dequant = 16'sd32767;
            else if (val_unclipped < -32'sd32768) calc_chroma_level1_dequant = -16'sd32768;
            else                                  calc_chroma_level1_dequant = val_unclipped[15:0];
        end
    endfunction

    // Match syntax_coeff.v: for AMVP inter CUs (!is_intra && !is_merge) or cu_skip_flag==1,
    // rqt_root_cbf is 0 when luma_cbf == 0 / skip, so skip Cb/Cr residuals & IDCT.
    wire chroma_root_cbf_zero = (tq_tu_comp != 2'd0) && !latched_cu_is_intra && (!latched_cu_merge || tq_cu_skip) && !cu_luma_cbf;
    wire tu_zero_cbf_bypass   = inv_quant_out_valid_0 && inv_quant_out_last_0 &&
                                (tq_cu_skip || ((tq_tu_comp == 2'd0) && !tu_has_nonzero) || chroma_root_cbf_zero);

`ifndef SYNTHESIS
    integer s_i, s_j;
`endif
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            idct_start_pre <= 1'b0;
            idct_start <= 1'b0;
            idct_start_pending <= 1'b0;
`ifndef SYNTHESIS
            for (s_i = 0; s_i < 8; s_i = s_i + 1) begin
                for (s_j = 0; s_j < 8; s_j = s_j + 1) begin
                    s2p_buf_8x8[s_i][s_j] <= 16'sd0;
                end
            end
            for (s_i = 0; s_i < 32; s_i = s_i + 1) begin
                for (s_j = 0; s_j < 32; s_j = s_j + 1) begin
                    s2p_buf_e[s_i][s_j] <= 16'sd0;
                    s2p_buf_o[s_i][s_j] <= 16'sd0;
                end
            end
`endif
        end else begin
            if (inv_quant_out_valid_0) begin
                s2p_buf_e[s2p_y0][s2p_x0] <= $signed(inv_quant_out_coeff_0);
                if (s2p_y0 < 5'd8 && s2p_x0 < 5'd8) begin
                    s2p_buf_8x8[s2p_y0[2:0]][s2p_x0[2:0]] <= $signed(inv_quant_out_coeff_0);
                end
            end
            if (inv_quant_out_valid_1) begin
                s2p_buf_o[s2p_y1][s2p_x1] <= $signed(inv_quant_out_coeff_1);
                if (s2p_y1 < 5'd8 && s2p_x1 < 5'd8) begin
                    s2p_buf_8x8[s2p_y1[2:0]][s2p_x1[2:0]] <= $signed(inv_quant_out_coeff_1);
                end
            end
            if (inv_quant_out_valid_0 && inv_quant_out_last_0 && (tq_tu_comp != 2'd0) && !tu_has_nonzero && !chroma_root_cbf_zero && !tq_cu_skip) begin
                s2p_buf_8x8[0][0] <= calc_chroma_level1_dequant(ctu_qp, dct_out_tu_size_log2);
                // synthesis translate_off
`ifndef QUIET_SIM
                $display("Time=%0t: [HEVC_TOP] Injecting chroma phantom DC coeff %0d into s2p_buffer for comp=%0d size=%0d (qp=%0d)",
                         $time, calc_chroma_level1_dequant(ctu_qp, dct_out_tu_size_log2), tq_tu_comp, dct_out_tu_size_log2, ctu_qp);
`endif
                // synthesis translate_on
            end

            // Trigger IDCT pipeline when the last coefficient is placed (bypass IDCT on zero-CBF Luma or skipped AMVP Chroma)
            idct_start <= idct_start_pre;

            if (inv_quant_out_valid_0 && inv_quant_out_last_0 && !tu_zero_cbf_bypass) begin
                if (!idct_p2s_active) begin
                    idct_start_pre <= 1'b1;
                end else begin
                    idct_start_pending <= 1'b1;
                end
            end else if (idct_start_pending && !idct_p2s_active) begin
                idct_start_pre <= 1'b1;
                idct_start_pending <= 1'b0;
            end else begin
                idct_start_pre <= 1'b0;
            end
        end
    end

    wire signed [15:0] idct_in_data [0:31][0:31];
    generate
        for (gi = 0; gi < 32; gi = gi + 1) begin : gen_idct_in_row
            for (gj = 0; gj < 32; gj = gj + 1) begin : gen_idct_in_col
                if (gi < 8 && gj < 8) begin : g_s2p_8x8
                    assign idct_in_data[gi][gj] = s2p_buf_8x8[gi][gj];
                end else if (((gi % 4 == 0) && (gj % 4 <= 1)) ||
                             ((gi % 4 == 1) && (gj % 4 >= 1)) ||
                             ((gi % 4 == 2) && (gj % 4 == 3)) ||
                             ((gi % 4 == 3) && (gj % 4 <= 1))) begin : g_s2p_even
                    assign idct_in_data[gi][gj] = s2p_buf_e[gi][gj];
                end else begin : g_s2p_odd
                    assign idct_in_data[gi][gj] = s2p_buf_o[gi][gj];
                end
                assign idct_in_data_flat[(gi*32+gj)*16 +: 16] = idct_in_data[gi][gj];
            end
        end
    endgenerate

    //-------------------------------------------------------------------------
    // Parallel to Serial (P2S) Raster Scanner for Recon
    //-------------------------------------------------------------------------
    // idct_p2s_active declared above (forward declaration)
    reg [9:0]  idct_p2s_idx;
    reg [9:0]  idct_p2s_max;
    reg [2:0]  idct_p2s_log2;
    reg signed [15:0] idct_p2s_coeff;
    assign residual_data = idct_p2s_coeff; // Connect debug wire
    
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

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            idct_p2s_active  <= 1'b0;
            idct_zero_bypass <= 1'b0;
            idct_p2s_idx     <= 10'd0;
            idct_p2s_max     <= 10'd0;
            idct_p2s_log2    <= 3'd0;
            idct_p2s_coeff   <= 16'sd0;
        end else begin
            if (idct_out_valid) begin // Triggered when IDCT finishes
                idct_p2s_active  <= 1'b1;
                idct_zero_bypass <= 1'b0;
                idct_p2s_idx     <= 10'd0;
                idct_p2s_max     <= (10'd1 << (idct_out_tu_size_log2 * 2)) - 10'd1;
                idct_p2s_log2    <= idct_out_tu_size_log2;
                idct_p2s_coeff   <= dct_out_data[0][0];
            end else if (tu_zero_cbf_bypass) begin // Zero-CBF Luma or skipped AMVP Chroma: skip IDCT pass
                idct_p2s_active  <= 1'b1;
                idct_zero_bypass <= 1'b1;
                idct_p2s_idx     <= 10'd0;
                idct_p2s_max     <= (10'd1 << (dct_out_tu_size_log2 * 2)) - 10'd1;
                idct_p2s_log2    <= dct_out_tu_size_log2;
                idct_p2s_coeff   <= 16'sd0;
            end else if (idct_p2s_active && idct_p2s_ready) begin
                if (idct_p2s_idx == idct_p2s_max) begin
                    idct_p2s_active  <= 1'b0;
                    idct_zero_bypass <= 1'b0;
                end else begin
                    idct_p2s_idx   <= idct_p2s_idx + 10'd1;
                    idct_p2s_coeff <= idct_zero_bypass ? 16'sd0 : shared_xform_rd_sample;
                end
            end
        end
    end

    recon_unit u_recon_unit (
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
        .res_coeff        (idct_p2s_coeff),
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

    // 2-entry SAO Stats FIFO decouples inloop S_STATS from CABAC Backend (Phase B2 Ping-Pong)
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
    wire       sao_fifo_pop  = (((cabac_be_state == CABAC_BE_IDLE) && (cabac_be_pending_cnt > 2'd0) && cfg_sao_enable) ||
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
            if (cabac_flush_done) cabac_finished  <= 1'b1;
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
        .FRAME_WIDTH  (FRAME_WIDTH),
        .FRAME_HEIGHT (FRAME_HEIGHT),
        .DPB_ADDR_W   (DPB_ADDR_W)
    ) u_pic_hash_calc (
        .clk                (clk),
        .rst_n              (rst_n),
        .frame_clear        (gop_frame_start),
        .start              (eff_sei_hash_enable && recon_finished_d1 && !recon_finished_d2),
        .wr_slot            (latched_wr_slot[0]),
        .active             (pic_hash_active),
        .rd_slot            (pic_hash_rd_slot),
        .rd_addr_y          (pic_hash_rd_addr_y),
        .rd_addr_c          (pic_hash_rd_addr_c),
        .dpb_y_data         (dpb_rd_luma_l0_b),
        .dpb_cb_data        (dpb_rd_cb_l0_b),
        .dpb_cr_data        (dpb_rd_cr_l0_b),
        .hash_valid         (pic_hash_valid),
        .hash_y             (pic_hash_y),
        .hash_cb            (pic_hash_cb),
        .hash_cr            (pic_hash_cr)
    );

    wire combined_frame_done = cabac_finished && recon_finished && (!eff_sei_hash_enable || slice_done_seen);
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

    reg recon_out_valid_d;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) recon_out_valid_d <= 1'b0;
        else recon_out_valid_d <= recon_out_valid;
    end

    // Compute CU size_log2 from cu_size for map_update
    wire [2:0] map_update_size_log2_w = (map_update_size_r >= 7'd64) ? 3'd6 :
                                         (map_update_size_r >= 7'd32) ? 3'd5 :
                                         (map_update_size_r >= 7'd16) ? 3'd4 :
                                         (map_update_size_r >= 7'd8)  ? 3'd3 : 3'd2;

    decoder_inloop_filters #(
        .FRAME_WIDTH      (FRAME_WIDTH),
        .FRAME_HEIGHT     (FRAME_HEIGHT)
    ) u_inloop_filters (
        .clk              (clk),
        .rst_n            (rst_n),
        .ctu_x            (ctu_x),
        .ctu_y            (ctu_y),
        .ctu_addr         (ctu_addr),
        .frame_width_px   (frame_width_px),
        .frame_height_px  (frame_height_px),
        .in_valid         (recon_out_valid),
        .in_pixel         (recon_out_pixel),
        .in_x             (recon_out_x),
        .in_y             (recon_out_y),
        .in_comp          (recon_out_comp),
        .orig_in_valid    (recon_out_valid_d),
        .orig_in_y        (orig_y_data_q),
        .orig_in_u        (orig_u_data_q),
        .orig_in_v        (orig_v_data_q),
        .sao_enable       (cfg_sao_enable),
        .ctu_qp           (ctu_qp),
        .sao_stats_done   (inloop_sao_stats_done),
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
        .beta_offset_div2    (eff_db_ctrl_en ? eff_db_beta_offset_div2 : 4'sd0),
        .tc_offset_div2      (eff_db_ctrl_en ? eff_db_tc_offset_div2   : 4'sd0),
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
        .inloop_ready     (inloop_ready)
    );

    frame_store #(
        .FRAME_WIDTH(FRAME_WIDTH),
        .FRAME_HEIGHT(FRAME_HEIGHT)
    ) u_frame_store (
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
        .wr_last          (sync_frame_done_pulse),


        
        .rd_req_valid     (1'b0),
        .rd_req_ready     (),
        .rd_slot          (3'd0),
        .rd_x             (13'd0),
        .rd_y             (13'd0),
        .rd_blk_w         (7'd0),
        .rd_blk_h         (7'd0),
        .rd_comp          (2'd0),
        .rd_resp_valid    (),
        .rd_resp_ready    (1'b1),
        .rd_resp_pixel    (),
        .rd_resp_last     (),

        .cache_valid      (),
        .cache_pixel      (),
        .cache_x          (),
        .cache_y          (),
        .cache_comp       (),

        .axi_awvalid      (axi_awvalid),
        .axi_awready      (axi_awready),
        .axi_awaddr       (axi_awaddr),
        .axi_awlen        (axi_awlen),
        .axi_awsize       (axi_awsize),
        .axi_awburst      (axi_awburst),
        .axi_wvalid       (axi_wvalid),
        .axi_wready       (axi_wready),
        .axi_wdata        (axi_wdata),
        .axi_wstrb        (axi_wstrb),
        .axi_wlast        (axi_wlast),
        .axi_bvalid       (axi_bvalid),
        .axi_bready       (axi_bready),
        .axi_arvalid      (fs_arvalid),
        .axi_arready      (fs_arready),
        .axi_araddr       (fs_araddr),
        .axi_arlen        (fs_arlen),
        .axi_arsize       (fs_arsize),
        .axi_arburst      (fs_arburst),
        .axi_rvalid       (fs_rvalid),
        .axi_rready       (fs_rready),
        .axi_rdata        (fs_rdata),
        .axi_rlast        (fs_rlast)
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
        
        .m_arvalid        (axi_arvalid),
        .m_arready        (axi_arready),
        .m_araddr         (axi_araddr),
        .m_arlen          (axi_arlen),
        .m_arsize         (axi_arsize),
        .m_arburst        (axi_arburst),
        .m_rvalid         (axi_rvalid),
        .m_rready         (axi_rready),
        .m_rdata          (axi_rdata),
        .m_rlast          (axi_rlast)
    );

    //-------------------------------------------------------------------------
    // Entropy & Output
    //-------------------------------------------------------------------------
    //-------------------------------------------------------------------------
    // CABAC Sequencer & Coefficient Buffer (4x4)
    //-------------------------------------------------------------------------
    wire        coeff_buf_re;
    wire [11:0] coeff_buf_raddr;
    wire signed [15:0] coeff_buf_rdata;
    
    coeff_buffer #(
        .DATA_W (16),
        .DEPTH  (4096),
        .ADDR_W (12)
    ) u_coeff_buffer (
        .clk    (clk),
        .we0    (quant_out_valid_0),
        .waddr0 ({tu_fifo_wr_ptr, quant_out_scan_idx_0[9:1]}),
        .wdata0 (quant_out_level_0),
        .we1    (quant_out_valid_1),
        .waddr1 ({tu_fifo_wr_ptr, quant_out_scan_idx_1[9:1]}),
        .wdata1 (quant_out_level_1),
        .re     (coeff_buf_re),
        .raddr  ({tu_fifo_rd_ptr, coeff_buf_raddr[9:0]}),
        .rdata  (coeff_buf_rdata)
    );

    reg         cu_cbf_latched;
    reg [9:0]   tu_last_sig_idx;
    reg [63:0]  tq_cg_nonzero_mask;

    // 4-entry TU Metadata FIFO decouples TQ/Recon from CABAC coeff entropy coding
    reg [1:0]   tu_fifo_comp      [0:3];
    reg [2:0]   tu_fifo_size_log2 [0:3];
    reg         tu_fifo_cbf       [0:3];
    reg [9:0]   tu_fifo_last_pos  [0:3];
    reg [1:0]   tu_fifo_scan_mode [0:3];
    reg [63:0]  tu_fifo_cg_mask   [0:3];
    reg         tu_fifo_is_intra  [0:3];

    wire [5:0]  quant_cg_bit      = (tq_tu_comp == 2'd0) ? quant_out_scan_idx_0[9:4] : {2'b00, quant_out_scan_idx_0[7:4]};
    wire        quant_cur_nz_0    = (quant_out_level_0 != 16'd0);
    wire        quant_cur_nz_1    = (quant_out_level_1 != 16'd0);
    assign      quant_cur_nz      = quant_cur_nz_0 | quant_cur_nz_1;
    assign      final_tu_nz       = !tq_cu_skip && (tu_has_nonzero | quant_cur_nz);
    wire [9:0]  final_tu_last_idx = quant_cur_nz_1 ? quant_out_scan_idx_1 :
                                    quant_cur_nz_0 ? quant_out_scan_idx_0 : tu_last_sig_idx;
    wire [63:0] final_tu_cg_mask  = tq_cg_nonzero_mask | (quant_cur_nz ? (64'd1 << quant_cg_bit) : 64'd0);

    wire        tu_fifo_push      = quant_out_valid_0 && quant_out_last_0 && !tq_cu_skip;
    wire        tu_fifo_pop       = (cabac_state == CABAC_WAIT_COEFF_DONE) && cabac_coeff_done;
    wire        tu_fifo_empty     = (tu_fifo_count == 3'd0);

    integer tf_i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cu_cbf_latched     <= 1'b0;
            cu_luma_cbf        <= 1'b0;
            tu_last_sig_idx    <= 10'd0;
            tu_has_nonzero     <= 1'b0;
            tq_cg_nonzero_mask <= 64'd0;
            tu_fifo_wr_ptr     <= 2'd0;
            tu_fifo_rd_ptr     <= 2'd0;
            tu_fifo_count      <= 3'd0;
            for (tf_i = 0; tf_i < 4; tf_i = tf_i + 1) begin
                tu_fifo_comp[tf_i]      <= 2'd0;
                tu_fifo_size_log2[tf_i] <= 3'd2;
                tu_fifo_cbf[tf_i]       <= 1'b0;
                tu_fifo_last_pos[tf_i]  <= 10'd0;
                tu_fifo_scan_mode[tf_i] <= 2'd0;
                tu_fifo_cg_mask[tf_i]   <= 64'd0;
                tu_fifo_is_intra[tf_i]  <= 1'b0;
                tu_fifo_is_last[tf_i]   <= 1'b0;
            end
        end else if (ctu_frame_start) begin
            cu_cbf_latched     <= 1'b0;
            cu_luma_cbf        <= 1'b0;
            tu_last_sig_idx    <= 10'd0;
            tu_has_nonzero     <= 1'b0;
            tq_cg_nonzero_mask <= 64'd0;
            tu_fifo_wr_ptr     <= 2'd0;
            tu_fifo_rd_ptr     <= 2'd0;
            tu_fifo_count      <= 3'd0;
        end else begin
            if (trigger_leaf_cu) begin
                cu_cbf_latched <= 1'b0;
                cu_luma_cbf    <= 1'b0;
            end
            if (dct_start) begin
                tu_last_sig_idx    <= 10'd0;
                tu_has_nonzero     <= 1'b0;
                tq_cg_nonzero_mask <= 64'd0;
            end else if (quant_out_valid_0) begin
                if (quant_cur_nz) begin
                    tu_last_sig_idx <= final_tu_last_idx;
                    tu_has_nonzero  <= 1'b1;
                    tq_cg_nonzero_mask[quant_cg_bit] <= 1'b1;
                end
                cu_cbf_latched <= cu_cbf_latched | quant_cur_nz;
            end

            if (tu_fifo_push) begin
                if (tq_tu_comp == 2'd0) begin
                    cu_luma_cbf <= final_tu_nz;
                end
                tu_fifo_comp[tu_fifo_wr_ptr]      <= tq_tu_comp;
                tu_fifo_size_log2[tu_fifo_wr_ptr] <= tq_tu_size_log2;
                tu_fifo_cbf[tu_fifo_wr_ptr]       <= final_tu_nz;
                tu_fifo_last_pos[tu_fifo_wr_ptr]  <= final_tu_last_idx;
                tu_fifo_scan_mode[tu_fifo_wr_ptr] <= scan_mode;
                tu_fifo_cg_mask[tu_fifo_wr_ptr]   <= final_tu_cg_mask;
                tu_fifo_is_intra[tu_fifo_wr_ptr]  <= latched_cu_is_intra;
                tu_fifo_is_last[tu_fifo_wr_ptr]   <= tq_tu_is_last_in_cu;
                tu_fifo_wr_ptr                    <= tu_fifo_wr_ptr + 2'd1;
                // synthesis translate_off
`ifndef QUIET_SIM
                $display("Time=%0t: [HEVC_TOP] TU quant done! comp=%0d, has_nonzero=%0d, last_idx=%0d", $time, tq_tu_comp, final_tu_nz, final_tu_last_idx);
`endif
                // synthesis translate_on
            end

            if (tu_fifo_pop) begin
                tu_fifo_rd_ptr <= tu_fifo_rd_ptr + 2'd1;
            end

            case ({tu_fifo_push, tu_fifo_pop})
                2'b10:   tu_fifo_count <= tu_fifo_count + 3'd1;
                2'b01:   tu_fifo_count <= tu_fifo_count - 3'd1;
                default: tu_fifo_count <= tu_fifo_count;
            endcase
        end
    end

    // =========================================================================
    // 4-Entry CU Metadata FIFO + Neighbor Skip Tracking
    // Decouples Mode Decision / Partitioner / TQ from CABAC syntax_cu/pred/coeff
    // =========================================================================
    wire [2:0] curr_cu_bx    = cu_x[5:3];
    wire [2:0] curr_cu_by    = cu_y[5:3];
    wire [3:0] curr_cu_bsize = 4'd8 >> cu_depth[1:0];

    // Exact 8x8-block neighbor skip tracking (HM getCtxSkipFlag)
    reg        ctu_skip_map   [0:7][0:7];
    reg        left_col_skip  [0:7];
    reg        above_row_skip [0:(CTU_COLS*8)-1];

    wire       skip_left_avail  = (curr_cu_bx > 3'd0) || (ctu_x > 0);
    wire       skip_above_avail = (curr_cu_by > 3'd0) || (ctu_y > 0);
    wire       skip_left_val    = (curr_cu_bx > 3'd0) ? ctu_skip_map[curr_cu_bx - 3'd1][curr_cu_by]
                                : (ctu_x > 0)          ? left_col_skip[curr_cu_by] : 1'b0;
    wire       skip_above_val   = (curr_cu_by > 3'd0) ? ctu_skip_map[curr_cu_bx][curr_cu_by - 3'd1]
                                : (ctu_y > 0)          ? above_row_skip[{ctu_x, curr_cu_bx}] : 1'b0;
    wire [1:0] cu_skip_ctx_w    = (skip_left_avail ? {1'b0, skip_left_val} : 2'd0) +
                                  (skip_above_avail ? {1'b0, skip_above_val} : 2'd0);

    integer s_init_x, s_init_y;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1)
                for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                    ctu_skip_map[s_init_x][s_init_y] <= 1'b0;
            for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                left_col_skip[s_init_y] <= 1'b0;
            for (s_init_x = 0; s_init_x < (CTU_COLS*8); s_init_x = s_init_x + 1)
                above_row_skip[s_init_x] <= 1'b0;
        end else if (gop_frame_start) begin
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1)
                for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                    ctu_skip_map[s_init_x][s_init_y] <= 1'b0;
            for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                left_col_skip[s_init_y] <= 1'b0;
            for (s_init_x = 0; s_init_x < (CTU_COLS*8); s_init_x = s_init_x + 1)
                above_row_skip[s_init_x] <= 1'b0;
        end else if (ctu_done_pulse) begin
            for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                left_col_skip[s_init_y] <= ctu_skip_map[7][s_init_y];
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1)
                above_row_skip[{ctu_x, s_init_x[2:0]}] <= ctu_skip_map[s_init_x][7];
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1)
                for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1)
                    ctu_skip_map[s_init_x][s_init_y] <= 1'b0;
        end else if (trigger_cu && !node_split_start) begin
            for (s_init_x = 0; s_init_x < 8; s_init_x = s_init_x + 1) begin
                for (s_init_y = 0; s_init_y < 8; s_init_y = s_init_y + 1) begin
                    if (s_init_x >= curr_cu_bx && s_init_x < curr_cu_bx + curr_cu_bsize &&
                        s_init_y >= curr_cu_by && s_init_y < curr_cu_by + curr_cu_bsize) begin
                        ctu_skip_map[s_init_x][s_init_y] <= md_eff_skip_flag;
                    end
                end
            end
        end
    end

    // Neighbor intra mode tracking for CABAC intra MPM derivation
    // Standard HEVC Clause 8.4.2 / HM getIntraDirPredictor
    reg [5:0] ctu_intra_mode_map [0:7][0:7];
    reg [5:0] left_col_intra_mode [0:7];

    // Inside CTU: neighbor at (curr_cu_bx - 1, curr_cu_by)
    // Left boundary of CTU: across CTU if ctu_x > 0, else unavailable (DC=1)
    wire [5:0] cu_left_intra_mode_w = (curr_cu_bx > 3'd0) ? ctu_intra_mode_map[curr_cu_bx - 3'd1][curr_cu_by]
                                    : (ctu_x > 0)          ? left_col_intra_mode[curr_cu_by]
                                    : 6'd1;

    // Inside CTU (curr_cu_by > 0): neighbor at (curr_cu_bx, curr_cu_by - 1).
    // CTU top boundary (curr_cu_by == 0): above neighbor is ALWAYS unavailable (mode defaults to DC=1).
    wire [5:0] cu_above_intra_mode_w = (curr_cu_by > 3'd0) ? ctu_intra_mode_map[curr_cu_bx][curr_cu_by - 3'd1]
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
            for (m_init_x = 0; m_init_x < 8; m_init_x = m_init_x + 1)
                for (m_init_y = 0; m_init_y < 8; m_init_y = m_init_y + 1)
                    ctu_intra_mode_map[m_init_x][m_init_y] <= 6'd1;
            for (m_init_y = 0; m_init_y < 8; m_init_y = m_init_y + 1)
                left_col_intra_mode[m_init_y] <= 6'd1;
        end else if (gop_frame_start) begin
            for (m_init_x = 0; m_init_x < 8; m_init_x = m_init_x + 1)
                for (m_init_y = 0; m_init_y < 8; m_init_y = m_init_y + 1)
                    ctu_intra_mode_map[m_init_x][m_init_y] <= 6'd1;
            for (m_init_y = 0; m_init_y < 8; m_init_y = m_init_y + 1)
                left_col_intra_mode[m_init_y] <= 6'd1;
        end else if (ctu_done_pulse) begin
            for (m_init_y = 0; m_init_y < 8; m_init_y = m_init_y + 1)
                left_col_intra_mode[m_init_y] <= ctu_intra_mode_map[7][m_init_y];
            for (m_init_x = 0; m_init_x < 8; m_init_x = m_init_x + 1)
                for (m_init_y = 0; m_init_y < 8; m_init_y = m_init_y + 1)
                    ctu_intra_mode_map[m_init_x][m_init_y] <= 6'd1;
        end else if (trigger_cu) begin
            if (leaf_cu_start) begin
                for (m_init_x = 0; m_init_x < 8; m_init_x = m_init_x + 1) begin
                    for (m_init_y = 0; m_init_y < 8; m_init_y = m_init_y + 1) begin
                        if (m_init_x >= curr_cu_bx && m_init_x < curr_cu_bx + curr_cu_bsize &&
                            m_init_y >= curr_cu_by && m_init_y < curr_cu_by + curr_cu_bsize) begin
                            ctu_intra_mode_map[m_init_x][m_init_y] <= md_eff_is_intra ? md_eff_intra_mode : 6'd1;
                        end
                    end
                end
            end
        end
    end

    // CU Metadata FIFO arrays (4 entries)
    reg         cu_fifo_is_split        [0:3];
    reg [1:0]   cu_fifo_depth           [0:3];
    reg [1:0]   cu_fifo_split_ctx       [0:3];
    reg         cu_fifo_skip            [0:3];
    reg [1:0]   cu_fifo_skip_ctx        [0:3];
    reg         cu_fifo_merge           [0:3];
    reg [2:0]   cu_fifo_merge_idx       [0:3];
    reg         cu_fifo_is_intra        [0:3];
    reg [5:0]   cu_fifo_intra_mode      [0:3];
    reg [2:0]   cu_fifo_chroma_pm       [0:3];
    reg [5:0]   cu_fifo_left_intra      [0:3];
    reg [5:0]   cu_fifo_above_intra     [0:3];
    reg signed [11:0] cu_fifo_mvd_x     [0:3];
    reg signed [11:0] cu_fifo_mvd_y     [0:3];
    reg [1:0]   cu_fifo_inter_dir       [0:3];
    reg         cu_fifo_mvp_flag_l0     [0:3];
    reg         cu_fifo_mvp_flag_l1     [0:3];
    reg signed [11:0] cu_fifo_mvd_l1_x  [0:3];
    reg signed [11:0] cu_fifo_mvd_l1_y  [0:3];
    reg         cu_fifo_is_last_in_ctu  [0:3];
    reg [`CTU_COORD_WIDTH-1:0] cu_fifo_ctu_x [0:3];
    reg [`CTU_COORD_WIDTH-1:0] cu_fifo_ctu_y [0:3];
    reg [1:0]   cu_fifo_slice_type      [0:3];

    reg [1:0]   cu_fifo_wr_ptr;
    reg [1:0]   cu_fifo_rd_ptr;

    // Active CU registers held stable across CABAC_WAIT_CU_DONE .. CABAC_WAIT_COEFF_DONE
    reg         cabac_cu_is_split;
    reg [1:0]   cabac_cu_depth;
    reg [1:0]   cabac_cu_split_ctx;
    reg         cabac_cu_skip;
    reg [1:0]   cabac_cu_skip_ctx;
    reg         cabac_cu_merge;
    reg [2:0]   cabac_cu_merge_idx;
    reg         cabac_cu_is_intra;
    reg [5:0]   cabac_cu_intra_mode;
    reg [2:0]   cabac_cu_chroma_pm;
    reg [5:0]   cabac_cu_left_intra;
    reg [5:0]   cabac_cu_above_intra;
    reg signed [11:0] cabac_cu_mvd_x;
    reg signed [11:0] cabac_cu_mvd_y;
    reg [1:0]   cabac_cu_inter_dir;
    reg         cabac_cu_mvp_flag_l0;
    reg         cabac_cu_mvp_flag_l1;
    reg signed [11:0] cabac_cu_mvd_l1_x;
    reg signed [11:0] cabac_cu_mvd_l1_y;
    reg         cabac_cu_is_last_in_ctu;
    reg [`CTU_COORD_WIDTH-1:0] cabac_cu_ctu_x;
    reg [`CTU_COORD_WIDTH-1:0] cabac_cu_ctu_y;
    reg [1:0]   cabac_cu_slice_type;

    wire        cu_fifo_push  = trigger_cu;
    wire        cabac_cu_pop  = (cabac_state == CABAC_IDLE) && (cu_fifo_count > 3'd0) && !cabac_ctx_init_busy &&
                                (cfg_sao_enable ? cabac_bin_wr_ready : ((cabac_be_state == CABAC_BE_IDLE) && (cabac_be_pending_cnt == 2'd0)));
    wire        cu_fifo_pop   = cabac_cu_pop;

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
            cabac_cu_chroma_pm      <= 3'd4;
            cabac_cu_left_intra     <= 6'd1;
            cabac_cu_above_intra    <= 6'd1;
            cabac_cu_mvd_x          <= 12'd0;
            cabac_cu_mvd_y          <= 12'd0;
            cabac_cu_inter_dir      <= 2'd0;
            cabac_cu_mvp_flag_l0    <= 1'b0;
            cabac_cu_mvp_flag_l1    <= 1'b0;
            cabac_cu_mvd_l1_x       <= 12'd0;
            cabac_cu_mvd_l1_y       <= 12'd0;
            cabac_cu_is_last_in_ctu <= 1'b0;
            cabac_cu_ctu_x          <= 0;
            cabac_cu_ctu_y          <= 0;
            cabac_cu_slice_type     <= SLICE_I;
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
                cu_fifo_chroma_pm[cf_i]      <= 3'd4;
                cu_fifo_left_intra[cf_i]     <= 6'd1;
                cu_fifo_above_intra[cf_i]    <= 6'd1;
                cu_fifo_mvd_x[cf_i]          <= 12'd0;
                cu_fifo_mvd_y[cf_i]          <= 12'd0;
                cu_fifo_inter_dir[cf_i]      <= 2'd0;
                cu_fifo_mvp_flag_l0[cf_i]    <= 1'b0;
                cu_fifo_mvp_flag_l1[cf_i]    <= 1'b0;
                cu_fifo_mvd_l1_x[cf_i]       <= 12'd0;
                cu_fifo_mvd_l1_y[cf_i]       <= 12'd0;
                cu_fifo_is_last_in_ctu[cf_i] <= 1'b0;
                cu_fifo_ctu_x[cf_i]          <= 0;
                cu_fifo_ctu_y[cf_i]          <= 0;
                cu_fifo_slice_type[cf_i]     <= SLICE_I;
            end
        end else if (ctu_frame_start) begin
            cu_fifo_wr_ptr          <= 2'd0;
            cu_fifo_rd_ptr          <= 2'd0;
            cu_fifo_count           <= 3'd0;
            cabac_cu_is_split       <= 1'b0;
            cabac_cu_is_last_in_ctu <= 1'b0;
        end else begin
            if (cu_fifo_push) begin
                cu_fifo_is_split[cu_fifo_wr_ptr]       <= node_split_start;
                cu_fifo_depth[cu_fifo_wr_ptr]          <= cu_depth[1:0];
                cu_fifo_split_ctx[cu_fifo_wr_ptr]      <= cu_split_ctx;
                cu_fifo_skip[cu_fifo_wr_ptr]           <= md_eff_skip_flag;
                cu_fifo_skip_ctx[cu_fifo_wr_ptr]       <= cu_skip_ctx_w;
                cu_fifo_merge[cu_fifo_wr_ptr]          <= md_eff_merge_flag;
                cu_fifo_merge_idx[cu_fifo_wr_ptr]      <= md_eff_merge_idx;
                cu_fifo_is_intra[cu_fifo_wr_ptr]       <= md_eff_is_intra;
                cu_fifo_intra_mode[cu_fifo_wr_ptr]     <= md_eff_intra_mode;
                cu_fifo_chroma_pm[cu_fifo_wr_ptr]      <= md_eff_chroma_pred_mode;
                cu_fifo_left_intra[cu_fifo_wr_ptr]     <= cu_left_intra_mode_w;
                cu_fifo_above_intra[cu_fifo_wr_ptr]    <= cu_above_intra_mode_w;
                cu_fifo_mvd_x[cu_fifo_wr_ptr]          <= md_cu_eff_mvd_l0_x;
                cu_fifo_mvd_y[cu_fifo_wr_ptr]          <= md_cu_eff_mvd_l0_y;
                cu_fifo_inter_dir[cu_fifo_wr_ptr]      <= md_cu_eff_inter_dir;
                cu_fifo_mvp_flag_l0[cu_fifo_wr_ptr]    <= md_cu_eff_mvp_l0;
                cu_fifo_mvp_flag_l1[cu_fifo_wr_ptr]    <= md_cu_eff_mvp_l1;
                cu_fifo_mvd_l1_x[cu_fifo_wr_ptr]       <= md_cu_eff_mvd_l1_x;
                cu_fifo_mvd_l1_y[cu_fifo_wr_ptr]       <= md_cu_eff_mvd_l1_y;
                cu_fifo_is_last_in_ctu[cu_fifo_wr_ptr] <= leaf_cu_start && cu_is_last_in_ctu;
                cu_fifo_ctu_x[cu_fifo_wr_ptr]          <= ctu_x;
                cu_fifo_ctu_y[cu_fifo_wr_ptr]          <= ctu_y;
                cu_fifo_slice_type[cu_fifo_wr_ptr]     <= ctu_slice_type;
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
                cabac_cu_chroma_pm      <= cu_fifo_chroma_pm[cu_fifo_rd_ptr];
                cabac_cu_left_intra     <= cu_fifo_left_intra[cu_fifo_rd_ptr];
                cabac_cu_above_intra    <= cu_fifo_above_intra[cu_fifo_rd_ptr];
                cabac_cu_mvd_x          <= cu_fifo_mvd_x[cu_fifo_rd_ptr];
                cabac_cu_mvd_y          <= cu_fifo_mvd_y[cu_fifo_rd_ptr];
                cabac_cu_inter_dir      <= cu_fifo_inter_dir[cu_fifo_rd_ptr];
                cabac_cu_mvp_flag_l0    <= cu_fifo_mvp_flag_l0[cu_fifo_rd_ptr];
                cabac_cu_mvp_flag_l1    <= cu_fifo_mvp_flag_l1[cu_fifo_rd_ptr];
                cabac_cu_mvd_l1_x       <= cu_fifo_mvd_l1_x[cu_fifo_rd_ptr];
                cabac_cu_mvd_l1_y       <= cu_fifo_mvd_l1_y[cu_fifo_rd_ptr];
                cabac_cu_is_last_in_ctu <= cu_fifo_is_last_in_ctu[cu_fifo_rd_ptr];
                cabac_cu_ctu_x          <= cu_fifo_ctu_x[cu_fifo_rd_ptr];
                cabac_cu_ctu_y          <= cu_fifo_ctu_y[cu_fifo_rd_ptr];
                cabac_cu_slice_type     <= cu_fifo_slice_type[cu_fifo_rd_ptr];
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
    // CABAC Frontend & Backend Split FSMs (Phase B2 CTU Ping-Pong)
    // FE encodes syntax_cu/pred/coeff into active ctu_bin_ram bank;
    // BE encodes syntax_sao, drains completed ctu_bin_ram bank, emits TRM.
    // =========================================================================
    assign cabac_bin_drain_en = (cabac_be_state == CABAC_BE_DRAIN);

    wire wire_cu_req    = cabac_cu_pop;
    wire wire_pred_req  = (cabac_state == CABAC_WAIT_PRED);
    wire wire_coeff_req = (cabac_state == CABAC_WAIT_COEFF) && !tu_fifo_empty;

    wire cabac_fe_ctu_done =
        ((cabac_state == CABAC_WAIT_CU_DONE) && cabac_cu_done && !cabac_cu_is_split && cabac_cu_skip && cabac_cu_is_last_in_ctu) ||
        ((cabac_state == CABAC_WAIT_COEFF_DONE) && cabac_coeff_done && tu_fifo_is_last[tu_fifo_rd_ptr] && cabac_cu_is_last_in_ctu);

    // 2-entry CTU coordinate FIFO for syntax_sao on BE
    reg [`CTU_COORD_WIDTH-1:0] ctu_be_coord_x [0:1];
    reg [`CTU_COORD_WIDTH-1:0] ctu_be_coord_y [0:1];
    reg        ctu_be_wr_ptr;
    reg        ctu_be_rd_ptr;

    assign ctu_trm_pulse_w = (cabac_be_state == CABAC_BE_TRM_CTU) && !cabac_enc_busy;

    // Frontend FSM
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cabac_state <= CABAC_IDLE;
        end else if (ctu_frame_start) begin
            cabac_state <= CABAC_IDLE;
        end else begin
            case (cabac_state)
                CABAC_IDLE: begin
                    if (cabac_cu_pop) begin
                        cabac_state <= CABAC_WAIT_CU_DONE;
                    end
                end
                CABAC_WAIT_CU_DONE: begin
                    if (cabac_cu_done) begin
                        if (cabac_cu_is_split) begin
                            cabac_state <= CABAC_IDLE;
                        end else if (cabac_cu_skip) begin
                            cabac_state <= CABAC_IDLE;
                        end else if (cabac_cu_merge) begin
                            cabac_state <= CABAC_WAIT_COEFF;
                        end else begin
                            cabac_state <= CABAC_WAIT_PRED;
                        end
                    end
                end
                CABAC_WAIT_PRED: begin
                    cabac_state <= CABAC_WAIT_PRED_DONE;
                end
                CABAC_WAIT_PRED_DONE: begin
                    if (cabac_pred_done) begin
                        cabac_state <= CABAC_WAIT_COEFF;
                    end
                end
                CABAC_WAIT_COEFF: begin
                    if (!tu_fifo_empty) begin
                        cabac_state <= CABAC_WAIT_COEFF_DONE;
                    end
                end
                CABAC_WAIT_COEFF_DONE: begin
                    if (cabac_coeff_done) begin
                        if (!tu_fifo_is_last[tu_fifo_rd_ptr]) begin
                            cabac_state <= CABAC_WAIT_COEFF;
                        end else begin
                            cabac_state <= CABAC_IDLE;
                        end
                    end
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
                    if (cabac_be_pending_cnt > 2'd0) begin
                        if (cfg_sao_enable) begin
                            if (sao_fifo_count > 2'd0) begin
                                cabac_sao_req_r <= 1'b1;
                                cabac_be_state  <= CABAC_BE_WAIT_SAO_DONE;
                            end else begin
                                cabac_be_state  <= CABAC_BE_WAIT_SAO_STATS;
                            end
                        end else begin
                            cabac_be_state <= CABAC_BE_TRM_CTU;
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
    reg       slice_trm_done;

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

    wire is_last_slice_ctu = (cabac_ctus_encoded_count >= total_frame_ctus - 16'd1);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cabac_flush_state <= 2'd0;
            cabac_idle_timer <= 8'd0;
            slice_trm_done <= 1'b0;
        end else if (ctu_frame_start) begin
            cabac_flush_state <= 2'd0;
            cabac_idle_timer <= 8'd0;
            slice_trm_done <= 1'b0;
        end else begin
            if (ctu_trm_pulse_w && is_last_slice_ctu) begin
                slice_trm_done <= 1'b1;
            end

            if (cabac_be_state == CABAC_BE_IDLE && cabac_be_pending_cnt == 2'd0 && slice_trm_done && !cabac_enc_busy) begin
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

    wire top_trm_req       = ctu_trm_pulse_w;
    wire top_trm_bin_val   = is_last_slice_ctu; // 1 for the last CTU in slice, 0 for others
    wire cabac_flush_pulse = (cabac_flush_state == 2'd1 && !cabac_enc_busy && cabac_idle_timer == 8'd3);

    // =========================================================================
    // HEVC Clause 9.3.3.1 CU Depth Map & Split Flag Context Derivation
    // Tracks CU quadtree split depth across the CTU and neighboring boundaries
    // =========================================================================
    reg [1:0] ctu_depth_map [0:7][0:7];
    reg [1:0] left_col_depth [0:7];
    reg [1:0] above_row_depth [0:(CTU_COLS*8)-1];

    // Left neighbor for split_cu_flag
    wire [1:0] split_left_depth = (curr_cu_bx > 3'd0) ? ctu_depth_map[curr_cu_bx - 3'd1][curr_cu_by]
                                : (ctu_x > 0)          ? left_col_depth[curr_cu_by]
                                : 2'd0;
    wire split_left_avail = (curr_cu_bx > 3'd0) || (ctu_x > 0);
    wire split_condL      = split_left_avail && (split_left_depth > cu_depth[1:0]);

    // Above neighbor for split_cu_flag
    wire [1:0] split_above_depth = (curr_cu_by > 3'd0) ? ctu_depth_map[curr_cu_bx][curr_cu_by - 3'd1]
                                 : (ctu_y > 0)          ? above_row_depth[{ctu_x, curr_cu_bx}]
                                 : 2'd0;
    wire split_above_avail = (curr_cu_by > 3'd0) || (ctu_y > 0);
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
            for (d_init_x = 0; d_init_x < (CTU_COLS*8); d_init_x = d_init_x + 1)
                above_row_depth[d_init_x] <= 2'd0;
        end else if (gop_frame_start) begin
            for (d_init_x = 0; d_init_x < 8; d_init_x = d_init_x + 1)
                for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1)
                    ctu_depth_map[d_init_x][d_init_y] <= 2'd0;
            for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1)
                left_col_depth[d_init_y] <= 2'd0;
            for (d_init_x = 0; d_init_x < (CTU_COLS*8); d_init_x = d_init_x + 1)
                above_row_depth[d_init_x] <= 2'd0;
        end else if (ctu_done_pulse) begin
            for (d_init_y = 0; d_init_y < 8; d_init_y = d_init_y + 1)
                left_col_depth[d_init_y] <= ctu_depth_map[7][d_init_y];
            for (d_init_x = 0; d_init_x < 8; d_init_x = d_init_x + 1)
                above_row_depth[{ctu_x, d_init_x[2:0]}] <= ctu_depth_map[d_init_x][7];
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
    wire [2:0] cabac_in_cu_chroma_pm = (cabac_state == CABAC_IDLE) ? cu_fifo_chroma_pm[cu_fifo_rd_ptr]   : cabac_cu_chroma_pm;
    wire [5:0] cabac_in_cu_left_m    = (cabac_state == CABAC_IDLE) ? cu_fifo_left_intra[cu_fifo_rd_ptr]  : cabac_cu_left_intra;
    wire [5:0] cabac_in_cu_above_m   = (cabac_state == CABAC_IDLE) ? cu_fifo_above_intra[cu_fifo_rd_ptr] : cabac_cu_above_intra;
    wire signed [11:0] cabac_in_cu_mvd_x = (cabac_state == CABAC_IDLE) ? cu_fifo_mvd_x[cu_fifo_rd_ptr]   : cabac_cu_mvd_x;
    wire signed [11:0] cabac_in_cu_mvd_y = (cabac_state == CABAC_IDLE) ? cu_fifo_mvd_y[cu_fifo_rd_ptr]   : cabac_cu_mvd_y;
    wire [1:0]         cabac_in_inter_dir   = (cabac_state == CABAC_IDLE) ? cu_fifo_inter_dir[cu_fifo_rd_ptr]   : cabac_cu_inter_dir;
    wire               cabac_in_mvp_flag_l0 = (cabac_state == CABAC_IDLE) ? cu_fifo_mvp_flag_l0[cu_fifo_rd_ptr] : cabac_cu_mvp_flag_l0;
    wire               cabac_in_mvp_flag_l1 = (cabac_state == CABAC_IDLE) ? cu_fifo_mvp_flag_l1[cu_fifo_rd_ptr] : cabac_cu_mvp_flag_l1;
    wire signed [11:0] cabac_in_cu_mvd_l1_x = (cabac_state == CABAC_IDLE) ? cu_fifo_mvd_l1_x[cu_fifo_rd_ptr]    : cabac_cu_mvd_l1_x;
    wire signed [11:0] cabac_in_cu_mvd_l1_y = (cabac_state == CABAC_IDLE) ? cu_fifo_mvd_l1_y[cu_fifo_rd_ptr]    : cabac_cu_mvd_l1_y;
    wire [1:0] cabac_in_slice_type   = (cabac_state == CABAC_IDLE) ? cu_fifo_slice_type[cu_fifo_rd_ptr]  : cabac_cu_slice_type;

    cabac_enc_top #(
        .CTX_ID_W(8)
    ) u_cabac_enc_top (
        .ctx_init_busy    (cabac_ctx_init_busy),
        .clk              (clk),
        .rst_n            (rst_n),
        .qp_in            ({1'b0, rc_frame_qp}),
        .slice_init       (gop_frame_start),
        .slice_type       (gop_frame_slice_type),
        
        .cu_req           (wire_cu_req),
        .cu_done          (cabac_cu_done),
        .cu_is_split      (cabac_in_cu_is_split),
        .slice_is_intra   (cabac_in_slice_type == SLICE_I),
        .cu_skip          (cabac_in_cu_skip),
        .cu_depth         (cabac_in_cu_depth),
        .cu_part_mode     (2'd0),  // PART_2Nx2N — only partition mode supported
        .cu_merge         (cabac_in_cu_merge),
        .cu_merge_idx     (cabac_in_cu_merge_idx),
        .cu_skip_ctx      (cabac_in_cu_skip_ctx),  // Skip context from left/above neighbors
        .cu_split_ctx     (cabac_in_cu_split_ctx),
        .cu_pred_intra    (cabac_in_cu_is_intra),
        .cu_intra_mode    (cabac_in_cu_intra_m),
        .cu_chroma_pred_mode (cabac_in_cu_chroma_pm),
        .cu_left_intra_mode (cabac_in_cu_left_m),
        .cu_above_intra_mode(cabac_in_cu_above_m),
        .cu_cbf           (cu_cbf_latched),


        // Prediction syntax
        .pred_req         (wire_pred_req),
        .pred_done        (cabac_pred_done),
        .slice_is_b       (cabac_in_slice_type == SLICE_B),
        .mvd_l1_zero_flag (eff_mvd_l1_zero),
        .inter_dir        (cabac_in_inter_dir),
        .ref_idx_l0       (3'd0),
        .mvp_flag_l0      (cabac_in_mvp_flag_l0),
        .mvd_l0_x         (cabac_in_cu_mvd_x),
        .mvd_l0_y         (cabac_in_cu_mvd_y),
        .ref_idx_l1       (3'd0),
        .mvp_flag_l1      (cabac_in_mvp_flag_l1),
        .mvd_l1_x         (cabac_in_cu_mvd_l1_x),
        .mvd_l1_y         (cabac_in_cu_mvd_l1_y),

        // Coeff syntax
        .coeff_req           (wire_coeff_req),
        .coeff_done          (cabac_coeff_done),
        .coeff_comp          (tu_fifo_comp[tu_fifo_rd_ptr]),
        .coeff_is_intra      (tu_fifo_is_intra[tu_fifo_rd_ptr]),
        .coeff_tu_size_log2  (tu_fifo_size_log2[tu_fifo_rd_ptr]),
        .coeff_tu_cbf        (tu_fifo_cbf[tu_fifo_rd_ptr]),
        .coeff_last_sig_pos  (tu_fifo_last_pos[tu_fifo_rd_ptr]),
        .coeff_scan_mode     (tu_fifo_scan_mode[tu_fifo_rd_ptr]),
        .tu_cg_mask_en       (1'b1),
        .tu_cg_nonzero_mask  (tu_fifo_cg_mask[tu_fifo_rd_ptr]),
        .coeff_rd_en         (coeff_buf_re),
        .coeff_rd_addr       (coeff_buf_raddr),
        .coeff_rd_data       (coeff_buf_rdata),

        // SAO syntax
        .ctu_x               (ctu_be_coord_x[ctu_be_rd_ptr]),
        .ctu_y               (ctu_be_coord_y[ctu_be_rd_ptr]),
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
        .ctu_sao_delay_en    (cfg_sao_enable),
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
        .byte_ready       (rbsp_ready),

        .enc_busy         (cabac_enc_busy)
    );

    // Write slice payload (CABAC) to output stream
    // Or slice header (from slice_controller) to output stream.
    // nal_writer handles multiplexing RBSP from CABAC vs Header!
    nal_writer u_nal_writer (
        .clk              (clk),
        .rst_n            (rst_n),
        .nal_start        (nal_start),
        .nal_type         (nal_type),
        .temporal_id      (nal_temporal_id),
        .nal_end          (nal_end),
        .nal_ready        (nal_writer_ready),
        .rbsp_valid       (rbsp_valid | cabac_out_valid),
        .rbsp_ready       (rbsp_ready),
        .rbsp_byte        (rbsp_valid ? rbsp_byte : cabac_out_byte),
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
        if (rst_n && cu_fifo_push && (cu_fifo_count == 3'd4) && !cu_fifo_pop) begin
            $fatal(1, "[HEVC_TOP] cu_fifo overflow!");
        end
        if (rst_n && tu_fifo_push && (tu_fifo_count == 3'd4) && !tu_fifo_pop) begin
            $fatal(1, "[HEVC_TOP] tu_meta_fifo overflow!");
        end
        if (rst_n && sao_fifo_push && (sao_fifo_count == 2'd2) && !sao_fifo_pop) begin
            $fatal(1, "[HEVC_TOP] sao_stats_fifo overflow!");
        end
        if (rst_n && sync_frame_done_pulse &&
            ((cu_fifo_count != 3'd0) || (tu_fifo_count != 3'd0) || (cabac_be_pending_cnt != 2'd0) || (sao_fifo_count != 2'd0))) begin
            $fatal(1, "[HEVC_TOP] Non-empty FIFOs at sync_frame_done_pulse!");
        end
        if (rst_n && (ctu_slice_type != 2'd2) && (dpb_wr_luma_d1 || dpb_wr_cb_d1 || dpb_wr_cr_d1) &&
            ((dpb_wr_slot_d1 == ref_slot_0[0]) || ((ctu_slice_type == 2'd0) && (dpb_wr_slot_d1 == ref_slot_1[0])))) begin
            $fatal(1, "[HEVC_TOP] DPB 2-slot aliasing hazard! wr_slot=%0d ref_l0=%0d ref_l1=%0d",
                   latched_wr_slot, ref_slot_0, ref_slot_1);
        end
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
