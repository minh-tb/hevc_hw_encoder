`timescale 1ns/1ps
// Bound the cost of multi-entry Palette by planar raw size. Use the same
// 10-bit SAD domain and Q8 lambda as motion decisions. The rate estimate
// charges a header, colour payload, index and run prefix, and escape levels.
// A bypass candidate competes on rate alone, with no distortion trade-off.
module palette_cost (
    input wire clk, rst_n, decided, accept,
    input wire bypass, ten_bit,
    input wire [1:0] chroma,
    input wire [5:0] side,
    input wire [6:0] size, reuse_count,
    input wire [10:0] runs,
    input wire [11:0] escapes,
    input wire [21:0] sad,
    input wire [27:0] lambda_q8,
    input wire [31:0] normal_cost,
    output wire valid,
    output reg win
);
    localparam [2:0] IDLE=0, TERMS=1, SUM=2, PRICE=3, SCORE=4, COMPARE=5, HOLD=6;
    reg [2:0] state;
    assign valid=state==HOLD;
    wire [6:0] symbols=size+{6'd0,escapes!=0};
    wire [3:0] run_bits=symbols>64 ? 10 : symbols>32 ? 9 :
        symbols>16 ? 8 : symbols>8 ? 7 : symbols>4 ? 6 :
        symbols>2 ? 5 : symbols>1 ? 4 : 3;
    wire [4:0] entry_bits=chroma==0 ? (ten_bit ? 10 : 8) : (ten_bit ? 30 : 24);
    wire [10:0] area=side==32 ? 1024 : side==16 ? 256 : 64;
    wire [4:0] pixel_bits=chroma==1 ? (ten_bit ? 15 : 12) : entry_bits;
    reg [3:0] run_width;
    reg [6:0] new_count;
    reg [15:0] raw, run_rate, escape_rate, header;
    reg [15:0] rate;
    reg [43:0] price;
    reg [36:0] cost;
    always @(posedge clk) begin
        if(!rst_n || accept) begin
            state<=IDLE;
            win<=0;
        end else case(state)
            IDLE: if(decided) begin
                run_width<=run_bits;
                new_count<=size-reuse_count;
                raw<=area*pixel_bits;
                state<=TERMS;
            end
            TERMS: begin
                header<=16'd12+new_count*entry_bits+{8'd0,reuse_count,1'b0};
                run_rate<=runs*run_width;
                escape_rate<=escapes*(ten_bit ? 4'd12 : 4'd10);
                state<=SUM;
            end
            SUM: begin
                rate<=header+run_rate+escape_rate;
                state<=PRICE;
            end
            PRICE: begin
                price<=rate*lambda_q8;
                state<=SCORE;
            end
            SCORE: begin
                cost<={1'b0,price[43:8]}+price[7]+
                      (ten_bit ? {15'd0,sad} : {13'd0,sad,2'd0});
                state<=COMPARE;
            end
            COMPARE: begin
                win<=size!=0 && rate<raw && (bypass || cost<{5'd0,normal_cost});
                state<=HOLD;
            end
            HOLD: state<=HOLD;
            default: state<=IDLE;
        endcase
    end
endmodule
