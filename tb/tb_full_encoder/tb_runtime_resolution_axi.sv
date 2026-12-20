`timescale 1ns / 1ps
//=============================================================================
// tb_runtime_resolution_axi.sv
// Runtime Resolution & No-Reset Reconfiguration SoC Verification
//
// Instantiates hevc_encoder_axi_top once at max 1920x1080 ceiling and verifies:
//   1. CSR 0x20 (RO max capability = 1920x1080) ignores writes
//   2. CSR 0x4C (RW active resolution) defaults to 1920x1080 and updates cleanly
//   3. Invalid-config rejection on 5 illegal cases (reg_error_status[0]==1, BUSY==0)
//   4. 4 back-to-back no-reset encodes:
//        Seq 1: 512x256 1f grid (RT_FAST=1, HASH=1, layout=01010000)
//        Seq 2: 128x128 3f legacy27 (RT_FAST=0, HASH=0, foreman)
//        Seq 3:  64x192 1f one_column (RT_FAST=1, HASH=1, P6=8 WPP)
//        Seq 4: 136x136 3f non-16-aligned + crop(4,4) + HASH=1
//=============================================================================

module tb_runtime_resolution_axi;

    localparam CLK_PERIOD  = 10;
    localparam MAX_W       = 1920;
    localparam MAX_H       = 1080;
    `ifdef EXTENDED_PROFILE
    localparam EXTENDED = 1;
    `else
    localparam EXTENDED = 0;
    `endif
    localparam MAX_CTUS = ((MAX_W + 63) / 64) * ((MAX_H + 63) / 64);
    localparam DRAM_WORDS = ((EXTENDED ? 48 : 24) * MAX_W * MAX_H + MAX_CTUS * (EXTENDED ? 622592 : 294912)) / 32;
    wire [32:0] memory_end;

    `ifdef FULL_FRAME
    // A single full-resolution picture, including unsubsampled chroma.
    localparam MAX_PIX_Y   = MAX_W * MAX_H;
    localparam MAX_PIX_C   = MAX_W * MAX_H;
    `else
    localparam MAX_PIX_Y   = 3 * 512 * 256;
    localparam MAX_PIX_C   = 3 * (512 / 2) * (256 / 2);
    `endif

    reg clk = 0;
    always #(CLK_PERIOD/2) clk = ~clk;

    reg rst_n = 0;

    // AXI4-Lite Slave
    reg  [11:0] s_axi_lite_awaddr  = 0;
    reg  [2:0]  s_axi_lite_awprot  = 0;
    reg         s_axi_lite_awvalid = 0;
    wire        s_axi_lite_awready;
    reg  [31:0] s_axi_lite_wdata   = 0;
    reg  [3:0]  s_axi_lite_wstrb   = 4'hF;
    reg         s_axi_lite_wvalid  = 0;
    wire        s_axi_lite_wready;
    wire [1:0]  s_axi_lite_bresp;
    wire        s_axi_lite_bvalid;
    reg         s_axi_lite_bready  = 0;
    reg  [11:0] s_axi_lite_araddr  = 0;
    reg  [2:0]  s_axi_lite_arprot  = 0;
    reg         s_axi_lite_arvalid = 0;
    wire        s_axi_lite_arready;
    wire [31:0] s_axi_lite_rdata;
    wire [1:0]  s_axi_lite_rresp;
    wire        s_axi_lite_rvalid;
    reg         s_axi_lite_rready  = 0;

    // AXI4-Stream Video In / Bitstream Out
    reg  [(EXTENDED ? 64 : 32)-1:0] s_axis_video_tdata  = 0;
    reg         s_axis_video_tvalid = 0;
    wire        s_axis_video_tready;
    reg         s_axis_video_tlast  = 0;
    reg         s_axis_video_tuser  = 0;
    wire [7:0]  m_axis_bitstream_tdata;
    wire        m_axis_bitstream_tvalid;
    reg         m_axis_bitstream_tready = 1'b1;
    wire        m_axis_bitstream_tlast;

    // AXI4 Memory Master -> 256MB Mock DRAM
    wire [0:0]   m_axi_mem_awid;
    wire [32:0]  m_axi_mem_awaddr;
    wire [7:0]   m_axi_mem_awlen;
    wire [2:0]   m_axi_mem_awsize;
    wire [1:0]   m_axi_mem_awburst;
    wire         m_axi_mem_awlock;
    wire [3:0]   m_axi_mem_awcache;
    wire [2:0]   m_axi_mem_awprot;
    wire [3:0]   m_axi_mem_awqos;
    wire         m_axi_mem_awvalid;
    reg          m_axi_mem_awready = 1'b1;
    wire [255:0] m_axi_mem_wdata;
    wire [31:0]  m_axi_mem_wstrb;
    wire         m_axi_mem_wlast;
    wire         m_axi_mem_wvalid;
    reg          m_axi_mem_wready  = 1'b0;
    reg  [0:0]   m_axi_mem_bid     = 1'b0;
    reg  [1:0]   m_axi_mem_bresp   = 2'b00;
    reg          m_axi_mem_bvalid  = 1'b0;
    wire         m_axi_mem_bready;
    wire [0:0]   m_axi_mem_arid;
    wire [32:0]  m_axi_mem_araddr;
    wire [7:0]   m_axi_mem_arlen;
    wire [2:0]   m_axi_mem_arsize;
    wire [1:0]   m_axi_mem_arburst;
    wire         m_axi_mem_arlock;
    wire [3:0]   m_axi_mem_arcache;
    wire [2:0]   m_axi_mem_arprot;
    wire [3:0]   m_axi_mem_arqos;
    wire         m_axi_mem_arvalid;
    reg          m_axi_mem_arready = 1'b1;
    reg  [0:0]   m_axi_mem_rid     = 1'b0;
    reg  [255:0] m_axi_mem_rdata   = 256'd0;
    reg  [1:0]   m_axi_mem_rresp   = 2'b00;
    reg          m_axi_mem_rlast   = 1'b0;
    reg          m_axi_mem_rvalid  = 1'b0;
    wire         m_axi_mem_rready;
    wire         irq;

    `ifdef EXTENDED_PROFILE
    assign memory_end = dut.u_encoder.active_memory_end;
    hevc_encoder_v2_axi_top #(
    `else
    assign memory_end = dut.active_memory_end;
    hevc_encoder_axi_top #(
    `endif
        // Exercise the shipping defaults. The 64x64 AXI bench covers overrides.
        .GOP_STRUCTURE       (1),
        .BASE_QP             (27),
        .RC_ENABLE           (0),
        .TARGET_BITRATE_KBPS (5000),
        .C_S_AXI_LITE_ADDR_WIDTH (12)
    ) dut (
        .clk                     (clk),
        .rst_n                   (rst_n),
        .s_axi_lite_awaddr       (s_axi_lite_awaddr),
        .s_axi_lite_awprot       (s_axi_lite_awprot),
        .s_axi_lite_awvalid      (s_axi_lite_awvalid),
        .s_axi_lite_awready      (s_axi_lite_awready),
        .s_axi_lite_wdata        (s_axi_lite_wdata),
        .s_axi_lite_wstrb        (s_axi_lite_wstrb),
        .s_axi_lite_wvalid       (s_axi_lite_wvalid),
        .s_axi_lite_wready       (s_axi_lite_wready),
        .s_axi_lite_bresp        (s_axi_lite_bresp),
        .s_axi_lite_bvalid       (s_axi_lite_bvalid),
        .s_axi_lite_bready       (s_axi_lite_bready),
        .s_axi_lite_araddr       (s_axi_lite_araddr),
        .s_axi_lite_arprot       (s_axi_lite_arprot),
        .s_axi_lite_arvalid      (s_axi_lite_arvalid),
        .s_axi_lite_arready      (s_axi_lite_arready),
        .s_axi_lite_rdata        (s_axi_lite_rdata),
        .s_axi_lite_rresp        (s_axi_lite_rresp),
        .s_axi_lite_rvalid       (s_axi_lite_rvalid),
        .s_axi_lite_rready       (s_axi_lite_rready),
        .s_axis_video_tdata      (s_axis_video_tdata),
        .s_axis_video_tvalid     (s_axis_video_tvalid),
        .s_axis_video_tready     (s_axis_video_tready),
        .s_axis_video_tlast      (s_axis_video_tlast),
        .s_axis_video_tuser      (s_axis_video_tuser),
        .m_axis_bitstream_tdata  (m_axis_bitstream_tdata),
        .m_axis_bitstream_tvalid (m_axis_bitstream_tvalid),
        .m_axis_bitstream_tready (m_axis_bitstream_tready),
        .m_axis_bitstream_tlast  (m_axis_bitstream_tlast),
        .m_axi_mem_awid          (m_axi_mem_awid),
        .m_axi_mem_awaddr        (m_axi_mem_awaddr),
        .m_axi_mem_awlen         (m_axi_mem_awlen),
        .m_axi_mem_awsize        (m_axi_mem_awsize),
        .m_axi_mem_awburst       (m_axi_mem_awburst),
        .m_axi_mem_awlock        (m_axi_mem_awlock),
        .m_axi_mem_awcache       (m_axi_mem_awcache),
        .m_axi_mem_awprot        (m_axi_mem_awprot),
        .m_axi_mem_awqos         (m_axi_mem_awqos),
        .m_axi_mem_awvalid       (m_axi_mem_awvalid),
        .m_axi_mem_awready       (m_axi_mem_awready),
        .m_axi_mem_wdata         (m_axi_mem_wdata),
        .m_axi_mem_wstrb         (m_axi_mem_wstrb),
        .m_axi_mem_wlast         (m_axi_mem_wlast),
        .m_axi_mem_wvalid        (m_axi_mem_wvalid),
        .m_axi_mem_wready        (m_axi_mem_wready),
        .m_axi_mem_bid           (m_axi_mem_bid),
        .m_axi_mem_bresp         (m_axi_mem_bresp),
        .m_axi_mem_bvalid        (m_axi_mem_bvalid),
        .m_axi_mem_bready        (m_axi_mem_bready),
        .m_axi_mem_arid          (m_axi_mem_arid),
        .m_axi_mem_araddr        (m_axi_mem_araddr),
        .m_axi_mem_arlen         (m_axi_mem_arlen),
        .m_axi_mem_arsize        (m_axi_mem_arsize),
        .m_axi_mem_arburst       (m_axi_mem_arburst),
        .m_axi_mem_arlock        (m_axi_mem_arlock),
        .m_axi_mem_arcache       (m_axi_mem_arcache),
        .m_axi_mem_arprot        (m_axi_mem_arprot),
        .m_axi_mem_arqos         (m_axi_mem_arqos),
        .m_axi_mem_arvalid       (m_axi_mem_arvalid),
        .m_axi_mem_arready       (m_axi_mem_arready),
        .m_axi_mem_rid           (m_axi_mem_rid),
        .m_axi_mem_rdata         (m_axi_mem_rdata),
        .m_axi_mem_rresp         (m_axi_mem_rresp),
        .m_axi_mem_rlast         (m_axi_mem_rlast),
        .m_axi_mem_rvalid        (m_axi_mem_rvalid),
        .m_axi_mem_rready        (m_axi_mem_rready),
        .irq                     (irq)
    );

    // 256MB Mock DRAM (full multi-beat AXI4 burst support)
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

    reg [32:0]  waddr_reg = 0;
    reg         w_active  = 0;
    // Commit after posedge reads, preserving read-before-write semantics
    // for the associative array without a nonblocking array assignment.
    reg [27:0] pending_address;
    reg [255:0] pending_data;
    reg pending_write;
    always @(posedge clk)
        pending_write <= rst_n && w_active && m_axi_mem_wvalid && m_axi_mem_wready;
    always @(negedge clk)
        if (pending_write) dram_mem[pending_address] = pending_data;


    reg [7:0]   rlen_cnt  = 0;
    reg         r_active  = 0;
    reg [32:0]  raddr_reg = 0;

    always @(posedge clk) begin
        if (!rst_n) begin
            m_axi_mem_awready <= 1'b1;
            m_axi_mem_wready  <= 1'b0;
            m_axi_mem_bvalid  <= 1'b0;
            w_active          <= 1'b0;
            m_axi_mem_arready <= 1'b1;
            m_axi_mem_rvalid  <= 1'b0;
            m_axi_mem_rlast   <= 1'b0;
            m_axi_mem_rdata   <= 256'd0;
            r_active          <= 1'b0;
        end else begin
            if (m_axi_mem_awvalid && m_axi_mem_awready) begin
                m_axi_mem_awready <= 1'b0;
                m_axi_mem_wready  <= 1'b1;
                waddr_reg         <= m_axi_mem_awaddr;
                w_active          <= 1'b1;
            end
            if (w_active && m_axi_mem_wvalid && m_axi_mem_wready) begin : dram_wr
                reg [255:0] cur_word;
                integer bi;
                cur_word = read_beat(waddr_reg);
                for (bi = 0; bi < 32; bi = bi + 1)
                    if (m_axi_mem_wstrb[bi])
                        cur_word[bi*8 +: 8] = m_axi_mem_wdata[bi*8 +: 8];
                pending_address <= waddr_reg[32:5];
                pending_data <= cur_word;
                waddr_reg <= waddr_reg + 33'd32;
                if (m_axi_mem_wlast) begin
                    w_active          <= 1'b0;
                    m_axi_mem_wready  <= 1'b0;
                    m_axi_mem_awready <= 1'b1;
                    m_axi_mem_bvalid  <= 1'b1;
                end
            end
            if (m_axi_mem_bvalid && m_axi_mem_bready)
                m_axi_mem_bvalid <= 1'b0;

            if (m_axi_mem_arvalid && m_axi_mem_arready) begin
                m_axi_mem_arready <= 1'b0;
                r_active          <= 1'b1;
                rlen_cnt          <= m_axi_mem_arlen;
                raddr_reg         <= m_axi_mem_araddr;
                m_axi_mem_rvalid  <= 1'b1;
                m_axi_mem_rlast   <= (m_axi_mem_arlen == 8'd0);
                m_axi_mem_rdata   <= read_beat(m_axi_mem_araddr);
            end else if (r_active && m_axi_mem_rvalid && m_axi_mem_rready) begin
                if (rlen_cnt == 8'd0) begin
                    r_active          <= 1'b0;
                    m_axi_mem_rvalid  <= 1'b0;
                    m_axi_mem_rlast   <= 1'b0;
                    m_axi_mem_arready <= 1'b1;
                end else begin
                    rlen_cnt         <= rlen_cnt - 8'd1;
                    raddr_reg        <= raddr_reg + 33'd32;
                    m_axi_mem_rdata  <= read_beat(raddr_reg + 33'd32);
                    m_axi_mem_rlast  <= (rlen_cnt == 8'd1);
                end
            end
        end
    end

    // Sequence bitstream capture
    integer fd_bin = 0;
    reg     capturing_bin = 0;
    integer seq_bytes = 0;
    always @(posedge clk) begin
        if (capturing_bin && m_axis_bitstream_tvalid && m_axis_bitstream_tready) begin
            $fwrite(fd_bin, "%c", m_axis_bitstream_tdata);
            seq_bytes <= seq_bytes + 1;
        end
    end

    // AXI-Lite Master Tasks
    task axi_write_strobed(input [11:0] addr, input [31:0] data, input [3:0] strobe);
        begin
            @(posedge clk);
            s_axi_lite_awaddr  <= addr;
            s_axi_lite_awvalid <= 1'b1;
            s_axi_lite_wdata   <= data;
            s_axi_lite_wstrb   <= strobe;
            s_axi_lite_wvalid  <= 1'b1;
            s_axi_lite_bready  <= 1'b1;
            @(posedge clk);
            while (!(s_axi_lite_awready && s_axi_lite_wready)) @(posedge clk);
            s_axi_lite_awvalid <= 1'b0;
            s_axi_lite_wvalid  <= 1'b0;
            while (!s_axi_lite_bvalid) @(posedge clk);
            @(posedge clk);
            s_axi_lite_bready  <= 1'b0;
        end
    endtask

    task axi_write(input [11:0] addr, input [31:0] data);
        axi_write_strobed(addr, data, 4'hf);
    endtask

    task axi_read(input [11:0] addr, output [31:0] data);
        begin
            @(posedge clk);
            s_axi_lite_araddr  <= addr;
            s_axi_lite_arvalid <= 1'b1;
            s_axi_lite_rready  <= 1'b1;
            @(posedge clk);
            while (!s_axi_lite_arready) @(posedge clk);
            s_axi_lite_arvalid <= 1'b0;
            while (!s_axi_lite_rvalid) @(posedge clk);
            data = s_axi_lite_rdata;
            @(posedge clk);
            s_axi_lite_rready  <= 1'b0;
        end
    endtask

    task expect_csr(input [11:0] addr, input [31:0] expected);
        reg [31:0] actual;
        begin
            axi_read(addr, actual);
            if (actual !== expected)
                $fatal(1, "CSR %h expected %h, read %h", addr, expected, actual);
        end
    endtask

    task check_format_regs;
        reg [31:0] previous_qp;
        begin
            axi_read(12'h010, previous_qp);
            expect_csr(12'h050, EXTENDED ? 5 : 0);
            expect_csr(12'h054, EXTENDED ? 32'hffff : 0);
            expect_csr(12'h058, 0);
            axi_write(12'h054, 32'hffff_ffff);
            expect_csr(12'h054, EXTENDED ? 32'hffff : 0);
            axi_write_strobed(12'h050, 32'hffff_ffff, 4'he);
            expect_csr(12'h050, EXTENDED ? 5 : 0);
            axi_write(12'h050, 6);
            axi_write(12'h02c, 32'h0003_0005);
            expect_csr(12'h02c, EXTENDED ? 32'h0003_0004 : 32'h0002_0004);
            axi_write(12'h050, 7);
            axi_write(12'h02c, 32'h0003_0005);
            expect_csr(12'h02c, EXTENDED ? 32'h0003_0005 : 32'h0002_0004);
            axi_write(12'h050, 4);
            axi_write(12'h02c, 32'h0003_0005);
            expect_csr(12'h02c, EXTENDED ? 32'h0003_0005 : 32'h0002_0004);
            axi_write(12'h050, 5);
            expect_csr(12'h02c, 32'h0002_0004);
            axi_write(12'h02c, 0);
            axi_write(12'h050, 32'h0d);
            expect_csr(12'h050, EXTENDED ? 13 : 0);
            expect_csr(12'h010, previous_qp);
            expect_csr(12'h04c, 32'h0780_0438);
            if (EXTENDED) begin
                axi_write(12'h000, 1);
                expect_csr(12'h004, 4);
                expect_csr(12'h048, 1);
                expect_csr(12'h058, 1);
                axi_write(12'h050, 32'h25);
                axi_write(12'h000, 1);
                expect_csr(12'h004, 4);
                expect_csr(12'h058, 3);
                axi_write(12'h058, 1);
                expect_csr(12'h058, 2);
                axi_write_strobed(12'h058, 2, 4'h2);
                expect_csr(12'h058, 2);
                axi_write(12'h058, 2);
                axi_write(12'h050, 5);
                expect_csr(12'h050, 5);
                expect_csr(12'h058, 0);
            end
            $display("PASS extended CSR reset, strobes, capability and isolation, extended=%d", EXTENDED);
        end
    endtask

    task check_invalid(
        input [15:0] w,
        input [15:0] h,
        input [11:0] crop_r,
        input [11:0] crop_b,
        input [31:0] layout,
        input [8*40-1:0] label
    );
        reg [31:0] st, p6st;
        begin
            axi_write(12'h04C, {w, h});
            axi_write(12'h02C, {4'd0, crop_b, 4'd0, crop_r});
            axi_write(12'h044, layout);
            axi_write(12'h000, 32'h0000_0001); // START (expects reject)
            repeat (4) @(posedge clk);
            axi_read(12'h004, st);
            axi_read(12'h048, p6st);
            if ((st & 32'h2) !== 32'd0 || (p6st & 32'h1) !== 32'h1) begin
                $display("FAIL invalid_config '%0s': status=0x%08h error_status=0x%08h", label, st, p6st);
                $fatal(1, "Invalid config rejection failed");
            end
            $display("  PASS reject %-28s -> status=0x%08h error_status=0x%08h", label, st, p6st);
        end
    endtask

    reg [11:0] vid_y [0:MAX_PIX_Y-1];
    reg [11:0] vid_u [0:MAX_PIX_C-1];
    reg [11:0] vid_v [0:MAX_PIX_C-1];

    reg [31:0] expected_format = 5;

    task run_sequence(
        input integer seq_id,
        input [15:0]  w,
        input [15:0]  h,
        input [15:0]  frames,
        input [5:0]   qp,
        input [31:0]  csr28,
        input [31:0]  crop_reg,
        input [3:0]   p6_mode,
        input [31:0]  layout,
        input [8*64-1:0] hex_y_path,
        input [8*64-1:0] hex_u_path,
        input [8*64-1:0] hex_v_path,
        input [8*64-1:0] out_bin_path
    );
        integer pix_y, pix_c, cw, ch, ctus_x, ctus_y, total_ctus;
        integer f_i, ctu_i, p_i, lx, ly, fx, fy, fcx, fcy;
        reg [11:0] py, pu, pv;
        reg [31:0] st;
        begin
            cw = expected_format[1:0]==3 ? w : (w >> 1);
            ch = expected_format[1] ? h : (h >> 1);
            pix_y = w * h;
            pix_c = cw * ch;
            ctus_x = (w + 63) / 64;
            ctus_y = (h + 63) / 64;
            total_ctus = ctus_x * ctus_y;

            if ((frames * pix_y > MAX_PIX_Y) || (expected_format[1:0]!=0 && frames * pix_c > MAX_PIX_C))
                $fatal(1, "Video input exceeds the configured testbench capacity");
            $readmemh(hex_y_path, vid_y, 0, frames * pix_y - 1);
            if (expected_format[1:0] != 0) $readmemh(hex_u_path, vid_u, 0, frames * pix_c - 1);
            if (expected_format[1:0] != 0) $readmemh(hex_v_path, vid_v, 0, frames * pix_c - 1);

            fd_bin = $fopen(out_bin_path, "wb");
            seq_bytes = 0;
            capturing_bin = 1'b1;

            axi_write(12'h04C, {w, h});
            axi_write(12'h00C, {16'd0, frames});
            axi_write(12'h010, {26'd0, qp});
            axi_write(12'h014, 32'd1); // GOP=1 (IPBB)
            axi_write(12'h01C, 32'd2); // rc_en=0, sao_en=1
            axi_write(12'h028, csr28);
            axi_write(12'h02C, crop_reg);
            axi_write(12'h040, {28'd0, p6_mode});
            axi_write(12'h044, layout);
            axi_write(12'h000, 32'h0000_0005); // START=1, IRQ_EN=1

            axi_read(12'h048, st);
            if ((st & 32'h1) !== 32'd0)
                $fatal(1, "Seq %0d rejected unexpectedly: error_status=0x%08h", seq_id, st);

            if (EXTENDED) begin
                axi_write(12'h050, 0);
                expect_csr(12'h050, expected_format);
                expect_csr(12'h058, 128);
                axi_write(12'h058, 128);
            end
            for (f_i = 0; f_i < frames; f_i = f_i + 1) begin
                for (ctu_i = 0; ctu_i < total_ctus; ctu_i = ctu_i + 1) begin
                    for (p_i = 0; p_i < 4096; p_i = p_i + 1) begin
                        lx = p_i % 64;
                        ly = p_i / 64;
                        fx = (ctu_i % ctus_x) * 64 + lx;
                        fy = (ctu_i / ctus_x) * 64 + ly;
                        fcx = expected_format[1:0]==3 ? fx : fx/2;
                        fcy = expected_format[1] ? fy : fy/2;
                        py = vid_y[f_i*pix_y + ((fy  < h ) ? fy  : (h  - 1))*w  + ((fx  < w ) ? fx  : (w  - 1))];
                        pu = expected_format[1:0] == 0 ? 0 : vid_u[f_i*pix_c + ((fcy < ch) ? fcy : (ch - 1))*cw + ((fcx < cw) ? fcx : (cw - 1))];
                        pv = expected_format[1:0] == 0 ? 0 : vid_v[f_i*pix_c + ((fcy < ch) ? fcy : (ch - 1))*cw + ((fcx < cw) ? fcx : (cw - 1))];
                        s_axis_video_tvalid <= 1'b1;
                        s_axis_video_tdata  <= EXTENDED ?
                            {16'd0, 4'd0, pv, 4'd0, pu, 4'd0, py} :
                            {34'd0, pv[9:0], pu[9:0], py[9:0]};
                        s_axis_video_tuser  <= (ctu_i == 0 && p_i == 0);
                        s_axis_video_tlast  <= (p_i == 4095);
                        @(posedge clk);
                        while (!s_axis_video_tready) @(posedge clk);
                    end
                    s_axis_video_tvalid <= 1'b0;
                    s_axis_video_tuser  <= 1'b0;
                    s_axis_video_tlast  <= 1'b0;
                    repeat (64) @(posedge clk);
                    `ifdef FULL_FRAME
                    if ((ctu_i+1) % ctus_x == 0) begin
                        $display("Completed input CTU row %0d/%0d at %0t",(ctu_i+1)/ctus_x,ctus_y,$time);
                        $fflush();
                    end
                    `endif
                end
            end

            // Wait for completion (clear intermediate per-frame IRQs until DONE=1)
            st = 32'd0;
            while ((st & 32'h1) == 32'd0) begin
                while (!irq) @(posedge clk);
                axi_read(12'h004, st);
                if ((st & 32'h1) == 32'd0) begin
                    axi_write(12'h008, 32'h0000_0001);
                    repeat (2) @(posedge clk);
                end
            end
            repeat (16) @(posedge clk);
            capturing_bin = 1'b0;

            // Append Annex B EOS NAL unit (00 00 00 01 48 01) matching tb_b_frame_encoder.v
            $fwrite(fd_bin, "%c%c%c%c%c%c", 8'h00, 8'h00, 8'h00, 8'h01, 8'h48, 8'h01);
            $fflush(fd_bin);
            $fclose(fd_bin);

            if ((st & 32'h1) !== 32'h1 || (st & 32'h2) !== 32'd0)
                $fatal(1, "Seq %0d completion status invalid: 0x%08h", seq_id, st);
            expect_csr(12'h058, 0);
            axi_write(12'h008, 32'h0000_0001); // W1C IRQ
            repeat (4) @(posedge clk);
            if (irq !== 1'b0)
                $fatal(1, "Seq %0d IRQ failed to clear", seq_id);

            $display("  PASS Seq %0d (%0dx%0d, %0df): stream_bytes=%0d (+6 EOS = %0d)",
                     seq_id, w, h, frames, seq_bytes, seq_bytes + 6);
        end
    endtask

    reg [31:0] rdata, csr28_rst;

    // Change the runtime format on one live wrapper. Use the same lossily
    // coded ramp as the standalone depth tests, including picture hashes.
    // Exercise illegal STARTs with a valid resolution, crop and layout so
    // the format byte is the only possible rejection source.
    reg rejecting_format = 0;
    reg matrix_active = 0;
    reg [7:0] format_order [0:163];
    integer matrix_size;
    integer entry, accepted_samples = 0, frame_starts = 0, ctu_ends = 0;
    always @(posedge clk) begin
        if (rejecting_format && (s_axis_video_tready || m_axis_bitstream_tvalid ||
            m_axi_mem_awvalid || m_axi_mem_arvalid || m_axi_mem_wvalid || irq))
            $fatal(1,"I/O on invalid START");
        if (matrix_active) begin
            if (!rst_n) $fatal(1,"Reset inside format matrix");
            if (s_axis_video_tready && s_axis_video_tvalid) begin
                accepted_samples <= accepted_samples+1;
                if (s_axis_video_tuser) frame_starts <= frame_starts+1;
                if (s_axis_video_tlast) ctu_ends <= ctu_ends+1;
            end
        end
    end

    task check_invalid_formats;
        integer code, rejected;
        reg [1:0] faults;
        begin
            axi_write(12'h04c,32'h0040_0040);
            axi_write(12'h02c,0);
            axi_write(12'h044,0);
            axi_write(12'h040,0);
            rejected=0;
            rejecting_format=1;
            for (code=0;code<256;code=code+1) begin
                faults[0]=code[3:2]==3;
                faults[1]=(code[7:6]!=0 && (code[3] || code[1:0]==2)) ||
                          (code[5] && code[1:0]!=3);
                axi_write(12'h050,code);
                expect_csr(12'h050,code);
                if (|faults) begin
                    axi_write(12'h000,5);
                    expect_csr(12'h004,4);
                    expect_csr(12'h048,1);
                    expect_csr(12'h058,{30'd0,faults});
                    axi_write(12'h058,{30'd0,faults});
                    expect_csr(12'h058,0);
                    rejected=rejected+1;
                end
            end
            rejecting_format=0;
            if (rejected!=178) $fatal(1,"wrong reject count");
            $display("PASS AXI rejected %0d invalid format bytes",rejected);
            axi_write(12'h050,5);
        end
    endtask

    task run_depth(input integer seq, input [7:0] fmt);
        reg [8*64-1:0] y_path, u_path, v_path, bin_path;
        begin
            expected_format = {24'd0, fmt};
            axi_write(12'h050, expected_format);
            expect_csr(12'h050, expected_format);
            $sformat(y_path, "seq%0d/in_y.hex", seq);
            $sformat(u_path, "seq%0d/in_u.hex", seq);
            $sformat(v_path, "seq%0d/in_v.hex", seq);
            $sformat(bin_path, "seq%0d/out.bin", seq);
            run_sequence(seq, 64, 64, 1, 22, csr28_rst | 4, 0, 0, 0,
                         y_path, u_path, v_path, bin_path);
        end
    endtask

    `ifdef FULL_FRAME
    task run_full_frame;
        integer width, height, ctus;
        begin
            width = $test$plusargs("SMALL_FRAME") ? 136 : MAX_W;
            height = $test$plusargs("SMALL_FRAME") ? 136 : MAX_H;
            ctus = ((width+63)/64) * ((height+63)/64);
            if ($test$plusargs("FULL_444")) begin
                if (!EXTENDED) $fatal(1,"12-bit 4:4:4 requires v2");
                expected_format = 11;
                axi_write(12'h050, expected_format);
            end
            expect_csr(12'h050, EXTENDED ? expected_format : 0);
            matrix_active=1;
            run_sequence(1, width, height, 1, 22, csr28_rst | 32'h24, 0, 2, 0,
                         "in_y.hex", "in_u.hex", "in_v.hex", "out.bin");
            expect_csr(12'h048, 0);
            if (accepted_samples != ctus*4096 || frame_starts!=1 || ctu_ends!=ctus)
                $fatal(1,"Incorrect full-frame input handshakes");
            $display("FRAME fmt=%02x width=%0d height=%0d samples=%0d ends=%0d starts=%0d",
                     expected_format[7:0],width,height,accepted_samples,ctu_ends,frame_starts);
        end
    endtask
    `endif

    initial begin
        rst_n = 0;
        repeat (10) @(posedge clk);
        rst_n = 1;
        repeat (5) @(posedge clk);

        axi_read(12'h028, csr28_rst);
        $display("[INIT] CSR 0x28 reset value = 0x%08h", csr28_rst);

        $display("[TEST 1] CSR 0x20 RO Capability & CSR 0x4C Default/RW");
        axi_read(12'h020, rdata);
        if (rdata !== 32'h0780_0438) $fatal(1, "CSR 0x20 expected 0x07800438, got 0x%08h", rdata);
        axi_write(12'h020, 32'h0100_0100);
        axi_read(12'h020, rdata);
        if (rdata !== 32'h0780_0438) $fatal(1, "CSR 0x20 was writable! got 0x%08h", rdata);

        axi_read(12'h04C, rdata);
        if (rdata !== 32'h0780_0438) $fatal(1, "CSR 0x4C default expected 0x07800438, got 0x%08h", rdata);
        check_format_regs();
        axi_write(12'h04C, 32'h0200_0100);
        axi_read(12'h04C, rdata);
        if (rdata !== 32'h0200_0100) $fatal(1, "CSR 0x4C RW mismatch: got 0x%08h", rdata);
        $display("  PASS 0x20 RO=0x07800438 & 0x4C RW=0x02000100");

        $display("[TEST 2] Invalid Config Rejections (5 cases)");
        check_invalid(16'd1928, 16'd1080, 12'd0,   12'd0, 32'h0000_0000, "width_gt_max_1928");
        check_invalid(16'd132,  16'd128,  12'd0,   12'd0, 32'h0000_0000, "width_not_mult8_132");
        check_invalid(16'd128,  16'd8,    12'd0,   12'd0, 32'h0000_0000, "height_lt_min_8");
        check_invalid(16'd128,  16'd128,  12'd128, 12'd0, 32'h0000_0000, "crop_r_ge_width");
        check_invalid(16'd256,  16'd256,  12'd0,   12'd0, 32'h0001_0000, "tile_cols_2_at_256");

        `ifdef FULL_FRAME
        run_full_frame();
        $finish;
        `else
        if ($test$plusargs("FORMAT_REJECT")) begin
            if (!EXTENDED) $fatal(1,"Format validation requires v2");
            check_invalid_formats();
            $finish;
        end else if ($test$plusargs("FORMAT_MATRIX")) begin
            if (!EXTENDED) $fatal(1,"Format switching requires v2");
            check_invalid_formats();
            matrix_size=$test$plusargs("SCC_MATRIX") ? 78 : 164;
            $readmemh("formats.hex",format_order,0,matrix_size-1);
            matrix_active=1;
            for (entry=0;entry<matrix_size;entry=entry+1) begin
                run_depth(entry+1,format_order[entry]);
                if (accepted_samples != (entry+1)*4096 || frame_starts!=entry+1 || ctu_ends!=entry+1)
                    $fatal(1,"Sequence %0d input framing",entry+1);
                expect_csr(12'h048,0);
                $display("FORMAT seq=%0d code=%02x samples=4096",entry+1,format_order[entry]);
                $fflush();
            end
            expect_csr(12'h050,5);
            $display("PASS AXI format matrix without reset");
            $finish;
        end else if ($test$plusargs("CHROMA_SWITCH")) begin
            if (!EXTENDED) $fatal(1, "Runtime chroma requires the extended wrapper");
            run_depth(1, 8'h0b);
            run_depth(2, 8'h02);
            run_depth(3, 8'h07);
            run_depth(4, 8'h0a);
            run_depth(5, 8'h03);
            run_depth(6, 8'h06);
            run_depth(7, 8'h05);
            $display("PASS AXI runtime chroma and depth without reset");
            $finish;
        end else if ($test$plusargs("MONO_SWITCH")) begin
            if (!EXTENDED) $fatal(1, "Monochrome requires the extended wrapper");
            run_depth(1, 8'h08);
            run_depth(2, 8'h05);
            run_depth(3, 8'h00);
            run_depth(4, 8'h04);
            run_depth(5, 8'h05);
            $display("PASS AXI runtime monochrome and 4:2:0 without reset");
            $finish;
        end else if ($test$plusargs("DEPTH_SWITCH")) begin
            if (!EXTENDED) $fatal(1, "Runtime depth requires the extended wrapper");
            run_depth(1, 8'h09);
            run_depth(2, 8'h01);
            run_depth(3, 8'h05);
            $display("PASS AXI runtime depth 12 -> 8 -> 10 without reset");
            $finish;
        end else begin
            $display("[TEST 3] 4 Back-to-Back No-Reset Multi-Resolution Encodes");
            run_sequence(1, 16'd512, 16'd256, 16'd1, 6'd22, csr28_rst | 32'h0000_0024, 32'h0000_0000, 4'h0, 32'h0101_0000,
                         "seq1/in_y.hex", "seq1/in_u.hex", "seq1/in_v.hex", "seq1/out.bin");
            run_sequence(2, 16'd128, 16'd128, 16'd3, 6'd27, csr28_rst,                 32'h0000_0000, 4'h0, 32'h0000_0000,
                         "seq2/in_y.hex", "seq2/in_u.hex", "seq2/in_v.hex", "seq2/out.bin");
            run_sequence(3, 16'd64,  16'd192, 16'd1, 6'd22, csr28_rst | 32'h0000_0024, 32'h0000_0000, 4'h8, 32'h0000_0000,
                         "seq3/in_y.hex", "seq3/in_u.hex", "seq3/in_v.hex", "seq3/out.bin");
            run_sequence(4, 16'd136, 16'd136, 16'd3, 6'd27, csr28_rst | 32'h0000_0004, 32'h0004_0004, 4'h0, 32'h0000_0000,
                         "seq4/in_y.hex", "seq4/in_u.hex", "seq4/in_v.hex", "seq4/out.bin");

            $display("[SUCCESS] ALL RUNTIME RESOLUTION AXI TESTS PASSED!");
            $finish;
        end
        `endif
    end

    initial begin
        #2000000000;
        $fatal(1, "ERROR: tb_runtime_resolution_axi timeout reached!");
    end

endmodule
