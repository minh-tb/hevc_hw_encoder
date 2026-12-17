`timescale 1ns / 1ps
//=============================================================================
// rbsp_bit_packer.v
// Synthesizable Bit-to-Byte RBSP Stream Serializer (ITU-T H.265 Clause 7.2)
// Supports fixed-width u(n), Exp-Golomb ue(v), signed se(v), and RBSP alignment.
//=============================================================================

module rbsp_bit_packer (
    input  wire        clk,
    input  wire        rst_n,

    input  wire        init,

    input  wire        cmd_valid,
    output wire        cmd_ready,
    input  wire [1:0]  cmd_type,       // 0=u(n), 1=ue(v), 2=se(v), 3=rbsp_align
    input  wire [31:0] cmd_val,
    input  wire [5:0]  cmd_nbits,      // 1..32 for cmd_type==0
    input  wire        cmd_emit_last,  // assert rbsp_last on final byte after align

    output wire        rbsp_valid,
    input  wire        rbsp_ready,
    output wire [7:0]  rbsp_byte,
    output wire        rbsp_last,
    output wire        packer_idle
);

    localparam [1:0] CMD_BITS  = 2'd0;
    localparam [1:0] CMD_UE    = 2'd1;
    localparam [1:0] CMD_SE    = 2'd2;
    localparam [1:0] CMD_ALIGN = 2'd3;

    // Buffer holds up to 7 residual bits + max 33-bit command = 40 bits (48b safe)
    reg [47:0] bit_buf;
    reg [5:0]  bit_cnt;
    reg        pending_last;

    // Drain whenever at least one full byte is buffered
    assign rbsp_valid  = (bit_cnt >= 6'd8);
    assign rbsp_byte   = bit_buf[47:40];
    assign rbsp_last   = pending_last && (bit_cnt == 6'd8);
    // Accept next command only after buffered full bytes drain (< 8 residual bits)
    assign cmd_ready   = (bit_cnt < 6'd8) && !init;
    assign packer_idle = (bit_cnt == 6'd0);

    // Combinational command encoding -> (add_len[5:0], add_bits[32:0])
    wire signed [15:0] se_in_val = $signed(cmd_val[15:0]);
    wire [15:0]        se_neg_abs = -se_in_val;
    wire [15:0]        se_to_ue = (se_in_val <= 16'sd0)
                                ? {se_neg_abs[14:0], 1'b0}
                                : ({se_in_val[14:0], 1'b0} - 16'd1);
    wire [15:0]        ue_sym = (cmd_type == CMD_SE) ? se_to_ue : cmd_val[15:0];
    wire [16:0]        ue_code_num = {1'b0, ue_sym} + 17'd1;

    function automatic [4:0] find_msb17;
        input [16:0] val;
        integer idx;
        begin
            find_msb17 = 5'd0;
            for (idx = 0; idx < 17; idx = idx + 1) begin
                if (val[idx])
                    find_msb17 = idx[4:0];
            end
        end
    endfunction

    wire [4:0]  ue_k      = find_msb17(ue_code_num);
    wire [5:0]  ue_len    = {ue_k, 1'b0} + 6'd1; // 2*k + 1 (1..33)
    wire [32:0] bits_mask = (cmd_nbits >= 6'd32) ? 33'h0_FFFF_FFFF
                                                 : ((33'd1 << cmd_nbits) - 33'd1);
    wire [2:0]  align_pad = 3'd7 - bit_cnt[2:0]; // 0..7 zeros after leading stop-1

    reg  [5:0]  add_len;
    reg  [32:0] add_bits;
    always @(*) begin
        add_len  = 6'd0;
        add_bits = 33'd0;
        case (cmd_type)
            CMD_BITS: begin
                add_len  = (cmd_nbits > 6'd32) ? 6'd32 : cmd_nbits;
                add_bits = {1'b0, cmd_val} & bits_mask;
            end
            CMD_UE,
            CMD_SE: begin
                add_len  = ue_len;
                add_bits = {16'd0, ue_code_num};
            end
            CMD_ALIGN: begin
                add_len  = {3'd0, align_pad} + 6'd1;
                add_bits = (33'd1 << align_pad);
            end
        endcase
    end

    wire [5:0] shift_amt = 6'd48 - bit_cnt - add_len;
    wire [47:0] packed_add = {15'd0, add_bits} << shift_amt;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bit_buf      <= 48'd0;
            bit_cnt      <= 6'd0;
            pending_last <= 1'b0;
        end else if (init) begin
            bit_buf      <= 48'd0;
            bit_cnt      <= 6'd0;
            pending_last <= 1'b0;
        end else if (cmd_valid && cmd_ready) begin
            bit_buf <= bit_buf | packed_add;
            bit_cnt <= bit_cnt + add_len;
            if (cmd_type == CMD_ALIGN)
                pending_last <= cmd_emit_last;
        end else if (rbsp_valid && rbsp_ready) begin
            bit_buf <= bit_buf << 8;
            bit_cnt <= bit_cnt - 6'd8;
            if (bit_cnt == 6'd8)
                pending_last <= 1'b0;
        end
    end

endmodule
