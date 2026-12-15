`timescale 1ns / 1ps
//=============================================================================
// gop_controller.v
// Top-Level GOP Controller (Random Access Main10)
//
// Function:
//   Orchestrates the encoding of a 16-frame GOP according to 
//   encoder_randomaccess_main10.cfg hierarchical B-frame order.
//   Manages POC generation, Slice Types, Temporal IDs, and 
//   Reference Picture List (RPL0 / RPL1) physical slot mapping.
//=============================================================================

`include "parameter_pkg.vh"
`include "hevc_interfaces.vh"

module gop_controller #(
    parameter GOP_STRUCTURE = 0  // 0: IPP, 1: IPBB (Low-Delay B), 2: Hierarchical B
)(
    input  wire                     clk,
    input  wire                     rst_n,

    // Runtime configuration
    input  wire [1:0]               cfg_gop_structure, // 0: IPP, 1: IPBB, 2: Hierarchical B

    // Global control
    input  wire                     encode_start,
    input  wire [15:0]              total_frames,
    output reg                      encode_done,

    // Interface to CTU Raster Scan (Frame Start Trigger)
    input wire multi_ref,lt_enable,
    input wire [7:0] lt_interval,
    output wire [31:0] st_rps,
    output wire [5:0] st_length,
    output wire lt_present,lt_used,
    output wire [15:0] lt_poc,
    output wire source_request,
    input wire source_ready,
    output reg                      frame_start,
    input  wire                     frame_done,
    output reg  [15:0]               frame_poc,
    output reg  [1:0]               frame_slice_type,
    
    // NAL Writer Info
    output reg  [2:0]               temporal_id,
    output reg  [5:0]               nal_type,

    // Interface to frame_store (DPB Slot Management)
    output reg                      alloc_valid,
    input  wire                     alloc_ready,
    output reg  [15:0]               alloc_poc,
    input  wire [2:0]               alloc_slot,

    output reg                      free_valid,
    output reg  [2:0]               free_slot,

    // Reference Picture Lists to frame_store
    output wire [14:0]              ref_l0,
    output wire [14:0]              ref_l1,
    output reg  [2:0]               ref_l0_count,
    output reg  [2:0]               ref_l1_count
);

    // SLICE TYPES
    localparam SLICE_B = 2'd0;
    localparam SLICE_P = 2'd1;
    localparam SLICE_I = 2'd2;

    // NAL TYPES (Subset of HEVC Spec)
    localparam NAL_TRAIL_R    = 6'd1;
    localparam NAL_IDR_W_RADL = 6'd19;
    localparam NAL_CRA_NUT    = 6'd21;

    localparam IDLE=0, PLAN=1, DROP=2, ALLOC=3, SOURCE=4, RUN=5, FINISH=6;
    reg [2:0] state;
    reg [15:0] base_poc,frames_encoded,anchor;
    reg [4:0] rank;
    reg [7:0] age;
    reg [7:0] occupied;
    reg [15:0] slots[0:7];
    reg [2:0] l0,l1,second0,second1;
    assign ref_l0={9'd0,second0,l0};
    assign ref_l1={9'd0,second1,l1};
    wire hierarchy=cfg_gop_structure==2;
    wire multi=multi_ref===1'b1;
    wire idr=frames_encoded==0;
    wire [15:0] remaining=total_frames-1-base_poc;
    wire [4:0] span=remaining>=16 ? 16 : remaining>=8 ? 8 : remaining>=4 ? 4 : remaining>=2 ? 2 : 1;
    wire [7:0] period=lt_interval>=2 ? lt_interval : 2;
    // Balanced GOP schedule. Short tails use the largest power of two that fits.
    // offset, lower and upper bracket, TID, ST retention mask, RPS length and bits
    reg [72:0] schedule;
    always @* begin
        case (span+rank)
            5'd1: schedule={5'd1,5'd0,5'd0,3'd0,17'h00001,6'd7,32'h00000017};
            5'd2: schedule={5'd2,5'd0,5'd0,3'd0,17'h00001,6'd9,32'h00000055};
            5'd3: schedule={5'd1,5'd0,5'd2,3'd1,17'h00005,6'd11,32'h0000012f};
            5'd4: schedule={5'd4,5'd0,5'd0,3'd0,17'h00001,6'd11,32'h00000149};
            5'd5: schedule={5'd2,5'd0,5'd4,3'd1,17'h00011,6'd15,32'h00001255};
            5'd6: schedule={5'd1,5'd0,5'd2,3'd2,17'h00015,6'd15,32'h000013f4};
            5'd7: schedule={5'd3,5'd2,5'd4,3'd2,17'h00015,6'd15,32'h00001ad3};
            5'd8: schedule={5'd8,5'd0,5'd0,3'd0,17'h00001,6'd13,32'h00000511};
            5'd9: schedule={5'd4,5'd0,5'd8,3'd1,17'h00101,6'd19,32'h00012249};
            5'd10: schedule={5'd2,5'd0,5'd4,3'd2,17'h00111,6'd21,32'h0004d548};
            5'd11: schedule={5'd1,5'd0,5'd2,3'd3,17'h00115,6'd23,32'h00113d08};
            5'd12: schedule={5'd3,5'd2,5'd4,3'd3,17'h00115,6'd21,32'h0006f4c8};
            5'd13: schedule={5'd6,5'd4,5'd8,3'd2,17'h00111,6'd21,32'h00069485};
            5'd14: schedule={5'd5,5'd4,5'd6,3'd3,17'h00151,6'd21,32'h0006f234};
            5'd15: schedule={5'd7,5'd6,5'd8,3'd3,17'h00141,6'd17,32'h00006b33};
            5'd16: schedule={5'd16,5'd0,5'd0,3'd0,17'h00001,6'd15,32'h00001421};
            5'd17: schedule={5'd8,5'd0,5'd16,3'd1,17'h10001,6'd23,32'h00121111};
            5'd18: schedule={5'd4,5'd0,5'd8,3'd2,17'h10101,6'd27,32'h01324910};
            5'd19: schedule={5'd2,5'd0,5'd4,3'd3,17'h10111,6'd31,32'h11154810};
            5'd20: schedule={5'd1,5'd0,5'd2,3'd4,17'h10115,6'd31,32'h117d0810};
            5'd21: schedule={5'd3,5'd2,5'd4,3'd4,17'h10115,6'd31,32'h1934c810};
            5'd22: schedule={5'd6,5'd4,5'd8,3'd3,17'h10111,6'd29,32'h06d48510};
            5'd23: schedule={5'd5,5'd4,5'd6,3'd4,17'h10151,6'd31,32'h19323410};
            5'd24: schedule={5'd7,5'd6,5'd8,3'd4,17'h10141,6'd25,32'h006f3310};
            5'd25: schedule={5'd12,5'd8,5'd16,3'd2,17'h10101,6'd27,32'h01a24409};
            5'd26: schedule={5'd10,5'd8,5'd12,3'd3,17'h11101,6'd29,32'h06d44148};
            5'd27: schedule={5'd9,5'd8,5'd10,3'd4,17'h11501,6'd31,32'h19310d08};
            5'd28: schedule={5'd11,5'd10,5'd12,3'd4,17'h11401,6'd25,32'h006f14c8};
            5'd29: schedule={5'd14,5'd12,5'd16,3'd3,17'h11001,6'd23,32'h001a5185};
            5'd30: schedule={5'd13,5'd12,5'd14,3'd4,17'h15001,6'd23,32'h001bc634};
            5'd31: schedule={5'd15,5'd14,5'd16,3'd4,17'h14001,6'd19,32'h0001ac73};
            default: schedule=0;
        endcase
    end
    wire [4:0] pos,lo,hi;
    wire [2:0] tid;
    wire [16:0] keep_mask;
    assign {pos,lo,hi,tid,keep_mask,st_length,st_rps}=schedule;
    wire [15:0] next_poc=idr ? 0 : hierarchy ? base_poc+pos : frames_encoded;
    wire b_slice=hierarchy ? rank!=0 : cfg_gop_structure==1 && frames_encoded>=2;
    assign lt_present=hierarchy && lt_enable && !idr && anchor!=base_poc;
    assign lt_used=lt_present && !b_slice && multi;
    assign lt_poc=anchor;
    wire two=multi && (hierarchy ? b_slice || lt_used : frames_encoded>=2);
    wire [15:0] prev_poc=hierarchy ? base_poc+lo : frames_encoded-1;
    wire [15:0] next_ref=hierarchy ? base_poc+hi : prev_poc;
    wire [15:0] other=hierarchy ? anchor : frames_encoded-2;

    function [2:0] find_slot;
        input [15:0] poc;
        integer j;
        begin
            find_slot=0;
            for (j=0;j<8;j=j+1)
                if (occupied[j] && slots[j]==poc) find_slot=j[2:0];
        end
    endfunction

    // Drop obsolete pictures one at a time, before allocation. A slot remains
    // owned through the final reconstruction, hash and write response.
    reg [7:0] discard;
    reg [2:0] victim;
    integer i;
    always @* begin
        victim=0;
        for (i=0;i<8;i=i+1) begin
            discard[i]=occupied[i] && !(hierarchy ?
                ((slots[i]>=base_poc && slots[i]-base_poc<=16 && keep_mask[slots[i]-base_poc]) ||
                 (lt_present && slots[i]==anchor)) :
                (slots[i]==prev_poc || (two && slots[i]==other)));
            if (discard[i]) victim=i[2:0];
        end
        free_valid=(state==DROP) && |discard;
        free_slot=victim;
        alloc_valid=state==ALLOC;
        alloc_poc=frame_poc;
    end
    assign source_request=state==SOURCE;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state<=IDLE;
            occupied<=0;
            frame_start<=0;
            encode_done<=0;
            frame_poc<=0;
            frame_slice_type<=SLICE_I;
            nal_type<=NAL_IDR_W_RADL;
            temporal_id<=0;
            ref_l0_count<=0; ref_l1_count<=0;
            l0<=0; l1<=0; second0<=0; second1<=0;
            frames_encoded<=0; rank<=0; anchor<=0; age<=0; base_poc<=0;
        end else begin
            frame_start<=0;
            encode_done<=0;
            case (state)
                IDLE: if (encode_start) begin
                    frames_encoded<=0; rank<=0; anchor<=0; age<=0; base_poc<=0;
                    occupied<=0;
                    state<=total_frames==0 ? FINISH : PLAN;
                end
                PLAN: begin
                    frame_poc<=next_poc;
                    frame_slice_type<=idr ? SLICE_I : b_slice ? SLICE_B : SLICE_P;
                    temporal_id<=hierarchy && !idr ? tid : 0;
                    nal_type<=idr ? NAL_IDR_W_RADL : hierarchy && tid==4 ? 6'd0 : NAL_TRAIL_R;
                    l0<=find_slot(prev_poc);
                    l1<=b_slice ? find_slot(next_ref) : 0;
                    second0<=two ? find_slot(hierarchy && b_slice ? next_ref : other) : 0;
                    second1<=two && b_slice ? find_slot(hierarchy ? prev_poc : other) : 0;
                    ref_l0_count<=idr ? 0 : two ? 2 : 1;
                    ref_l1_count<=b_slice ? (two ? 2 : 1) : 0;
                    state<=DROP;
                end
                DROP: if (free_valid) occupied[victim]<=0;
                      else state<=ALLOC;
                ALLOC: if (alloc_ready) begin
                    occupied[alloc_slot]<=1;
                    slots[alloc_slot]<=frame_poc;
                    state<=SOURCE;
                end
                SOURCE: if (source_ready!==1'b0) begin
                    frame_start<=1;
                    state<=RUN;
                end
                RUN: if (frame_done) begin
                    frames_encoded<=frames_encoded+1'b1;
                    if (!idr && hierarchy) begin
                        if (rank==span-1) begin
                            rank<=0;
                            base_poc<=base_poc+span;
                            if (age==period-1) begin
                                anchor<=base_poc+span;
                                age<=0;
                            end else age<=age+1'b1;
                        end else rank<=rank+1'b1;
                    end
                    state<=frames_encoded+1>=total_frames ? FINISH : PLAN;
                end
                FINISH: begin encode_done<=1; state<=IDLE; end
                default: state<=IDLE;
            endcase
        end
    end
endmodule
