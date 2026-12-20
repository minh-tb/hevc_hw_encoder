`timescale 1ns/1ps
// H.265 equation 8-79 and 9.3.2.4/5. All commands belong to the
// frontend. The delayed CABAC reader has no port on the predictor.
// Three banks let a WPP row snapshot survive arbitrary subsequent CUs.
module palette_predictor (
    input wire clk, rst_n,
    input wire clear, save, restore,
    input wire [6:0] read_idx,
    output wire [29:0] entry,
    output reg [7:0] size,
    input wire put,
    input wire [5:0] write_idx,
    input wire [29:0] new_entry,
    input wire commit,
    input wire [6:0] current_size,
    input wire [127:0] reused,
    output reg busy
);
    (* ram_style="distributed" *) reg [29:0] entries [0:383];
    reg [1:0] live, snapshot;
    reg [7:0] saved_size;
    wire [1:0] spare = live!=0 && snapshot!=0 ? 0 :
                       live!=1 && snapshot!=1 ? 1 : 2;
    reg [127:0] skip;
    reg [6:0] src;
    reg [7:0] dst;
    reg save_pending;
    wire [6:0] lookup = busy ? src : read_idx;
    assign entry = entries[{live,lookup}];
    wire [7:0] next_size = dst + (skip[0] ? 8'd0 : 8'd1);
    wire finish = {1'b0,src}+8'd1==size || next_size==128;

    // Trial writes are speculative. Only commit changes the visible bank.
    // Current entries already include the reused prefix in predictor order.
    always @(posedge clk) begin
        if(busy ? !skip[0] : put)
            entries[{spare,busy ? dst[6:0] : {1'b0,write_idx}}] <= busy ? entry : new_entry;
    end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            live<=0; snapshot<=0; size<=0; saved_size<=0; busy<=0;
            src<=0; dst<=0; skip<=0; save_pending<=0;
        end else if(clear) begin
            live<=0; snapshot<=0; size<=0; saved_size<=0; busy<=0;
        end else if(busy) begin
            skip<={1'b0,skip[127:1]};
            src<=src+1'b1;
            dst<=next_size;
            if(finish) begin
                live<=spare;
                size<=next_size;
                busy<=0;
                if(save_pending) begin snapshot<=spare; saved_size<=next_size; end
            end
        end else if(restore) begin
            live<=snapshot;
            size<=saved_size;
        end else if(commit) begin
            if(size==0) begin
                live<=spare;
                size<={1'b0,current_size};
                if(save) begin snapshot<=spare; saved_size<={1'b0,current_size}; end
            end else begin
                busy<=1;
                src<=0;
                dst<={1'b0,current_size};
                skip<=reused;
                save_pending<=save;
            end
        end else if(save) begin
            snapshot<=live;
            saved_size<=size;
        end
    end
endmodule
