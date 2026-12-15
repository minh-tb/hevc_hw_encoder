`timescale 1ns / 1ps
//=============================================================================
// deblock_motion_store.v
// Ping-Pong CTU Motion Tuple Store for Deblocking Boundary Strength
//
// Stores one 73-bit motion tuple per committed PU (max 256 per CTU). CBF and
// QP updates do not allocate new tuples. Supplies cell addresses one clock
// before S_BS_REQ and exposes right/bottom border tuples at CTU retirement.
//=============================================================================

module deblock_motion_store (
    input  wire            clk,
    input  wire            rst_n,
    input  wire            fill_bank,
    input  wire            proc_bank,
    input  wire            fill_done,
    input  wire            release_bank,
    input  wire            wr,
    input  wire [255:0]    mask,
    input  wire [72:0]     motion,
    input  wire [7:0]      p_idx,
    input  wire [7:0]      q_idx,
    output wire [72:0]     p_motion,
    output wire [72:0]     q_motion,
    output wire [16*73-1:0] right_col,
    output wire [16*73-1:0] bottom_row
);

    // The fill engine changes banks only on fill_done. An independent
    // validity bitmap allows partial CTUs and reuse without clearing RAM.
    reg [7:0] next_id;
    (* ram_style = "distributed" *) reg [72:0] records [0:511];

    always @(posedge clk) begin
        if (!rst_n || fill_done)
            next_id <= 8'd0;
        else if (wr)
            next_id <= next_id + 1'b1;

        if (wr)
            records[{fill_bank, next_id}] <= motion;
    end

    wire [7:0]   p_id [0:1], q_id [0:1];
    wire [255:0] available [0:1];

    genvar bank, cell_no, edge_no;
    generate
        for (bank = 0; bank < 2; bank = bank + 1) begin : banks
            reg [255:0] valid;
            reg [7:0]   owner [0:255];
            wire        write_bank = wr && (fill_bank == bank);

            always @(posedge clk) begin
                if (!rst_n || (release_bank && (proc_bank == bank)))
                    valid <= 256'd0;
                else if (write_bank)
                    valid <= valid | mask;
            end
            assign available[bank] = valid;

            for (cell_no = 0; cell_no < 256; cell_no = cell_no + 1) begin : cells
                always @(posedge clk) begin
                    if (write_bank && mask[cell_no])
                        owner[cell_no] <= next_id;
                end
            end

            assign p_id[bank] = owner[p_idx];
            assign q_id[bank] = owner[q_idx];
        end
    endgenerate

    reg [8:0] p_addr, q_addr;
    reg       p_valid, q_valid;

    always @(posedge clk) begin
        p_addr  <= {proc_bank, p_id[proc_bank]};
        q_addr  <= {proc_bank, q_id[proc_bank]};
        p_valid <= available[proc_bank][p_idx];
        q_valid <= available[proc_bank][q_idx];
    end

    assign p_motion = p_valid ? records[p_addr] : 73'd0;
    assign q_motion = q_valid ? records[q_addr] : 73'd0;

    generate
        for (edge_no = 0; edge_no < 16; edge_no = edge_no + 1) begin : borders
            localparam integer R = 16 * edge_no + 15;
            localparam integer B = 240 + edge_no;
            reg [72:0] right [0:1], bottom [0:1];

            always @(posedge clk) begin
                if (wr && mask[R]) right[fill_bank]  <= motion;
                if (wr && mask[B]) bottom[fill_bank] <= motion;
            end

            assign right_col[73*edge_no +: 73]  = available[proc_bank][R] ? right[proc_bank]  : 73'd0;
            assign bottom_row[73*edge_no +: 73] = available[proc_bank][B] ? bottom[proc_bank] : 73'd0;
        end
    endgenerate

    // synthesis translate_off
    reg full;
    always @(posedge clk) begin
        if (!rst_n || fill_done)
            full <= 1'b0;
        else if (wr && &next_id)
            full <= 1'b1;
        if (rst_n && wr && full)
            $fatal(1, "More than 256 motion updates in one CTU");
        if (rst_n && wr && release_bank && (fill_bank == proc_bank))
            $fatal(1, "Motion bank released while still being filled");
    end
    // synthesis translate_on

endmodule
