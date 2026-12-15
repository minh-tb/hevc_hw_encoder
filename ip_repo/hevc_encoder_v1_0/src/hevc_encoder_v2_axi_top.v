`timescale 1ns / 1ps
`include "parameter_pkg.vh"

// Extended video interface, with the same AXI-Lite and DDR channels as Main10.
module hevc_encoder_v2_axi_top #(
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
    parameter C_S_AXIS_VIDEO_DATA_WIDTH   = 64,
    parameter C_M_AXIS_BITSTREAM_DATA_WIDTH = 8,
    parameter C_M_AXI_MEM_ID_WIDTH        = 1,
    parameter C_M_AXI_MEM_ADDR_WIDTH      = 33,
    parameter C_M_AXI_MEM_DATA_WIDTH      = 256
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
    // AXI4-Stream Video Input (three right-aligned 16-bit lanes)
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

    hevc_encoder_axi_top #(
        .EXTENDED_PROFILE_EN(1),
        .FRAME_WIDTH(FRAME_WIDTH),
        .FRAME_HEIGHT(FRAME_HEIGHT),
        .GOP_STRUCTURE(GOP_STRUCTURE),
        .BASE_QP(BASE_QP),
        .RC_ENABLE(RC_ENABLE),
        .TARGET_BITRATE_KBPS(TARGET_BITRATE_KBPS),
        .C_S_AXI_LITE_DATA_WIDTH(C_S_AXI_LITE_DATA_WIDTH),
        .C_S_AXI_LITE_ADDR_WIDTH(C_S_AXI_LITE_ADDR_WIDTH),
        .C_S_AXIS_VIDEO_DATA_WIDTH(C_S_AXIS_VIDEO_DATA_WIDTH),
        .C_M_AXIS_BITSTREAM_DATA_WIDTH(C_M_AXIS_BITSTREAM_DATA_WIDTH),
        .C_M_AXI_MEM_ID_WIDTH(C_M_AXI_MEM_ID_WIDTH),
        .C_M_AXI_MEM_ADDR_WIDTH(C_M_AXI_MEM_ADDR_WIDTH),
        .C_M_AXI_MEM_DATA_WIDTH(C_M_AXI_MEM_DATA_WIDTH)
    ) u_encoder (
        .clk(clk),
        .rst_n(rst_n),
        .s_axi_lite_awaddr(s_axi_lite_awaddr),
        .s_axi_lite_awprot(s_axi_lite_awprot),
        .s_axi_lite_awvalid(s_axi_lite_awvalid),
        .s_axi_lite_awready(s_axi_lite_awready),
        .s_axi_lite_wdata(s_axi_lite_wdata),
        .s_axi_lite_wstrb(s_axi_lite_wstrb),
        .s_axi_lite_wvalid(s_axi_lite_wvalid),
        .s_axi_lite_wready(s_axi_lite_wready),
        .s_axi_lite_bresp(s_axi_lite_bresp),
        .s_axi_lite_bvalid(s_axi_lite_bvalid),
        .s_axi_lite_bready(s_axi_lite_bready),
        .s_axi_lite_araddr(s_axi_lite_araddr),
        .s_axi_lite_arprot(s_axi_lite_arprot),
        .s_axi_lite_arvalid(s_axi_lite_arvalid),
        .s_axi_lite_arready(s_axi_lite_arready),
        .s_axi_lite_rdata(s_axi_lite_rdata),
        .s_axi_lite_rresp(s_axi_lite_rresp),
        .s_axi_lite_rvalid(s_axi_lite_rvalid),
        .s_axi_lite_rready(s_axi_lite_rready),
        .s_axis_video_tdata(s_axis_video_tdata),
        .s_axis_video_tvalid(s_axis_video_tvalid),
        .s_axis_video_tready(s_axis_video_tready),
        .s_axis_video_tlast(s_axis_video_tlast),
        .s_axis_video_tuser(s_axis_video_tuser),
        .m_axis_bitstream_tdata(m_axis_bitstream_tdata),
        .m_axis_bitstream_tvalid(m_axis_bitstream_tvalid),
        .m_axis_bitstream_tready(m_axis_bitstream_tready),
        .m_axis_bitstream_tlast(m_axis_bitstream_tlast),
        .m_axi_mem_awid(m_axi_mem_awid),
        .m_axi_mem_awaddr(m_axi_mem_awaddr),
        .m_axi_mem_awlen(m_axi_mem_awlen),
        .m_axi_mem_awsize(m_axi_mem_awsize),
        .m_axi_mem_awburst(m_axi_mem_awburst),
        .m_axi_mem_awlock(m_axi_mem_awlock),
        .m_axi_mem_awcache(m_axi_mem_awcache),
        .m_axi_mem_awprot(m_axi_mem_awprot),
        .m_axi_mem_awqos(m_axi_mem_awqos),
        .m_axi_mem_awvalid(m_axi_mem_awvalid),
        .m_axi_mem_awready(m_axi_mem_awready),
        .m_axi_mem_wdata(m_axi_mem_wdata),
        .m_axi_mem_wstrb(m_axi_mem_wstrb),
        .m_axi_mem_wlast(m_axi_mem_wlast),
        .m_axi_mem_wvalid(m_axi_mem_wvalid),
        .m_axi_mem_wready(m_axi_mem_wready),
        .m_axi_mem_bid(m_axi_mem_bid),
        .m_axi_mem_bresp(m_axi_mem_bresp),
        .m_axi_mem_bvalid(m_axi_mem_bvalid),
        .m_axi_mem_bready(m_axi_mem_bready),
        .m_axi_mem_arid(m_axi_mem_arid),
        .m_axi_mem_araddr(m_axi_mem_araddr),
        .m_axi_mem_arlen(m_axi_mem_arlen),
        .m_axi_mem_arsize(m_axi_mem_arsize),
        .m_axi_mem_arburst(m_axi_mem_arburst),
        .m_axi_mem_arlock(m_axi_mem_arlock),
        .m_axi_mem_arcache(m_axi_mem_arcache),
        .m_axi_mem_arprot(m_axi_mem_arprot),
        .m_axi_mem_arqos(m_axi_mem_arqos),
        .m_axi_mem_arvalid(m_axi_mem_arvalid),
        .m_axi_mem_arready(m_axi_mem_arready),
        .m_axi_mem_rid(m_axi_mem_rid),
        .m_axi_mem_rdata(m_axi_mem_rdata),
        .m_axi_mem_rresp(m_axi_mem_rresp),
        .m_axi_mem_rlast(m_axi_mem_rlast),
        .m_axi_mem_rvalid(m_axi_mem_rvalid),
        .m_axi_mem_rready(m_axi_mem_rready),
        .irq(irq)
    );
endmodule
