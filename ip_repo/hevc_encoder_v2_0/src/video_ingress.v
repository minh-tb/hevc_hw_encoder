`timescale 1ns / 1ps
// CTU-raster input. Each CTU has 4096 transfers including edge replication.
// Sixteen-bit lanes contain right-aligned Y, Cb and Cr, respectively.
module video_ingress (
    input wire clk, rst_n, start, accept,
    input wire [11:0] width, height,
    input wire [3:0] cfg_format,
    input wire [63:0] data,
    input wire first, last,
    output wire [11:0] y, cb, cr,
    output wire framing_error
);
    reg [11:0] position;
    reg [5:0] col, row;
    wire [5:0] last_col = (width - 12'd1) >> 6;
    wire [5:0] last_row = (height - 12'd1) >> 6;
    wire end_ctu = &position;
    wire start_picture = !(|{position, col, row});
    wire monochrome = cfg_format[1:0] == 0;
    wire [15:0] mask = cfg_format[3:2] == 0 ? 16'h00ff :
                       cfg_format[3:2] == 1 ? 16'h03ff : 16'h0fff;
    wire [15:0] c_mask = monochrome ? 16'd0 : mask;
    assign y  = data[11:0] & mask[11:0];
    assign cb = data[27:16] & c_mask[11:0];
    assign cr = data[43:32] & c_mask[11:0];
    wire bad_lanes = |(data & ~{16'd0, c_mask, c_mask, mask});
    assign framing_error = accept && (bad_lanes || first != start_picture || last != end_ctu);

    always @(posedge clk) begin
        if (!rst_n || start) begin
            position <= 0;
            col <= 0;
            row <= 0;
        end else if (accept) begin
            position <= position + 1'b1;
            if (end_ctu) begin
                col <= col == last_col ? 0 : col + 1'b1;
                if (col == last_col) row <= row == last_row ? 0 : row + 1'b1;
            end
        end
    end
endmodule
