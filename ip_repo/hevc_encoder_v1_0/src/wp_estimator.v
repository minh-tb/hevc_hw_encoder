`timescale 1ns/1ps

// Estimate frame weights from the unfiltered input means and the original
// means retained per physical DPB slot. L0 precedes L1, Y precedes Cb and Cr.
module wp_estimator #(
    parameter PIXEL_WIDTH = 10,
    parameter PREPARE_MEANS = (PIXEL_WIDTH == 12)
) (
    input wire clk, accept, frame_start,
    input wire [3:0] sample_depth,
    input wire [3*PIXEL_WIDTH-1:0] source_mean,
    input wire [2:0] write_slot,
    input wire [5:0] ref_l0, ref_l1,
    output wire [191:0] weights
);
    reg [3*PIXEL_WIDTH-1:0] ref_mean[0:7];
    reg [47:0] pred_weight[0:3];
    assign weights = {pred_weight[3],pred_weight[2],pred_weight[1],pred_weight[0]};

    // Bounded gain estimate from the source picture means. Model the
    // remaining DC shift in 8-bit offset units. Retain means per DPB slot
    // so original-ring recycling cannot replace an anchor's statistics.
    function automatic [7:0] estimate_gain;
        input [PIXEL_WIDTH-1:0] cur,prev;
        integer threshold;
        begin
            threshold = 2 << (sample_depth - 8);
            estimate_gain = cur > prev+threshold ? 68 : cur+threshold < prev ? 60 :
                            cur > prev ? 65 : cur < prev ? 63 : 64;
        end
    endfunction

    function automatic [15:0] estimate_tap;
        input [PIXEL_WIDTH-1:0] cur,prev;
        input [7:0] gain_code;
        input chroma;
        integer gain,offset,delta,scale;
        // Offsets in pred_weight_table are in eight-bit units.
        begin
            scale = sample_depth-8;
            gain = gain_code;
            // Fit the chroma DC shift around midpoint 128 (Eq. 7-57).
            delta=($signed({1'b0,cur})-$signed({1'b0,prev})+((1<<scale)>>1))>>>scale;
            offset=chroma ? delta+128-((128*gain)>>>6) :
                ($signed({1'b0,cur})*64-$signed({1'b0,prev})*gain+(32<<scale))>>>(6+scale);
            if (offset>127) offset=127;
            if (offset< -128) offset=-128;
            estimate_tap={offset[7:0],gain[7:0]};
        end
    endfunction

    // SOURCE accepts the picture one edge before the GOP raises frame_start.
    // Capture both ring reads and gain comparisons before the offset DSPs.
    // The DPB and slice table still commit together at frame_start.
    reg [3*PIXEL_WIDTH-1:0] captured_mean;
    always @(posedge clk) if (accept) captured_mean <= source_mean;
    wire [3*PIXEL_WIDTH-1:0] picture_mean =
        PREPARE_MEANS ? captured_mean : source_mean;
    always @(posedge clk) if (frame_start) ref_mean[write_slot] <= picture_mean;

    genvar wp_ref, wp_comp;
    generate for (wp_ref=0; wp_ref<4; wp_ref=wp_ref+1) begin : prepare_reference
        wire [11:0] slots = {ref_l1[5:0],ref_l0[5:0]};
        wire [2:0] slot = slots[3*wp_ref +: 3];
        wire [3*PIXEL_WIDTH-1:0] anchor = ref_mean[slot];
        for (wp_comp=0; wp_comp<3; wp_comp=wp_comp+1) begin : component
            wire [PIXEL_WIDTH-1:0] cur = source_mean[PIXEL_WIDTH*wp_comp +: PIXEL_WIDTH];
            wire [PIXEL_WIDTH-1:0] prev = anchor[PIXEL_WIDTH*wp_comp +: PIXEL_WIDTH];
            wire [7:0] gain = estimate_gain(cur,prev);
            reg [PIXEL_WIDTH-1:0] prev_q;
            reg [7:0] gain_q;
            always @(posedge clk) if (accept) begin
                prev_q <= prev;
                gain_q <= gain;
            end
            always @(posedge clk) if (frame_start)
                pred_weight[wp_ref][16*wp_comp +: 16] <= estimate_tap(
                    picture_mean[PIXEL_WIDTH*wp_comp +: PIXEL_WIDTH],
                    PREPARE_MEANS ? prev_q : prev,
                    PREPARE_MEANS ? gain_q : gain, wp_comp!=0);
        end
    end endgenerate
endmodule
