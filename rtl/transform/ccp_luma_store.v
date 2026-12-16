`timescale 1ns/1ps
// Keep signed luma residuals before prediction add and clipping. A 64x64
// CU has two overlapping trial sizes (32 and 16). Smaller CUs can address
// four sizes using only five coordinate bits per axis. The winning chroma
// TU reads the bank corresponding to its luma transform size.
module ccp_luma_store (
    input wire clk, rst_n, start_cu, large_cu,
    input wire update, cbf,
    input wire [3:0] update_slot, slot,
    output wire available,
    input wire wr, rd,
    input wire [2:0] wr_log2, rd_log2,
    input wire [5:0] wr_x, wr_y, rd_x, rd_y,
    input wire signed [15:0] sample,
    output reg signed [15:0] luma
);
    reg [15:0] valid_slots;
    assign available = valid_slots[slot];
    always @(posedge clk) begin
        if (!rst_n || start_cu) valid_slots <= 0;
        else if (update) valid_slots[update_slot] <= cbf;
    end

    wire [12:0] wr_addr = large_cu ? {wr_log2[0],wr_y,wr_x} :
                          {1'b0,wr_log2[1:0],wr_y[4:0],wr_x[4:0]};
    wire [12:0] rd_addr = large_cu ? {rd_log2[0],rd_y,rd_x} :
                          {1'b0,rd_log2[1:0],rd_y[4:0],rd_x[4:0]};
    (* ram_style = "block" *) reg signed [15:0] values [0:8191];
    always @(posedge clk) begin
        if (wr) values[wr_addr] <= sample;
        if (rd) luma <= values[rd_addr];
    end
endmodule
