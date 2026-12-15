`timescale 1ns / 1ps

// pcm_output.v
// The PCM payload is byte aligned for 4:2:0 Main10 at all three CU sizes.
// Hold the oldest byte while stalled. No context store access during PCM.
module pcm_output(
    input wire clk,rst_n,start,valid,ready,
    input wire [1:0] depth,
    input wire [9:0] pel,
    output wire take,active,byte_valid,
    output wire [7:0] byte_out,
    output reg restart
);
    reg [10:0] remaining;
    reg [17:0] reservoir;
    reg [4:0] bits;
    assign active=remaining!=0 || bits!=0;
    assign take=remaining!=0 && bits<8;
    assign byte_valid=bits>=8;
    assign byte_out=reservoir[17:10];
    always @(posedge clk) begin
        restart<=0;
        if(!rst_n || start) begin
            remaining<=!rst_n ? 0 : depth==1 ? 1536 : depth==2 ? 384 : 96;
            bits<=0;
            reservoir<=0;
        end else if(take && valid) begin
            reservoir<=reservoir | ({pel,8'b0} >> bits);
            remaining<=remaining-1'b1;
            bits<=bits+10;
        end else if(byte_valid && ready) begin
            bits<=bits-8;
            reservoir<=reservoir<<8;
            restart<=remaining==0 && bits==8;
        end
    end
endmodule
