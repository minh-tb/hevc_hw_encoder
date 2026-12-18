`timescale 1ns/1ps

// Closed-loop 4x4 transform skip candidate. The quantized difference feeds
// the inverse path before the next sample can reference its reconstruction.
// Position and scaling-list weight stay fixed until this feedback returns.
module rdpcm_skip (
    input wire clk, rst_n, start, vertical,
    input wire load,
    input wire [1:0] x, y,
    input wire signed [15:0] residual,
    input wire [1:0] depth_code, chroma_format, comp,
    input wire [5:0] qp,
    input wire signed [5:0] cb_offset, cr_offset,
    input wire scaling,
    input wire [7:0] weight,
    output reg [3:0] pos,
    output wire valid,
    output wire signed [15:0] level,
    output reg done
);
    reg signed [15:0] samples [0:15];
    reg signed [17:0] above [0:3];
    reg signed [17:0] left;
    reg issue;
    wire first = vertical ? pos[3:2] == 0 : pos[1:0] == 0;
    wire signed [17:0] pred = first ? 18'sd0 : vertical ? above[pos[1:0]] : left;
    wire signed [17:0] delta = $signed(samples[pos]) - pred;
    wire [2:0] shift = depth_code == 0 ? 3'd5 : depth_code == 2 ? 3'd1 : 3'd3;
    wire signed [22:0] scaled = delta <<< shift;
    wire signed [15:0] in_coeff = scaled > 32767 ? 16'sh7fff :
                                   scaled < -32768 ? 16'sh8000 : scaled[15:0];

    fwd_quant #(.HALF_ROUND(1), .PREPARE_TU_SCALE(1)) u_quant (
        .clk(clk), .rst_n(rst_n), .depth_code(depth_code), .chroma_format(chroma_format),
        .qp(qp), .tu_comp(comp), .cb_qp_offset(cb_offset), .cr_qp_offset(cr_offset),
        .tu_size_log2(3'd2), .is_intra(1'b0), .tq_bypass(1'b0),
        .scaling_en(scaling), .weight(weight), .in_valid(issue), .in_ready(),
        .in_coeff(in_coeff), .in_scan_idx({6'd0,pos}), .in_last(&pos),
        .out_valid(valid), .out_ready(1'b1), .out_level(level),
        .out_scan_idx(), .out_last(), .out_cbf(), .out_q_floor(), .out_frac_q8(), .out_sign()
    );

    wire restored;
    wire signed [15:0] dequant;
    inv_quant #(.PREPARE_TU_SCALE(1)) u_inverse (
        .clk(clk), .rst_n(rst_n), .depth_code(depth_code), .chroma_format(chroma_format),
        .qp(qp), .tu_comp(comp), .cb_qp_offset(cb_offset), .cr_qp_offset(cr_offset),
        .tu_size_log2(3'd2), .tq_bypass(1'b0), .scaling_en(scaling), .weight(weight),
        .in_valid(valid), .in_ready(), .in_level(level), .in_scan_idx({6'd0,pos}), .in_last(&pos),
        .out_valid(restored), .out_ready(1'b1), .out_coeff(dequant), .out_scan_idx(), .out_last()
    );
    wire signed [17:0] step = (dequant + (18'sd1 <<< (shift-1))) >>> shift;
    always @(posedge clk) begin
        if (load) samples[{y,x}] <= residual;
        if (restored) begin
            left <= pred + step;
            above[pos[1:0]] <= pred + step;
        end
        if (!rst_n) begin
            pos <= 0;
            issue <= 0;
            done <= 0;
        end else begin
            issue <= start || (restored && !(&pos));
            done <= restored && (&pos);
            if (start) pos <= 0;
            else if (restored) pos <= pos + 1'b1;
        end
    end
endmodule
