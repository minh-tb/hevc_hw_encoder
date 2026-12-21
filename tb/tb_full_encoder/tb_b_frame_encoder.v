//=============================================================================
// tb_b_frame_encoder.v
// Bi-Directional B-Frame & Merge/Skip Validation Testbench
// Resolution: 128x128 (2x2 = 4 CTUs per frame, 3 Frames: I - P - B)
// Tests:
//   - Multi-CTU raster traversal
//   - Frame 0 (POC 0): IDR I-Slice
//   - Frame 1 (POC 1): P-Slice (Uni-prediction from Frame 0)
//   - Frame 2 (POC 2): B-Slice (Bi-prediction from Frame 1 and Frame 0 + Merge/Skip)
//=============================================================================

`timescale 1ns / 1ps

`include "parameter_pkg.vh"

module tb_b_frame_encoder;
    `ifdef EXTENDED_PROFILE
    localparam EXTENDED = 1;
    `else
    localparam EXTENDED = 0;
    `endif
    localparam PIXEL_WIDTH = EXTENDED ? 12 : 10;
    reg [7:0] act_format;
    wire mono = act_format[1:0] == 0;
    integer sample_depth;

    task automatic write_sample(input integer fd, input [PIXEL_WIDTH-1:0] pel);
        begin
            $fwrite(fd, "%c", pel[7:0]);
            if (sample_depth != 8)
                $fwrite(fd, "%c", {{(16-PIXEL_WIDTH){1'b0}},pel[PIXEL_WIDTH-1:8]});
        end
    endtask

    reg clk;
    reg rst_n;

    // Clock generation (100 MHz)
    always #5 clk = ~clk;

    // Reset generation
    initial begin
        clk = 0;
        rst_n = 0;
        #50;
        rst_n = 1;
    end

    // Interface signals
    reg         encode_start;
    reg  [15:0] total_frames;
    wire        encode_done;
    wire        frame_done;

    reg         in_valid;
    wire        in_ready;
    reg  [PIXEL_WIDTH-1:0] in_pixel_y;
    reg  [PIXEL_WIDTH-1:0] in_pixel_u;
    reg  [PIXEL_WIDTH-1:0] in_pixel_v;

    wire        out_valid;
    reg         out_ready;
    wire [7:0]  out_byte;

    wire        axi_awvalid;
    reg         axi_awready;
    wire [32:0] axi_awaddr;
    wire [7:0]  axi_awlen;
    wire [2:0]  axi_awsize;
    wire [1:0]  axi_awburst;
    wire        axi_wvalid;
    reg         axi_wready;
    wire [255:0] axi_wdata;
    wire [31:0] axi_wstrb;
    wire        axi_wlast;
    reg         axi_bvalid;
    reg [4:0]   b_delay;
    reg         delay_writes;
    reg [15:0] out_random=16'h4ac3;
    always @(negedge clk) if ($test$plusargs("STALL_OUT")) begin
        out_random <= {out_random[14:0],out_random[15]^out_random[13]^out_random[12]^out_random[10]};
        out_ready <= |out_random[1:0];
    end
    initial delay_writes = $test$plusargs("STALL_DPB");
    wire        axi_bready;

    wire        axi_arvalid;
    reg         axi_arready;
    wire [32:0] axi_araddr;
    wire [7:0]  axi_arlen;
    wire [2:0]  axi_arsize;
    wire [1:0]  axi_arburst;
    reg         axi_rvalid;
    wire        axi_rready;
    reg  [255:0] axi_rdata;
    reg         axi_rlast;

`ifdef SWEEP_QP_22
    localparam CFG_QP = 6'd22;
    localparam BITSTREAM_OUT = "str_b_frame_qp22.bin";
    localparam RECON_OUT = "hw_recon_qp22.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_qp22.yuv";
`elsif SWEEP_QP_27
    localparam CFG_QP = 6'd27;
    localparam BITSTREAM_OUT = "str_b_frame_qp27.bin";
    localparam RECON_OUT = "hw_recon_qp27.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_qp27.yuv";
`elsif SWEEP_QP_32
    localparam CFG_QP = 6'd32;
    localparam BITSTREAM_OUT = "str_b_frame_qp32.bin";
    localparam RECON_OUT = "hw_recon_qp32.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_qp32.yuv";
`elsif SWEEP_QP_37
    localparam CFG_QP = 6'd37;
    localparam BITSTREAM_OUT = "str_b_frame_qp37.bin";
    localparam RECON_OUT = "hw_recon_qp37.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_qp37.yuv";
`elsif PATTERN_FLAT
    localparam CFG_QP = 6'd29;
    localparam BITSTREAM_OUT = "str_b_frame_flat.bin";
    localparam RECON_OUT = "hw_recon_flat.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_flat.yuv";
`elsif PATTERN_CHECKER
    localparam CFG_QP = 6'd29;
    localparam BITSTREAM_OUT = "str_b_frame_checker.bin";
    localparam RECON_OUT = "hw_recon_checker.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_checker.yuv";
`elsif PATTERN_HIGH_MOTION
    localparam CFG_QP = 6'd29;
    localparam BITSTREAM_OUT = "str_b_frame_high_motion.bin";
    localparam RECON_OUT = "hw_recon_high_motion.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_high_motion.yuv";
`elsif CFG_720P_60F
    localparam CFG_QP = 6'd27;
    localparam BITSTREAM_OUT = "str_b_frame_720p_60f.bin";
    localparam RECON_OUT = "hw_recon_720p_60f.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_720p_60f.yuv";
`elsif CFG_720P
    localparam CFG_QP = 6'd27;
    localparam BITSTREAM_OUT = "str_b_frame_720p.bin";
    localparam RECON_OUT = "hw_recon_720p.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_720p.yuv";
`elsif CFG_15_FRAMES
    localparam CFG_QP = 6'd27;
    localparam BITSTREAM_OUT = "str_b_frame_15f.bin";
    localparam RECON_OUT = "hw_recon_15f.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_15f.yuv";
`elsif ENABLE_RC
    localparam CFG_QP = 6'd29;
`ifdef CFG_SAO_ENABLE
    localparam BITSTREAM_OUT = "str_b_frame.bin";
    localparam RECON_OUT = "hw_recon.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre.yuv";
`else
    localparam BITSTREAM_OUT = "str_b_frame_rc.bin";
    localparam RECON_OUT = "hw_recon_rc.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre_rc.yuv";
`endif
`else
    localparam CFG_QP = 6'd29;
    localparam BITSTREAM_OUT = "str_b_frame.bin";
    localparam RECON_OUT = "hw_recon.yuv";
    localparam RECON_PRE_OUT = "hw_recon_pre.yuv";
`endif

`ifdef ENABLE_RC
    localparam CFG_RC = 1'b1;
    localparam CFG_BITRATE = 16'd250; // 250 kbps @ 30 fps (scaled for 128x128 sequence)
`else
    localparam CFG_RC = 1'b0;
    localparam CFG_BITRATE = 16'd5000;
`endif

`ifdef PATTERN_FLAT
    localparam HEX_FILE_Y = "flat_y.hex";
    localparam HEX_FILE_U = "flat_u.hex";
    localparam HEX_FILE_V = "flat_v.hex";
`elsif PATTERN_CHECKER
    localparam HEX_FILE_Y = "checker_y.hex";
    localparam HEX_FILE_U = "checker_u.hex";
    localparam HEX_FILE_V = "checker_v.hex";
`elsif PATTERN_HIGH_MOTION
    localparam HEX_FILE_Y = "high_motion_y.hex";
    localparam HEX_FILE_U = "high_motion_u.hex";
    localparam HEX_FILE_V = "high_motion_v.hex";
`elsif CFG_720P_60F
    localparam HEX_FILE_Y = "foreman720p_60f_y.hex";
    localparam HEX_FILE_U = "foreman720p_60f_u.hex";
    localparam HEX_FILE_V = "foreman720p_60f_v.hex";
`elsif CFG_720P
    localparam HEX_FILE_Y = "foreman720p_10f_y.hex";
    localparam HEX_FILE_U = "foreman720p_10f_u.hex";
    localparam HEX_FILE_V = "foreman720p_10f_v.hex";
`elsif CFG_QCIF_176X144
    localparam HEX_FILE_Y = "qcif176x144_y.hex";
    localparam HEX_FILE_U = "qcif176x144_u.hex";
    localparam HEX_FILE_V = "qcif176x144_v.hex";
`elsif CFG_CROP_80X72
    localparam HEX_FILE_Y = "crop80x72_y.hex";
    localparam HEX_FILE_U = "crop80x72_u.hex";
    localparam HEX_FILE_V = "crop80x72_v.hex";
`elsif CFG_15_FRAMES
    localparam HEX_FILE_Y = "foreman15_y.hex";
    localparam HEX_FILE_U = "foreman15_u.hex";
    localparam HEX_FILE_V = "foreman15_v.hex";
`else
    localparam HEX_FILE_Y = "foreman_y.hex";
    localparam HEX_FILE_U = "foreman_u.hex";
    localparam HEX_FILE_V = "foreman_v.hex";
`endif

    localparam TB_WIDTH        = `DEFAULT_FRAME_WIDTH;
    localparam TB_HEIGHT       = `DEFAULT_FRAME_HEIGHT;
    localparam CTUS_X          = (TB_WIDTH + `CTU_SIZE - 1) / `CTU_SIZE;
    localparam CTUS_Y          = (TB_HEIGHT + `CTU_SIZE - 1) / `CTU_SIZE;
    localparam TOTAL_CTUS      = CTUS_X * CTUS_Y;
    localparam FRAME_PIXELS_Y  = TB_WIDTH * TB_HEIGHT;
    localparam FRAME_PIXELS_C  = EXTENDED ? FRAME_PIXELS_Y : (TB_WIDTH / 2) * (TB_HEIGHT / 2);
    localparam CHROMA_WIDTH    = TB_WIDTH / 2;
    localparam CHROMA_HEIGHT   = TB_HEIGHT / 2;
    localparam MAX_CTUS = ((TB_WIDTH + 63) / 64) * ((TB_HEIGHT + 63) / 64);
    localparam DRAM_WORDS = ((EXTENDED ? 48 : 24) * TB_WIDTH * TB_HEIGHT + MAX_CTUS * (EXTENDED ? 622592 : 294912)) / 32;
    wire [32:0] memory_end;


`ifdef CFG_CROP_RIGHT
    localparam [11:0] TB_CROP_RIGHT  = `CFG_CROP_RIGHT;
`else
    localparam [11:0] TB_CROP_RIGHT  = 12'd0;
`endif
`ifdef CFG_CROP_BOTTOM
    localparam [11:0] TB_CROP_BOTTOM = `CFG_CROP_BOTTOM;
`else
    localparam [11:0] TB_CROP_BOTTOM = 12'd0;
`endif
`ifdef CFG_AUD_ENABLE
    localparam TB_AUD_EN = 1'b1;
`else
    localparam TB_AUD_EN = 1'b0;
`endif
`ifdef CFG_VUI_ENABLE
    localparam TB_VUI_EN = 1'b1;
`else
    localparam TB_VUI_EN = 1'b0;
`endif
`ifdef CFG_SEI_HASH_ENABLE
    localparam TB_SEI_HASH_EN = 1'b1;
`else
    localparam TB_SEI_HASH_EN = 1'b0;
`endif
`ifdef CFG_MVD_L1_ZERO
    localparam TB_MVD_L1_ZERO = 1'b1;
`else
    localparam TB_MVD_L1_ZERO = 1'b0;
`endif
`ifdef CFG_DB_CTRL_EN
    localparam TB_DB_CTRL_EN = 1'b1;
`else
    localparam TB_DB_CTRL_EN = 1'b0;
`endif
`ifdef CFG_RT_FAST_MODE
    localparam TB_RT_FAST_MODE = 1'b1;
`else
    localparam TB_RT_FAST_MODE = 1'b0;
`endif
`ifdef CFG_DB_BETA_OFF
    localparam signed [3:0] TB_DB_BETA_OFF = `CFG_DB_BETA_OFF;
`else
    localparam signed [3:0] TB_DB_BETA_OFF = 4'sd0;
`endif
`ifdef CFG_DB_TC_OFF
    localparam signed [3:0] TB_DB_TC_OFF = `CFG_DB_TC_OFF;
`else
    localparam signed [3:0] TB_DB_TC_OFF = 4'sd0;
`endif
`ifdef CFG_SDH_EN
    localparam TB_SDH_EN = `CFG_SDH_EN;
`else
    localparam TB_SDH_EN = 1'b1;
`endif
`ifdef CFG_RDOQ_EN
    localparam TB_RDOQ_EN = `CFG_RDOQ_EN;
`else
    localparam TB_RDOQ_EN = 1'b1;
`endif
`ifdef CFG_TS_EN
    localparam TB_TS_EN = `CFG_TS_EN;
`else
    localparam TB_TS_EN = 1'b1;
`endif
`ifdef CFG_AQ_EN
    localparam TB_AQ_EN = `CFG_AQ_EN;
`else
    localparam TB_AQ_EN = 1'b0;
`endif
`ifdef CFG_AQ_STRENGTH
    localparam [2:0] TB_AQ_STRENGTH = `CFG_AQ_STRENGTH;
`else
    localparam [2:0] TB_AQ_STRENGTH = 3'd2;
`endif
`ifdef CFG_SLICE_CHROMA_QP_EN
    localparam TB_SLICE_CHROMA_QP_EN = `CFG_SLICE_CHROMA_QP_EN;
`else
    localparam TB_SLICE_CHROMA_QP_EN = 1'b0;
`endif
`ifdef CFG_RQT_EN
    localparam TB_RQT_EN = `CFG_RQT_EN;
`else
    localparam TB_RQT_EN = 1'b1;
`endif
`ifdef CFG_RQT_MAX_DEPTH
    localparam [1:0] TB_RQT_MAX_DEPTH = `CFG_RQT_MAX_DEPTH;
`else
    localparam [1:0] TB_RQT_MAX_DEPTH = 2'd2;
`endif
`ifdef CFG_INTRA_NXN_EN
    localparam TB_INTRA_NXN_EN = `CFG_INTRA_NXN_EN;
`else
    localparam TB_INTRA_NXN_EN = 1'b1;
`endif
`ifdef CFG_SUB_PU_EN
    localparam TB_SUB_PU_EN = `CFG_SUB_PU_EN;
`else
    localparam TB_SUB_PU_EN = 1'b1;
`endif
`ifdef CFG_AMP_EN
    localparam TB_AMP_EN = `CFG_AMP_EN;
`else
    localparam TB_AMP_EN = 1'b1;
`endif
`ifdef CFG_BUP_RDO_EN
    localparam TB_BUP_RDO_EN = `CFG_BUP_RDO_EN;
`else
    localparam TB_BUP_RDO_EN = 1'b1;
`endif
`ifdef CFG_CU64_SKIP_EN
    localparam TB_CU64_SKIP_EN = `CFG_CU64_SKIP_EN;
`else
    localparam TB_CU64_SKIP_EN = 1'b1;
`endif
`ifdef CFG_PPS_CB_OFF
    localparam signed [4:0] TB_PPS_CB_OFF = `CFG_PPS_CB_OFF;
`else
    localparam signed [4:0] TB_PPS_CB_OFF = 5'sd0;
`endif
`ifdef CFG_PPS_CR_OFF
    localparam signed [4:0] TB_PPS_CR_OFF = `CFG_PPS_CR_OFF;
`else
    localparam signed [4:0] TB_PPS_CR_OFF = 5'sd0;
`endif
`ifdef CFG_SLICE_CB_OFF
    localparam signed [4:0] TB_SLICE_CB_OFF = `CFG_SLICE_CB_OFF;
`else
    localparam signed [4:0] TB_SLICE_CB_OFF = 5'sd0;
`endif
`ifdef CFG_SLICE_CR_OFF
    localparam signed [4:0] TB_SLICE_CR_OFF = `CFG_SLICE_CR_OFF;
`else
    localparam signed [4:0] TB_SLICE_CR_OFF = 5'sd0;
`endif
`ifdef CFG_QP_VAL
    localparam [5:0] TB_BASE_QP = `CFG_QP_VAL;
`else
    localparam [5:0] TB_BASE_QP = CFG_QP;
`endif

    reg [3:0] tb_cu_mode_wpp;
    reg [1:0] sim_gop;
    initial if (!$value$plusargs("GOP=%d",sim_gop)) sim_gop=`DEFAULT_GOP_STRUCTURE;
    reg [11:0] act_w, act_h, act_crop_r, act_crop_b;
    reg [15:0] act_frames;
    reg [5:0]  act_qp;
    reg        act_rt_fast, act_sei_hash;
    integer    act_w_i, act_h_i, act_cw, act_ch, act_ctus_x, act_ctus_y, act_total_ctus, act_pixels_y, act_pixels_c;
    reg [8*256-1:0] str_hex_y, str_hex_u, str_hex_v, str_out_bin, str_out_yuv, str_out_pre_yuv;
    reg sl_we=0;
    reg [9:0] sl_ptr=0;
    // Override only the CU policy in the directed integration bench. Exercise
    // real residual, entropy, filter, DDR and header paths on both edge sides.
`ifdef TEST_MIXED_TQ
    always @(negedge clk) begin
        if (tb_cu_mode_wpp[1:0]==1) begin
            if (uut.cu_x[5] ^ uut.cu_y[5] ^ uut.gop_frame_poc[0])
                force uut.leaf_bypass = 1'b1;
            else force uut.leaf_bypass = 1'b0;
        end
    end
`endif
    always @(posedge clk) if (uut.trigger_leaf_cu && tb_cu_mode_wpp!=0)
        $display("P6_CU pcm=%b bypass=%b size=%0d",uut.leaf_pcm,uut.leaf_bypass,uut.cu_size);
    always @(posedge clk) if (uut.ctu_read_limit_error)
        $fatal(1,"coding_tree_unit read budget exceeded");
    // Independent byte oracle observes raw arithmetic output before staging.
    always @(posedge clk) if (uut.framed) begin
        if (uut.cabac_out_valid && uut.stage_ready) $display("P6_BYTE %02h",uut.cabac_out_byte);
        if (uut.cabac_flush_done) $display("P6_END %b",uut.subset_restart);
    end
    reg [31:0] tb_slice_tile_layout;
    initial if (!$value$plusargs("P6=%h",tb_cu_mode_wpp)) tb_cu_mode_wpp=0;
    initial if (!$value$plusargs("LAYOUT=%h",tb_slice_tile_layout)) tb_slice_tile_layout=0;
    reg [31:0] tb_pred_scaling_tools;
    wire [7:0] sl_byte=sl_ptr>=992 ? 12+(sl_ptr-992) : 8+((sl_ptr*17+7)%29);
    initial if (!$value$plusargs("P5=%h",tb_pred_scaling_tools)) tb_pred_scaling_tools=0;
    // Instantiate Top-Level with Parameterized Resolution and GOP_STRUCTURE = 1 (IPBB)
    wire segment_overflow;
    always @(posedge clk)
        if (rst_n && segment_overflow) $fatal(1, "Segment store overflow");
    hevc_encoder_top #(
        .EXTENDED_PROFILE_EN(EXTENDED),
        .FRAME_WIDTH         (TB_WIDTH),
        .FRAME_HEIGHT        (TB_HEIGHT),
        .GOP_STRUCTURE       (`DEFAULT_GOP_STRUCTURE),
        .BASE_QP             (TB_BASE_QP),
        .RC_ENABLE           (CFG_RC),
        .TARGET_BITRATE_KBPS (CFG_BITRATE)
    ) uut (
        .clk(clk),
        .rst_n(rst_n),
        .encode_start(encode_start),
        .total_frames(total_frames),
        .encode_done(encode_done),
        .in_valid(in_valid),
        .in_ready(in_ready),
        .in_pixel_y(in_pixel_y),
        .in_pixel_u(in_pixel_u),
        .in_pixel_v(in_pixel_v),
        .out_valid(out_valid),
        .out_ready(out_ready),
        .out_byte(out_byte),
        .axi_awvalid(axi_awvalid),
        .axi_awready(axi_awready),
        .axi_awaddr(axi_awaddr),
        .axi_awlen(axi_awlen),
        .axi_awsize(axi_awsize),
        .axi_awburst(axi_awburst),
        .axi_wvalid(axi_wvalid),
        .axi_wready(axi_wready),
        .axi_wdata(axi_wdata),
        .axi_wstrb(axi_wstrb),
        .axi_wlast(axi_wlast),
        .axi_bvalid(axi_bvalid),
        .axi_bready(axi_bready),
        .axi_arvalid(axi_arvalid),
        .axi_arready(axi_arready),
        .axi_araddr(axi_araddr),
        .axi_arlen(axi_arlen),
        .axi_arsize(axi_arsize),
        .axi_arburst(axi_arburst),
        .axi_rvalid(axi_rvalid),
        .axi_rready(axi_rready),
        .axi_rdata(axi_rdata),
        .axi_rlast(axi_rlast),
        .frame_done(frame_done),
        .cfg_base_qp(act_qp),
        .cfg_gop_structure(sim_gop),
        .cfg_rc_enable(CFG_RC[0]),
        .cfg_target_bitrate_kbps(CFG_BITRATE),
`ifdef CFG_SAO_ENABLE
        .cfg_sao_enable(1'b1),
`else
        .cfg_sao_enable(1'b0),
`endif
        .cfg_aud_enable(TB_AUD_EN),
        .cfg_vui_enable(TB_VUI_EN),
        .cfg_sei_hash_enable(act_sei_hash),
        .cfg_mvd_l1_zero(TB_MVD_L1_ZERO || $test$plusargs("ZERO_L1")),
        .cfg_db_ctrl_en(TB_DB_CTRL_EN),
        .cfg_rt_fast_mode(act_rt_fast),
        .cfg_sdh_en(TB_SDH_EN),
        .cfg_rdoq_en(TB_RDOQ_EN),
        .cfg_ts_en(TB_TS_EN),
        .cfg_aq_en(TB_AQ_EN || $test$plusargs("ENABLE_AQ")),
        .cfg_aq_strength(TB_AQ_STRENGTH),
        .cfg_slice_chroma_qp_en(TB_SLICE_CHROMA_QP_EN),
        .cfg_rqt_en(TB_RQT_EN),
        .cfg_rqt_max_depth(TB_RQT_MAX_DEPTH),
        .cfg_intra_nxn_en(TB_INTRA_NXN_EN),
        .cfg_sub_pu_en(TB_SUB_PU_EN),
        .cfg_amp_en(TB_AMP_EN),
        .cfg_bup_rdo_en(TB_BUP_RDO_EN),
        .cfg_cu_mode_wpp(tb_cu_mode_wpp),.cfg_slice_tile_layout(tb_slice_tile_layout),
        .cfg_pred_scaling_tools(tb_pred_scaling_tools),.sl_we(sl_we),.sl_addr(sl_ptr),.sl_data(sl_byte),
        .cfg_cu64_skip_en(TB_CU64_SKIP_EN),
        .cfg_db_beta_offset_div2(TB_DB_BETA_OFF),
        .cfg_db_tc_offset_div2(TB_DB_TC_OFF),
        .cfg_pps_cb_qp_offset(TB_PPS_CB_OFF),
        .cfg_pps_cr_qp_offset(TB_PPS_CR_OFF),
        .cfg_slice_cb_qp_offset(TB_SLICE_CB_OFF),
        .cfg_slice_cr_qp_offset(TB_SLICE_CR_OFF),
        .cfg_crop_right_px(act_crop_r),
        .cfg_crop_bottom_px(act_crop_b),
        .status_vbv_fullness_pct(),
        .cfg_frame_width(act_w),
        .cfg_frame_height(act_h),
        .cfg_format(act_format),
        .active_memory_end(memory_end),
        .segment_overflow(segment_overflow)
    );

    // Key by the full AXI word address. Sparse storage avoids reserving
    // the full resolution ceiling for each small parallel simulation.
    `ifdef VERILATOR
    reg [255:0] dram_mem [bit [27:0]];
    `else
    reg [255:0] dram_mem [0:DRAM_WORDS-1];
    integer i_mem;
    initial begin
        for (i_mem = 0; i_mem < DRAM_WORDS; i_mem = i_mem + 1) dram_mem[i_mem] = 256'd0;
    end
    `endif

    function automatic [255:0] read_beat(input [32:0] addr);
        begin
            if (addr[4:0] != 0 || addr >= memory_end || addr[32:5] >= DRAM_WORDS)
                $fatal(1, "Invalid AXI beat %h, memory ends at %h", addr, memory_end);
            `ifdef VERILATOR
            if (!dram_mem.exists(addr[32:5])) read_beat = 0;
            else
            `endif
                read_beat = dram_mem[addr[32:5]];
        end
    endfunction

    // AXI Write Channel
    reg [32:0] waddr_reg;
    reg        w_active;
    // Commit after posedge reads, preserving read-before-write semantics
    // for the associative array without a nonblocking array assignment.
    reg [27:0] pending_address;
    reg [255:0] pending_data;
    reg pending_write;
    // The source reorder and segment regions share the AXI port with the
    // eight planar picture slots. Count only DPB transfers, and check the
    // component at the request boundary before addresses lose plane identity.
    // Neighbor deblocking and SAO can rewrite border pixels. Track unique
    // coordinates separately from all writes accepted by frame_store.
    // Count completed reconstruction transactions, including matching
    // upper/lower transform pairs. A launch alone is insufficient.
    // Count only accepted coefficient payloads, never an RQT trial or header.
    integer implicit_bypass=0, implicit_skip=0, explicit_bypass=0, explicit_skip=0;
    // Count only accepted scale syntax, once per plane. Check the
    // reconstruction separately, before the luma addition is clipped.
    integer ccp_cb=0,ccp_cr=0,ccp_zero_cb=0,ccp_zero_cr=0,ccp_off=0;
    integer ccp_intra=0,ccp_inter=0,ccp_negative=0,ccp_positive=0;
    integer ccp_fix_cb=0,ccp_fix_cr=0,ccp_inverse=0,scale_ref,delta_ref;
    // The mixed-edge fixture is one CTU per frame. Pair each attempted
    // p0/q0 luma update with its owning CU in the external trace checker.
    integer plt_frame=-1;
    always @(posedge clk) if (rst_n && $test$plusargs("TRACE_PLT_EDGES")) begin
        if (uut.ctu_frame_start) plt_frame<=plt_frame+1;
        if (uut.trigger_leaf_cu)
            $display("PLT_OWNER frame=%0d x=%0d y=%0d n=%0d palette=%0d intra=%0d protected=%0d",
                plt_frame,uut.cu_x,uut.cu_y,uut.cu_size,uut.leaf_palette,
                uut.md_eff_is_intra,uut.leaf_bypass || uut.leaf_pcm);
        if (uut.u_inloop_filters.db_pix_wr_raw && uut.u_inloop_filters.db_pix_wr_ready &&
            uut.u_inloop_filters.db_pix_wr_comp==0 && !uut.u_inloop_filters.db_pix_wr_neighbor &&
            (uut.u_inloop_filters.u_deblock.write_cnt==0 || uut.u_inloop_filters.u_deblock.write_cnt==3))
            $display("PLT_EDGE frame=%0d x=%0d y=%0d vert=%0d q=%0d bs=%0d write=%0d changed=%0d",
                plt_frame,uut.u_inloop_filters.db_pix_wr_x,uut.u_inloop_filters.db_pix_wr_y,
                uut.u_inloop_filters.db_pix_wr_is_vert,uut.u_inloop_filters.u_deblock.write_cnt==3,
                uut.u_inloop_filters.u_deblock.latched_bs,uut.u_inloop_filters.db_pix_wr_valid,
                uut.u_inloop_filters.db_pix_wr_data!=(uut.u_inloop_filters.u_deblock.write_cnt==3 ?
                    uut.u_inloop_filters.u_deblock.px_q[0] : uut.u_inloop_filters.u_deblock.px_p[0]));
    end
    // Audit the post-list decision before RDO can discard a restricted
    // candidate. A different winning PU is legal after the cost changes.
    genvar guard_index;
    generate for (guard_index=0;guard_index<5;guard_index=guard_index+1) begin : check_merge
        always @(posedge clk) if (rst_n && uut.merge_s2_valid_out &&
                                  uut.merge_valid_s2_bus[guard_index] &&
                                  uut.merge_restriction[guard_index].l0_only) begin
            if (!act_format[6] || !uut.merge_8x8 ||
                uut.merge_dir_s2_flat[2*guard_index+:2]!=0 ||
                uut.merge_mv_l1_x_s2_flat[12*guard_index+:12]!=0 ||
                uut.merge_mv_l1_y_s2_flat[12*guard_index+:12]!=0 ||
                uut.merge_ref_l1_s2_flat[4*guard_index+:4]!=0)
                $fatal(1,"invalid 8x8 merge restriction");
            if ($test$plusargs("TRACE_SCC_BI"))
                $display("SCC_L0 poc=%0d x=%0d y=%0d index=%0d mv0=%0d,%0d mv1=%0d,%0d",
                    uut.gop_frame_poc,uut.cu_x,uut.cu_y,guard_index,
                    $signed(uut.merge_mv_l0_x_s2_flat[12*guard_index+:12]),
                    $signed(uut.merge_mv_l0_y_s2_flat[12*guard_index+:12]),
                    $signed(uut.raw_merge_x1[12*guard_index+:12]),
                    $signed(uut.raw_merge_y1[12*guard_index+:12]));
        end
    end endgenerate
    always @(posedge clk) if (rst_n && $test$plusargs("TRACE_SCC_BI")) begin
        if (uut.u_inter_pred.me_state==uut.u_inter_pred.ME_BI_L1_WAIT &&
            uut.u_inter_pred.fme_done && uut.u_inter_pred.bi_drop_l1)
            $display("SCC_AMVP_RESTRICT poc=%0d",uut.gop_frame_poc);
        if (uut.latched_ibc && uut.ibc_out_valid && uut.wp_active &&
            (!uut.inter_pred_valid || uut.inter_pred_pixel!=uut.ibc_out_pixel))
            $fatal(1,"weighted current-picture prediction");
    end
    integer palette_flag_count=0;
    integer palette_coded=0, palette_chosen=0;
    always @(posedge clk) if (rst_n) begin
        if (uut.trigger_leaf_cu && uut.leaf_palette) begin
            if (!act_format[7] || uut.leaf_pcm || uut.leaf_ibc || uut.md_eff_skip_flag ||
                !uut.md_eff_is_intra || !uut.palette_decided)
                $fatal(1,"invalid Palette decision");
            palette_chosen<=palette_chosen+1;
            if ($test$plusargs("TRACE_PALETTE"))
                $display("PALETTE poc=%0d x=%0d y=%0d n=%0d entries=%0d reuse=%0d runs=%0d escapes=%0d bypass=%0d sad=%0d",
                    uut.gop_frame_poc,{uut.ctu_x,uut.cu_x[5:0]},{uut.ctu_y,uut.cu_y[5:0]},
                    uut.cu_size,uut.palette_size,uut.palette_reuse_count,uut.palette_runs,
                    uut.palette_escapes,uut.leaf_bypass,uut.palette_sad);
        end
        if(uut.rqt_cu_fin_push && uut.latched_palette) begin
            if(uut.rqt_leaf_emit_dqp !== (uut.rqt_cu_dqp_en && !uut.ctu_dqp_coded && uut.palette_escapes!=0))
                $fatal(1,"Palette QP delta eligibility");
        end
        if(uut.palette_bin_valid && uut.palette_bin_ready && !uut.palette_bin_ep) begin
            if(uut.palette_bin_ctx==16 && $test$plusargs("TRACE_PALETTE"))
                $display("PLT_DQP bypass=%0d delta=%0d",uut.cabac_bypass,uut.cabac_cu_dqp_val);
            if(uut.palette_bin_ctx==208) $fatal(1,"unconfigured chroma adjustment");
        end
        if(uut.palette_valid && (uut.pcm_recon || !uut.latched_palette))
            $fatal(1,"Palette replay ownership");
        if(uut.palette_read && (uut.ibc_orig_read || uut.pcm_recon || uut.recon_out_valid))
            $fatal(1,"Palette source read conflict");
    end
    always @(posedge clk) if (rst_n && uut.u_cabac_enc_top.sc_bin_valid &&
        uut.u_cabac_enc_top.cu_bin_rdy && uut.u_cabac_enc_top.sc_ctx_id==200) begin
        if (!act_format[7] || uut.u_cabac_enc_top.sc_is_ep) $fatal(1,"Unexpected Palette context");
        palette_flag_count <= palette_flag_count+1;
        if(uut.u_cabac_enc_top.sc_bin_value) palette_coded <= palette_coded+1;
    end
    always @(posedge clk) if (rst_n && act_format[5]) begin
        if (uut.u_cabac_enc_top.u_sc.bin_valid && uut.u_cabac_enc_top.cu_bin_rdy &&
            uut.u_cabac_enc_top.u_sc.state == uut.u_cabac_enc_top.u_sc.S_CCP_ABS &&
            uut.u_cabac_enc_top.u_sc.scale_bin==0) begin
            if (uut.cabac_cur_comp==0 || (uut.cabac_cu_is_intra && uut.cabac_cu_chroma_pm!=4))
                $fatal(1,"CCP outside eligible TU");
            if (uut.cabac_cur_alpha==0) ccp_off <= ccp_off+1;
            else begin
                if (uut.cabac_cu_is_intra) ccp_intra <= ccp_intra+1;
                else ccp_inter <= ccp_inter+1;
                if (uut.cabac_cur_alpha[3]) ccp_negative <= ccp_negative+1;
                else ccp_positive <= ccp_positive+1;
                if (uut.cabac_cur_comp==1) begin
                    ccp_cb <= ccp_cb+1;
                    if (!uut.cabac_cur_cbf) ccp_zero_cb <= ccp_zero_cb+1;
                end else begin
                    ccp_cr <= ccp_cr+1;
                    if (!uut.cabac_cur_cbf) ccp_zero_cr <= ccp_zero_cr+1;
                end
            end
        end
        if (uut.tq_ccp_alpha!=0 && uut.idct_p2s_active && uut.idct_p2s_ready) begin
            if (uut.tq_tu_comp==0 || !uut.ccp_luma_cbf) $fatal(1,"CCP without luma");
            if (uut.idct_p2s_idx==0) ccp_inverse <= ccp_inverse+1;
            scale_ref=1 << (uut.tq_ccp_alpha[2:0]-1);
            if (uut.tq_ccp_alpha[3]) scale_ref=-scale_ref;
            delta_ref=((scale_ref*$signed(uut.ccp_luma))>>>3)+$signed(uut.idct_p2s_coeff_w);
            if (delta_ref>32767) delta_ref=32767;
            if (delta_ref< -32768) delta_ref=-32768;
            if (uut.recon_residual!==delta_ref[15:0]) $fatal(1,"CCP inverse");
            if (uut.idct_zero_bypass && delta_ref!=0) begin
                if (uut.tq_tu_comp==1) ccp_fix_cb <= ccp_fix_cb+1;
                else ccp_fix_cr <= ccp_fix_cr+1;
            end
        end
    end

    integer rdpcm_h=0, rdpcm_v=0, rdpcm_off=0, rdpcm_dirs=0;
    integer skip_trials=0, skip_wins=0, eligible_inter=0;
    reg [3:0] implicit_sizes=0;
    always @(posedge clk) if (rst_n && act_format[4]) begin
        if (uut.skip_trial_start) skip_trials<=skip_trials+1;
        if (uut.skip_trial_done && uut.prefer_directional) skip_wins<=skip_wins+1;
        if (uut.u_cabac_enc_top.u_sc.bin_valid && uut.u_cabac_enc_top.cu_bin_rdy) begin
            if (uut.u_cabac_enc_top.u_sc.state == uut.u_cabac_enc_top.u_sc.S_RDPCM_DIR)
                rdpcm_dirs <= rdpcm_dirs+1;
            if (uut.u_cabac_enc_top.u_sc.state == uut.u_cabac_enc_top.u_sc.S_LAST_X_PRE &&
                uut.u_cabac_enc_top.u_sc.pfx_cnt == 0 && (uut.cabac_bypass || uut.cabac_cur_ts)) begin
                if (!uut.cabac_cu_is_intra) eligible_inter<=eligible_inter+1;
                if (uut.cabac_cur_rdpcm == 0) begin
                    if (!uut.cabac_cu_is_intra) rdpcm_off<=rdpcm_off+1;
                end else begin
                    if (uut.u_cabac_enc_top.u_sc.eff_sdh_en) $fatal(1,"RDPCM sign hiding");
                    if (uut.cabac_cur_rdpcm == 1) rdpcm_h<=rdpcm_h+1;
                    else rdpcm_v<=rdpcm_v+1;
                    if (uut.cabac_cu_is_intra) begin
                        if (uut.cabac_bypass) begin
                            implicit_bypass<=implicit_bypass+1;
                            implicit_sizes[uut.cabac_cur_tu_l2-2]<=1'b1;
                        end else implicit_skip<=implicit_skip+1;
                    end else if (uut.cabac_bypass) explicit_bypass<=explicit_bypass+1;
                    else explicit_skip<=explicit_skip+1;
                end
            end
        end
    end

    integer dual_tus, full_tus;
    reg upper_pending;
    reg [1:0] upper_comp;
    reg [5:0] upper_x, upper_y;
    reg [2:0] upper_l2;
    always @(posedge clk) begin
        if (!rst_n) begin
            dual_tus <= 0;
            full_tus <= 0;
            upper_pending <= 0;
        end else if (uut.recon_out_valid && uut.recon_out_last && uut.recon_out_comp != 0) begin
            if (act_format[1:0]==2) begin
                if (uut.rqt_chroma_bottom) begin
                    if (!upper_pending || upper_comp != uut.recon_out_comp || upper_l2 != uut.tq_tu_size_log2 ||
                        upper_x != uut.tq_tu_x || upper_y + (6'd1 << upper_l2) != uut.tq_tu_y)
                        $fatal(1,"Unpaired 4:2:2 chroma transform");
                    dual_tus <= dual_tus+1;
                    upper_pending <= 0;
                end else begin
                    if (upper_pending) $fatal(1,"Dropped bottom chroma TU");
                    upper_pending <= 1;
                    upper_comp <= uut.recon_out_comp;
                    upper_l2 <= uut.tq_tu_size_log2;
                    upper_x <= uut.tq_tu_x;
                    upper_y <= uut.tq_tu_y;
                end
            end
            if (act_format[1:0]==3 && uut.tq_tu_size_log2==5) full_tus <= full_tus+1;
        end
    end
    reg mono_seen [0:FRAME_PIXELS_Y-1];
    integer mono_i, mono_addr;
    integer mono_samples, mono_writes, mono_reads, mono_write_bytes, mono_frames;
    always @(posedge clk) begin
        if (!rst_n) begin
            mono_samples <= 0;
            mono_writes <= 0;
            mono_reads <= 0;
            mono_write_bytes <= 0;
            mono_frames <= 0;
        end else if (mono) begin
            if (uut.ctu_frame_start) begin
                if (uut.active_slot_stride !== 2*act_pixels_y ||
                    uut.active_orig_base !== 16*act_pixels_y)
                    $fatal(1, "Monochrome DPB contains chroma storage");
                for (mono_i = 0; mono_i < act_pixels_y; mono_i = mono_i + 1)
                    mono_seen[mono_i] = 0;
                mono_frames <= mono_frames + 1;
            end
            if (uut.tu_valid && uut.tu_ready_signal && uut.tu_comp !== 0)
                $fatal(1, "Chroma transform in monochrome picture");
            if (uut.filter_out_valid && uut.filter_out_ready) begin
                if (uut.filter_out_comp !== 0) $fatal(1, "Chroma DPB write");
                if (uut.filter_out_x >= act_w_i || uut.filter_out_y >= act_h_i)
                    $fatal(1, "Monochrome sample outside coded picture");
                mono_addr = uut.filter_out_y * act_w_i + uut.filter_out_x;
                if (!mono_seen[mono_addr]) mono_samples <= mono_samples + 1;
                mono_seen[mono_addr] = 1;
                mono_writes <= mono_writes + 1;
            end
            if (uut.u_frame_store.rd_req_valid && uut.u_frame_store.rd_req_ready &&
                uut.u_frame_store.rd_comp !== 0) $fatal(1, "Chroma DPB read");
            if (axi_arvalid && axi_arready && axi_araddr < 16*act_pixels_y)
                mono_reads <= mono_reads + 1;
            if (w_active && axi_wvalid && axi_wready && waddr_reg < 16*act_pixels_y)
                mono_write_bytes <= mono_write_bytes + $countones(axi_wstrb);
        end
    end

    always @(posedge clk)
        pending_write <= rst_n && w_active && axi_wvalid && axi_wready;
    always @(negedge clk)
        if (pending_write) dram_mem[pending_address] = pending_data;


    always @(posedge clk) begin
        if (!rst_n) begin
            axi_awready <= 1'b1;
            axi_wready  <= 1'b0;
            axi_bvalid  <= 1'b0;
            b_delay <= 0;
            w_active    <= 1'b0;
        end else begin
            if (axi_awvalid && axi_awready) begin
                axi_awready <= 1'b0;
                axi_wready  <= 1'b1;
                waddr_reg   <= axi_awaddr;
                w_active    <= 1'b1;
                // $display("Time=%0t: [TB_AXI_AW] addr=0x%0h", $time, axi_awaddr);
            end
            if (w_active && axi_wvalid && axi_wready) begin : mem_write_with_strb
                reg [255:0] cur_mem_word;
                integer b_idx;
                cur_mem_word = read_beat(waddr_reg);
                for (b_idx = 0; b_idx < 32; b_idx = b_idx + 1) begin
                    if (axi_wstrb[b_idx]) begin
                        cur_mem_word[b_idx*8 +: 8] = axi_wdata[b_idx*8 +: 8];
                    end
                end
                pending_address <= waddr_reg[32:5];
                pending_data <= cur_mem_word;
                // $display("Time=%0t: [TB_AXI_W] beat_idx=%0d addr=0x%0h strb=0x%0h data=0x%0h result=0x%0h", 
                //          $time, waddr_reg[19:5], waddr_reg, axi_wstrb, axi_wdata, cur_mem_word);
                waddr_reg <= waddr_reg + 32;
                if (axi_wlast) begin
                    w_active    <= 1'b0;
                    axi_wready  <= 1'b0;
                    axi_awready <= 1'b1;
                    if (delay_writes) b_delay <= 5'd11;
                    else axi_bvalid <= 1'b1;
                end
            end
            if (b_delay!=0) begin
                b_delay <= b_delay-1'b1;
                if (b_delay==1) axi_bvalid<=1;
            end
            if (axi_bvalid && axi_bready) axi_bvalid <= 1'b0;
        end
    end

    // AXI Read Channel
    reg [7:0] rlen_cnt;
    reg       r_active;
    reg [32:0] raddr_reg;
    always @(posedge clk) begin
        if (!rst_n) begin
            axi_arready <= 1'b1;
            axi_rvalid  <= 1'b0;
            axi_rlast   <= 1'b0;
            axi_rdata   <= 256'd0;
            r_active    <= 1'b0;
        end else begin
            if (axi_arvalid && axi_arready) begin
                axi_arready <= 1'b0;
                r_active    <= 1'b1;
                rlen_cnt    <= axi_arlen;
                raddr_reg   <= axi_araddr;
                axi_rvalid  <= 1'b1;
                axi_rlast   <= (axi_arlen == 0);
                axi_rdata   <= read_beat(axi_araddr);
                // $display("Time=%0t: [TB_AXI_AR] beat_idx=%0d addr=0x%0h rdata=0x%0h", 
                //          $time, axi_araddr[19:5], axi_araddr, dram_mem[axi_araddr[19:5]]);
            end else if (r_active && axi_rvalid && axi_rready) begin
                if (rlen_cnt == 0) begin
                    r_active    <= 1'b0;
                    axi_rvalid  <= 1'b0;
                    axi_arready <= 1'b1;
                end else begin
                    rlen_cnt    <= rlen_cnt - 1;
                    raddr_reg   <= raddr_reg + 32;
                    axi_rdata   <= read_beat(raddr_reg + 33'd32);
                    axi_rlast   <= (rlen_cnt == 1);
                    // $display("Time=%0t: [TB_AXI_R] beat_idx=%0d addr=0x%0h rdata=0x%0h", 
                    //          $time, (raddr_reg + 32) >> 5, raddr_reg + 32, dram_mem[(raddr_reg + 32) >> 5]);
                end
            end
        end
    end

`ifdef CFG_TOTAL_FRAMES
    localparam TOTAL_FRAMES = `CFG_TOTAL_FRAMES;
`else
    localparam TOTAL_FRAMES = 5;
`endif

    // Video Memory
    reg [PIXEL_WIDTH-1:0] foreman_mem_y [0:TOTAL_FRAMES*FRAME_PIXELS_Y-1];
    reg [PIXEL_WIDTH-1:0] foreman_mem_u [0:TOTAL_FRAMES*FRAME_PIXELS_C-1];
    reg [PIXEL_WIDTH-1:0] foreman_mem_v [0:TOTAL_FRAMES*FRAME_PIXELS_C-1];

    // Hardware Reconstructed Frame Capture (Post-Deblock)
    reg [PIXEL_WIDTH-1:0] hw_recon_y  [0:TOTAL_FRAMES-1][0:FRAME_PIXELS_Y-1];
    reg [PIXEL_WIDTH-1:0] hw_recon_cb [0:TOTAL_FRAMES-1][0:FRAME_PIXELS_C-1];
    reg [PIXEL_WIDTH-1:0] hw_recon_cr [0:TOTAL_FRAMES-1][0:FRAME_PIXELS_C-1];

    // Hardware Reconstructed Frame Capture (Pre-Deblock / Raw Recon)
    reg [PIXEL_WIDTH-1:0] hw_pre_recon_y  [0:TOTAL_FRAMES-1][0:FRAME_PIXELS_Y-1];
    reg [PIXEL_WIDTH-1:0] hw_pre_recon_cb [0:TOTAL_FRAMES-1][0:FRAME_PIXELS_C-1];
    reg [PIXEL_WIDTH-1:0] hw_pre_recon_cr [0:TOTAL_FRAMES-1][0:FRAME_PIXELS_C-1];

    // File Output Stream
    integer fd_out;
    integer f_idx, ctu_idx, pix_idx;
    integer lx, ly, fx, fy, fcx, fcy;
    integer hi_init, hf_init, tmp_flag;
    initial begin
        if (!$value$plusargs("FORMAT=%h", act_format)) act_format = 8'h05;
        if ((!EXTENDED && act_format != 5) ||
            (act_format[7:6] != 0 && (act_format[3] || act_format[1:0]==2)) ||
            act_format[3:2] == 3 || (act_format[5] && act_format[1:0]!=3))
            $fatal(1, "Unsupported video format %h", act_format);
        sample_depth = 8 + 2 * act_format[3:2];
        if (!$value$plusargs("ACTIVE_W=%d", act_w)) act_w = TB_WIDTH[11:0];
        if (!$value$plusargs("ACTIVE_H=%d", act_h)) act_h = TB_HEIGHT[11:0];
        if (!$value$plusargs("FRAMES=%d", act_frames)) act_frames = TOTAL_FRAMES[15:0];
        if (!$value$plusargs("QP=%d", act_qp)) act_qp = TB_BASE_QP;
        if ($value$plusargs("RT_FAST=%d", tmp_flag)) act_rt_fast = (tmp_flag != 0);
        else if ($test$plusargs("RT_FAST")) act_rt_fast = 1'b1;
        else act_rt_fast = TB_RT_FAST_MODE;
        if ($value$plusargs("SEI_HASH=%d", tmp_flag)) act_sei_hash = (tmp_flag != 0);
        else if ($test$plusargs("SEI_HASH") || $test$plusargs("HASH")) act_sei_hash = 1'b1;
        else act_sei_hash = TB_SEI_HASH_EN;
        if (!$value$plusargs("CROP_R=%d", act_crop_r)) act_crop_r = TB_CROP_RIGHT;
        if (!$value$plusargs("CROP_B=%d", act_crop_b)) act_crop_b = TB_CROP_BOTTOM;

        str_hex_y = 0; if (!$value$plusargs("HEX_Y=%s", str_hex_y)) str_hex_y = HEX_FILE_Y;
        str_hex_u = 0; if (!$value$plusargs("HEX_U=%s", str_hex_u)) str_hex_u = HEX_FILE_U;
        str_hex_v = 0; if (!$value$plusargs("HEX_V=%s", str_hex_v)) str_hex_v = HEX_FILE_V;
        str_out_bin = 0; if (!$value$plusargs("OUT_BIN=%s", str_out_bin)) str_out_bin = BITSTREAM_OUT;
        str_out_yuv = 0; if (!$value$plusargs("OUT_YUV=%s", str_out_yuv)) str_out_yuv = RECON_OUT;
        str_out_pre_yuv = 0; if (!$value$plusargs("OUT_PRE_YUV=%s", str_out_pre_yuv)) str_out_pre_yuv = RECON_PRE_OUT;

        if (act_w < 12'd16 || act_h < 12'd16 || act_w > TB_WIDTH[11:0] || act_h > TB_HEIGHT[11:0] ||
            act_frames == 16'd0 || act_frames > TOTAL_FRAMES[15:0]) begin
            $fatal(1, "Invalid runtime config %0dx%0d %0df (ceiling %0dx%0d %0df)",
                   act_w, act_h, act_frames, TB_WIDTH, TB_HEIGHT, TOTAL_FRAMES);
        end

        act_w_i        = act_w;
        act_h_i        = act_h;
        act_cw         = (act_format[1:0] == 3) ? act_w : (act_w >> 1);
        act_ch         = act_format[1] ? act_h : (act_h >> 1);
        act_ctus_x     = (act_w + `CTU_SIZE - 1) / `CTU_SIZE;
        act_ctus_y     = (act_h + `CTU_SIZE - 1) / `CTU_SIZE;
        act_total_ctus = act_ctus_x * act_ctus_y;
        act_pixels_y   = act_w * act_h;
        act_pixels_c = mono ? 0 : act_cw * act_ch;

        for (hf_init = 0; hf_init < act_frames; hf_init = hf_init + 1) begin
            for (hi_init = 0; hi_init < act_pixels_y; hi_init = hi_init + 1) begin
                hw_recon_y[hf_init][hi_init] = (1 << (sample_depth-1));
                hw_pre_recon_y[hf_init][hi_init] = (1 << (sample_depth-1));
            end
            for (hi_init = 0; hi_init < act_pixels_c; hi_init = hi_init + 1) begin
                hw_recon_cb[hf_init][hi_init] = (1 << (sample_depth-1));
                hw_recon_cr[hf_init][hi_init] = (1 << (sample_depth-1));
                hw_pre_recon_cb[hf_init][hi_init] = (1 << (sample_depth-1));
                hw_pre_recon_cr[hf_init][hi_init] = (1 << (sample_depth-1));
            end
        end

        $readmemh(str_hex_y, foreman_mem_y, 0, act_frames * act_pixels_y - 1);
        if (!mono) $readmemh(str_hex_u, foreman_mem_u, 0, act_frames * act_pixels_c - 1);
        if (!mono) $readmemh(str_hex_v, foreman_mem_v, 0, act_frames * act_pixels_c - 1);

        fd_out = $fopen(str_out_bin, "wb");
        encode_start = 0;
        total_frames = act_frames;
        in_valid   = 0;
        in_pixel_y = 0;
        in_pixel_u = (1 << (sample_depth-1));
        in_pixel_v = (1 << (sample_depth-1));
        out_ready  = 1;

        @(posedge rst_n);
        #20;
        if (tb_pred_scaling_tools[6:5]==2) begin
            @(negedge clk);
            sl_we=1;
            for (sl_ptr=0;sl_ptr<1000;sl_ptr=sl_ptr+1) @(negedge clk);
            sl_we=0;
        end

        $display("[%0t] Starting B-Frame & Multi-CTU Encoder with Real Video (%0dx%0d %0db, %0d Frames, %0d CTUs/frame)...",
                 $time, act_w, act_h, sample_depth, act_frames, act_total_ctus);
        @(posedge clk);
        encode_start <= 1'b1;
        total_frames <= act_frames;
        @(posedge clk);
        encode_start <= 1'b0;

        // ---------------------------------------------------------------------
        // Multi-Frame Streaming Loop (Foreman Frames 0 to act_frames-1)
        // ---------------------------------------------------------------------
        for (f_idx = 0; f_idx < act_frames; f_idx = f_idx + 1) begin
            $display("[%0t] Streaming Frame %0d/%0d (%0d CTUs)...", $time, f_idx, act_frames, act_total_ctus);
            for (ctu_idx = 0; ctu_idx < act_total_ctus; ctu_idx = ctu_idx + 1) begin
`ifndef QUIET_SIM
                $display("[%0t] Streaming Frame %0d CTU %0d/%0d...", $time, f_idx, ctu_idx, act_total_ctus);
`endif
                for (pix_idx = 0; pix_idx < `CTU_LUMA_SAMPLES; pix_idx = pix_idx + 1) begin
                    lx = pix_idx % `CTU_SIZE;
                    ly = pix_idx / `CTU_SIZE;
                    fx = (ctu_idx % act_ctus_x) * `CTU_SIZE + lx;
                    fy = (ctu_idx / act_ctus_x) * `CTU_SIZE + ly;
                    fcx = act_format[1:0]==3 ? fx : fx/2;
                    fcy = act_format[1] ? fy : fy/2;

                    in_valid   <= 1'b1;
                    in_pixel_y <= foreman_mem_y[f_idx*act_pixels_y + ((fy  < act_h_i) ? fy  : (act_h_i - 1)) * act_w_i + ((fx  < act_w_i) ? fx  : (act_w_i - 1))];
                    in_pixel_u <= mono ? 0 : foreman_mem_u[f_idx*act_pixels_c + ((fcy < act_ch)  ? fcy : (act_ch  - 1)) * act_cw  + ((fcx < act_cw)  ? fcx : (act_cw  - 1))];
                    in_pixel_v <= mono ? 0 : foreman_mem_v[f_idx*act_pixels_c + ((fcy < act_ch)  ? fcy : (act_ch  - 1)) * act_cw  + ((fcx < act_cw)  ? fcx : (act_cw  - 1))];
                    @(posedge clk);
                    while (!in_ready) @(posedge clk);
                end
                in_valid <= 1'b0;
                repeat(100) @(posedge clk);
            end

            // Wait for Frame completion before starting next frame, except for the last frame
            if (sim_gop!=2 && f_idx < act_frames - 1) begin
                while (!frame_done) @(posedge clk);
                @(posedge clk);
            end
        end

        $display("[%0t] Input Streaming Complete (%0d Frames). Waiting for encode_done...", $time, act_frames);
    end

    // Heartbeat monitor (every 10ms sim time)
    always #(10000000) begin
        $display("[%0t] Simulation Heartbeat: Frame POC=%0d, slice_type=%0d, ctu_addr=%0d, cabac_state=%0d", 
                 $time, uut.gop_frame_poc, uut.gop_frame_slice_type, uut.ctu_addr, uut.cabac_state);
    end

    always @(posedge clk) begin
        if (uut.filter_out_valid && uut.filter_out_ready) begin
            if (uut.filter_out_comp == 2'd0 && uut.filter_out_x < act_w && uut.filter_out_y < act_h)
                hw_recon_y[uut.gop_frame_poc][uut.filter_out_y * act_w_i + uut.filter_out_x] <= uut.filter_out_pixel;
            else if (uut.filter_out_comp == 2'd1 && uut.filter_out_x < act_cw && uut.filter_out_y < act_ch)
                hw_recon_cb[uut.gop_frame_poc][uut.filter_out_y * act_cw + uut.filter_out_x] <= uut.filter_out_pixel;
            else if (uut.filter_out_comp == 2'd2 && uut.filter_out_x < act_cw && uut.filter_out_y < act_ch)
                hw_recon_cr[uut.gop_frame_poc][uut.filter_out_y * act_cw + uut.filter_out_x] <= uut.filter_out_pixel;
        end
        if (uut.inloop_in_valid) begin
            if (uut.inloop_in_comp == 2'd0 && uut.abs_recon_x < act_w && uut.abs_recon_y < act_h)
                hw_pre_recon_y[uut.gop_frame_poc][uut.abs_recon_y * act_w_i + uut.abs_recon_x] <= uut.inloop_in_pixel;
            else if (uut.inloop_in_comp == 2'd1 && uut.abs_recon_x_chr < act_cw && uut.abs_recon_y_chr < act_ch)
                hw_pre_recon_cb[uut.gop_frame_poc][uut.abs_recon_y_chr * act_cw + uut.abs_recon_x_chr] <= uut.inloop_in_pixel;
            else if (uut.inloop_in_comp == 2'd2 && uut.abs_recon_x_chr < act_cw && uut.abs_recon_y_chr < act_ch)
                hw_pre_recon_cr[uut.gop_frame_poc][uut.abs_recon_y_chr * act_cw + uut.abs_recon_x_chr] <= uut.inloop_in_pixel;
        end
    end

    // Optional backend trace, in decoder order (after delayed SAO).
    always @(posedge clk) if (rst_n && $test$plusargs("TRACE_BINS")) begin
        if (uut.u_cabac_enc_top.be_skid_pop)
            $display("BIN %0d %s %0d %0d",uut.gop_frame_poc,
                uut.u_cabac_enc_top.be_is_ep ? "E" : "C",
                uut.u_cabac_enc_top.be_bin_value,uut.u_cabac_enc_top.be_ctx_id);
        if (uut.u_cabac_enc_top.eff_trm_valid)
            $display("BIN %0d T %0d 0",uut.gop_frame_poc,uut.u_cabac_enc_top.eff_trm_val);
    end

    // Reconstruct address and component indices independently of the DUT.
    // The reference planes above sample the committed, pre-filter stream.
    integer copy_writes, copy_reads, copy_local, copy_matches, copy_frames;
    integer copy_i,copy_p,copy_b,copy_odd,copy_far,copy_weighted;
    reg copy_map;
    reg signed [15:0] copy_mvx,copy_mvy;
    integer copy_word, copy_ctu, copy_plane, copy_lane, copy_x, copy_y;
    integer copy_offset, copy_pitch, copy_expected, copy_limit;
    reg [15:0] copy_sample;
    always @(posedge clk) begin
        if (!rst_n) begin
            copy_writes <= 0;
            copy_reads <= 0;
            copy_local <= 0;
            copy_matches <= 0;
            copy_i<=0;copy_p<=0;copy_b<=0;copy_odd<=0;copy_far<=0;copy_weighted<=0;
            copy_map<=0;
            copy_frames <= 0;
        end else begin
            copy_limit = 16*(act_pixels_y + 2*act_pixels_c) + act_total_ctus*(EXTENDED ? 589824 : 294912);
            if (uut.ctu_frame_start) begin
                if (memory_end !== copy_limit + (act_format[6] ? act_total_ctus*32768 : 0))
                    $fatal(1,"IBC memory reservation mismatch %h",memory_end);
                copy_frames <= copy_frames+1;
            end
            if (!act_format[6] && (uut.ibc_awvalid || uut.ibc_wvalid || uut.ibc_arvalid ||
                                    uut.ibc_req_valid || uut.ibc_rsp_valid))
                $fatal(1,"IBC traffic while disabled");
            if (axi_arvalid && axi_arready && axi_araddr>=copy_limit) begin
                if (!act_format[6] || axi_arlen!=0 || axi_araddr>=memory_end || !uut.ibc_arvalid)
                    $fatal(1,"unexpected IBC AR");
                copy_reads <= copy_reads+1;
            end
            if (uut.ibc_rsp_valid && uut.ibc_rsp_ready && uut.ibc_rsp_local)
                copy_local <= copy_local+1;
            if (uut.trigger_leaf_cu && uut.ibc_match) copy_matches <= copy_matches+1;
            if (copy_map && (!uut.map_update_valid_r || uut.map_update_ref_l0_r!==4'd9 ||
                uut.map_update_ref_l1_r!==4'd8 || uut.map_update_mvx_r!==copy_mvx ||
                uut.map_update_mvy_r!==copy_mvy)) $fatal(1,"IBC motion identity or precision");
            copy_map<=uut.trigger_leaf_cu && uut.leaf_ibc;
            if (act_format[6] && uut.trigger_leaf_cu && uut.md_eff_merge_flag &&
                !uut.md_is_cu64_skip && !uut.md_is_subpu && !uut.p2n_mrg_valid)
                $fatal(1,"rejected 2Nx2N temporal merge selected");
            if ($test$plusargs("TRACE_IBC") && uut.trigger_leaf_cu && !uut.md_eff_is_intra)
                $display("PU poc=%0d x=%0d y=%0d n=%0d part=%0d dir=%0d refs=%0d merge=%0d mi=%0d mv=%0d,%0d mvd=%0d,%0d mvp=%b",
                    uut.gop_frame_poc,{uut.ctu_x,uut.cu_x[5:0]},{uut.ctu_y,uut.cu_y[5:0]},uut.cu_size,
                    uut.md_eff_part_mode,uut.md_cu_eff_inter_dir,uut.md_cu_eff_refs,uut.md_eff_merge_flag,
                    uut.md_eff_merge_idx,$signed(uut.md_cu_eff_mv_l0_x),$signed(uut.md_cu_eff_mv_l0_y),
                    $signed(uut.md_cu_eff_mvd_l0_x),$signed(uut.md_cu_eff_mvd_l0_y),uut.md_cu_eff_mvp_l0);
`ifdef EXTENDED_PROFILE
            if (uut.trigger_leaf_cu && act_format[6] && $test$plusargs("TRACE_IBC_COST"))
                $display("TRIAL pos=%0d,%0d n=%0d hit=%b legal=%b d=%0d,%0d sad=%0d price=%0d normal=%0d win=%b pcm=%b",
                    {uut.ctu_x,uut.cu_x[5:0]},{uut.ctu_y,uut.cu_y[5:0]},uut.cu_size,uut.ibc_match,
                    uut.current_picture.u_trial.legal,$signed(uut.ibc_dx),$signed(uut.ibc_dy),
                    uut.current_picture.u_trial.sad,uut.current_picture.u_trial.total,
                    uut.current_picture.u_trial.normal,uut.ibc_win,uut.leaf_pcm);
`endif
            if (uut.trigger_leaf_cu && uut.leaf_ibc) begin
                if (!act_format[6] || uut.md_eff_is_intra || uut.md_eff_skip_flag ||
                    uut.md_eff_merge_flag || uut.md_eff_part_mode!=0 || uut.md_cu_eff_inter_dir!=0)
                    $fatal(1,"invalid IBC selection");
                case (uut.gop_frame_slice_type)
                    2: copy_i<=copy_i+1;
                    1: copy_p<=copy_p+1;
                    0: copy_b<=copy_b+1;
                endcase
                copy_mvx<=$signed(uut.ibc_dx)*4;
                copy_mvy<=$signed(uut.ibc_dy)*4;
                if (uut.wp_active) copy_weighted<=copy_weighted+1;
                if (act_format[1:0]==1 && (uut.ibc_dx[0] || uut.ibc_dy[0])) copy_odd<=copy_odd+1;
                if ($signed(uut.ibc_dx)<-512 || $signed(uut.ibc_dx)>511 ||
                    $signed(uut.ibc_dy)<-512 || $signed(uut.ibc_dy)>511) copy_far<=copy_far+1;
                if ($test$plusargs("TRACE_IBC"))
                    $display("COPY poc=%0d x=%0d y=%0d n=%0d dx=%0d dy=%0d ex=%0d ey=%0d",
                        uut.gop_frame_poc,{uut.ctu_x,uut.cu_x[5:0]},{uut.ctu_y,uut.cu_y[5:0]},
                        uut.cu_size,$signed(uut.ibc_dx),$signed(uut.ibc_dy),
                        $signed(uut.ibc_mvd_x),$signed(uut.ibc_mvd_y));
            end
            if (uut.latched_ibc && (uut.mc_fetch_start || uut.mc_fetch_prep))
                $fatal(1,"temporal MC request on currPic");
            if (w_active && axi_wvalid && axi_wready && waddr_reg>=copy_limit) begin
                if (!act_format[6] || axi_wstrb!==32'hffffffff || !axi_wlast || !uut.ibc_wvalid)
                    $fatal(1,"unexpected IBC W");
                copy_word = (waddr_reg-copy_limit)>>5;
                copy_ctu = copy_word>>10;
                copy_plane = (copy_word>>8)&3;
                if (copy_ctu>=act_total_ctus || copy_plane==3 || (mono && copy_plane!=0))
                    $fatal(1,"bad IBC plane address %h",waddr_reg);
                copy_pitch = (copy_plane!=0 && act_format[1:0]==1) ? 32 : 64;
                for (copy_lane=0;copy_lane<16;copy_lane=copy_lane+1) begin
                    copy_x = (copy_ctu%act_ctus_x)*copy_pitch + (copy_word&15)*4 + (copy_lane%4);
                    copy_y = (copy_ctu/act_ctus_x)*copy_pitch + ((copy_word>>4)&15)*4 + (copy_lane/4);
                    if (copy_x >= (copy_plane ? act_cw:act_w_i) || copy_y >= (copy_plane ? act_ch:act_h_i))
                        $fatal(1,"padded IBC sample at %0d,%0d",copy_x,copy_y);
                    copy_offset = copy_y*(copy_plane ? act_cw:act_w_i)+copy_x;
                    case(copy_plane)
                        0: copy_sample=hw_pre_recon_y[uut.gop_frame_poc][copy_offset];
                        1: copy_sample=hw_pre_recon_cb[uut.gop_frame_poc][copy_offset];
                        default: copy_sample=hw_pre_recon_cr[uut.gop_frame_poc][copy_offset];
                    endcase
                    if (axi_wdata[16*copy_lane+:16]!==copy_sample)
                        $fatal(1,"IBC prefilter mismatch c=%0d x=%0d y=%0d",copy_plane,copy_x,copy_y);
                end
                copy_writes <= copy_writes+1;
            end
            if (uut.sync_frame_done_pulse && act_format[6]) begin
                copy_expected=copy_frames*((act_pixels_y+2*act_pixels_c)/16);
                if (copy_writes!=copy_expected || !uut.ibc_idle)
                    $fatal(1,"IBC frame fence writes=%0d expected=%0d",copy_writes,copy_expected);
            end
        end
    end

    // File Output Monitor
    always @(posedge clk) begin
        if (out_valid && out_ready) begin
            $fwrite(fd_out, "%c", out_byte);
            // $fflush(fd_out);
            // $display("Time=%0t: [TB_OUT] byte=0x%02x (%0d)", $time, out_byte, out_byte);
        end
    end

    // =========================================================================
    // Pipeline Profiling & Cycle-Accurate Throughput Instrumentation (Overlapped)
    // =========================================================================
    integer ctu_start_cycle [0:TOTAL_FRAMES-1][0:TOTAL_CTUS-1];
    integer ctu_total_cycles [0:TOTAL_FRAMES-1][0:TOTAL_CTUS-1];
    integer ctu_md_cycles [0:TOTAL_FRAMES-1][0:TOTAL_CTUS-1];
    integer ctu_tq_cycles [0:TOTAL_FRAMES-1][0:TOTAL_CTUS-1];
    integer ctu_db_cycles [0:TOTAL_FRAMES-1][0:TOTAL_CTUS-1];
    integer ctu_cabac_cycles [0:TOTAL_FRAMES-1][0:TOTAL_CTUS-1];
    integer ctu_stall_cabac [0:TOTAL_FRAMES-1][0:TOTAL_CTUS-1];
    integer ctu_stall_inloop [0:TOTAL_FRAMES-1][0:TOTAL_CTUS-1];

    reg [31:0] global_cycle_count;
    reg [31:0] frame_start_cycle;
    reg [31:0] prev_inloop_done_cycle;
    reg [9:0]  fe_mon_poc;
    reg [`CTU_ADDR_WIDTH-1:0] fe_mon_ctu;
    reg        fe_mon_active;
    reg [9:0]  inloop_mon_poc;
    reg [`CTU_ADDR_WIDTH:0] inloop_mon_ctu;
    reg [`CTU_ADDR_WIDTH:0] cabac_fe_mon_ctu;
    reg [`CTU_ADDR_WIDTH:0] cabac_be_mon_ctu;

    wire md_stage_active    = (uut.u_mode_decision.state != 3'd0) || uut.eval_inter_start;
    wire tq_stage_active    = uut.p2s_active || uut.idct_active || uut.idct_p2s_active || uut.recon_out_valid || uut.intra_ref_active;
    wire db_stage_active    = (uut.u_inloop_filters.filter_state == 2'd1); // S_DB
    wire cabac_fe_active    = (uut.cabac_state != 4'd0);
    wire cabac_be_active    = (uut.cabac_be_state != 3'd0);
    wire cabac_stage_active = cabac_fe_active || cabac_be_active;
    wire stall_cabac_active = uut.cu_valid && !uut.cabac_cu_ready;
    wire stall_inloop_active= uut.orig_bank_full[uut.orig_rd_bank] && !uut.fe_ctu_active && !uut.inloop_ready;

    integer cur_f, cur_c;
    initial begin
        global_cycle_count = 32'd0;
        for (cur_f = 0; cur_f < TOTAL_FRAMES; cur_f = cur_f + 1) begin
            for (cur_c = 0; cur_c < TOTAL_CTUS; cur_c = cur_c + 1) begin
                ctu_start_cycle[cur_f][cur_c] = 0;
                ctu_total_cycles[cur_f][cur_c] = 0;
                ctu_md_cycles[cur_f][cur_c] = 0;
                ctu_tq_cycles[cur_f][cur_c] = 0;
                ctu_db_cycles[cur_f][cur_c] = 0;
                ctu_cabac_cycles[cur_f][cur_c] = 0;
                ctu_stall_cabac[cur_f][cur_c] = 0;
                ctu_stall_inloop[cur_f][cur_c] = 0;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            global_cycle_count     <= 32'd0;
            frame_start_cycle      <= 32'd0;
            prev_inloop_done_cycle <= 32'd0;
            fe_mon_poc             <= 10'd0;
            fe_mon_ctu             <= {`CTU_ADDR_WIDTH{1'b0}};
            fe_mon_active          <= 1'b0;
            inloop_mon_poc         <= 10'd0;
            inloop_mon_ctu         <= {(`CTU_ADDR_WIDTH+1){1'b0}};
            cabac_fe_mon_ctu       <= {(`CTU_ADDR_WIDTH+1){1'b0}};
            cabac_be_mon_ctu       <= {(`CTU_ADDR_WIDTH+1){1'b0}};
        end else begin
            global_cycle_count <= global_cycle_count + 32'd1;

            if (uut.ctu_frame_start) begin
                inloop_mon_ctu   <= {(`CTU_ADDR_WIDTH+1){1'b0}};
                cabac_fe_mon_ctu <= {(`CTU_ADDR_WIDTH+1){1'b0}};
                cabac_be_mon_ctu <= {(`CTU_ADDR_WIDTH+1){1'b0}};
            end

            if (uut.ctu_partitioner_accepted) begin
                fe_mon_poc    <= uut.gop_frame_poc;
                fe_mon_ctu    <= uut.ctu_addr;
                fe_mon_active <= 1'b1;
                ctu_start_cycle[uut.gop_frame_poc][uut.ctu_addr] <= global_cycle_count;
                if (uut.ctu_addr == {`CTU_ADDR_WIDTH{1'b0}}) begin
                    inloop_mon_poc         <= uut.gop_frame_poc;
                    frame_start_cycle      <= global_cycle_count;
                    prev_inloop_done_cycle <= global_cycle_count;
                end
            end else if (uut.fe_ctu_recon_done_d1) begin
                fe_mon_active <= 1'b0;
            end

            if (fe_mon_active) begin
                if (md_stage_active)
                    ctu_md_cycles[fe_mon_poc][fe_mon_ctu] <= ctu_md_cycles[fe_mon_poc][fe_mon_ctu] + 1;
                if (tq_stage_active)
                    ctu_tq_cycles[fe_mon_poc][fe_mon_ctu] <= ctu_tq_cycles[fe_mon_poc][fe_mon_ctu] + 1;
                if (stall_cabac_active)
                    ctu_stall_cabac[fe_mon_poc][fe_mon_ctu] <= ctu_stall_cabac[fe_mon_poc][fe_mon_ctu] + 1;
            end

            if (inloop_mon_ctu < act_total_ctus) begin
                if (db_stage_active)
                    ctu_db_cycles[inloop_mon_poc][inloop_mon_ctu] <= ctu_db_cycles[inloop_mon_poc][inloop_mon_ctu] + 1;
                if (stall_inloop_active)
                    ctu_stall_inloop[inloop_mon_poc][inloop_mon_ctu] <= ctu_stall_inloop[inloop_mon_poc][inloop_mon_ctu] + 1;
            end

            if (cabac_fe_active && cabac_be_active) begin
                if ((cabac_fe_mon_ctu == cabac_be_mon_ctu) && (cabac_fe_mon_ctu < act_total_ctus)) begin
                    ctu_cabac_cycles[inloop_mon_poc][cabac_fe_mon_ctu] <= ctu_cabac_cycles[inloop_mon_poc][cabac_fe_mon_ctu] + 1;
                end else begin
                    if (cabac_fe_mon_ctu < act_total_ctus)
                        ctu_cabac_cycles[inloop_mon_poc][cabac_fe_mon_ctu] <= ctu_cabac_cycles[inloop_mon_poc][cabac_fe_mon_ctu] + 1;
                    if (cabac_be_mon_ctu < act_total_ctus)
                        ctu_cabac_cycles[inloop_mon_poc][cabac_be_mon_ctu] <= ctu_cabac_cycles[inloop_mon_poc][cabac_be_mon_ctu] + 1;
                end
            end else if (cabac_fe_active && (cabac_fe_mon_ctu < act_total_ctus)) begin
                ctu_cabac_cycles[inloop_mon_poc][cabac_fe_mon_ctu] <= ctu_cabac_cycles[inloop_mon_poc][cabac_fe_mon_ctu] + 1;
            end else if (cabac_be_active && (cabac_be_mon_ctu < act_total_ctus)) begin
                ctu_cabac_cycles[inloop_mon_poc][cabac_be_mon_ctu] <= ctu_cabac_cycles[inloop_mon_poc][cabac_be_mon_ctu] + 1;
            end

            if (uut.cabac_fe_ctu_done) begin
                cabac_fe_mon_ctu <= cabac_fe_mon_ctu + 1'b1;
            end

            if (uut.ctu_trm_pulse_w) begin
                cabac_be_mon_ctu <= cabac_be_mon_ctu + 1'b1;
            end

            if (uut.inloop_ctu_done) begin
                ctu_total_cycles[inloop_mon_poc][inloop_mon_ctu] <= global_cycle_count - prev_inloop_done_cycle;
                prev_inloop_done_cycle <= global_cycle_count;
                $display("[PROFILER] Frame %0d CTU %0d: Total=%0d cycles | T_MD=%0d | T_TQ=%0d | T_DB=%0d | T_CABAC=%0d | Stall_CABAC=%0d | Stall_Inloop=%0d",
                    inloop_mon_poc, inloop_mon_ctu,
                    global_cycle_count - prev_inloop_done_cycle,
                    ctu_md_cycles[inloop_mon_poc][inloop_mon_ctu],
                    ctu_tq_cycles[inloop_mon_poc][inloop_mon_ctu],
                    ctu_db_cycles[inloop_mon_poc][inloop_mon_ctu],
                    ctu_cabac_cycles[inloop_mon_poc][inloop_mon_ctu],
                    ctu_stall_cabac[inloop_mon_poc][inloop_mon_ctu],
                    ctu_stall_inloop[inloop_mon_poc][inloop_mon_ctu]);
                inloop_mon_ctu <= inloop_mon_ctu + 1'b1;
            end

            if (uut.sync_frame_done_pulse) begin
                $display("[FRAME_WALLCLOCK] Frame %0d: WallClock=%0d cycles",
                    inloop_mon_poc, global_cycle_count - frame_start_cycle);
            end
        end
    end

    // =========================================================================
    // Stall Watchdog & Heartbeat Timers
    // =========================================================================
    reg [31:0] stall_cabac_timer;
    reg [31:0] stall_inloop_timer;
    reg [31:0] ctu_progress_timer;

    localparam MAX_CONSECUTIVE_STALL = `STALL_WATCHDOG_LIMIT;
    localparam MAX_CTU_PROGRESS      = `CTU_WATCHDOG_LIMIT;
    // Two active references in each B list require four serial search pairs.
    wire [31:0] ctu_cycle_limit=uut.two_refs ? 4*MAX_CTU_PROGRESS : MAX_CTU_PROGRESS;
    localparam HEARTBEAT_INTERVAL    = `HEARTBEAT_INTERVAL;

    wire any_ctu_active = fe_mon_active || (uut.u_inloop_filters.filter_state != 2'd0) || cabac_stage_active;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stall_cabac_timer  <= 32'd0;
            stall_inloop_timer <= 32'd0;
            ctu_progress_timer <= 32'd0;
        end else begin
            // 1. Periodic Heartbeat Monitor
            if (global_cycle_count > 0 && (global_cycle_count % HEARTBEAT_INTERVAL == 0)) begin
                $display("[HEARTBEAT] Time=%0t | Cycles=%0d | POC=%0d FE_CTU=%0d INLOOP_CTU=%0d | CTU_Cycles=%0d | CABAC_Stall=%0d Inloop_Stall=%0d",
                    $time, global_cycle_count, inloop_mon_poc, fe_mon_ctu, inloop_mon_ctu, ctu_progress_timer, stall_cabac_timer, stall_inloop_timer);
            end

            // 2. CABAC Backpressure Stall Watchdog
            if (stall_cabac_active) begin
                stall_cabac_timer <= stall_cabac_timer + 32'd1;
                if (stall_cabac_timer >= MAX_CONSECUTIVE_STALL) begin
                    $display("\n[ERROR] [STALL_WATCHDOG] CABAC backpressure stall exceeded %0d consecutive cycles at time %0t!",
                             MAX_CONSECUTIVE_STALL, $time);
                    $display("        Current FE_CTU: %0d, POC: %0d", fe_mon_ctu, uut.gop_frame_poc);
                    $display("        CABAC FE state: %0d, CABAC BE state: %0d, RangeCoder range: %0d",
                             uut.cabac_state, uut.cabac_be_state, uut.u_cabac_enc_top.u_rc.range_r);
                    $finish;
                end
            end else begin
                stall_cabac_timer <= 32'd0;
            end

            // 3. Inloop Filter Stall Watchdog
            if (stall_inloop_active) begin
                stall_inloop_timer <= stall_inloop_timer + 32'd1;
                if (stall_inloop_timer >= MAX_CONSECUTIVE_STALL) begin
                    $display("\n[ERROR] [STALL_WATCHDOG] Inloop filter stall exceeded %0d consecutive cycles at time %0t!",
                             MAX_CONSECUTIVE_STALL, $time);
                    $display("        Current INLOOP_CTU: %0d, POC: %0d", inloop_mon_ctu, uut.gop_frame_poc);
                    $display("        Filter state: %0d, dump_count: %0d", uut.u_inloop_filters.filter_state, uut.u_inloop_filters.dump_count);
                    $finish;
                end
            end else begin
                stall_inloop_timer <= 32'd0;
            end

            // 4. CTU Execution Duration Watchdog
            if (uut.ctu_frame_start || uut.inloop_ctu_done) begin
                ctu_progress_timer <= 32'd0;
            end else if (any_ctu_active) begin
                ctu_progress_timer <= ctu_progress_timer + 32'd1;
                if (ctu_progress_timer >= ctu_cycle_limit) begin
                    $display("\n[ERROR] [STALL_WATCHDOG] CTU progress watchdog tripped! CTU %0d has run for %0d cycles (> %0d limit) at time %0t!",
                             inloop_mon_ctu, ctu_progress_timer, ctu_cycle_limit, $time);
                    $display("        Pipeline States: MD state=%0d, TQ active=%b, DB state=%0d, CABAC FE=%0d BE=%0d",
                             uut.u_mode_decision.state, tq_stage_active, uut.u_inloop_filters.filter_state, uut.cabac_state, uut.cabac_be_state);
                    $finish;
                end
            end else begin
                ctu_progress_timer <= 32'd0;
            end
        end
    end

    // Rate Control Monitor
    always @(posedge clk) begin
        if (uut.sync_frame_done_pulse) begin
            $display("[RATE_CONTROL] Frame %0d Finished: SliceType=%0d, FrameBits=%0d, NextQP=%0d, SliceDeltaQP=%0d, VBV_Fullness=%0d%%", 
                     uut.gop_frame_poc, uut.gop_frame_slice_type, uut.frame_bit_counter, uut.rc_frame_qp, uut.rc_slice_qp_delta, uut.rc_vbv_fullness);
        end
    end

    // Completion Monitor
    integer fd_hw, h_f, h_i;
    always @(posedge clk) begin
        if (encode_done) begin
            if (palette_chosen!=palette_coded) $fatal(1,"Palette flag/selection mismatch");
            if (act_format[7:6]!=0) $display("SCC palette_flags=%0d",palette_flag_count);
            if (act_format[6]) $display("IBC surface writes=%0d reads=%0d local=%0d matches=%0d",
                                        copy_writes,copy_reads,copy_local,copy_matches);
            if (act_format[6]) $display("IBC selected idr=%0d p=%0d b=%0d odd420=%0d far=%0d weighted=%0d",
                copy_i,copy_p,copy_b,copy_odd,copy_far,copy_weighted);
            if (act_format[5]) begin
                $display("CCP cb=%0d cr=%0d zero_cb=%0d zero_cr=%0d fix_cb=%0d fix_cr=%0d intra=%0d inter=%0d pos=%0d neg=%0d off=%0d inverse=%0d",
                    ccp_cb,ccp_cr,ccp_zero_cb,ccp_zero_cr,ccp_fix_cb,ccp_fix_cr,ccp_intra,ccp_inter,
                    ccp_positive,ccp_negative,ccp_off,ccp_inverse);
                if(ccp_inverse!=ccp_cb+ccp_cr) $fatal(1,"CCP syntax/reconstruction disagreement");
            end
            if (act_format[4]) begin
                $display("RDPCM intra_bypass=%0d intra_ts=%0d inter_bypass=%0d inter_ts=%0d hor=%0d ver=%0d sizes=%0h off=%0d dirs=%0d trials=%0d wins=%0d",
                    implicit_bypass,implicit_skip,explicit_bypass,explicit_skip,rdpcm_h,rdpcm_v,
                    implicit_sizes,rdpcm_off,rdpcm_dirs,skip_trials,skip_wins);
                if (explicit_bypass+explicit_skip!=rdpcm_dirs || eligible_inter!=rdpcm_off+rdpcm_dirs)
                    $fatal(1,"Inconsistent explicit RDPCM syntax");
            end
            if (act_format[1]) begin
                    if (upper_pending) $fatal(1,"Missing bottom TU at end");
                    $display("CHROMA dual_422=%0d full_444=%0d",dual_tus,full_tus);
                end
                if (mono) begin
                    $display("MONO frames=%0d luma=%0d dpb_read_bursts=%0d dpb_write_bytes=%0d writes=%0d chroma=0",
                             mono_frames, mono_samples, mono_reads, mono_write_bytes, mono_writes);
                    if (mono_frames != act_frames || mono_samples != act_pixels_y*act_frames ||
                        mono_write_bytes != 2*mono_writes || !mono_reads)
                        $fatal(1, "Incomplete monochrome frame or DPB coverage");
                end
            $display("[%0t] %0dx%0d %0d-Frame Encoding Finished Successfully!", $time, act_w, act_h, act_frames);
            // Write standard Annex B End of Sequence (EOS) NAL unit: 00 00 00 01 48 01
            $fwrite(fd_out, "%c%c%c%c%c%c", 8'h00, 8'h00, 8'h00, 8'h01, 8'h48, 8'h01);
            $fflush(fd_out);
            $fclose(fd_out);

            // Dump Hardware Reconstructed Frame to str_out_yuv (10-bit Little Endian)
            fd_hw = $fopen(str_out_yuv, "wb");
            for (h_f = 0; h_f < act_frames; h_f = h_f + 1) begin
                for (h_i = 0; h_i < act_pixels_y; h_i = h_i + 1) begin
                    write_sample(fd_hw, hw_recon_y[h_f][h_i]);
                end
                for (h_i = 0; h_i < act_pixels_c; h_i = h_i + 1) begin
                    write_sample(fd_hw, hw_recon_cb[h_f][h_i]);
                end
                for (h_i = 0; h_i < act_pixels_c; h_i = h_i + 1) begin
                    write_sample(fd_hw, hw_recon_cr[h_f][h_i]);
                end
            end
            $fclose(fd_hw);
            $display("Dumping Hardware Reconstructed frame: %s complete.", str_out_yuv);

            // Dump Hardware Reconstructed Frame Before Deblocking to str_out_pre_yuv (10-bit Little Endian)
            fd_hw = $fopen(str_out_pre_yuv, "wb");
            for (h_f = 0; h_f < act_frames; h_f = h_f + 1) begin
                for (h_i = 0; h_i < act_pixels_y; h_i = h_i + 1) begin
                    write_sample(fd_hw, hw_pre_recon_y[h_f][h_i]);
                end
                for (h_i = 0; h_i < act_pixels_c; h_i = h_i + 1) begin
                    write_sample(fd_hw, hw_pre_recon_cb[h_f][h_i]);
                end
                for (h_i = 0; h_i < act_pixels_c; h_i = h_i + 1) begin
                    write_sample(fd_hw, hw_pre_recon_cr[h_f][h_i]);
                end
            end
            $fclose(fd_hw);
            $display("Dumping Hardware Pre-Deblock Reconstructed frame: %s complete.", str_out_pre_yuv);

            // Print Pipeline Profiling Scorecard
            $display("\n====================================================================================================");
            $display("                            PIPELINE PROFILING & THROUGHPUT SCORECARD                               ");
            $display("====================================================================================================");
            $display(" Frame | CTU | Total Cyc | T_MD (cyc) | T_TQ (cyc) | T_DB (cyc) | T_CABAC (cyc) | Stall_CABAC | Stall_Inloop");
            $display("-------+-----+-----------+------------+------------+------------+---------------+-------------+-------------");
            for (h_f = 0; h_f < act_frames; h_f = h_f + 1) begin
                for (h_i = 0; h_i < act_total_ctus; h_i = h_i + 1) begin
                    $display("   %0d   |  %0d  |   %7d |    %7d |    %7d |    %7d |       %7d |     %7d |     %7d",
                        h_f, h_i,
                        ctu_total_cycles[h_f][h_i],
                        ctu_md_cycles[h_f][h_i],
                        ctu_tq_cycles[h_f][h_i],
                        ctu_db_cycles[h_f][h_i],
                        ctu_cabac_cycles[h_f][h_i],
                        ctu_stall_cabac[h_f][h_i],
                        ctu_stall_inloop[h_f][h_i]
                    );
                end
            end
            $display("====================================================================================================\n");

            $finish;
        end
    end

    // Watchdog (scaled with act_frames: base 10s + 1s/frame sim time)
    initial begin
        #1;
        repeat(100 + act_frames * 10) #100000000;
        $display("ERROR: Simulation timeout reached!");
        $finish;
    end

endmodule
