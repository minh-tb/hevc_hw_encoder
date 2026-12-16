`timescale 1ns / 1ps

// cabac_record_buffer.v
// One CTU per bank. REG carries {bin,context}, EP packs up to twelve
// consecutive bits (oldest in bit zero), TRM a value, PCM a pel of up to 12 bits.
// The pending word can be extended without consuming another RAM address.
module cabac_record_buffer #(parameter PIXEL_WIDTH=10) (
    input wire clk,rst_n,clear,seal,retire,drain,
    input wire valid,ready,
    input wire [1:0] tag_in,
    input wire [PIXEL_WIDTH-1:0] data_in,
    output wire in_ready,out_valid,done,
    output wire [1:0] tag_out,
    output wire [PIXEL_WIDTH-1:0] data_out,
    output reg overflow
);
    localparam EP=2'd1;
    // Keep the Main10 bank size and read latency. V2 stores four records
    // per URAM row and has 131072 record credits per CTU.
    localparam EXTENDED = PIXEL_WIDTH == 12;
    localparam ADDR_BITS = EXTENDED ? 17 : 16;
    reg [17:0] pending;
    reg pending_valid,wb,rb,closing;
    wire prefetch;
    reg [1:0] full;
    reg [ADDR_BITS:0] wp,rp,length[0:1];
    reg [3:0] bit_idx;
    wire extend_ep=pending_valid && pending[17:16]==EP && tag_in==EP && pending[15:12]<11;
    wire last_slot = &wp[ADDR_BITS-1:0];
    wire room=!wp[ADDR_BITS] && (!last_slot || !pending_valid || extend_ep);
    assign in_ready=!full[wb] && !closing && room;
    wire accept=valid && in_ready;
    wire commit=pending_valid && ((!accept && seal) || closing || (accept && !extend_ep));
    wire close_bank = (seal && !accept) || closing;
    wire [17:0] word_out;
    assign tag_out=word_out[17:16];
    assign data_out=tag_out==EP ? {{(PIXEL_WIDTH-1){1'b0}},word_out[bit_idx]} : word_out[PIXEL_WIDTH-1:0];
    assign out_valid=drain && prefetch && full[rb] && rp<length[rb];
    wire next_word=out_valid && ready && (tag_out!=EP || bit_idx==word_out[15:12]);
    wire [ADDR_BITS:0] addr=rp+next_word;
    assign done=drain && full[rb] && rp==length[rb];

    generate if (EXTENDED) begin : g_packed
        // One writer and one reader, always in different banks. A seal
        // flushes a partial row once, including the final pending record.
        (* ram_style="ultra" *) reg [71:0] rows [0:65535];
        reg [53:0] tail;
        wire [71:0] row_in = wp[1:0]==0 ? {54'b0,pending} :
                             wp[1:0]==1 ? {36'b0,pending,tail[17:0]} :
                             wp[1:0]==2 ? {18'b0,pending,tail[35:0]} :
                                          {pending,tail};
        wire write_row = commit && (close_bank || wp[1:0]==3);
        always @(posedge clk) begin
            if (commit) begin
                case (wp[1:0])
                    0: tail[17:0]  <= pending;
                    1: tail[35:18] <= pending;
                    2: tail[53:36] <= pending;
                    default: ;
                endcase
            end
            if (write_row) rows[{wb,wp[16:2]}] <= row_in;
        end

        // Prime both stages, then keep the following row in the RAM
        // output register. Hold both registers until lane three is consumed,
        // including all EP bits and any downstream backpressure.
        reg [14:0] read_row;
        reg [1:0] row_valid;
        reg [71:0] ahead, current_row;
        wire advance = full[rb] && (!row_valid[1] || (next_word && rp[1:0]==3));
        always @(posedge clk) begin
            if (advance) begin
                ahead <= rows[{rb,read_row}];
                current_row <= ahead;
            end
        end
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                row_valid <= 0;
                read_row <= 0;
            end else if (clear || retire) begin
                row_valid <= 0;
                read_row <= 0;
            end else if (advance) begin
                row_valid <= {row_valid[0],1'b1};
                read_row <= read_row + 1'b1;
            end
        end
        assign prefetch = row_valid[1];
        assign word_out = current_row[18*rp[1:0] +: 18];
    end else begin : g_main10
        (* ram_style="block" *) reg [17:0] bank0[0:65535],bank1[0:65535];
        reg [17:0] q0,q1;
        reg read_valid;
        always @(posedge clk) begin
            if(commit && !wb) bank0[wp[15:0]]<=pending;
            if(commit && wb)  bank1[wp[15:0]]<=pending;
            q0<=bank0[addr[15:0]];
            q1<=bank1[addr[15:0]];
        end
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) read_valid<=0;
            else if (clear || retire) read_valid<=0;
            else read_valid<=full[rb];
        end
        assign prefetch = read_valid;
        assign word_out = rb ? q1 : q0;
    end endgenerate

    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            wb<=0; rb<=0; wp<=0; rp<=0; full<=0;
            bit_idx<=0; pending_valid<=0; closing<=0; overflow<=0;
        end else if(clear) begin
            wb<=0; rb<=0; wp<=0; rp<=0; full<=0;
            bit_idx<=0; pending_valid<=0; closing<=0; overflow<=0;
        end else begin
            if(valid && !room && !full[wb] && !closing) overflow<=1;
            if(accept) begin
                pending_valid<=1;
                if(extend_ep) begin
                    pending[15:12]<=pending[15:12]+1'b1;
                    pending[pending[15:12]+1'b1]<=data_in[0];
                end else pending<={tag_in,4'd0,{(12-PIXEL_WIDTH){1'b0}},data_in};
            end
            // Seal coincident with a final input needs one more write cycle.
            closing<=seal && accept;
            if(close_bank) begin
                pending_valid<=0;
                length[wb]<=wp+commit;
                full[wb]<=1;
                wb<=~wb;
                wp<=0;
            end else if(commit) wp<=wp+1'b1;
            if(retire) begin
                full[rb]<=0;
                rb<=~rb; rp<=0; bit_idx<=0;
            end else begin
                rp<=addr;
                if(next_word) bit_idx<=0;
                else if(out_valid && ready) bit_idx<=bit_idx+1'b1;
            end
        end
    end
endmodule
