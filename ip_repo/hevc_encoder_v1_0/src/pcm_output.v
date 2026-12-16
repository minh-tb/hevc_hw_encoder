`timescale 1ns / 1ps

// pcm_output.v
// The PCM payload is byte aligned for all supported chroma formats at 8, 10 and 12 bits at all three CU sizes.
// Hold the oldest byte while stalled. No context store access during PCM.
module pcm_output #(parameter PIXEL_WIDTH=10) (
    input wire clk,rst_n,start,valid,ready,
    input wire [1:0] depth,
    input wire [PIXEL_WIDTH-1:0] pel,
    input wire [1:0] depth_code,
    input wire [1:0] chroma_format,
    output wire take,active,byte_valid,
    output wire [7:0] byte_out,
    output reg restart
);
    wire [11:0] samples;
    pcm_sample_count u_samples(.chroma_format(chroma_format),
        .log2_size(3'd6 - {1'b0,depth}), .samples(samples));
    reg [11:0] remaining;
    reg [19:0] reservoir;
    reg [3:0] sample_bits;
    wire [11:0] sample = {{(12-PIXEL_WIDTH){1'b0}},pel};
    wire [11:0] aligned = sample_bits == 8 ? {sample[7:0],4'd0} :
                          sample_bits == 10 ? {sample[9:0],2'd0} : sample;
    reg [4:0] bits;
    assign active=remaining!=0 || bits!=0;
    assign take=remaining!=0 && bits<8;
    assign byte_valid=bits>=8;
    assign byte_out=reservoir[19:12];
    always @(posedge clk) begin
        restart<=0;
        if(!rst_n || start) begin
            case(depth_code)
                0: sample_bits<=8;
                2: sample_bits<=12;
                default: sample_bits<=10;
            endcase
            remaining<=!rst_n ? 0 : samples;
            bits<=0;
            reservoir<=0;
        end else if(take && valid) begin
            reservoir<=reservoir | ({aligned,8'b0} >> bits);
            remaining<=remaining-1'b1;
            bits<=bits+sample_bits;
        end else if(byte_valid && ready) begin
            bits<=bits-8;
            reservoir<=reservoir<<8;
            restart<=remaining==0 && bits==8;
        end
    end
endmodule
