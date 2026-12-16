// H.265 D.3.19 checksum, type 2. Walk the committed, uncropped DDR slot
// in 64-sample runs. frame_store arbitrates this port with final MC.
module pic_hash_calc #(
    parameter FRAME_WIDTH = 128, FRAME_HEIGHT = 128, PIXEL_WIDTH = 10
)(
    input wire clk, rst_n, frame_clear, start,
    output reg active, output reg hash_valid,
    output reg [31:0] hash_y, hash_cb, hash_cr,
    output reg [1:0] comp,
    output reg [11:0] x, y,
    output wire [6:0] count,
    output wire request, input wire ready, valid, last,
    input wire [PIXEL_WIDTH-1:0] pixel,
    input wire [1:0] depth_code,
    input wire [1:0] chroma_format,
    input wire [11:0] active_width,
    input wire [11:0] active_height
);
    wire mono = chroma_format == 0;
`ifdef SYNTHESIS
    wire [11:0] eff_w = (active_width  != 12'd0) ? active_width  : FRAME_WIDTH[11:0];
    wire [11:0] eff_h = (active_height != 12'd0) ? active_height : FRAME_HEIGHT[11:0];
`else
    wire aw_k = (^active_width  === 1'b0) || (^active_width  === 1'b1);
    wire ah_k = (^active_height === 1'b0) || (^active_height === 1'b1);
    wire [11:0] eff_w = (aw_k && (active_width  != 12'd0)) ? active_width  : FRAME_WIDTH[11:0];
    wire [11:0] eff_h = (ah_k && (active_height != 12'd0)) ? active_height : FRAME_HEIGHT[11:0];
`endif
    reg streaming;
    wire [11:0] width = (comp == 2'd0 || chroma_format == 3) ? eff_w : {1'b0, eff_w[11:1]};
    wire [11:0] height = (comp == 2'd0 || chroma_format != 1) ? eff_h : {1'b0, eff_h[11:1]};
    wire [11:0] remaining = width-x;
    assign count = remaining > 64 ? 7'd64 : remaining[6:0];
    assign request = active && !streaming;
    wire [7:0] mask = x[7:0] ^ y[7:0] ^ {4'd0,x[11:8]} ^ {4'd0,y[11:8]};
    // HM checksums each byte separately. An 8-bit sample has no high byte.
    wire [7:0] high_byte = pixel >> 8;
    wire omit_high = (PIXEL_WIDTH > 10) && (depth_code == 2'd0);
    wire [8:0] addend = {1'b0,pixel[7:0]^mask} +
                        (omit_high ? 9'd0 : {1'b0,high_byte^mask});
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active<=0; streaming<=0; hash_valid<=0;
            comp<=0; x<=0; y<=0; hash_y<=0; hash_cb<=0; hash_cr<=0;
        end else if (frame_clear) begin
            active<=0; streaming<=0; hash_valid<=0;
            comp<=0; x<=0; y<=0; hash_y<=0; hash_cb<=0; hash_cr<=0;
        end else if (!active) begin
            if (start && !hash_valid) active<=1;
        end else begin
            if (request && ready) streaming<=1;
            if (streaming && valid) begin
                if (last) streaming<=0;
                case (comp)
                    0: hash_y<=hash_y+addend;
                    1: hash_cb<=hash_cb+addend;
                    2: hash_cr<=hash_cr+addend;
                    default: ;
                endcase
                if (x == width-1) begin
                    x<=0;
                    if (y == height-1) begin
                        y<=0;
                        if (mono || comp==2) begin active<=0; hash_valid<=1; end
                        else comp<=comp+1'b1;
                    end else y<=y+1'b1;
                end else x<=x+1'b1;
            end
        end
    end
endmodule
