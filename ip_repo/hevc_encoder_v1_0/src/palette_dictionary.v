`timescale 1ns/1ps
// Exact colour search for a single CU. Singleton and overflow samples use
// the escape index. Table entries are packed as {Cr,Cb,Y}. The first pass
// returns provisional IDs. After done, lookup maps them to equation 7-82
// order, with the predictor prefix sorted by its original positions.
module palette_dictionary (
    input wire clk, rst_n, start,
    input wire valid, last, luma_only,
    input wire [29:0] colour,
    output wire ready,
    output reg id_valid,
    output reg [6:0] local_id,
    input wire [7:0] pred_size,
    output reg [6:0] pred_idx,
    input wire [29:0] pred_colour,
    output wire put,
    output wire [5:0] write_idx,
    output wire [29:0] new_entry,
    output reg [6:0] size, num_reused,
    output reg [127:0] reused,
    input wire [6:0] lookup,
    output wire [6:0] mapped,
    output wire done
);
    localparam [2:0] IDLE=0, INPUT_PEL=1, SEARCH=2, PREP=3,
                     PRED=4, MATCH=5, APPEND=6, FINISH=7;
    reg [2:0] state;
    reg [29:0] sample_colour, reference;
    reg luma, tail;
    reg [6:0] count;
    reg [5:0] pos;
    reg [63:0] frequent, claimed;
    (* ram_style="distributed" *) reg [29:0] colours [0:63];
    (* ram_style="distributed" *) reg [5:0] order [0:63];
    wire [29:0] item=colours[pos];
    wire hit=({1'b0,pos}<count) && item[9:0]==sample_colour[9:0] &&
             (luma || item[29:10]==sample_colour[29:10]);
    wire end_scan={1'b0,pos}+7'd1>=count;
    wire insert=state==SEARCH && !hit && end_scan && count<64;
    wire take=frequent[pos] && !claimed[pos] && item==reference;
    wire last_pred={1'b0,pred_idx}+8'd1==pred_size;
    assign ready=state==INPUT_PEL;
    assign done=state==FINISH;
    assign put=(state==MATCH && take) ||
               (state==APPEND && frequent[pos] && !claimed[pos]);
    assign new_entry=item;
    assign write_idx=size[5:0];
    assign mapped=lookup[6] || !frequent[lookup[5:0]] ? size :
                  {1'b0,order[lookup[5:0]]};

    always @(posedge clk) begin
        if(insert) colours[count[5:0]]<=sample_colour;
        if(put) order[pos]<=size[5:0];
    end

    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=IDLE;
            id_valid<=0;
            size<=0; count<=0; pred_idx<=0;
            pos<=0; reused<=0; num_reused<=0;
            frequent<=0; claimed<=0;
        end else begin
            id_valid<=0;
            if(put) size<=size+1'b1;
            case(state)
                IDLE: if(start) begin
                    state<=INPUT_PEL;
                    size<=0; count<=0; pred_idx<=0;
                    reused<=0; num_reused<=0;
                    frequent<=0; claimed<=0;
                end
                INPUT_PEL: if(valid) begin
                    sample_colour<=colour;
                    luma<=luma_only;
                    tail<=last;
                    pos<=0;
                    state<=SEARCH;
                end
                SEARCH: if(hit || end_scan) begin
                    id_valid<=1;
                    local_id<=hit ? {1'b0,pos} : count;
                    if(hit) frequent[pos]<=1;
                    if(insert) count<=count+1'b1;
                    state<=tail ? PREP : INPUT_PEL;
                end else pos<=pos+1'b1;
                PREP: begin
                    pos<=0;
                    state<=!(|frequent) ? FINISH : pred_size==0 ? APPEND : PRED;
                end
                PRED: begin
                    reference<=pred_colour;
                    pos<=0;
                    state<=MATCH;
                end
                MATCH: begin
                    if(take) begin
                        claimed[pos]<=1;
                        reused[pred_idx]<=1;
                        num_reused<=num_reused+1'b1;
                    end
                    if(take || end_scan) begin
                        pos<=0;
                        pred_idx<=pred_idx+1'b1;
                        state<=last_pred ? APPEND : PRED;
                    end else pos<=pos+1'b1;
                end
                APPEND: if(end_scan) state<=FINISH;
                        else pos<=pos+1'b1;
                default: state<=IDLE;
            endcase
        end
    end
endmodule
