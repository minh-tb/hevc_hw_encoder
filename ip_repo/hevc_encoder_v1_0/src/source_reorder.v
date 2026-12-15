`timescale 1ns / 1ps
//=============================================================================
// source_reorder.v
// Source Picture Reordering & External DRAM Staging Engine
//
// Captures incoming CTU-raster YUV 4:2:0 pictures into external DRAM slots
// (sixteen original picture slots following the eight compact reconstruction
// slots, 32 or 64 bits per input beat) and computes per-component frame means
// for weighted prediction. Replays pictures in tile-raster / WPP-compatible
// order using runtime geometry inputs.
//=============================================================================

module source_reorder #(
    parameter WIDTH  = 128,
    parameter HEIGHT = 128,
    parameter EXTENDED_PROFILE_EN = 0
)(
    output wire [(EXTENDED_PROFILE_EN ? 36 : 30)-1:0]  mean,
    input  wire         clk,
    input  wire         rst_n,
    input  wire         start,
    input  wire         enable,
    input  wire         request,
    input  wire         play,
    input  wire [63:0]  xheads,
    input  wire [63:0]  yheads,
    input  wire [15:0]  poc,
    output wire         ready,
    input  wire         in_valid,
    input  wire         out_ready,
    output wire         in_ready,
    output wire         out_valid,
    input  wire [(EXTENDED_PROFILE_EN ? 36 : 30)-1:0]  pixel,
    output wire [(EXTENDED_PROFILE_EN ? 36 : 30)-1:0]  sample,
    output wire         capturing,
    output wire         awvalid,
    output wire         wvalid,
    output wire         bready,
    output wire         arvalid,
    output wire         rready,
    output wire [32:0]  awaddr,
    output wire [32:0]  araddr,
    output reg  [255:0] wdata,
    input  wire         awready,
    input  wire         wready,
    input  wire         bvalid,
    input  wire         arready,
    input  wire         rvalid,
    input  wire [255:0] rdata,
    input  wire [5:0]   active_cols,
    input  wire [5:0]   active_rows,
    input  wire [11:0]  active_total_ctus,
    input  wire [32:0]  active_orig_base
);
    localparam PIXEL_WIDTH = EXTENDED_PROFILE_EN ? 12 : 10;

    localparam COLS   = (WIDTH  + 63) / 64;
    localparam ROWS   = (HEIGHT + 63) / 64;
    localparam INIT_N = COLS * ROWS;
    localparam [32:0] BASE = 33'd24 * WIDTH * HEIGHT;

`ifdef SYNTHESIS
    wire [5:0]  eff_cols       = (active_cols != 6'd0)        ? active_cols       : COLS[5:0];
    wire [5:0]  eff_rows       = (active_rows != 6'd0)        ? active_rows       : ROWS[5:0];
    wire [11:0] eff_total_ctus = (active_total_ctus != 12'd0) ? active_total_ctus : INIT_N[11:0];
    wire [32:0] eff_orig_base  = (active_orig_base != 33'd0)  ? active_orig_base  : BASE;
`else
    wire        ac_k           = (^active_cols === 1'b0)       || (^active_cols === 1'b1);
    wire        ar_k           = (^active_rows === 1'b0)       || (^active_rows === 1'b1);
    wire        at_k           = (^active_total_ctus === 1'b0) || (^active_total_ctus === 1'b1);
    wire        ab_k           = (^active_orig_base === 1'b0)  || (^active_orig_base === 1'b1);
    wire [5:0]  eff_cols       = (ac_k && (active_cols != 6'd0))        ? active_cols       : COLS[5:0];
    wire [5:0]  eff_rows       = (ar_k && (active_rows != 6'd0))        ? active_rows       : ROWS[5:0];
    wire [11:0] eff_total_ctus = (at_k && (active_total_ctus != 12'd0)) ? active_total_ctus : INIT_N[11:0];
    wire [32:0] eff_orig_base  = (ab_k && (active_orig_base != 33'd0))  ? active_orig_base  : BASE;
`endif

    localparam LANE_BITS = EXTENDED_PROFILE_EN ? 64 : 32;
    localparam LAST_LANE = EXTENDED_PROFILE_EN ? 3'd3 : 3'd7;
    localparam BEAT_BITS = EXTENDED_PROFILE_EN ? 10 : 9;
    localparam CTU_SHIFT = BEAT_BITS + 5;
    wire [21:0] eff_beats = {10'd0, eff_total_ctus} << BEAT_BITS;

    localparam [2:0]
        IDLE       = 3'd0,
        FILL       = 3'd1,
        WRITE      = 3'd2,
        RESP       = 3'd3,
        READ       = 3'd4,
        WAIT_R     = 3'd5,
        OUTPUT_PIX = 3'd6,
        DIV_MEAN   = 3'd7;

    reg [2:0]   state, lane;
    reg [15:0]  captured;
    reg [21:0]  beat;
    reg [255:0] pixels;
    reg         aw_sent, w_sent;
    reg [3*PIXEL_WIDTH-1:0]  means [0:15];

    assign mean = means[poc[3:0]];

    reg [34:0]  sum [0:2];
    reg [1:0]   div_ch;
    reg [4:0]   div_cnt;
    reg [23:0]  div_dvd;
    reg [12:0]  div_rem;
    reg [PIXEL_WIDTH-1:0] div_quo;

    wire [34:0] div_round_bias = {12'd0, eff_total_ctus, 11'd0};

    function automatic [23:0] calc_div_init;
        input [34:0] s_val;
        input [34:0] r_bias;
        reg   [35:0] tmp;
        begin
            tmp = {1'b0, s_val} + {1'b0, r_bias};
            calc_div_init = tmp[35:12];
        end
    endfunction

    wire [12:0] div_next_rem = {div_rem[11:0], div_dvd[23]};
    wire        div_sub_ok   = (div_next_rem >= {1'b0, eff_total_ctus});
    wire [PIXEL_WIDTH-1:0] div_next_quo = {div_quo[PIXEL_WIDTH-2:0], div_sub_ok};

    integer ch;
    always @(posedge clk) begin
        for (ch = 0; ch < 3; ch = ch + 1) begin
            if (start || (state == IDLE && request && !ready))
                sum[ch] <= 35'd0;
            else if (state == FILL && in_valid)
                sum[ch] <= sum[ch] + pixel[PIXEL_WIDTH*ch +: PIXEL_WIDTH];
        end
    end

    assign ready     = !enable || (captured > poc && state == IDLE);
    assign capturing = (state == FILL) || (state == WRITE) || (state == RESP) || (state == DIV_MEAN);
    assign in_ready  = enable ? (state == FILL)       : out_ready;
    assign out_valid = enable ? (state == OUTPUT_PIX) : in_valid;
    wire [LANE_BITS-1:0] stored_pixel;
    wire [3*PIXEL_WIDTH-1:0] replay_pixel;
    generate
        if (EXTENDED_PROFILE_EN) begin : g_wide
            assign stored_pixel = {20'd0, pixel[35:24], 4'd0, pixel[23:12], 4'd0, pixel[11:0]};
            assign replay_pixel = {pixels[43:32], pixels[27:16], pixels[11:0]};
        end else begin : g_compact
            assign stored_pixel = {2'b0, pixel};
            assign replay_pixel = pixels[3*PIXEL_WIDTH-1:0];
        end
    endgenerate
    assign sample = enable ? replay_pixel : pixel;

    wire [15:0] cap_ctu_off = {12'd0, captured[3:0]} * {4'd0, eff_total_ctus};
    assign awaddr = eff_orig_base + ({17'd0, cap_ctu_off} << CTU_SHIFT) + {6'd0, beat, 5'd0};

    wire [5:0] rx, ry;
    tile_cursor #(.COLS(COLS), .ROWS(ROWS)) u_replay_grid (
        .clk         (clk),
        .rst_n       (rst_n),
        .clear       (play),
        .advance     (state == OUTPUT_PIX && out_ready && lane == LAST_LANE && &beat[BEAT_BITS-1:0]),
        .xheads      (xheads),
        .yheads      (yheads),
        .x           (rx),
        .y           (ry),
        .active_cols (eff_cols),
        .active_rows (eff_rows)
    );

    wire [15:0] poc_ctu_off = {12'd0, poc[3:0]} * {4'd0, eff_total_ctus};
    wire [11:0] rs          = {6'd0, ry} * {6'd0, eff_cols} + {6'd0, rx};
    assign araddr  = eff_orig_base + ({17'd0, poc_ctu_off} << CTU_SHIFT) +
                     ({21'd0, rs} << CTU_SHIFT) + {beat[BEAT_BITS-1:0], 5'd0};
    assign awvalid = (state == WRITE) && !aw_sent;
    assign wvalid  = (state == WRITE) && !w_sent;
    assign bready  = (state == RESP);
    assign arvalid = (state == READ);
    assign rready  = (state == WAIT_R);

    always @(posedge clk) begin
        if (!rst_n || start) begin
            state    <= IDLE;
            captured <= 16'd0;
            beat     <= 22'd0;
            lane     <= 3'd0;
            aw_sent  <= 1'b0;
            w_sent   <= 1'b0;
            div_ch   <= 2'd0;
            div_cnt  <= 5'd0;
            div_dvd  <= 24'd0;
            div_rem  <= 13'd0;
            div_quo  <= 10'd0;
        end else if (enable) begin
            case (state)
                IDLE: begin
                    if (play)
                        state <= READ;
                    else if (request && !ready)
                        state <= FILL;
                end
                FILL: begin
                    if (in_valid) begin
                        wdata[lane*LANE_BITS +: LANE_BITS] <= stored_pixel;
                        lane <= lane == LAST_LANE ? 3'd0 : lane + 3'd1;
                        if (lane == LAST_LANE) begin
                            state   <= WRITE;
                            aw_sent <= 1'b0;
                            w_sent  <= 1'b0;
                        end
                    end
                end
                WRITE: begin
                    if (awready) aw_sent <= 1'b1;
                    if (wready)  w_sent  <= 1'b1;
                    if ((aw_sent || awready) && (w_sent || wready))
                        state <= RESP;
                end
                RESP: begin
                    if (bvalid) begin
                        if (beat == (eff_beats - 22'd1)) begin
                            div_ch  <= 2'd0;
                            div_cnt <= 5'd23;
                            div_dvd <= calc_div_init(sum[0], div_round_bias);
                            div_rem <= 13'd0;
                            div_quo <= 10'd0;
                            state   <= DIV_MEAN;
                        end else begin
                            beat  <= beat + 22'd1;
                            state <= FILL;
                        end
                    end
                end
                DIV_MEAN: begin
                    div_rem <= div_sub_ok ? (div_next_rem - {1'b0, eff_total_ctus}) : div_next_rem;
                    div_quo <= div_next_quo;
                    div_dvd <= {div_dvd[22:0], 1'b0};
                    if (div_cnt == 5'd0) begin
                        means[captured[3:0]][PIXEL_WIDTH*div_ch +: PIXEL_WIDTH] <= div_next_quo;
                        if (div_ch == 2'd2) begin
                            beat     <= 22'd0;
                            captured <= captured + 16'd1;
                            state    <= IDLE;
                        end else begin
                            div_ch  <= div_ch + 2'd1;
                            div_cnt <= 5'd23;
                            div_dvd <= calc_div_init((div_ch == 2'd0) ? sum[1] : sum[2], div_round_bias);
                            div_rem <= 13'd0;
                            div_quo <= 10'd0;
                        end
                    end else begin
                        div_cnt <= div_cnt - 5'd1;
                    end
                end
                READ: begin
                    if (arready) state <= WAIT_R;
                end
                WAIT_R: begin
                    if (rvalid) begin
                        pixels <= rdata;
                        state  <= OUTPUT_PIX;
                    end
                end
                OUTPUT_PIX: begin
                    if (out_ready) begin
                        pixels <= pixels >> LANE_BITS;
                        lane   <= lane == LAST_LANE ? 3'd0 : lane + 3'd1;
                        if (lane == LAST_LANE) begin
                            if (beat == (eff_beats - 22'd1)) begin
                                beat  <= 22'd0;
                                state <= IDLE;
                            end else begin
                                beat  <= beat + 22'd1;
                                state <= READ;
                            end
                        end
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end

endmodule
