//=============================================================================
// hadamard_satd_4x4.v
// Pipelined 2D 4x4 Hadamard Transform Engine for Perceptual Distortion (SATD)
//
// Computes:
//   Y_2D = H4 * Diff_4x4 * H4^T
//   SATD = (sum(|Y_2D(i,j)|) + 1) >> 1
//=============================================================================

`timescale 1ns / 1ps

module hadamard_satd_4x4 #(parameter PIXEL_WIDTH=10) (
    input  wire                     clk,
    input  wire                     rst_n,
    input  wire                     start,
    
    input  wire signed [PIXEL_WIDTH:0]       diff_0,  diff_1,  diff_2,  diff_3,
    input  wire signed [PIXEL_WIDTH:0]       diff_4,  diff_5,  diff_6,  diff_7,
    input  wire signed [PIXEL_WIDTH:0]       diff_8,  diff_9,  diff_10, diff_11,
    input  wire signed [PIXEL_WIDTH:0]       diff_12, diff_13, diff_14, diff_15,
    
    output reg                      done,
    output reg  [PIXEL_WIDTH+5:0]              satd_out
);

    // =========================================================================
    // =========================================================================
    localparam ROW_W = PIXEL_WIDTH+3, COL_W = PIXEL_WIDTH+5;
    function automatic [4*ROW_W-1:0] hadamard_1d_s1;
        input signed [PIXEL_WIDTH:0] a, b, c, d;
        reg   signed [ROW_W-1:0] ax, bx, cx, dx;
        reg   signed [ROW_W-1:0] s0, d0, s1, d1;
        reg   signed [ROW_W-1:0] y0, y1, y2, y3;
        begin
            ax = a;
            bx = b;
            cx = c;
            dx = d;
            s0 = ax + dx;
            d0 = ax - dx;
            s1 = bx + cx;
            d1 = bx - cx;
            y0 = s0 + s1;
            y1 = d0 + d1;
            y2 = d0 - d1;
            y3 = s0 - s1;
            hadamard_1d_s1 = {y3, y2, y1, y0};
        end
    endfunction

    // =========================================================================
    // =========================================================================
    function automatic [4*COL_W-1:0] hadamard_1d_s2;
        input signed [ROW_W-1:0] a, b, c, d;
        reg   signed [COL_W-1:0] ax, bx, cx, dx;
        reg   signed [COL_W-1:0] s0, d0, s1, d1;
        reg   signed [COL_W-1:0] y0, y1, y2, y3;
        begin
            ax = a;
            bx = b;
            cx = c;
            dx = d;
            s0 = ax + dx;
            d0 = ax - dx;
            s1 = bx + cx;
            d1 = bx - cx;
            y0 = s0 + s1;
            y1 = d0 + d1;
            y2 = d0 - d1;
            y3 = s0 - s1;
            hadamard_1d_s2 = {y3, y2, y1, y0};
        end
    endfunction

    // Stage 1: Row Transform (latches all 16 diff_0..15 on start clock edge)
    reg signed [ROW_W-1:0] row_t [0:15];
    reg               stg1_valid;

    wire [4*ROW_W-1:0] r0_out = hadamard_1d_s1(diff_0,  diff_1,  diff_2,  diff_3);
    wire [4*ROW_W-1:0] r1_out = hadamard_1d_s1(diff_4,  diff_5,  diff_6,  diff_7);
    wire [4*ROW_W-1:0] r2_out = hadamard_1d_s1(diff_8,  diff_9,  diff_10, diff_11);
    wire [4*ROW_W-1:0] r3_out = hadamard_1d_s1(diff_12, diff_13, diff_14, diff_15);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            stg1_valid <= 1'b0;
        end else begin
            stg1_valid <= start;
            if (start) begin
                row_t[0]  <= r0_out[0*ROW_W +: ROW_W];  row_t[1]  <= r0_out[1*ROW_W +: ROW_W]; row_t[2]  <= r0_out[2*ROW_W +: ROW_W]; row_t[3]  <= r0_out[3*ROW_W +: ROW_W];
                row_t[4]  <= r1_out[0*ROW_W +: ROW_W];  row_t[5]  <= r1_out[1*ROW_W +: ROW_W]; row_t[6]  <= r1_out[2*ROW_W +: ROW_W]; row_t[7]  <= r1_out[3*ROW_W +: ROW_W];
                row_t[8]  <= r2_out[0*ROW_W +: ROW_W];  row_t[9]  <= r2_out[1*ROW_W +: ROW_W]; row_t[10] <= r2_out[2*ROW_W +: ROW_W]; row_t[11] <= r2_out[3*ROW_W +: ROW_W];
                row_t[12] <= r3_out[0*ROW_W +: ROW_W];  row_t[13] <= r3_out[1*ROW_W +: ROW_W]; row_t[14] <= r3_out[2*ROW_W +: ROW_W]; row_t[15] <= r3_out[3*ROW_W +: ROW_W];
            end
        end
    end

    // Stage 2: Column Transform & Absolute Sum (reads only registered row_t)
    wire [4*COL_W-1:0] c0_out = hadamard_1d_s2(row_t[0], row_t[4], row_t[8],  row_t[12]);
    wire [4*COL_W-1:0] c1_out = hadamard_1d_s2(row_t[1], row_t[5], row_t[9],  row_t[13]);
    wire [4*COL_W-1:0] c2_out = hadamard_1d_s2(row_t[2], row_t[6], row_t[10], row_t[14]);
    wire [4*COL_W-1:0] c3_out = hadamard_1d_s2(row_t[3], row_t[7], row_t[11], row_t[15]);

    reg signed [COL_W-1:0] col_t [0:15];
    integer i;
    reg        [PIXEL_WIDTH+6:0] abs_sum;
    reg        [PIXEL_WIDTH+6:0] satd_norm;
    reg signed [COL_W-1:0] sample;
    reg        [COL_W-1:0] abs_val;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done     <= 1'b0;
            satd_out <= 16'd0;
        end else begin
            done <= stg1_valid;
            if (stg1_valid) begin
                col_t[0]  = c0_out[0*COL_W +: COL_W];  col_t[4]  = c0_out[1*COL_W +: COL_W]; col_t[8]  = c0_out[2*COL_W +: COL_W]; col_t[12] = c0_out[3*COL_W +: COL_W];
                col_t[1]  = c1_out[0*COL_W +: COL_W];  col_t[5]  = c1_out[1*COL_W +: COL_W]; col_t[9]  = c1_out[2*COL_W +: COL_W]; col_t[13] = c1_out[3*COL_W +: COL_W];
                col_t[2]  = c2_out[0*COL_W +: COL_W];  col_t[6]  = c2_out[1*COL_W +: COL_W]; col_t[10] = c2_out[2*COL_W +: COL_W]; col_t[14] = c2_out[3*COL_W +: COL_W];
                col_t[3]  = c3_out[0*COL_W +: COL_W];  col_t[7]  = c3_out[1*COL_W +: COL_W]; col_t[11] = c3_out[2*COL_W +: COL_W]; col_t[15] = c3_out[3*COL_W +: COL_W];

                abs_sum = 17'd0;
                for (i = 0; i < 16; i = i + 1) begin
                    sample  = col_t[i];
                    abs_val = sample[COL_W-1] ? (~sample[COL_W-1:0] + 15'd1) : sample[COL_W-1:0];
                    abs_sum = abs_sum + {2'b00, abs_val};
                end

                // Normalization: (abs_sum + 1) >> 1 (max 32,736)
                satd_norm = (abs_sum + 17'd1) >> 1;
                satd_out <= satd_norm[PIXEL_WIDTH+5:0];
            end
        end
    end

endmodule
