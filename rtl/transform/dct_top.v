//=============================================================================
// dct_top.v
// HEVC 2D Transform Engine (Row-Serial Architecture)
//
// Mapped from HM source:
//   TLibCommon/TComTrQuant.cpp  xTrMxN() / xITrMxN()
//   TLibCommon/TComRom.cpp      g_aiT4, g_aiT8, g_aiT16, g_aiT32
//
// Architecture:
//   Replaces the legacy fully-unrolled 2D parallel transform (~57,411 mults)
//   with an area-efficient row-serial architecture (~949 mults):
//     - 1x transform_1d_core (DCT-II 4/8/16/32-pt & DST-VII 4-pt)
//     - 1x transpose_ram_32x32 (Dual-Port row-write / col-read buffer)
//     - Pipelined FSM controller (Pass 1 row transform -> Transpose RAM ->
//       Pass 2 col transform -> Output register array)
//
// Latency:
//   - 4x4:   2N+6 = 14 cycles
//   - 8x8:   2N+6 = 22 cycles
//   - 16x16: 2N+6 = 38 cycles
//   - 32x32: 2N+6 = 70 cycles
//   (Far faster than downstream serialization/quantization budget of N^2 cycles)
//
// Pin & Interface Compatibility:
//   - in_data [16383:0]: 32x32 signed 16-bit coefficients (row-major)
//   - out_data [16383:0]: 32x32 signed 16-bit coefficients (row-major)
//   - in_valid / in_ready handshake
//   - out_valid / out_ready handshake
//   - out_tu_size_log2, out_fwd_inv_n passthrough
//=============================================================================

`timescale 1ns / 1ps
`include "parameter_pkg.vh"

module dct_top #(
    parameter STREAM_IO = 0,
    parameter FOLD_TRANSPOSE = 0
) (
    input  wire         clk,
    input  wire         rst_n,

    // Control — from tu_info_if
    input  wire [1:0]   depth_code,
    input  wire         fwd_inv_n,          // 1=forward, 0=inverse
    input  wire [2:0]   tu_size_log2,       // 2=4x4, 3=8x8, 4=16x16, 5=32x32
    input  wire         is_dst7,
    input  wire         tq_bypass,
    input  wire [1:0]   rdpcm_mode,        // streamed bypass and inverse skip
    input  wire         is_ts,              // X/Z-safe 4x4 Transform Skip bypass

    // Input — max 32x32, smaller TUs packed in top-left (legacy STREAM_IO==0)
    // Matches TU_INFO_BUS: data arrives row-major
    input  wire         in_valid,
    output wire         in_ready,
    input  wire [16383:0] in_data,

    // Output — max 32x32, smaller TUs valid in [0:N-1][0:N-1] (legacy STREAM_IO==0)
    output wire         out_valid,
    input  wire         out_ready,
    output wire [16383:0] out_data,

    // Passthrough size info for downstream quant_unit (driven combinationally)
    output wire [2:0]   out_tu_size_log2,
    output wire         out_fwd_inv_n,
    output wire         fwd_in_done,

    // STREAM_IO == 1 BRAM streaming interface (1-cycle synchronous read latency)
    output wire [9:0]   stream_in_addr0,
    output wire [9:0]   stream_in_addr1,
    output wire         stream_in_fwd_sel,
    input  wire signed [15:0] stream_in_data0,
    input  wire signed [15:0] stream_in_data1,
    input  wire         stream_out_rd_en0,
    input  wire         stream_out_rd_en1,
    input  wire [9:0]   stream_out_rd_addr0,
    input  wire [9:0]   stream_out_rd_addr1,
    output wire signed [15:0] stream_out_rd_data0,
    output wire signed [15:0] stream_out_rd_data1
);

    //-------------------------------------------------------------------------
    // FSM States
    //-------------------------------------------------------------------------
    localparam S_IDLE       = 3'd0;
    localparam S_ROW_FEED   = 3'd1; // Stream vectors into 1D core (Pass 1)
    localparam S_ROW_WAIT   = 3'd2; // Wait for last 1D core output of Pass 1
    localparam S_ROW_DONE   = 3'd3; // Request col 0 from RAM
    localparam S_COL_PREP   = 3'd4; // Wait for col 0 from RAM
    localparam S_COL_FEED   = 3'd5; // Stream columns from RAM into 1D core (Pass 2)
    localparam S_COL_WAIT   = 3'd6; // Wait for last 1D core output of Pass 2
    localparam S_DONE       = 3'd7; // Assert out_valid and hold output

    reg [2:0] state;

    // Latched control registers
    reg        latched_fwd_inv_n;
    reg [2:0]  latched_tu_size_log2;
    reg        latched_is_dst7;
    reg        ts_fwd_in_done_r;
    wire lossless = tq_bypass === 1'b1;
    wire       eff_is_ts = (is_ts === 1'b1) && (tu_size_log2 == 3'd2);
    wire [5:0] tu_size = (6'd1 << latched_tu_size_log2); // 4, 8, 16, or 32

    reg [1:0] latched_depth;
    always @(posedge clk)
        if (in_valid && in_ready) latched_depth <= depth_code;

    // HEVC transform skip uses 15 - BitDepth - log2(4).
    function automatic signed [15:0] skip_4x4;
        input signed [15:0] sample;
        input forward;
        input [1:0] code;
        reg [2:0] shift;
        reg signed [20:0] scaled;
        begin
            case (code)
                0: shift = 5;
                2: shift = 1;
                default: shift = 3;
            endcase
            scaled = {{5{sample[15]}}, sample};
            if (forward) scaled = scaled <<< shift;
            else scaled = (scaled + (21'sd1 <<< (shift-1))) >>> shift;
            if (scaled > 32767) skip_4x4 = 16'sh7fff;
            else if (scaled < -32768) skip_4x4 = 16'sh8000;
            else skip_4x4 = scaled[15:0];
        end
    endfunction

    // Handshake and sideband assignments
    assign in_ready         = (state == S_IDLE);
    assign out_valid        = (state == S_DONE);
    assign out_tu_size_log2 = latched_tu_size_log2;
    assign out_fwd_inv_n    = latched_fwd_inv_n;

    // Counters for streaming passes
    reg [5:0] feed_cnt;
    reg [5:0] wr_cnt;
    reg [5:0] out_cnt;

    //-------------------------------------------------------------------------
    // 1D Transform Core Connections
    //-------------------------------------------------------------------------
    reg         core_fwd_inv_n;
    reg  [2:0]  core_tu_size_log2;
    reg         core_is_second_pass;
    reg         core_in_valid;
    wire        core_in_ready;
    reg  [511:0] core_in_vec;
    wire        core_out_valid;
    wire        core_out_ready;
    wire [511:0] core_out_vec;

    transform_1d_core u_1d_core (
        .depth_code     (latched_depth),
        .clk            (clk),
        .rst_n          (rst_n),
        .fwd_inv_n      (core_fwd_inv_n),
        .tu_size_log2   (core_tu_size_log2),
        .is_dst7        (latched_is_dst7),
        .is_second_pass (core_is_second_pass),
        .in_valid       (core_in_valid),
        .in_ready       (core_in_ready),
        .in_vec         (core_in_vec),
        .out_valid      (core_out_valid),
        .out_ready      (core_out_ready),
        .out_vec        (core_out_vec)
    );

    //-------------------------------------------------------------------------
    // Transpose RAM Buffer (32x32 x 16-bit)
    //-------------------------------------------------------------------------
    reg         ram_wr_en;
    reg  [4:0]  ram_wr_row;
    reg  [511:0] ram_wr_vec;
    reg  [4:0]  ram_rd_col;
    wire [511:0] ram_rd_vec;

    wire ram_busy;
    transpose_ram_32x32 #(.FOLD_WRITE(FOLD_TRANSPOSE && STREAM_IO)) u_transpose_ram (
        .rst_n       (rst_n),
        .tu_size_log2(latched_tu_size_log2),
        .busy        (ram_busy),
        .clk    (clk),
        .wr_en  (ram_wr_en),
        .wr_row (ram_wr_row),
        .wr_vec (ram_wr_vec),
        .rd_col (ram_rd_col),
        .rd_vec (ram_rd_vec)
    );

    // Helper functions / variables
    integer r, c, k;

    generate
    if (STREAM_IO == 0) begin : gen_legacy_io
        // Legacy 16,384-bit parallel I/O mode (unit testbenches)
        reg signed [15:0] out_data_reg [0:31][0:31];

`ifndef SYNTHESIS
        integer init_r, init_c;
        initial begin
            for (init_r = 0; init_r < 32; init_r = init_r + 1)
                for (init_c = 0; init_c < 32; init_c = init_c + 1)
                    out_data_reg[init_r][init_c] = 16'sd0;
        end
`endif

        genvar gi, gj;
        for (gi = 0; gi < 32; gi = gi + 1) begin : gen_out_row
            for (gj = 0; gj < 32; gj = gj + 1) begin : gen_out_col
                assign out_data[(gi*32+gj)*16 +: 16] = out_data_reg[gi][gj];
            end
        end

        assign core_out_ready      = 1'b1;
        assign fwd_in_done         = ts_fwd_in_done_r || ((state == S_ROW_FEED) && latched_fwd_inv_n && core_in_valid && core_in_ready && (feed_cnt == tu_size - 6'd1));
        assign stream_in_addr0     = 10'd0;
        assign stream_in_addr1     = 10'd0;
        assign stream_in_fwd_sel   = 1'b0;
        assign stream_out_rd_data0 = 16'sd0;
        assign stream_out_rd_data1 = 16'sd0;

        reg [511:0] pass1_vec;
        always @(*) begin
            pass1_vec = 512'd0;
            for (c = 0; c < 32; c = c + 1) begin
                if (c < tu_size) begin
                    if (latched_fwd_inv_n) begin
                        pass1_vec[c*16 +: 16] = in_data[(feed_cnt[4:0]*32 + c)*16 +: 16];
                    end else begin
                        pass1_vec[c*16 +: 16] = in_data[(c*32 + feed_cnt[4:0])*16 +: 16];
                    end
                end
            end
        end

        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                state                <= S_IDLE;
                latched_fwd_inv_n    <= 1'b1;
                latched_tu_size_log2 <= 3'd2;
                latched_is_dst7      <= 1'b0;
                ts_fwd_in_done_r     <= 1'b0;
                feed_cnt             <= 6'd0;
                wr_cnt               <= 6'd0;
                out_cnt              <= 6'd0;
                core_in_valid        <= 1'b0;
                core_in_vec          <= 512'd0;
                core_fwd_inv_n       <= 1'b1;
                core_tu_size_log2    <= 3'd2;
                core_is_second_pass  <= 1'b0;
                ram_wr_en            <= 1'b0;
                ram_wr_row           <= 5'd0;
                ram_wr_vec           <= 512'd0;
                ram_rd_col           <= 5'd0;
            end else begin
                ram_wr_en        <= 1'b0;
                ts_fwd_in_done_r <= 1'b0;

                case (state)
                    S_IDLE: begin
                        core_in_valid <= 1'b0;
                        if (in_valid && in_ready) begin
                            latched_fwd_inv_n    <= fwd_inv_n;
                            latched_tu_size_log2 <= tu_size_log2;
                            latched_is_dst7      <= (is_dst7 === 1'b1);
                            feed_cnt             <= 6'd0;
                            wr_cnt               <= 6'd0;
                            out_cnt              <= 6'd0;
                            if (lossless) begin
                                ts_fwd_in_done_r <= fwd_inv_n;
                                for (r=0;r<32;r=r+1)
                                    for (c=0;c<32;c=c+1)
                                        out_data_reg[r][c]<=in_data[(r*32+c)*16 +: 16];
                                state<=S_DONE;
                            end else if (eff_is_ts) begin : ts_bypass_blk
                                reg signed [15:0] ts_in_s;
                                ts_fwd_in_done_r <= fwd_inv_n;
                                for (r = 0; r < 4; r = r + 1) begin
                                    for (c = 0; c < 4; c = c + 1) begin
                                        ts_in_s  = $signed(in_data[(r*32 + c)*16 +: 16]);
                                        out_data_reg[r][c] <= skip_4x4(ts_in_s, fwd_inv_n, depth_code);
                                    end
                                end
                                state <= S_DONE;
                            end else begin
                                state <= S_ROW_FEED;
                            end
                        end
                    end

                    S_ROW_FEED: begin
                        core_fwd_inv_n      <= latched_fwd_inv_n;
                        core_tu_size_log2   <= latched_tu_size_log2;
                        core_is_second_pass <= 1'b0;

                        if (!core_in_valid) begin
                            core_in_valid <= 1'b1;
                            core_in_vec   <= pass1_vec;
                        end else if (core_in_ready) begin
                            core_in_valid <= 1'b0;
                            if (feed_cnt == tu_size - 6'd1) begin
                                state <= S_ROW_WAIT;
                            end else begin
                                feed_cnt <= feed_cnt + 6'd1;
                            end
                        end

                        if (core_out_valid) begin
                            ram_wr_en  <= 1'b1;
                            ram_wr_row <= wr_cnt[4:0];
                            ram_wr_vec <= core_out_vec;
                            wr_cnt     <= wr_cnt + 6'd1;
                        end
                    end

                    S_ROW_WAIT: begin
                        if (core_out_valid) begin
                            ram_wr_en  <= 1'b1;
                            ram_wr_row <= wr_cnt[4:0];
                            ram_wr_vec <= core_out_vec;
                            wr_cnt     <= wr_cnt + 6'd1;

                            if (wr_cnt == tu_size - 6'd1) begin
                                state <= S_ROW_DONE;
                            end
                        end
                    end

                    S_ROW_DONE: begin
                        ram_rd_col <= 5'd0;
                        state      <= S_COL_PREP;
                    end

                    S_COL_PREP: begin
                        feed_cnt   <= 6'd0;
                        out_cnt    <= 6'd0;
                        state      <= S_COL_FEED;
                    end

                    S_COL_FEED: begin
                        core_fwd_inv_n      <= latched_fwd_inv_n;
                        core_tu_size_log2   <= latched_tu_size_log2;
                        core_is_second_pass <= 1'b1;

                        if (!core_in_valid) begin
                            core_in_valid <= 1'b1;
                            core_in_vec   <= ram_rd_vec;
                            if (feed_cnt < tu_size - 6'd1) begin
                                ram_rd_col <= feed_cnt[4:0] + 5'd1;
                            end
                        end else if (core_in_ready) begin
                            core_in_valid <= 1'b0;
                            if (feed_cnt == tu_size - 6'd1) begin
                                state <= S_COL_WAIT;
                            end else begin
                                feed_cnt <= feed_cnt + 6'd1;
                            end
                        end

                        if (core_out_valid) begin
                            for (k = 0; k < 32; k = k + 1) begin
                                if (k < tu_size) begin
                                    if (latched_fwd_inv_n)
                                        out_data_reg[k][out_cnt[4:0]] <= core_out_vec[k*16 +: 16];
                                    else
                                        out_data_reg[out_cnt[4:0]][k] <= core_out_vec[k*16 +: 16];
                                end
                            end
                            out_cnt <= out_cnt + 6'd1;
                        end
                    end

                    S_COL_WAIT: begin
                        core_in_valid <= 1'b0;
                        if (core_out_valid) begin
                            for (k = 0; k < 32; k = k + 1) begin
                                if (k < tu_size) begin
                                    if (latched_fwd_inv_n)
                                        out_data_reg[k][out_cnt[4:0]] <= core_out_vec[k*16 +: 16];
                                    else
                                        out_data_reg[out_cnt[4:0]][k] <= core_out_vec[k*16 +: 16];
                                end
                            end
                            out_cnt <= out_cnt + 6'd1;

                            if (out_cnt == tu_size - 6'd1) begin
                                state <= S_DONE;
                            end
                        end
                    end

                    S_DONE: begin
                        if (out_ready) begin
                            state <= S_IDLE;
                        end
                    end

                    default: state <= S_IDLE;
                endcase
            end
        end
    end else begin : gen_stream_io
        // Streaming 2-sample/cycle BRAM I/O mode (1x RAMB18E2 output buffer)
        assign out_data    = 16384'd0;
        assign fwd_in_done = ts_fwd_in_done_r;

        reg [9:0] st_in_addr0, st_in_addr1;
        reg       st_in_fwd_sel;
        assign stream_in_addr0   = st_in_addr0;
        assign stream_in_addr1   = st_in_addr1;
        assign stream_in_fwd_sel = st_in_fwd_sel;

        // 4x4 Transform Skip streaming read/write state
        reg       ts_mode_r;
        reg [1:0] rdpcm_r;
        reg       ts_rd_active;
        reg [8:0] ts_rd_cnt;
        reg bypass_r;
        wire [8:0] pair_last = latched_tu_size_log2==2 ? 7 :
            latched_tu_size_log2==3 ? 31 : latched_tu_size_log2==4 ? 127 : 511;
        function automatic [9:0] pair_addr(input [8:0] idx, input [2:0] lg);
            case(lg)
                2: pair_addr={3'd0,idx[2:1],3'd0,idx[0],1'b0};
                3: pair_addr={2'd0,idx[4:2],2'd0,idx[1:0],1'b0};
                4: pair_addr={1'b0,idx[6:3],1'b0,idx[2:0],1'b0};
                default: pair_addr={idx,1'b0};
            endcase
        endfunction
        reg       ts_pipe_v;
        reg [8:0] ts_wr_idx;

        // Pass 1 2-sample/cycle row/col loader into 512-bit row_buf
        reg         ld_active;
        reg         ld_pipe_v;
        reg         ld_ready;
        reg [4:0]   ld_row;
        reg [3:0]   ld_pair;
        reg [3:0]   ld_wr_pair;
        reg [511:0] ld_buf;

        // Pass 2 2-sample/cycle output drainer into out_buf_ram
        reg         drain_active;
        reg [3:0]   drain_pair;
        reg [4:0]   drain_col;
        reg [511:0] drain_vec;

        wire [4:0] tu_half_m1 = tu_size[5:1] - 5'd1; // 1, 3, 7, 15
        wire       st_is_pass2 = (state == S_COL_FEED) || (state == S_COL_WAIT);
        // A registered row request reserves the bank until its final four samples land.
        wire row_ready = !FOLD_TRANSPOSE || (!ram_wr_en && !ram_busy);
        assign core_out_ready = st_is_pass2 ? !drain_active : row_ready;

        // Single 1024x16 True Dual-Port Block RAM (1x RAMB18E2)
        (* ram_style = "block" *) reg signed [15:0] out_buf_ram [0:1023];
        reg signed [15:0] st_out_rd_data0, st_out_rd_data1;
        assign stream_out_rd_data0 = st_out_rd_data0;
        assign stream_out_rd_data1 = st_out_rd_data1;

`ifndef SYNTHESIS
        integer init_idx;
        initial begin
            for (init_idx = 0; init_idx < 1024; init_idx = init_idx + 1)
                out_buf_ram[init_idx] = 16'sd0;
        end
`endif

        wire signed [15:0] ts_calc0 = skip_4x4(stream_in_data0, latched_fwd_inv_n, latched_depth);
        wire signed [15:0] ts_calc1 = skip_4x4(stream_in_data1, latched_fwd_inv_n, latched_depth);

        wire [4:0] dr_p0 = {drain_pair, 1'b0};
        wire [4:0] dr_p1 = {drain_pair, 1'b1};
        wire       out_wr_en    = (ts_mode_r && ts_pipe_v) || drain_active;
        wire [9:0] out_wr_addr0 = ts_mode_r ? (pair_addr(ts_wr_idx,latched_tu_size_log2) | 10'd0)
                                            : (latched_fwd_inv_n ? {dr_p0, drain_col} : {drain_col, dr_p0});
        wire [9:0] out_wr_addr1 = ts_mode_r ? (pair_addr(ts_wr_idx,latched_tu_size_log2) | 10'd1)
                                            : (latched_fwd_inv_n ? {dr_p1, drain_col} : {drain_col, dr_p1});
        wire signed [15:0] plain0 = bypass_r ? stream_in_data0 : ts_calc0;
        wire signed [15:0] plain1 = bypass_r ? stream_in_data1 : ts_calc1;
        wire signed [15:0] residual0, residual1;
        rdpcm_pair u_residual (
            .clk(clk), .valid(ts_mode_r && ts_pipe_v && |rdpcm_r),
            .inverse(!latched_fwd_inv_n), .vertical(rdpcm_r[1]),
            .x(out_wr_addr0[4:0]), .y(out_wr_addr0[9:5]),
            .a(plain0), .b(plain1), .p(residual0), .q(residual1)
        );
        wire signed [15:0] out_wr_data0 = ts_mode_r ? (|rdpcm_r ? residual0 : plain0) :
                                           $signed(drain_vec[dr_p0*16 +: 16]);
        wire signed [15:0] out_wr_data1 = ts_mode_r ? (|rdpcm_r ? residual1 : plain1) :
                                           $signed(drain_vec[dr_p1*16 +: 16]);

        always @(posedge clk) begin
            if (out_wr_en) out_buf_ram[out_wr_addr0] <= out_wr_data0;
            else if (stream_out_rd_en0) st_out_rd_data0 <= out_buf_ram[stream_out_rd_addr0];
        end
        always @(posedge clk) begin
            if (out_wr_en) out_buf_ram[out_wr_addr1] <= out_wr_data1;
            else if (stream_out_rd_en1) st_out_rd_data1 <= out_buf_ram[stream_out_rd_addr1];
        end

        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                state                <= S_IDLE;
                latched_fwd_inv_n    <= 1'b1;
                latched_tu_size_log2 <= 3'd2;
                latched_is_dst7      <= 1'b0;
                ts_fwd_in_done_r     <= 1'b0;
                feed_cnt             <= 6'd0;
                wr_cnt               <= 6'd0;
                out_cnt              <= 6'd0;
                core_in_valid        <= 1'b0;
                core_in_vec          <= 512'd0;
                core_fwd_inv_n       <= 1'b1;
                core_tu_size_log2    <= 3'd2;
                core_is_second_pass  <= 1'b0;
                ram_wr_en            <= 1'b0;
                ram_wr_row           <= 5'd0;
                ram_wr_vec           <= 512'd0;
                ram_rd_col           <= 5'd0;
                st_in_addr0          <= 10'd0;
                st_in_addr1          <= 10'd0;
                st_in_fwd_sel        <= 1'b0;
                ts_mode_r            <= 1'b0;
                ts_rd_active         <= 1'b0;
                ts_rd_cnt            <= 3'd0;
                ts_pipe_v            <= 1'b0;
                ts_wr_idx            <= 3'd0;
                ld_active            <= 1'b0;
                ld_pipe_v            <= 1'b0;
                ld_ready             <= 1'b0;
                ld_row               <= 5'd0;
                ld_pair              <= 4'd0;
                ld_wr_pair           <= 4'd0;
                ld_buf               <= 512'd0;
                drain_active         <= 1'b0;
                drain_pair           <= 4'd0;
                drain_col            <= 5'd0;
                drain_vec            <= 512'd0;
            end else begin
                ram_wr_en        <= 1'b0;
                ts_fwd_in_done_r <= 1'b0;

                // Pipeline capture for Pass 1 2-sample/cycle BRAM reads
                ld_pipe_v <= ld_active;
                if (ld_active) begin : ld_rd_issue
                    reg [3:0] nxt_p;
                    ld_wr_pair <= ld_pair;
                    if (ld_pair == tu_half_m1[3:0]) begin
                        ld_active <= 1'b0;
                        if (latched_fwd_inv_n && ({1'b0, ld_row} == tu_size - 6'd1)) begin
                            ts_fwd_in_done_r <= 1'b1;
                        end
                    end else begin
                        nxt_p   = ld_pair + 4'd1;
                        ld_pair <= nxt_p;
                        st_in_addr0 <= latched_fwd_inv_n ? {ld_row, nxt_p, 1'b0} : {nxt_p, 1'b0, ld_row};
                        st_in_addr1 <= latched_fwd_inv_n ? {ld_row, nxt_p, 1'b1} : {nxt_p, 1'b1, ld_row};
                    end
                end
                if (ld_pipe_v) begin
                    ld_buf[{ld_wr_pair, 1'b0}*16 +: 16] <= stream_in_data0;
                    ld_buf[{ld_wr_pair, 1'b1}*16 +: 16] <= stream_in_data1;
                    if (ld_wr_pair == tu_half_m1[3:0]) begin
                        ld_ready <= 1'b1;
                    end
                end

                case (state)
                    S_IDLE: begin
                        core_in_valid <= 1'b0;
                        ts_mode_r     <= 1'b0;
                        ts_rd_active  <= 1'b0;
                        ts_pipe_v     <= 1'b0;
                        ld_active     <= 1'b0;
                        ld_pipe_v     <= 1'b0;
                        ld_ready      <= 1'b0;
                        drain_active  <= 1'b0;
                        if (in_valid && in_ready) begin
                            latched_fwd_inv_n    <= fwd_inv_n;
                            latched_tu_size_log2 <= tu_size_log2;
                            latched_is_dst7      <= (is_dst7 === 1'b1);
                            feed_cnt             <= 6'd0;
                            wr_cnt               <= 6'd0;
                            out_cnt              <= 6'd0;
                            st_in_fwd_sel        <= fwd_inv_n;
                            bypass_r<=lossless;
                            // Forward lossy TS has its own closed-loop quantizer.
                            case (rdpcm_mode)
                                1,2: rdpcm_r <= (lossless || !fwd_inv_n) ? rdpcm_mode : 2'd0;
                                default: rdpcm_r <= 0;
                            endcase
                            if (eff_is_ts || lossless) begin
                                ts_mode_r    <= 1'b1;
                                ts_rd_active <= 1'b1;
                                ts_rd_cnt    <= 3'd0;
                                ts_pipe_v    <= 1'b0;
                                st_in_addr0  <= 10'd0;
                                st_in_addr1  <= 10'd1;
                                state        <= S_ROW_WAIT; // repurposed for TS stream
                            end else begin
                                ts_mode_r   <= 1'b0;
                                ld_active   <= 1'b1;
                                ld_ready    <= 1'b0;
                                ld_row      <= 5'd0;
                                ld_pair     <= 4'd0;
                                ld_buf      <= 512'd0;
                                st_in_addr0 <= 10'd0;
                                st_in_addr1 <= fwd_inv_n ? 10'd1 : {5'd1, 5'd0};
                                state       <= S_ROW_FEED;
                            end
                        end
                    end

                    S_ROW_FEED: begin
                        core_fwd_inv_n      <= latched_fwd_inv_n;
                        core_tu_size_log2   <= latched_tu_size_log2;
                        core_is_second_pass <= 1'b0;

                        if (!core_in_valid && ld_ready) begin : push_row_blk
                            reg [4:0] nxt_r;
                            core_in_valid <= 1'b1;
                            core_in_vec   <= ld_buf;
                            ld_ready      <= 1'b0;
                            if ({1'b0, ld_row} < tu_size - 6'd1) begin
                                nxt_r       = ld_row + 5'd1;
                                ld_row      <= nxt_r;
                                ld_pair     <= 4'd0;
                                ld_active   <= 1'b1;
                                ld_buf      <= 512'd0;
                                st_in_addr0 <= latched_fwd_inv_n ? {nxt_r, 5'd0} : {5'd0, nxt_r};
                                st_in_addr1 <= latched_fwd_inv_n ? {nxt_r, 5'd1} : {5'd1, nxt_r};
                            end
                        end else if (core_in_valid && core_in_ready) begin
                            core_in_valid <= 1'b0;
                            if (feed_cnt == tu_size - 6'd1) begin
                                state <= S_ROW_WAIT;
                            end else begin
                                feed_cnt <= feed_cnt + 6'd1;
                            end
                        end

                        if (core_out_valid && core_out_ready) begin
                            ram_wr_en  <= 1'b1;
                            ram_wr_row <= wr_cnt[4:0];
                            ram_wr_vec <= core_out_vec;
                            wr_cnt     <= wr_cnt + 6'd1;
                        end
                    end

                    S_ROW_WAIT: begin
                        if (ts_mode_r) begin
                            ts_pipe_v <= ts_rd_active;
                            if (ts_rd_active) begin : ts_rd_step
                                reg [8:0] nxt_ts;
                                ts_wr_idx <= ts_rd_cnt;
                                if (ts_rd_cnt == pair_last) begin
                                    ts_rd_active     <= 1'b0;
                                    ts_fwd_in_done_r <= latched_fwd_inv_n;
                                end else begin
                                    nxt_ts      = ts_rd_cnt + 3'd1;
                                    ts_rd_cnt   <= nxt_ts;
                                    st_in_addr0 <= (pair_addr(nxt_ts,latched_tu_size_log2) | 10'd0);
                                    st_in_addr1 <= (pair_addr(nxt_ts,latched_tu_size_log2) | 10'd1);
                                end
                            end
                            if (ts_pipe_v && (ts_wr_idx == pair_last)) begin
                                ts_pipe_v <= 1'b0;
                                ts_mode_r <= 1'b0;
                                state     <= S_DONE;
                            end
                        end else if (core_out_valid && core_out_ready) begin
                            ram_wr_en  <= 1'b1;
                            ram_wr_row <= wr_cnt[4:0];
                            ram_wr_vec <= core_out_vec;
                            wr_cnt     <= wr_cnt + 6'd1;

                            if (wr_cnt == tu_size - 6'd1) begin
                                state <= S_ROW_DONE;
                            end
                        end
                    end

                    // The last row writes columns 0..3 on this edge. The first
                    // synchronous read follows in S_COL_PREP. Four columns
                    // drain per clock while pass two consumes at most one,
                    // so its read never reaches an unwritten word.
                    S_ROW_DONE: begin
                        ram_rd_col <= 5'd0;
                        state      <= S_COL_PREP;
                    end

                    S_COL_PREP: begin
                        feed_cnt <= 6'd0;
                        out_cnt  <= 6'd0;
                        state    <= S_COL_FEED;
                    end

                    S_COL_FEED: begin
                        core_fwd_inv_n      <= latched_fwd_inv_n;
                        core_tu_size_log2   <= latched_tu_size_log2;
                        core_is_second_pass <= 1'b1;

                        if (!core_in_valid) begin
                            core_in_valid <= 1'b1;
                            core_in_vec   <= ram_rd_vec;
                            if (feed_cnt < tu_size - 6'd1) begin
                                ram_rd_col <= feed_cnt[4:0] + 5'd1;
                            end
                        end else if (core_in_ready) begin
                            core_in_valid <= 1'b0;
                            if (feed_cnt == tu_size - 6'd1) begin
                                state <= S_COL_WAIT;
                            end else begin
                                feed_cnt <= feed_cnt + 6'd1;
                            end
                        end

                        if (drain_active) begin
                            if (drain_pair == tu_half_m1[3:0]) begin
                                drain_active <= 1'b0;
                            end else begin
                                drain_pair <= drain_pair + 4'd1;
                            end
                        end else if (core_out_valid) begin
                            drain_active <= 1'b1;
                            drain_pair   <= 4'd0;
                            drain_col    <= out_cnt[4:0];
                            drain_vec    <= core_out_vec;
                            out_cnt      <= out_cnt + 6'd1;
                        end
                    end

                    S_COL_WAIT: begin
                        core_in_valid <= 1'b0;
                        if (drain_active) begin
                            if (drain_pair == tu_half_m1[3:0]) begin
                                drain_active <= 1'b0;
                                if (out_cnt == tu_size) begin
                                    state <= S_DONE;
                                end
                            end else begin
                                drain_pair <= drain_pair + 4'd1;
                            end
                        end else if (core_out_valid) begin
                            drain_active <= 1'b1;
                            drain_pair   <= 4'd0;
                            drain_col    <= out_cnt[4:0];
                            drain_vec    <= core_out_vec;
                            out_cnt      <= out_cnt + 6'd1;
                        end
                    end

                    S_DONE: begin
                        if (out_ready) begin
                            state <= S_IDLE;
                        end
                    end

                    default: state <= S_IDLE;
                endcase
            end
        end
    end
    endgenerate

endmodule