`timescale 1ns / 1ps
//=============================================================================
// hevc_encoder_axi_top.v
// SoC Integration Top-Level Wrapper for HEVC/H.265 Hardware Video Encoder
//
// Interfaces:
//   - s_axi_lite:       AXI4-Lite Slave (Control / Status Registers)
//   - s_axis_video:     AXI4-Stream Slave (YUV 4:2:0 Video Pixel Input)
//   - m_axis_bitstream: AXI4-Stream Master (Annex B Bitstream Byte Output)
//   - m_axi_mem:        AXI4 Full Master (External DRAM for Reference Frames)
//   - irq:              Interrupt Output (Level/Pulse to Host Processor)
//
// Register Map (s_axi_lite, 32-bit registers):
//   0x00: Control Register (RW)
//         bit [0]: START (Write 1 triggers encode_start pulse, self-clearing)
//         bit [1]: SOFT_RESET (Active high soft reset to core)
//         bit [2]: IRQ_EN (1 = Enable interrupt assertion on completion)
//   0x04: Status Register (RO)
//         bit [0]: DONE (Encode completed)
//         bit [1]: BUSY (Encoder is running)
//         bit [2]: READY (Encoder idle, ready for start)
//   0x08: IRQ Status & Acknowledge (RW)
//         bit [0]: IRQ_STATUS (Read: irq pending; Write 1: clear interrupt)
//   0x0C: Total Frames (RW, default: 1)
//         bits [15:0]: total_frames to encode
//   0x10: Base QP (RW, default: BASE_QP parameter)
//         bits [5:0]: base_qp [0..51]
//   0x14: GOP Structure (RW, default: GOP_STRUCTURE parameter)
//         bits [1:0]: 0=IPP, 1=IPBB (Low-Delay B), 2=Hierarchical B
//   0x18: Target Bitrate (RW, default: TARGET_BITRATE_KBPS parameter)
//         bits [15:0]: target_bitrate_kbps
//   0x1C: Magic ID (RO)
//         bits [31:0]: 0x48455643 (ASCII "HEVC")
//   0x20: Resolution (RO)
//         bits [31:16]: FRAME_WIDTH
//         bits [15:0]:  FRAME_HEIGHT
//   0x4C: Active Resolution (RW, idle-only, reset = {FRAME_WIDTH, FRAME_HEIGHT})
//         bits [31:16]: active_width (16..FRAME_WIDTH, mult of 8, 0 -> max)
//         bits [15:0]:  active_height (16..FRAME_HEIGHT, mult of 8, 0 -> max)
//=============================================================================

`include "parameter_pkg.vh"
`include "hevc_interfaces.vh"

module hevc_encoder_axi_top #(
    // Video Encoder Core Parameters
    parameter FRAME_WIDTH                 = `DEFAULT_FRAME_WIDTH,
    parameter FRAME_HEIGHT                = `DEFAULT_FRAME_HEIGHT,
    parameter GOP_STRUCTURE               = `DEFAULT_GOP_STRUCTURE,
    parameter [5:0]  BASE_QP              = `QP_DEFAULT,
    parameter        RC_ENABLE            = `RATE_CONTROL,
    parameter [15:0] TARGET_BITRATE_KBPS  = `TARGET_BITRATE_DEFAULT,

    // Bus Width Parameters
    parameter C_S_AXI_LITE_DATA_WIDTH     = 32,
    parameter C_S_AXI_LITE_ADDR_WIDTH     = 12,
    parameter C_S_AXIS_VIDEO_DATA_WIDTH   = 32,
    parameter C_M_AXIS_BITSTREAM_DATA_WIDTH = 8,
    parameter C_M_AXI_MEM_ID_WIDTH        = 1,
    parameter C_M_AXI_MEM_ADDR_WIDTH      = 33,
    parameter C_M_AXI_MEM_DATA_WIDTH      = 256,
    parameter EXTENDED_PROFILE_EN         = 0
)(
    // Global Clock & Reset
    input  wire                                         clk,
    input  wire                                         rst_n,

    //=========================================================================
    // AXI4-Lite Slave Interface (Control and Status Registers)
    //=========================================================================
    input  wire [C_S_AXI_LITE_ADDR_WIDTH-1:0]           s_axi_lite_awaddr,
    input  wire [2:0]                                   s_axi_lite_awprot,
    input  wire                                         s_axi_lite_awvalid,
    output wire                                         s_axi_lite_awready,

    input  wire [C_S_AXI_LITE_DATA_WIDTH-1:0]           s_axi_lite_wdata,
    input  wire [(C_S_AXI_LITE_DATA_WIDTH/8)-1:0]       s_axi_lite_wstrb,
    input  wire                                         s_axi_lite_wvalid,
    output wire                                         s_axi_lite_wready,

    output wire [1:0]                                   s_axi_lite_bresp,
    output wire                                         s_axi_lite_bvalid,
    input  wire                                         s_axi_lite_bready,

    input  wire [C_S_AXI_LITE_ADDR_WIDTH-1:0]           s_axi_lite_araddr,
    input  wire [2:0]                                   s_axi_lite_arprot,
    input  wire                                         s_axi_lite_arvalid,
    output wire                                         s_axi_lite_arready,

    output wire [C_S_AXI_LITE_DATA_WIDTH-1:0]           s_axi_lite_rdata,
    output wire [1:0]                                   s_axi_lite_rresp,
    output wire                                         s_axi_lite_rvalid,
    input  wire                                         s_axi_lite_rready,

    //=========================================================================
    // AXI4-Stream Video Input (YUV 4:2:0)
    //=========================================================================
    input  wire [C_S_AXIS_VIDEO_DATA_WIDTH-1:0]         s_axis_video_tdata,
    input  wire                                         s_axis_video_tvalid,
    output wire                                         s_axis_video_tready,
    input  wire                                         s_axis_video_tlast,
    input  wire                                         s_axis_video_tuser,

    //=========================================================================
    // AXI4-Stream Bitstream Output (Annex B Stream)
    //=========================================================================
    output wire [C_M_AXIS_BITSTREAM_DATA_WIDTH-1:0]     m_axis_bitstream_tdata,
    output wire                                         m_axis_bitstream_tvalid,
    input  wire                                         m_axis_bitstream_tready,
    output wire                                         m_axis_bitstream_tlast,

    //=========================================================================
    // AXI4 Master Memory Interface (Reference Frames in DRAM)
    //=========================================================================
    // Write Address Channel
    output wire [C_M_AXI_MEM_ID_WIDTH-1:0]              m_axi_mem_awid,
    output wire [C_M_AXI_MEM_ADDR_WIDTH-1:0]            m_axi_mem_awaddr,
    output wire [7:0]                                   m_axi_mem_awlen,
    output wire [2:0]                                   m_axi_mem_awsize,
    output wire [1:0]                                   m_axi_mem_awburst,
    output wire                                         m_axi_mem_awlock,
    output wire [3:0]                                   m_axi_mem_awcache,
    output wire [2:0]                                   m_axi_mem_awprot,
    output wire [3:0]                                   m_axi_mem_awqos,
    output wire                                         m_axi_mem_awvalid,
    input  wire                                         m_axi_mem_awready,

    // Write Data Channel
    output wire [C_M_AXI_MEM_DATA_WIDTH-1:0]            m_axi_mem_wdata,
    output wire [(C_M_AXI_MEM_DATA_WIDTH/8)-1:0]        m_axi_mem_wstrb,
    output wire                                         m_axi_mem_wlast,
    output wire                                         m_axi_mem_wvalid,
    input  wire                                         m_axi_mem_wready,

    // Write Response Channel
    input  wire [C_M_AXI_MEM_ID_WIDTH-1:0]              m_axi_mem_bid,
    input  wire [1:0]                                   m_axi_mem_bresp,
    input  wire                                         m_axi_mem_bvalid,
    output wire                                         m_axi_mem_bready,

    // Read Address Channel
    output wire [C_M_AXI_MEM_ID_WIDTH-1:0]              m_axi_mem_arid,
    output wire [C_M_AXI_MEM_ADDR_WIDTH-1:0]            m_axi_mem_araddr,
    output wire [7:0]                                   m_axi_mem_arlen,
    output wire [2:0]                                   m_axi_mem_arsize,
    output wire [1:0]                                   m_axi_mem_arburst,
    output wire                                         m_axi_mem_arlock,
    output wire [3:0]                                   m_axi_mem_arcache,
    output wire [2:0]                                   m_axi_mem_arprot,
    output wire [3:0]                                   m_axi_mem_arqos,
    output wire                                         m_axi_mem_arvalid,
    input  wire                                         m_axi_mem_arready,

    // Read Data Channel
    input  wire [C_M_AXI_MEM_ID_WIDTH-1:0]              m_axi_mem_rid,
    input  wire [C_M_AXI_MEM_DATA_WIDTH-1:0]            m_axi_mem_rdata,
    input  wire [1:0]                                   m_axi_mem_rresp,
    input  wire                                         m_axi_mem_rlast,
    input  wire                                         m_axi_mem_rvalid,
    output wire                                         m_axi_mem_rready,

    //=========================================================================
    // Interrupt Output
    //=========================================================================
    output wire                                         irq
);

    //=========================================================================
    // Internal Core Interface Signals
    //=========================================================================
    wire        core_rst_n;
    wire        core_encode_done;
    wire        core_frame_done;
    reg         encode_start_pulse;
    wire [7:0]  core_out_byte;
    wire        core_out_valid;
    wire        core_out_ready;

    wire [32:0] core_axi_awaddr;
    wire [32:0] core_axi_araddr;

    //=========================================================================
    // AXI4-Lite CSR Registers
    //=========================================================================
    reg        axi_awready;
    reg        axi_wready;
    reg [1:0]  axi_bresp;
    reg        axi_bvalid;

    reg        axi_arready;
    reg [31:0] axi_rdata;
    reg [1:0]  axi_rresp;
    reg        axi_rvalid;

    reg        reg_soft_rst;
    reg        reg_irq_en;
    reg        reg_busy;
    reg        reg_done;
    reg        irq_status;
    reg        prev_encode_done;
    reg        prev_frame_done;
    reg [15:0] frame_done_cnt;

    reg [15:0] reg_total_frames;
    reg [5:0]  reg_base_qp;
    reg [1:0]  reg_gop_structure;
    reg [15:0] reg_target_bitrate_kbps;
    reg        reg_rc_enable;
    reg        reg_sao_enable;
    reg        reg_aud_enable;
    reg        reg_vui_enable;
    reg        reg_sei_hash_enable;
    reg        reg_mvd_l1_zero;
    reg        reg_db_ctrl_en;
    reg        reg_rt_fast_mode;
    reg        reg_sdh_en;
    reg        reg_rdoq_en;
    reg        reg_ts_en;
    reg        reg_aq_en;
    reg [2:0]  reg_aq_strength;
    reg        reg_slice_chroma_qp_en;
    reg        reg_rqt_en;
    reg        reg_intra_nxn_en;
    reg [1:0]  reg_rqt_max_depth;
    reg        reg_sub_pu_en;
    reg        reg_amp_en;
    reg        reg_bup_rdo_en;
    reg [31:0] reg_pred_scaling_tools;
    // 0x40: CU coding mode & WPP, 0x44: slice/tile layout, 0x48: sticky error status, 0x4C: active resolution.
    reg [3:0]  reg_cu_mode_wpp;
    reg [31:0] reg_slice_tile_layout;
    reg [2:0]  reg_error_status;
    reg [15:0] reg_active_width;
    reg [15:0] reg_active_height;
    reg [11:0] reg_crop_right_px;
    reg [11:0] reg_crop_bottom_px;
    wire cabac_record_overflow;
    wire ctu_read_limit_error;
    wire tiles_requested = |reg_slice_tile_layout[31:16];
    // Uniform spacing puts fractional CTUs in the last tile. Check the
    // actual coded picture size, including that partial final CTU.
    wire [8:0] tile_columns = {1'b0, reg_slice_tile_layout[23:16]} + 1'b1;
    wire [8:0] tile_rows    = {1'b0, reg_slice_tile_layout[31:24]} + 1'b1;
    wire [15:0] eff_active_w = (reg_active_width  == 16'd0) ? FRAME_WIDTH[15:0]  : reg_active_width;
    wire [15:0] eff_active_h = (reg_active_height == 16'd0) ? FRAME_HEIGHT[15:0] : reg_active_height;
    wire invalid_res  = (eff_active_w < 16'd16) || (eff_active_w > FRAME_WIDTH[15:0])  || (eff_active_w[2:0] != 3'd0) ||
                        (eff_active_h < 16'd16) || (eff_active_h > FRAME_HEIGHT[15:0]) || (eff_active_h[2:0] != 3'd0);
    wire invalid_grid = ({tile_columns, 8'd0} > {1'b0, eff_active_w}) || ({2'd0, tile_rows, 6'd0} > {1'b0, eff_active_h});
    wire [7:0] reg_format, reg_ext_status;
    wire single_crop_x = EXTENDED_PROFILE_EN && (reg_format[1:0] == 0 || reg_format[1:0] == 3);
    wire single_crop_y = EXTENDED_PROFILE_EN && reg_format[1:0] != 1;
    wire [11:0] crop_right = {reg_crop_right_px[11:1], single_crop_x && reg_crop_right_px[0]};
    wire [11:0] crop_bottom = {reg_crop_bottom_px[11:1], single_crop_y && reg_crop_bottom_px[0]};
    wire invalid_crop = ({4'd0, crop_right} >= eff_active_w) || ({4'd0, crop_bottom} >= eff_active_h);
    wire [15:0] format_capabilities;
    wire invalid_format, segment_overflow;
    wire [32:0] active_memory_end;
    wire invalid_config = invalid_format || invalid_res || invalid_crop || (reg_cu_mode_wpp[1:0] == 2'd3) || (tiles_requested && (reg_cu_mode_wpp[3] || invalid_grid));
    wire config_idle = !reg_busy && !encode_start_pulse;
    reg [9:0] sl_count;
    reg sl_error;
    wire sl_complete=sl_count==1000 && !sl_error;
    wire slv_wren = s_axi_lite_awvalid && s_axi_lite_wvalid && (!axi_awready) && (!axi_bvalid || s_axi_lite_bready);
    wire sl_write=slv_wren && s_axi_lite_awaddr[C_S_AXI_LITE_ADDR_WIDTH-1:2]==4'hf && s_axi_lite_wstrb[0] &&
                  !reg_busy && !encode_start_pulse && sl_count<1000 && s_axi_lite_wdata[7:0]!=0;
    // Incomplete uploads and reserved mode fall back to flat.
    wire [1:0] sl_mode = (reg_pred_scaling_tools[6:5] == 2'd1) ? 2'd1 :
                         (reg_pred_scaling_tools[6:5] == 2'd2 && sl_complete) ? 2'd2 : 2'd0;
    reg        reg_cu64_skip_en;
    reg signed [3:0] reg_db_beta_offset_div2;
    reg signed [3:0] reg_db_tc_offset_div2;
    reg signed [4:0] reg_pps_cb_qp_offset;
    reg signed [4:0] reg_pps_cr_qp_offset;
    reg signed [4:0] reg_slice_cb_qp_offset;
    reg signed [4:0] reg_slice_cr_qp_offset;
    wire [15:0] status_vbv_fullness_pct;

    // Active-low soft reset combined with hardware pin reset
    // Synchronized to clk to eliminate glitchy combinational LUT driving async clear (LUTAR-1)
    reg core_rst_n_reg;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            core_rst_n_reg <= 1'b0;
        else
            core_rst_n_reg <= ~reg_soft_rst;
    end
    assign core_rst_n = core_rst_n_reg;

    // Interrupt output: asserted if enabled and event pending
    assign irq = reg_irq_en & irq_status;

    //-------------------------------------------------------------------------
    // AXI-Lite Write Address and Data Handshake
    //-------------------------------------------------------------------------

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            axi_awready <= 1'b0;
            axi_wready  <= 1'b0;
            axi_bvalid  <= 1'b0;
            axi_bresp   <= 2'b00;
        end else begin
            if (slv_wren) begin
                axi_awready <= 1'b1;
                axi_wready  <= 1'b1;
                axi_bvalid  <= 1'b1;
                axi_bresp   <= 2'b00; // OKAY
            end else begin
                axi_awready <= 1'b0;
                axi_wready  <= 1'b0;
                if (s_axi_lite_bready && axi_bvalid) begin
                    axi_bvalid <= 1'b0;
                end
            end
        end
    end

    assign s_axi_lite_awready = axi_awready;
    assign s_axi_lite_wready  = axi_wready;
    assign s_axi_lite_bvalid  = axi_bvalid;
    assign s_axi_lite_bresp   = axi_bresp;

    //-------------------------------------------------------------------------
    // Register Writes
    //-------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            encode_start_pulse      <= 1'b0;
            reg_soft_rst            <= 1'b0;
            reg_irq_en              <= 1'b0;
            reg_total_frames        <= 16'd1;
            reg_base_qp             <= BASE_QP;
            reg_gop_structure       <= GOP_STRUCTURE;
            reg_target_bitrate_kbps <= TARGET_BITRATE_KBPS;
            reg_rc_enable           <= RC_ENABLE[0];
            reg_sao_enable          <= 1'b0;
            reg_aud_enable          <= 1'b0;
            reg_vui_enable          <= 1'b0;
            reg_sei_hash_enable     <= 1'b0;
            reg_mvd_l1_zero         <= 1'b0;
            reg_db_ctrl_en          <= 1'b0;
            reg_rt_fast_mode        <= 1'b0;
            reg_sdh_en              <= 1'b1;
            reg_rdoq_en             <= 1'b1;
            reg_ts_en               <= 1'b1;
            reg_aq_en               <= 1'b0;
            reg_aq_strength         <= 3'd2;
            reg_slice_chroma_qp_en  <= 1'b0;
            reg_rqt_en              <= 1'b1;
            reg_intra_nxn_en        <= 1'b1;
            reg_rqt_max_depth       <= 2'd2;
            reg_sub_pu_en           <= 1'b1;
            reg_amp_en              <= 1'b1;
            reg_bup_rdo_en          <= 1'b1;
            reg_pred_scaling_tools <= 32'd0;
            reg_cu_mode_wpp        <= 4'd0;
            reg_slice_tile_layout  <= 32'd0;
            reg_error_status       <= 3'd0;
            reg_active_width  <= FRAME_WIDTH[15:0];
            reg_active_height <= FRAME_HEIGHT[15:0];
            sl_count<=0;
            sl_error<=0;
            reg_cu64_skip_en        <= 1'b1;
            reg_db_beta_offset_div2 <= 4'sd0;
            reg_db_tc_offset_div2   <= 4'sd0;
            reg_pps_cb_qp_offset    <= 5'sd0;
            reg_pps_cr_qp_offset    <= 5'sd0;
            reg_slice_cb_qp_offset  <= 5'sd0;
            reg_slice_cr_qp_offset  <= 5'sd0;
            reg_crop_right_px       <= 12'd0;
            reg_crop_bottom_px      <= 12'd0;
        end else begin
            // Single-cycle pulse on start
            encode_start_pulse <= 1'b0;

            if (reg_soft_rst) reg_error_status <= 3'd0;
            else if (reg_busy) begin
                if (cabac_record_overflow) reg_error_status[1] <= 1'b1;
                if (ctu_read_limit_error)  reg_error_status[2] <= 1'b1;
            end
            if (slv_wren) begin
                case (s_axi_lite_awaddr[C_S_AXI_LITE_ADDR_WIDTH-1:2])
                    10'h10: if (config_idle && s_axi_lite_wstrb[0])
                        reg_cu_mode_wpp <= s_axi_lite_wdata[3:0];
                    10'h11: if (config_idle) begin
                        if (s_axi_lite_wstrb[0]) reg_slice_tile_layout[7:0]   <= s_axi_lite_wdata[7:0];
                        if (s_axi_lite_wstrb[1]) reg_slice_tile_layout[15:8]  <= s_axi_lite_wdata[15:8];
                        if (s_axi_lite_wstrb[2]) reg_slice_tile_layout[23:16] <= s_axi_lite_wdata[23:16];
                        if (s_axi_lite_wstrb[3]) reg_slice_tile_layout[31:24] <= s_axi_lite_wdata[31:24];
                    end
                    10'h13: if (config_idle) begin
                        if (s_axi_lite_wstrb[0]) reg_active_height[7:0]  <= s_axi_lite_wdata[7:0];
                        if (s_axi_lite_wstrb[1]) reg_active_height[15:8] <= s_axi_lite_wdata[15:8];
                        if (s_axi_lite_wstrb[2]) reg_active_width[7:0]   <= s_axi_lite_wdata[23:16];
                        if (s_axi_lite_wstrb[3]) reg_active_width[15:8]  <= s_axi_lite_wdata[31:24];
                    end
                    4'h0: begin // 0x00: Control Register
                        if (s_axi_lite_wstrb[0]) begin
                            if (s_axi_lite_wdata[0] && config_idle) begin
                                encode_start_pulse <= !invalid_config;
                                reg_error_status   <= {2'b0, invalid_config};
                            end
                            reg_soft_rst <= s_axi_lite_wdata[1];
                            reg_irq_en   <= s_axi_lite_wdata[2];
                        end
                    end
                    4'h3: begin // 0x0C: Total Frames
                        if (s_axi_lite_wstrb[0]) reg_total_frames[7:0]  <= s_axi_lite_wdata[7:0];
                        if (s_axi_lite_wstrb[1]) reg_total_frames[15:8] <= s_axi_lite_wdata[15:8];
                    end
                    4'h4: begin // 0x10: Base QP
                        if (s_axi_lite_wstrb[0]) reg_base_qp <= s_axi_lite_wdata[5:0];
                    end
                    4'h5: begin // 0x14: GOP Structure
                        if (s_axi_lite_wstrb[0]) reg_gop_structure <= s_axi_lite_wdata[1:0];
                    end
                    4'h6: begin // 0x18: Target Bitrate
                        if (s_axi_lite_wstrb[0]) reg_target_bitrate_kbps[7:0]  <= s_axi_lite_wdata[7:0];
                        if (s_axi_lite_wstrb[1]) reg_target_bitrate_kbps[15:8] <= s_axi_lite_wdata[15:8];
                    end
                    4'h7: begin // 0x1C: Feature Enable (write), Magic ID (read)
                        if (s_axi_lite_wstrb[0]) begin
                            reg_rc_enable  <= s_axi_lite_wdata[0];
                            reg_sao_enable <= s_axi_lite_wdata[1];
                        end
                    end
                    4'hA: begin // 0x28: Coding tools (HLS + MVD_L1_ZERO + DB Ctrl + RT_FAST_MODE + SDH/RDOQ/TS/AQ)
                        if (s_axi_lite_wstrb[0]) begin
                            reg_aud_enable      <= s_axi_lite_wdata[0];
                            reg_vui_enable      <= s_axi_lite_wdata[1];
                            reg_sei_hash_enable <= s_axi_lite_wdata[2];
                            reg_mvd_l1_zero     <= s_axi_lite_wdata[3];
                            reg_db_ctrl_en      <= s_axi_lite_wdata[4];
                            reg_rt_fast_mode    <= s_axi_lite_wdata[5];
                            reg_sdh_en          <= s_axi_lite_wdata[6];
                            reg_rdoq_en         <= s_axi_lite_wdata[7];
                        end
                        if (s_axi_lite_wstrb[1]) begin
                            reg_db_beta_offset_div2 <= s_axi_lite_wdata[11:8];
                            reg_db_tc_offset_div2   <= s_axi_lite_wdata[15:12];
                        end
                        if (s_axi_lite_wstrb[2]) begin
                            reg_ts_en              <= s_axi_lite_wdata[16];
                            reg_aq_en              <= s_axi_lite_wdata[17];
                            reg_aq_strength        <= s_axi_lite_wdata[20:18];
                            reg_slice_chroma_qp_en <= s_axi_lite_wdata[21];
                            reg_rqt_en             <= s_axi_lite_wdata[22];
                            reg_intra_nxn_en       <= s_axi_lite_wdata[23];
                        end
                        if (s_axi_lite_wstrb[3]) begin
                            reg_rqt_max_depth      <= s_axi_lite_wdata[25:24];
                            reg_sub_pu_en          <= s_axi_lite_wdata[26];
                            reg_amp_en             <= s_axi_lite_wdata[27];
                            reg_bup_rdo_en         <= s_axi_lite_wdata[28];
                            reg_cu64_skip_en       <= s_axi_lite_wdata[29];
                        end
                    end
                    4'hB: begin // 0x2C: Conformance Crop Window (even for 4:2:0; [11:0]=right, [27:16]=bottom)
                        if (s_axi_lite_wstrb[0]) reg_crop_right_px[7:0]  <= {s_axi_lite_wdata[7:1], single_crop_x && s_axi_lite_wdata[0]};
                        if (s_axi_lite_wstrb[1]) reg_crop_right_px[11:8] <= s_axi_lite_wdata[11:8];
                        if (s_axi_lite_wstrb[2]) reg_crop_bottom_px[7:0] <= {s_axi_lite_wdata[23:17], single_crop_y && s_axi_lite_wdata[16]};
                        if (s_axi_lite_wstrb[3]) reg_crop_bottom_px[11:8]<= s_axi_lite_wdata[27:24];
                    end
                    4'hE: if (!reg_busy && !encode_start_pulse && s_axi_lite_wstrb[0]) begin
                        sl_count<=0;
                        sl_error<=0;
                    end
                    4'hF: if (!reg_busy && !encode_start_pulse && s_axi_lite_wstrb[0]) begin
                        if (sl_write) sl_count<=sl_count+1'b1;
                        else sl_error<=1;
                    end
                    4'hD: if (!reg_busy && !encode_start_pulse) begin // 0x34, latched by core on START
                        if (s_axi_lite_wstrb[0]) reg_pred_scaling_tools[7:0]  <= s_axi_lite_wdata[7:0];
                        if (s_axi_lite_wstrb[1]) reg_pred_scaling_tools[15:8] <= s_axi_lite_wdata[15:8];
                    end
                    4'hC: begin // 0x30: Chroma QP Offsets (signed 5-bit [-12..+12])
                        if (s_axi_lite_wstrb[0]) reg_pps_cb_qp_offset   <= s_axi_lite_wdata[4:0];
                        if (s_axi_lite_wstrb[1]) reg_pps_cr_qp_offset   <= s_axi_lite_wdata[12:8];
                        if (s_axi_lite_wstrb[2]) reg_slice_cb_qp_offset <= s_axi_lite_wdata[20:16];
                        if (s_axi_lite_wstrb[3]) reg_slice_cr_qp_offset <= s_axi_lite_wdata[28:24];
                    end
                    default: ;
                endcase
            end
        end
    end

    //-------------------------------------------------------------------------
    // Status & Interrupt Event Tracking
    //-------------------------------------------------------------------------
    wire core_frame_done_pulse = core_frame_done && !prev_frame_done;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            reg_busy         <= 1'b0;
            reg_done         <= 1'b0;
            irq_status       <= 1'b0;
            prev_encode_done <= 1'b0;
            prev_frame_done  <= 1'b0;
            frame_done_cnt   <= 16'd0;
        end else begin
            prev_encode_done <= core_encode_done;
            prev_frame_done  <= core_frame_done;

            if (reg_soft_rst) begin
                reg_busy       <= 1'b0;
                reg_done       <= 1'b0;
                irq_status     <= 1'b0;
                prev_frame_done <= 1'b0;
                frame_done_cnt <= 16'd0;
            end else begin
                // State transitions for Busy & Done
                if (encode_start_pulse) begin
                    reg_busy       <= 1'b1;
                    reg_done       <= 1'b0;
                    frame_done_cnt <= 16'd0;
                end else begin
                    if (core_frame_done_pulse) begin
                        frame_done_cnt <= frame_done_cnt + 16'd1;
                    end
                    if (core_encode_done) begin
                        reg_busy <= 1'b0;
                        reg_done <= 1'b1;
                    end
                end

                // Interrupt event detection & W1C handling:
                // Align final-frame IRQ with core_encode_done (DONE=1, BUSY=0), while preserving
                // edge-detected intermediate per-frame IRQs when reg_total_frames > 1.
                if ((core_encode_done && !prev_encode_done) ||
                    (core_frame_done_pulse && ((frame_done_cnt + 16'd1) < reg_total_frames))) begin
                    irq_status <= 1'b1;
                end else if (slv_wren && (s_axi_lite_awaddr[C_S_AXI_LITE_ADDR_WIDTH-1:2] == 4'h2) && s_axi_lite_wstrb[0] && s_axi_lite_wdata[0]) begin
                    // 0x08: Write 1 to clear IRQ
                    irq_status <= 1'b0;
                end
            end
        end
    end

    //-------------------------------------------------------------------------
    // AXI-Lite Read Handshake and Data Multiplexer
    //-------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            axi_arready <= 1'b0;
            axi_rvalid  <= 1'b0;
            axi_rresp   <= 2'b00;
            axi_rdata   <= 32'h0;
        end else begin
            if (~axi_arready && s_axi_lite_arvalid && (~axi_rvalid || s_axi_lite_rready)) begin
                axi_arready <= 1'b1;
                axi_rvalid  <= 1'b1;
                axi_rresp   <= 2'b00;

                case (s_axi_lite_araddr[C_S_AXI_LITE_ADDR_WIDTH-1:2])
                    10'h10: axi_rdata <= {28'd0, reg_cu_mode_wpp};
                    10'h11: axi_rdata <= reg_slice_tile_layout;
                    10'h12: axi_rdata <= {29'd0, reg_error_status};
                    10'h14: axi_rdata <= EXTENDED_PROFILE_EN ? {24'd0, reg_format} : 0;
                    10'h15: axi_rdata <= {16'd0, format_capabilities};
                    10'h16: axi_rdata <= {24'd0, reg_ext_status};
                    10'h13: axi_rdata <= {reg_active_width, reg_active_height};
                    4'h0: axi_rdata <= {29'd0, reg_irq_en, reg_soft_rst, 1'b0};
                    4'h1: axi_rdata <= {29'd0, ~reg_busy, reg_busy, reg_done};
                    4'h2: axi_rdata <= {31'd0, irq_status};
                    4'h3: axi_rdata <= {16'd0, reg_total_frames};
                    4'h4: axi_rdata <= {26'd0, reg_base_qp};
                    4'h5: axi_rdata <= {30'd0, reg_gop_structure};
                    4'h6: axi_rdata <= {16'd0, reg_target_bitrate_kbps};
                    4'h7: axi_rdata <= 32'h48455643; // Magic ID: "HEVC"
                    4'h8: axi_rdata <= {FRAME_WIDTH[15:0], FRAME_HEIGHT[15:0]};
                    4'h9: axi_rdata <= {16'd0, status_vbv_fullness_pct}; // 0x24: VBV Fullness Pct
                    4'hA: axi_rdata <= {2'd0, reg_cu64_skip_en, reg_bup_rdo_en, reg_amp_en, reg_sub_pu_en, reg_rqt_max_depth, reg_intra_nxn_en, reg_rqt_en, reg_slice_chroma_qp_en, reg_aq_strength, reg_aq_en, reg_ts_en, reg_db_tc_offset_div2, reg_db_beta_offset_div2, reg_rdoq_en, reg_sdh_en, reg_rt_fast_mode, reg_db_ctrl_en, reg_mvd_l1_zero, reg_sei_hash_enable, reg_vui_enable, reg_aud_enable}; // 0x28
                    4'hB: axi_rdata <= {4'd0, crop_bottom, 4'd0, crop_right};          // 0x2C: CROP_WINDOW
                    4'hD: axi_rdata <= reg_pred_scaling_tools;
                    4'hE: axi_rdata <= {18'd0,sl_mode,sl_error,sl_complete,sl_count};
                    4'hC: axi_rdata <= {3'd0, reg_slice_cr_qp_offset, 3'd0, reg_slice_cb_qp_offset, 3'd0, reg_pps_cr_qp_offset, 3'd0, reg_pps_cb_qp_offset}; // 0x30: CHROMA_QP_OFFSETS
                    default: axi_rdata <= 32'h0;
                endcase
            end else begin
                axi_arready <= 1'b0;
                if (s_axi_lite_rready && axi_rvalid) begin
                    axi_rvalid <= 1'b0;
                end
            end
        end
    end

    assign s_axi_lite_arready = axi_arready;
    assign s_axi_lite_rvalid  = axi_rvalid;
    assign s_axi_lite_rresp   = axi_rresp;
    assign s_axi_lite_rdata   = axi_rdata;

    //=========================================================================
    // AXI4-Stream Video Input Mapping (YUV 4:2:0)
    //=========================================================================
    localparam PIXEL_WIDTH = EXTENDED_PROFILE_EN ? 12 : 10;
    wire [PIXEL_WIDTH-1:0] core_in_pixel_y;
    wire [PIXEL_WIDTH-1:0] core_in_pixel_u;
    wire [PIXEL_WIDTH-1:0] core_in_pixel_v;

    wire core_in_ready;
    wire video_enabled = !EXTENDED_PROFILE_EN || reg_busy;
    assign s_axis_video_tready = video_enabled && core_in_ready;
    generate
        if (EXTENDED_PROFILE_EN) begin : g_format
            wire [11:0] y, cb, cr;
            wire framing_error;
            wire [C_S_AXI_LITE_ADDR_WIDTH-3:0] word_addr =
                s_axi_lite_awaddr[C_S_AXI_LITE_ADDR_WIDTH-1:2];
            wire byte_write = slv_wren && s_axi_lite_wstrb[0];
            wire read_fault = m_axi_mem_rvalid && m_axi_mem_rready && m_axi_mem_rresp[1];
            wire write_fault = m_axi_mem_bvalid && m_axi_mem_bready && m_axi_mem_bresp[1];
            wire [33:0] read_end = {1'b0, core_axi_araddr} + ({26'd0,m_axi_mem_arlen} + 1'b1)*32;
            wire [33:0] write_end = {1'b0, core_axi_awaddr} + ({26'd0,m_axi_mem_awlen} + 1'b1)*32;
            wire address_error =
                (m_axi_mem_arvalid && m_axi_mem_arready && read_end > {1'b0, active_memory_end}) ||
                (m_axi_mem_awvalid && m_axi_mem_awready && write_end > {1'b0, active_memory_end});
            wire [4:0] errors = {segment_overflow || cabac_record_overflow,
                                 write_fault, read_fault, address_error, framing_error};
            video_format_control u_format (
                .clk(clk), .rst_n(rst_n), .soft_reset(reg_soft_rst), .idle(config_idle),
                .write_format(byte_write && word_addr == 10'h14),
                .clear_status(byte_write && word_addr == 10'h16),
                .start_request(byte_write && word_addr == 0 && config_idle && s_axi_lite_wdata[0]),
                .write_byte(s_axi_lite_wdata[7:0]), .errors(reg_busy ? errors : 5'd0),
                .reg_format(reg_format), .capabilities(format_capabilities),
                .reg_status(reg_ext_status), .invalid(invalid_format)
            );
            video_ingress u_ingress (
                .clk(clk), .rst_n(core_rst_n), .start(encode_start_pulse),
                .accept(s_axis_video_tvalid && s_axis_video_tready),
                .width(eff_active_w[11:0]), .height(eff_active_h[11:0]),
                .cfg_format(reg_format[3:0]), .data(s_axis_video_tdata),
                .first(s_axis_video_tuser), .last(s_axis_video_tlast),
                .y(y), .cb(cb), .cr(cr), .framing_error(framing_error)
            );
            assign core_in_pixel_y = y;
            assign core_in_pixel_u = cb;
            assign core_in_pixel_v = cr;
        end else begin : g_main10
            assign reg_format = 8'h05;
            assign format_capabilities = 0;
            assign reg_ext_status = 0;
            assign invalid_format = 0;
            assign core_in_pixel_y = s_axis_video_tdata[9:0];
            assign core_in_pixel_u = s_axis_video_tdata[19:10];
            assign core_in_pixel_v = s_axis_video_tdata[29:20];
        end
    endgenerate

    //=========================================================================
    // AXI4-Stream Bitstream Output Staging & TLAST Generation
    // Uses a 2-entry staging FIFO to detect the final byte of each frame
    // and assert m_axis_bitstream_tlast coincident with that byte.
    //=========================================================================
    reg [7:0] bitstream_buf [0:1];
    reg [1:0] bitstream_cnt;
    reg       bitstream_wr_ptr;
    reg       bitstream_rd_ptr;
    reg       bitstream_frame_ending;

    wire core_wr = core_out_valid && core_out_ready;
    wire axis_rd = m_axis_bitstream_tvalid && m_axis_bitstream_tready;

    assign core_out_ready          = (bitstream_cnt < 2'd2) || axis_rd;
    assign m_axis_bitstream_tvalid = bitstream_frame_ending ? (bitstream_cnt > 2'd0) : (bitstream_cnt >= 2'd2);
    assign m_axis_bitstream_tdata  = bitstream_buf[bitstream_rd_ptr];
    assign m_axis_bitstream_tlast  = bitstream_frame_ending && (bitstream_cnt == 2'd1);

    always @(posedge clk or negedge core_rst_n) begin
        if (!core_rst_n) begin
            bitstream_cnt          <= 2'd0;
            bitstream_wr_ptr       <= 1'b0;
            bitstream_rd_ptr       <= 1'b0;
            bitstream_frame_ending <= 1'b0;
        end else begin
            // Detect frame completion to flush remaining bytes with TLAST on final byte
            if (core_frame_done || core_encode_done) begin
                if (bitstream_cnt > 2'd0 || core_wr) begin
                    bitstream_frame_ending <= 1'b1;
                end
            end

            // Write into FIFO from core
            if (core_wr) begin
                bitstream_buf[bitstream_wr_ptr] <= core_out_byte;
                bitstream_wr_ptr <= ~bitstream_wr_ptr;
            end

            // Read out of FIFO to AXI-Stream master
            if (axis_rd) begin
                bitstream_rd_ptr <= ~bitstream_rd_ptr;
                if (m_axis_bitstream_tlast) begin
                    bitstream_frame_ending <= 1'b0;
                end
            end

            // Occupancy counter tracking
            case ({core_wr, axis_rd})
                2'b10: bitstream_cnt <= bitstream_cnt + 2'd1;
                2'b01: bitstream_cnt <= bitstream_cnt - 2'd1;
                default: ; // unchanged
            endcase
        end
    end

    //=========================================================================
    // AXI4 Memory Master Mapping (External DRAM Frame Buffers)
    //=========================================================================
    assign m_axi_mem_awid    = {C_M_AXI_MEM_ID_WIDTH{1'b0}};
    assign m_axi_mem_awlock  = 1'b0;
    assign m_axi_mem_awcache = 4'b0011; // Normal Non-cacheable Bufferable
    assign m_axi_mem_awprot  = 3'b000;
    assign m_axi_mem_awqos   = 4'b0000;

    assign m_axi_mem_arid    = {C_M_AXI_MEM_ID_WIDTH{1'b0}};
    assign m_axi_mem_arlock  = 1'b0;
    assign m_axi_mem_arcache = 4'b0011;
    assign m_axi_mem_arprot  = 3'b000;
    assign m_axi_mem_arqos   = 4'b0000;

    // Address width parameter adaptation
    generate
        if (C_M_AXI_MEM_ADDR_WIDTH > 33) begin : gen_addr_wide
            assign m_axi_mem_awaddr = {{(C_M_AXI_MEM_ADDR_WIDTH-33){1'b0}}, core_axi_awaddr};
            assign m_axi_mem_araddr = {{(C_M_AXI_MEM_ADDR_WIDTH-33){1'b0}}, core_axi_araddr};
        end else if (C_M_AXI_MEM_ADDR_WIDTH == 33) begin : gen_addr_match
            assign m_axi_mem_awaddr = core_axi_awaddr;
            assign m_axi_mem_araddr = core_axi_araddr;
        end else begin : gen_addr_narrow
            assign m_axi_mem_awaddr = core_axi_awaddr[C_M_AXI_MEM_ADDR_WIDTH-1:0];
            assign m_axi_mem_araddr = core_axi_araddr[C_M_AXI_MEM_ADDR_WIDTH-1:0];
        end
    endgenerate

    //=========================================================================
    // Core Instance: hevc_encoder_top
    //=========================================================================
    wire [31:0] cfg_pred_scaling_effective = {
        reg_pred_scaling_tools[31:7],
        sl_mode,
        reg_pred_scaling_tools[4:0]
    };

    hevc_encoder_top #(
        .EXTENDED_PROFILE_EN (EXTENDED_PROFILE_EN),
        .FRAME_WIDTH         (FRAME_WIDTH),
        .FRAME_HEIGHT        (FRAME_HEIGHT),
        .GOP_STRUCTURE       (GOP_STRUCTURE),
        .BASE_QP             (BASE_QP),
        .RC_ENABLE           (RC_ENABLE),
        .TARGET_BITRATE_KBPS (TARGET_BITRATE_KBPS)
    ) u_hevc_encoder_top (
        .clk          (clk),
        .rst_n        (core_rst_n),

        // Host Control
        .encode_start (encode_start_pulse),
        .total_frames (reg_total_frames),
        .encode_done  (core_encode_done),
        .frame_done   (core_frame_done),

        // Video Stream In
        .cfg_format   (reg_format),
        .active_memory_end(active_memory_end),
        .segment_overflow(segment_overflow),
        .in_valid     (s_axis_video_tvalid && video_enabled),
        .in_ready     (core_in_ready),
        .in_pixel_y   (core_in_pixel_y),
        .in_pixel_u   (core_in_pixel_u),
        .in_pixel_v   (core_in_pixel_v),

        // Bitstream Stream Out
        .out_valid    (core_out_valid),
        .out_ready    (core_out_ready),
        .out_byte     (core_out_byte),

        // External Memory Master
        .axi_awvalid  (m_axi_mem_awvalid),
        .axi_awready  (m_axi_mem_awready),
        .axi_awaddr   (core_axi_awaddr),
        .axi_awlen    (m_axi_mem_awlen),
        .axi_awsize   (m_axi_mem_awsize),
        .axi_awburst  (m_axi_mem_awburst),

        .axi_wvalid   (m_axi_mem_wvalid),
        .axi_wready   (m_axi_mem_wready),
        .axi_wdata    (m_axi_mem_wdata),
        .axi_wstrb    (m_axi_mem_wstrb),
        .axi_wlast    (m_axi_mem_wlast),

        .axi_bvalid   (m_axi_mem_bvalid),
        .axi_bready   (m_axi_mem_bready),

        .axi_arvalid  (m_axi_mem_arvalid),
        .axi_arready  (m_axi_mem_arready),
        .axi_araddr   (core_axi_araddr),
        .axi_arlen    (m_axi_mem_arlen),
        .axi_arsize   (m_axi_mem_arsize),
        .axi_arburst  (m_axi_mem_arburst),

        .axi_rvalid   (m_axi_mem_rvalid),
        .axi_rready   (m_axi_mem_rready),
        .axi_rdata    (m_axi_mem_rdata),
        .axi_rlast    (m_axi_mem_rlast),

        // Runtime Dynamic Configuration & Status Interface
        .cfg_base_qp             (reg_base_qp),
        .cfg_gop_structure       (reg_gop_structure),
        .cfg_rc_enable           (reg_rc_enable),
        .cfg_target_bitrate_kbps (reg_target_bitrate_kbps),
        .cfg_sao_enable          (reg_sao_enable),
        .cfg_aud_enable          (reg_aud_enable),
        .cfg_vui_enable          (reg_vui_enable),
        .cfg_sei_hash_enable     (reg_sei_hash_enable),
        .cfg_mvd_l1_zero         (reg_mvd_l1_zero),
        .cfg_db_ctrl_en          (reg_db_ctrl_en),
        .cfg_rt_fast_mode        (reg_rt_fast_mode),
        .cfg_sdh_en              (reg_sdh_en),
        .cfg_rdoq_en             (reg_rdoq_en),
        .cfg_ts_en               (reg_ts_en),
        .cfg_aq_en               (reg_aq_en),
        .cfg_aq_strength         (reg_aq_strength),
        .cfg_slice_chroma_qp_en  (reg_slice_chroma_qp_en),
        .cfg_rqt_en              (reg_rqt_en),
        .cfg_rqt_max_depth       (reg_rqt_max_depth),
        .cfg_intra_nxn_en        (reg_intra_nxn_en),
        .cfg_sub_pu_en           (reg_sub_pu_en),
        .cfg_amp_en              (reg_amp_en),
        .cfg_bup_rdo_en          (reg_bup_rdo_en),
        .cfg_cu64_skip_en        (reg_cu64_skip_en),

        // Prediction and scaling tools
        .cfg_pred_scaling_tools  (cfg_pred_scaling_effective),
        .sl_we                   (sl_write),
        .sl_addr                 (sl_count),
        .sl_data                 (s_axi_lite_wdata[7:0]),

        // CU coding and parallel processing
        .cfg_cu_mode_wpp         (reg_cu_mode_wpp),
        .cfg_slice_tile_layout   (reg_slice_tile_layout),

        // Rate control status and error reporting
        .status_vbv_fullness_pct (status_vbv_fullness_pct),
        .cabac_record_overflow   (cabac_record_overflow),
        .ctu_read_limit_error    (ctu_read_limit_error),

        // Deblocking and chroma quantization offsets
        .cfg_db_beta_offset_div2 (reg_db_beta_offset_div2),
        .cfg_db_tc_offset_div2   (reg_db_tc_offset_div2),
        .cfg_pps_cb_qp_offset    (reg_pps_cb_qp_offset),
        .cfg_pps_cr_qp_offset    (reg_pps_cr_qp_offset),
        .cfg_slice_cb_qp_offset  (reg_slice_cb_qp_offset),
        .cfg_slice_cr_qp_offset  (reg_slice_cr_qp_offset),

        // Active picture and conformance window
        .cfg_crop_right_px       (crop_right),
        .cfg_crop_bottom_px      (crop_bottom),
        .cfg_frame_width         (eff_active_w[11:0]),
        .cfg_frame_height        (eff_active_h[11:0])
    );

endmodule
