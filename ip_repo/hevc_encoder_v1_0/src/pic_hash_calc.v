`timescale 1ns / 1ps
//=============================================================================
// pic_hash_calc.v
// Decoded Picture Hash Checksum Calculator (ITU-T H.265 Clause D.3.19, type=2)
// Matches Fraunhofer HM 18.0 TComPicYuvMD5.cpp :: compChecksum() (10-bit)
// Reads finalized DPB Port-B BRAMs over full coded picture dimensions (prior to conformance crop).
//=============================================================================

`include "parameter_pkg.vh"

module pic_hash_calc #(
    parameter FRAME_WIDTH  = `DEFAULT_FRAME_WIDTH,
    parameter FRAME_HEIGHT = `DEFAULT_FRAME_HEIGHT,
    parameter DPB_ADDR_W   = 24
)(
    input  wire                  clk,
    input  wire                  rst_n,

    input  wire                  frame_clear,
    input  wire                  start,
    input  wire                  wr_slot,

    output reg                   active,
    output reg                   rd_slot,
    output reg  [DPB_ADDR_W-1:0] rd_addr_y,
    output reg  [DPB_ADDR_W-1:0] rd_addr_c,
    input  wire [9:0]            dpb_y_data,
    input  wire [9:0]            dpb_cb_data,
    input  wire [9:0]            dpb_cr_data,

    output reg                   hash_valid,
    output reg  [31:0]           hash_y,
    output reg  [31:0]           hash_cb,
    output reg  [31:0]           hash_cr
);

    localparam [1:0] S_IDLE = 2'd0;
    localparam [1:0] S_SCAN = 2'd1;

    localparam [11:0] FW_Y = FRAME_WIDTH[11:0];
    localparam [11:0] FH_Y = FRAME_HEIGHT[11:0];
    localparam [11:0] FW_C = FW_Y >> 1;
    localparam [11:0] FH_C = FH_Y >> 1;

    reg [1:0]  state;

    reg        scan_y_en, scan_c_en;
    reg [11:0] x, y, cx, cy;
    reg [DPB_ADDR_W-1:0] row_base_y, row_base_c;

    // 1-cycle BRAM read alignment registers
    reg        vld_y_d1, vld_c_d1;
    reg [11:0] x_d1, y_d1, cx_d1, cy_d1;

    reg [31:0] sum_y, sum_cb, sum_cr;

    wire [7:0] xor_y = x_d1[7:0]  ^ y_d1[7:0]  ^ {4'd0, x_d1[11:8]}  ^ {4'd0, y_d1[11:8]};
    wire [7:0] xor_c = cx_d1[7:0] ^ cy_d1[7:0] ^ {4'd0, cx_d1[11:8]} ^ {4'd0, cy_d1[11:8]};

    wire [7:0] y_lo  = dpb_y_data[7:0]  ^ xor_y;
    wire [7:0] y_hi  = {6'd0, dpb_y_data[9:8]}  ^ xor_y;
    wire [7:0] cb_lo = dpb_cb_data[7:0] ^ xor_c;
    wire [7:0] cb_hi = {6'd0, dpb_cb_data[9:8]} ^ xor_c;
    wire [7:0] cr_lo = dpb_cr_data[7:0] ^ xor_c;
    wire [7:0] cr_hi = {6'd0, dpb_cr_data[9:8]} ^ xor_c;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= S_IDLE;
            active     <= 1'b0;
            rd_slot    <= 1'b0;
            rd_addr_y  <= {DPB_ADDR_W{1'b0}};
            rd_addr_c  <= {DPB_ADDR_W{1'b0}};
            row_base_y <= {DPB_ADDR_W{1'b0}};
            row_base_c <= {DPB_ADDR_W{1'b0}};
            scan_y_en  <= 1'b0;
            scan_c_en  <= 1'b0;
            x          <= 12'd0;
            y          <= 12'd0;
            cx         <= 12'd0;
            cy         <= 12'd0;
            vld_y_d1   <= 1'b0;
            vld_c_d1   <= 1'b0;
            x_d1       <= 12'd0;
            y_d1       <= 12'd0;
            cx_d1      <= 12'd0;
            cy_d1      <= 12'd0;
            sum_y      <= 32'd0;
            sum_cb     <= 32'd0;
            sum_cr     <= 32'd0;
            hash_valid <= 1'b0;
            hash_y     <= 32'd0;
            hash_cb    <= 32'd0;
            hash_cr    <= 32'd0;
        end else begin
            if (frame_clear) begin
                hash_valid <= 1'b0;
            end

            case (state)
                S_IDLE: begin
                    vld_y_d1 <= 1'b0;
                    vld_c_d1 <= 1'b0;
                    if (start) begin
                        state      <= S_SCAN;
                        active     <= 1'b1;
                        rd_slot    <= wr_slot;
                        scan_y_en  <= (FW_Y > 12'd0) && (FH_Y > 12'd0);
                        scan_c_en  <= (FW_C > 12'd0) && (FH_C > 12'd0);
                        x          <= 12'd0;
                        y          <= 12'd0;
                        cx         <= 12'd0;
                        cy         <= 12'd0;
                        rd_addr_y  <= {DPB_ADDR_W{1'b0}};
                        rd_addr_c  <= {DPB_ADDR_W{1'b0}};
                        row_base_y <= {DPB_ADDR_W{1'b0}};
                        row_base_c <= {DPB_ADDR_W{1'b0}};
                        sum_y      <= 32'd0;
                        sum_cb     <= 32'd0;
                        sum_cr     <= 32'd0;
                        hash_valid <= 1'b0;
                    end else begin
                        active <= 1'b0;
                    end
                end

                S_SCAN: begin
                    // Stage 0: Issue BRAM reads & capture current coordinates
                    vld_y_d1 <= scan_y_en;
                    x_d1     <= x;
                    y_d1     <= y;
                    if (scan_y_en) begin
                        if (x + 12'd1 < FW_Y) begin
                            x         <= x + 12'd1;
                            rd_addr_y <= rd_addr_y + {{(DPB_ADDR_W-1){1'b0}}, 1'b1};
                        end else begin
                            x <= 12'd0;
                            if (y + 12'd1 < FH_Y) begin
                                y          <= y + 12'd1;
                                row_base_y <= row_base_y + {{(DPB_ADDR_W-12){1'b0}}, FW_Y};
                                rd_addr_y  <= row_base_y + {{(DPB_ADDR_W-12){1'b0}}, FW_Y};
                            end else begin
                                scan_y_en <= 1'b0;
                            end
                        end
                    end

                    vld_c_d1 <= scan_c_en;
                    cx_d1    <= cx;
                    cy_d1    <= cy;
                    if (scan_c_en) begin
                        if (cx + 12'd1 < FW_C) begin
                            cx        <= cx + 12'd1;
                            rd_addr_c <= rd_addr_c + {{(DPB_ADDR_W-1){1'b0}}, 1'b1};
                        end else begin
                            cx <= 12'd0;
                            if (cy + 12'd1 < FH_C) begin
                                cy         <= cy + 12'd1;
                                row_base_c <= row_base_c + {{(DPB_ADDR_W-12){1'b0}}, FW_C};
                                rd_addr_c  <= row_base_c + {{(DPB_ADDR_W-12){1'b0}}, FW_C};
                            end else begin
                                scan_c_en <= 1'b0;
                            end
                        end
                    end

                    // Stage 1: Accumulate HM compChecksum()
                    if (vld_y_d1) begin
                        sum_y <= sum_y + {24'd0, y_lo} + {24'd0, y_hi};
                    end
                    if (vld_c_d1) begin
                        sum_cb <= sum_cb + {24'd0, cb_lo} + {24'd0, cb_hi};
                        sum_cr <= sum_cr + {24'd0, cr_lo} + {24'd0, cr_hi};
                    end

                    // Completion check after final pipeline stage drains
                    if (!scan_y_en && !scan_c_en && !vld_y_d1 && !vld_c_d1) begin
                        hash_y     <= sum_y;
                        hash_cb    <= sum_cb;
                        hash_cr    <= sum_cr;
                        hash_valid <= 1'b1;
                        active     <= 1'b0;
                        state      <= S_IDLE;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
