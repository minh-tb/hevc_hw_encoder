`timescale 1ns/1ps
// Palette predictor runs, new entries and escape presence (7.3.8.13).
// All bins here are bypass-coded. The descriptor belongs to the frontend
// and stays stable through done. entry_data has one clock of read latency.
module palette_header (
    input wire clk, rst_n, start, mono, ten_bit, escapes,
    input wire [7:0] pred_size,
    input wire [6:0] size, num_reused,
    input wire [127:0] reused,
    output reg [5:0] entry_addr,
    input wire [29:0] entry_data,
    input wire bin_ready,
    output wire bin_valid, bin_value, done
);
    localparam [3:0] IDLE=0, PRED=1, COUNT=2, PREFIX=3, SUFFIX=4,
                     FIRST=5, READ=6, SAMPLE=7, FLAG=8, FINISH=9;
    reg [3:0] state, resume_state;
    reg [7:0] left;
    reg [127:0] mask;
    reg [6:0] needed, gap;
    reg [7:0] value, step;
    reg [3:0] bit_idx;
    reg [1:0] comp;
    wire [9:0] component=comp==0 ? entry_data[9:0] :
                         comp==1 ? entry_data[19:10] : entry_data[29:20];
    wire more=value>=step;
    assign done=state==FINISH;
    assign bin_valid=state==PREFIX || state==SUFFIX || state==SAMPLE || state==FLAG;
    assign bin_value=state==PREFIX ? more :
                     state==SUFFIX ? value[bit_idx[2:0]] :
                     state==SAMPLE ? component[bit_idx] : escapes;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=IDLE;
            entry_addr<=0;
        end else case(state)
            IDLE: if(start) begin
                mask<=reused;
                left<=pred_size;
                needed<=num_reused;
                gap<=0;
                state<=PRED;
            end
            PRED: begin
                step<=1;
                bit_idx<=0;
                if(left==0 || (num_reused==64 && needed==0)) state<=COUNT;
                else if(needed==0) begin
                    value<=1; // end of predictor reuse
                    resume_state<=COUNT;
                    state<=PREFIX;
                end else begin
                    left<=left-1'b1;
                    mask<={1'b0,mask[127:1]};
                    if(mask[0]) begin
                        value<=gap==0 ? 8'd0 : {1'b0,gap}+1'b1;
                        gap<=0;
                        needed<=needed-1'b1;
                        resume_state<=PRED;
                        state<=PREFIX;
                    end else gap<=gap+1'b1;
                end
            end
            COUNT: begin
                value<={1'b0,size}-{1'b0,num_reused};
                step<=1;
                bit_idx<=0;
                resume_state<=FIRST;
                state<=num_reused==64 ? FIRST : PREFIX;
            end
            PREFIX: if(bin_ready) begin
                if(more) begin
                    value<=value-step;
                    step<=step<<1;
                    bit_idx<=bit_idx+1'b1;
                end else if(bit_idx==0) state<=resume_state;
                else begin
                    bit_idx<=bit_idx-1'b1;
                    state<=SUFFIX;
                end
            end
            SUFFIX: if(bin_ready) begin
                if(bit_idx==0) state<=resume_state;
                else bit_idx<=bit_idx-1'b1;
            end
            FIRST: begin
                comp<=0;
                entry_addr<=num_reused[5:0];
                state<=size==0 ? FINISH : size==num_reused ? FLAG : READ;
            end
            READ: begin
                bit_idx<=ten_bit ? 9 : 7;
                state<=SAMPLE;
            end
            SAMPLE: if(bin_ready) begin
                if(bit_idx!=0) bit_idx<=bit_idx-1'b1;
                else if({1'b0,entry_addr}+7'd1!=size) begin
                    entry_addr<=entry_addr+1'b1;
                    state<=READ;
                end else if(mono || comp==2) state<=FLAG;
                else begin
                    comp<=comp+1'b1;
                    entry_addr<=num_reused[5:0];
                    state<=READ;
                end
            end
            FLAG: if(bin_ready) state<=FINISH;
            default: state<=IDLE;
        endcase
    end
endmodule
