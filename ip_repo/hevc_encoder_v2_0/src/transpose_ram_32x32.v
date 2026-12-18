`timescale 1ns / 1ps

// Pass one writes rows. Pass two reads one whole column with a one-clock
// synchronous read. In folded mode wait for busy to clear before a new row.
module transpose_ram_32x32 #(
    parameter FOLD_WRITE = 0
) (
    input wire clk, rst_n,
    input wire [2:0] tu_size_log2,
    input wire wr_en,
    input wire [4:0] wr_row,
    input wire [511:0] wr_vec,
    output wire busy,
    input wire [4:0] rd_col,
    output wire [511:0] rd_vec
);
    genvar bank;
    generate if (!FOLD_WRITE) begin : direct
        reg [15:0] mem [0:31][0:31];
        reg [511:0] column;
        integer i;
        always @(posedge clk) begin
            for (i=0; i<32; i=i+1) begin
                if (wr_en) mem[wr_row][i] <= wr_vec[16*i+:16];
                column[16*i+:16] <= mem[i][rd_col];
            end
        end
        assign rd_vec = column;
        assign busy = 1'b0;
    end else begin : folded
        // Four samples per beat. Each row has a separate bank so all 32
        // elements can still be read concurrently on the second pass.
        reg [447:0] tail;
        reg [4:0] row;
        reg [2:0] index, final_index;
        reg [1:0] select;
        wire [2:0] last = tu_size_log2==5 ? 7 : tu_size_log2==4 ? 3 :
                          tu_size_log2==3 ? 1 : 0;
        assign busy = index != 0;
        wire [63:0] data = busy ? tail[63:0] : wr_vec[63:0];
        wire [4:0] dest = busy ? row : wr_row;

        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) index <= 0;
            else if (busy) index <= (index == final_index) ? 0 : index+1'b1;
            else if (wr_en && last != 0) index <= 1;
        end
        always @(posedge clk) begin
            select <= rd_col[1:0];
            if (busy) tail <= tail >> 64;
            else if (wr_en) begin
                tail <= wr_vec[511:64];
                row <= wr_row;
                final_index <= last;
            end
        end

        for (bank=0; bank<32; bank=bank+1) begin : rows
            (* ram_style = "block" *) reg [63:0] words [0:7];
            reg [63:0] quad;
            always @(posedge clk) begin
                if ((wr_en || busy) && dest==bank)
                    words[index] <= data;
                quad <= words[rd_col[4:2]];
            end
            assign rd_vec[bank*16+:16] = quad[16*select+:16];
        end
    end endgenerate
endmodule
