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
    (* ram_style="block" *) reg [17:0] bank0[0:65535],bank1[0:65535];
    reg [17:0] q0,q1,pending;
    reg pending_valid,wb,rb,prefetch,closing;
    reg [1:0] full;
    reg [16:0] wp,rp,length[0:1];
    reg [3:0] bit_idx;
    wire extend_ep=pending_valid && pending[17:16]==EP && tag_in==EP && pending[15:12]<11;
    wire room=!wp[16] && (wp!=65535 || !pending_valid || extend_ep);
    assign in_ready=!full[wb] && !closing && room;
    wire accept=valid && in_ready;
    wire commit=pending_valid && ((!accept && seal) || closing || (accept && !extend_ep));
    wire [17:0] word_out=rb?q1:q0;
    assign tag_out=word_out[17:16];
    assign data_out=tag_out==EP ? {{(PIXEL_WIDTH-1){1'b0}},word_out[bit_idx]} : word_out[PIXEL_WIDTH-1:0];
    assign out_valid=drain && prefetch && full[rb] && rp<length[rb];
    wire next_word=out_valid && ready && (tag_out!=EP || bit_idx==word_out[15:12]);
    wire [16:0] addr=rp+next_word;
    assign done=drain && full[rb] && rp==length[rb];

    always @(posedge clk) begin
        if(commit && !wb) bank0[wp[15:0]]<=pending;
        if(commit && wb)  bank1[wp[15:0]]<=pending;
        q0<=bank0[addr[15:0]];
        q1<=bank1[addr[15:0]];
    end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            wb<=0; rb<=0; wp<=0; rp<=0; full<=0; prefetch<=0;
            bit_idx<=0; pending_valid<=0; closing<=0; overflow<=0;
        end else if(clear) begin
            wb<=0; rb<=0; wp<=0; rp<=0; full<=0; prefetch<=0;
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
            if((seal && !accept) || closing) begin
                pending_valid<=0;
                length[wb]<=wp+commit;
                full[wb]<=1;
                wb<=~wb;
                wp<=0;
            end else if(commit) wp<=wp+1'b1;
            if(retire) begin
                full[rb]<=0;
                rb<=~rb; rp<=0; prefetch<=0; bit_idx<=0;
            end else begin
                prefetch<=full[rb];
                rp<=addr;
                if(next_word) bit_idx<=0;
                else if(out_valid && ready) bit_idx<=bit_idx+1'b1;
            end
        end
    end
endmodule
