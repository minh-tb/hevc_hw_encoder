`timescale 1ns / 1ps
// One candidate per bucket. Index by the first three luma samples, then
// check an independent tag including the fourth. Store 8x8 coordinates.
// A reconstruction is searchable only after every active component commits.
module ibc_directory (
    input wire clk, rst_n, frame_start, enable,
    input wire ctu_start, scope_start,
    input wire [5:0] ctu_x, ctu_y,
    input wire [1:0] chroma,
    input wire pixel_valid,
    input wire [1:0] pixel_comp,
    input wire [5:0] pixel_x, pixel_y,
    input wire [9:0] pixel,
    input wire query,
    input wire [39:0] query_samples,
    output wire ready,
    output reg result_valid,
    output wire hit,
    output wire [8:0] ref_x, ref_y
);
    function [19:0] tap;
        input [1:0] which;
        input [9:0] pel;
        begin
            case (which)
                0: tap = {10'd0,pel};
                1: tap = {pel,pel[6:0],pel[9:7]};
                2: tap = {pel[7:0],pel[9:8],pel[4:0],pel[9:5]};
                default: tap = {pel[2:0],pel[9:3],10'd0};
            endcase
        end
    endfunction
    wire [19:0] key = tap(0,query_samples[9:0]) ^ tap(1,query_samples[19:10]) ^
                      tap(2,query_samples[29:20]) ^ tap(3,query_samples[39:30]);

    // Minimum CU alignment guarantees complete 8x8 regions at partial CTUs.
    // Each 4:2:0 chroma plane contributes 16 samples to its luma region.
    wire [5:0] region = chroma == 1 && pixel_comp != 0 ?
                         {pixel_y[4:2],pixel_x[4:2]} : {pixel_y[5:3],pixel_x[5:3]};
    wire [7:0] last = chroma == 0 ? 63 : chroma == 1 ? 95 : 191;
    reg [63:0] touched;
    reg [11:0] origin, scope;
    (* ram_style = "distributed" *) reg [27:0] partial [0:63];
    wire [27:0] previous = touched[region] ? partial[region] : 0;
    wire anchor = pixel_comp == 0 && pixel_y[2:0] == 0 && !pixel_x[2];
    wire [19:0] signature = previous[19:0] ^ (anchor ? tap(pixel_x[1:0],pixel) : 20'b0);
    reg publish;
    reg [9:0] bucket;
    reg [40:0] entry;
    always @(posedge clk) begin
        publish <= 0;
        if (!rst_n || !enable || frame_start) begin
            touched <= 0;
            scope <= 0;
        end else if (ctu_start) begin
            origin <= {ctu_y,ctu_x};
            if (scope_start) scope <= {ctu_y,ctu_x};
            touched <= 0;
        end else if (pixel_valid) begin
            touched[region] <= 1;
            partial[region] <= {previous[27:20]+8'd1,signature};
            publish <= previous[27:20] == last;
            bucket <= signature[9:0];
            entry <= {1'b1,scope,signature[19:10],origin[11:6],region[5:3],origin[5:0],region[2:0]};
        end
    end

    // Sweep the valid bits during the first CTU input load. Avoid a mass
    // reset of BRAM. A publication wins a same-address lookup collision.
    (* ram_style = "block" *) reg [40:0] directory [0:1023];
    reg clearing;
    reg [9:0] cursor, lookup_tag;
    reg [40:0] result;
    assign ready = enable && !frame_start && !clearing && !publish;
    assign {ref_y,ref_x} = result[17:0];
    assign hit = result_valid && result[40:18] == {1'b1,scope,lookup_tag};
    always @(posedge clk) begin
        if (clearing) directory[cursor] <= 0;
        else if (publish) directory[bucket] <= entry;
        if (ready && query) begin
            result <= directory[key[9:0]];
            lookup_tag <= key[19:10];
        end
        result_valid <= rst_n && ready && query;
        if (!rst_n || frame_start || !enable) begin
            clearing <= enable;
            cursor <= 0;
        end else if (clearing) begin
            cursor <= cursor + 1'b1;
            if (&cursor) clearing <= 0;
        end
    end
endmodule
