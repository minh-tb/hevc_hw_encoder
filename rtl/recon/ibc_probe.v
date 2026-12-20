`timescale 1ns / 1ps
// Prefetch the first 4x4 of an aligned, committed 8x8 luma candidate.
// The directory checks the slice/tile scope and waits for all components.
// This stage checks the seed only. A larger PU or a fractional chroma
// footprint requires a separate check of both extended corners.
module ibc_probe (
    input wire clk, rst_n, frame_start, enable, start, accept,
    input wire [8:0] x, y,
    input wire [5:0] cols,
    input wire [39:0] samples,
    output wire done,
    output reg match,
    output reg [8:0] candidate_x, candidate_y,
    output wire query,
    input wire ready, result_valid, hit,
    input wire [8:0] ref_x, ref_y,
    output wire req_valid,
    input wire req_ready,
    output reg [11:0] req_ctu,
    output wire [3:0] req_x, req_y,
    input wire rsp_valid,
    output wire rsp_ready,
    input wire [159:0] rsp_data
);
    localparam IDLE=0, LOOKUP=1, CHECK=2, ADDRESS=3, ISSUE=4, RECEIVE=5, HOLD=6, COMPARE=7;
    reg [2:0] state;
    reg [39:0] source;
    // A successfully verified reconstruction is immutable within this
    // picture. Only reuse it after a fresh directory and order check.
    reg cache_valid;
    reg [57:0] cache;
    reg [39:0] returned;
    wire reuse = cache_valid && cache == {candidate_y,candidate_x,source};
    reg [11:0] row;
    reg [8:0] cur_x,cur_y;
    wire [5:0] cx=cur_x[8:3],cy=cur_y[8:3],rx=candidate_x[8:3],ry=candidate_y[8:3];
    wire [5:0] cur_z={cur_y[2],cur_x[2],cur_y[1],cur_x[1],cur_y[0],cur_x[0]};
    wire [5:0] ref_z={candidate_y[2],candidate_x[2],candidate_y[1],candidate_x[1],candidate_y[0],candidate_x[0]};
    // H.265 6.4.1, 8.5.3.2.1. For an aligned 8x8 seed each corner
    // belongs to the same CTU. Equation 8-106 becomes rx+ry <= cx+cy.
    wire prior = ry < cy || (ry == cy && (rx < cx || (rx == cx && ref_z < cur_z)));
    wire reach = {1'b0,rx}+{1'b0,ry} <= {1'b0,cx}+{1'b0,cy};
    assign done = !enable || state == HOLD;
    assign query = enable && state == IDLE && start && ready;
    assign req_valid = state == ISSUE;
    assign req_x = {candidate_x[2:0],1'b0};
    assign req_y = {candidate_y[2:0],1'b0};
    assign rsp_ready = state == RECEIVE;

    always @(posedge clk) begin
        if (!rst_n || !enable || frame_start) begin
            state <= IDLE;
            match <= 0;
            cache_valid <= 0;
        end else case (state)
            IDLE: if (query) begin
                source <= samples;
                cur_x <= x;
                cur_y <= y;
                state <= LOOKUP;
            end
            LOOKUP: if (result_valid) begin
                candidate_x <= ref_x;
                candidate_y <= ref_y;
                state <= hit ? CHECK : HOLD;
            end
            CHECK: begin
                row <= ry * cols;
                state <= prior && reach ? ADDRESS : HOLD;
            end
            ADDRESS: begin
                req_ctu <= row + {6'b0,rx};
                match <= reuse;
                state <= reuse ? HOLD : ISSUE;
            end
            ISSUE: if (req_ready) state <= RECEIVE;
            RECEIVE: if (rsp_valid) begin
                returned <= rsp_data[39:0];
                state <= COMPARE;
            end
            COMPARE: begin
                match <= returned == source;
                if (returned == source) begin
                    cache_valid <= 1;
                    cache <= {candidate_y,candidate_x,source};
                end
                state <= HOLD;
            end
            HOLD: if (accept) begin
                match <= 0;
                state <= IDLE;
            end
            default: state <= IDLE;
        endcase
    end
endmodule
