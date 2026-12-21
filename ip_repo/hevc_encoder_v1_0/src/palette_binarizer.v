`timescale 1ns/1ps
// One syntax symbol at a time. FL uses a bit count, TB and run use an
// inclusive maximum, EG and index count take the order in limit. DQP is
// a signed seven-bit value. Context IDs 203..207 code explicit runs.
module palette_binarizer (
    input wire clk, rst_n, start,
    input wire [2:0] kind,
    input wire [10:0] symbol, limit,
    input wire [6:0] idc,
    input wire bin_ready,
    output reg bin_valid, bin_value, bin_ep,
    output reg [7:0] bin_ctx,
    output wire done
);
    localparam [2:0] FL=0, TB=1, EG=2, COUNT=3, RUN=4, DQP=5, CTX=6;
    localparam [3:0] IDLE=0, BITS=1, TRUNC=2, TB_CODE=3, GOLOMB=4,
        RICE=5, RUN_PREP=6, PREFIX=7, REFINE=8, DELTA=9, SIGN=10,
        SINGLE=11, FINISH=12;
    reg [3:0] state, width, pos, run_len, max_len;
    reg [11:0] val, bound, step;
    reg [7:0] ctx;
    reg negative, send_sign;
    wire [3:0] after_bits=send_sign ? SIGN : FINISH;
    wire [11:0] threshold=(12'd1<<width)-bound-1'b1;
    wire [11:0] offset=(12'd1<<run_len)>>1;
    wire [6:0] magnitude=symbol[6] ? -symbol[6:0] : symbol[6:0];
    function [3:0] length;
        input [11:0] v;
        integer k;
        begin
            length=0;
            for(k=0;k<12;k=k+1) if(v[k]) length=k+1;
        end
    endfunction
    assign done=state==FINISH;
    always @* begin
        bin_valid=1;
        bin_ctx=0;
        bin_ep=1;
        bin_value=0;
        case(state)
            BITS: bin_value=val[width-1'b1];
            RICE,GOLOMB: bin_value=val>=step;
            PREFIX: begin
                // Table 9-51. The context depends on the adjusted idc,
                // even when its value was inferred from a two-color map.
                bin_ep=pos>4;
                bin_ctx=pos==0 ? ctx : pos<3 ? 8'd206 : 8'd207;
                bin_value=pos<run_len;
            end
            DELTA: begin
                bin_value=val!=0;
                bin_ep=0;
                bin_ctx=pos==0 ? 8'd16 : 8'd17;
            end
            SIGN: bin_value=negative;
            SINGLE: begin
                bin_value=val[0];
                bin_ctx=ctx;
                bin_ep=0;
            end
            default: bin_valid=0;
        endcase
    end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) state<=IDLE;
        else case(state)
            IDLE: if(start) begin
                val<={1'b0,symbol};
                bound<={1'b0,limit};
                width<=limit[3:0];
                step<=12'd1<<limit[3:0];
                pos<=0;
                send_sign<=0;
                ctx<=limit[7:0];
                case(kind)
                    FL: state<=limit==0 ? FINISH : BITS;
                    TB: state<=TRUNC;
                    EG: state<=GOLOMB;
                    COUNT: state<=RICE;
                    RUN: begin
                        ctx<=idc==0 ? 8'd203 : idc<3 ? 8'd204 : 8'd205;
                        state<=limit==0 ? FINISH : RUN_PREP;
                    end
                    DQP: begin
                        val<={5'd0,magnitude};
                        negative<=symbol[6];
                        send_sign<=magnitude!=0;
                        state<=DELTA;
                    end
                    CTX: state<=SINGLE;
                    default: state<=FINISH;
                endcase
            end
            TRUNC: begin
                // Equation 9-17, using the bit length of cMax+1.
                width<=length(bound+1'b1);
                state<=bound==0 ? after_bits : TB_CODE;
            end
            TB_CODE: begin
                if(val<threshold) width<=width-1'b1;
                else val<=val+threshold;
                state<=BITS;
            end
            BITS: if(bin_ready) begin
                if(width==1) state<=after_bits;
                else width<=width-1'b1;
            end
            RICE: if(bin_ready) begin
                // 9.3.3.14. Four ones switch to EG of order k+1.
                if(val>=step) begin
                    val<=val-step;
                    pos<=pos+1'b1;
                    if(pos==3) begin
                        width<=width+1'b1;
                        step<=step<<1;
                        state<=GOLOMB;
                    end
                end else state<=BITS;
            end
            GOLOMB: if(bin_ready) begin
                if(val>=step) begin
                    val<=val-step;
                    step<=step<<1;
                    width<=width+1'b1;
                end else state<=width==0 ? after_bits : BITS;
            end
            RUN_PREP: begin
                run_len<=length(val);
                max_len<=length(bound);
                state<=PREFIX;
            end
            PREFIX: if(bin_ready) begin
                if(pos==run_len || pos+1'b1==max_len)
                    state<=run_len<2 ? FINISH : REFINE;
                else pos<=pos+1'b1;
            end
            REFINE: begin
                val<=val-offset;
                if(run_len==max_len) begin
                    bound<=bound-offset;
                    state<=TRUNC;
                end else begin
                    width<=run_len-1'b1;
                    state<=BITS;
                end
            end
            DELTA: if(bin_ready) begin
                if(val==0) state<=after_bits;
                else begin
                    val<=val-1'b1;
                    pos<=pos+1'b1;
                    if(pos==4) begin
                        width<=0;
                        step<=1;
                        state<=GOLOMB;
                    end
                end
            end
            SINGLE,SIGN: if(bin_ready) state<=FINISH;
            default: state<=IDLE;
        endcase
    end
endmodule
