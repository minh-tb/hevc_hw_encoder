`timescale 1ns/1ps
// One TU at a time. Minimize the absolute residual sum across the nine
// allowed scales. A zero scale wins ties. Replay supplies the transform
// and RDPCM with identical corrected residuals. Alpha remains valid through
// inverse reconstruction, including blocks whose decoded residual is zero.
module ccp_residual (
    input wire clk, rst_n, in_valid, in_last,
    input wire [4:0] x, y,
    input wire [2:0] log2_size,
    input wire signed [15:0] luma, chroma, decoded,
    output reg [3:0] alpha, // {sign,log2_res_scale_abs_plus1}
    output reg out_valid, out_last,
    output reg [4:0] out_x, out_y,
    output wire signed [15:0] residual, reconstructed
);
    function automatic signed [16:0] scale(input signed [15:0] value, input [3:0] code);
        reg signed [16:0] v;
        begin
            // Negate before shifting so negative odd products round down.
            v = code[3] ? -$signed({value[15],value}) : $signed({value[15],value});
            case (code[2:0])
                1: scale = v >>> 3;
                2: scale = v >>> 2;
                3: scale = v >>> 1;
                4: scale = v;
                default: scale = 0;
            endcase
        end
    endfunction
    function automatic signed [15:0] clip(input signed [17:0] v);
        clip = v > 32767 ? 16'sh7fff : v < -32768 ? 16'sh8000 : v[15:0];
    endfunction
    assign reconstructed = clip(decoded + scale(luma,alpha));

    (* ram_style = "block" *) reg [31:0] pairs [0:1023];
    reg [31:0] pair_q;
    reg [4:0] col, row;
    reg replay;
    always @(posedge clk) begin
        if (in_valid) pairs[{y,x}] <= {chroma,luma};
        if (replay) pair_q <= pairs[{row,col}];
    end
    assign residual = clip($signed(pair_q[31:16]) - scale(pair_q[15:0],alpha));

    reg valid_q, last_q, first_q;
    reg [25:0] cost [0:8];
    reg [16:0] error_q [0:8];
    // Do not select an out-of-range difference. The bound also leaves
    // room for a subsequent signed 16-bit directional difference.
    genvar i;
    generate for (i=0;i<9;i=i+1) begin : candidate
        localparam [3:0] CODE = i < 5 ? i : i+4;
        wire signed [17:0] diff = chroma - scale(luma,CODE);
        wire [16:0] magnitude = diff < 0 ? -diff : diff;
        always @(posedge clk) begin
            if (in_valid) error_q[i] <= magnitude;
            if (valid_q) begin
                if (error_q[i] > 16383) cost[i] <= {26{1'b1}};
                else if (first_q) cost[i] <= error_q[i];
                else if (!cost[i][25]) cost[i] <= cost[i] + error_q[i];
            end
        end
    end endgenerate

    reg [3:0] index;
    reg [25:0] best;
    wire [4:0] edge_pos = (6'd1 << log2_size) - 1'b1;
    wire last = col == edge_pos && row == edge_pos;
    always @(posedge clk) begin
        if (!rst_n) begin
            index <= 0;
            valid_q <= 0;
            last_q <= 0;
            first_q <= 0;
            replay <= 0;
            out_valid <= 0;
            out_last <= 0;
            alpha <= 0;
        end else begin
            valid_q <= in_valid;
            last_q <= in_last;
            first_q <= x == 0 && y == 0;
            out_valid <= replay;
            out_last <= replay && last;
            out_x <= col;
            out_y <= row;
            if (valid_q && last_q) begin
                index <= 1;
                alpha <= 0;
            end else if (index != 0) begin
                if (index == 1 || cost[index-1] < best) begin
                    best <= cost[index-1];
                    alpha <= (index <= 5) ? index-1'b1 : index+4'd3;
                end
                if (index == 9) begin
                    index <= 0;
                    col <= 0;
                    row <= 0;
                    replay <= 1;
                end else index <= index+1'b1;
            end else if (replay) begin
                col <= col == edge_pos ? 0 : col+1'b1;
                if (col == edge_pos) row <= row+1'b1;
                if (last) replay <= 0;
            end
        end
    end
endmodule
