`timescale 1ns/1ps
// H.265 7.3.8.13, 8.4.5.2. Coordinates refer to the luma index map.
// The frontend supplies one component at a time, including bubbles. The
// unrounded escape can exceed the sample bit depth by one bit at low QP'.
module palette_escape (
    input wire clk, rst_n, valid, bypass,
    input wire [1:0] depth_code, chroma_format, comp,
    input wire [5:0] qp,
    input wire signed [5:0] cb_qp_offset, cr_qp_offset,
    input wire [4:0] x, y,
    input wire [9:0] pel,
    output wire out_valid,
    output reg [10:0] level,
    output reg [9:0] recon
);
    wire active = comp==0 || (comp!=3 && (chroma_format==3 ||
                  (chroma_format==1 && !x[0] && !y[0])));
    wire [4:0] per;
    wire [2:0] rem_qp;
    quant_parameters u_qp (
        .depth_code(depth_code),.chroma_format(chroma_format),.tu_comp(comp),
        .qp(qp),.cb_qp_offset(cb_qp_offset),.cr_qp_offset(cr_qp_offset),
        .sample_depth(),.qp_prime(),.qp_per(per),.qp_rem(rem_qp)
    );

    // SCM TEncSearch uses round-to-nearest for direct (non-transform)
    // sample levels. No scaling lists or intra dead-zone adjustment apply.
    function [21:0] scale_pair;
        input [2:0] r;
        case (r)
            0: scale_pair={15'd26214,7'd40};
            1: scale_pair={15'd23302,7'd45};
            2: scale_pair={15'd20560,7'd51};
            3: scale_pair={15'd18396,7'd57};
            4: scale_pair={15'd16384,7'd64};
            default: scale_pair={15'd14564,7'd72};
        endcase
    endfunction
    reg [4:0] pending;
    reg [3:0] exp_a, exp_b, exp_c, exp_d;
    reg [3:0] raw, ten;
    reg [9:0] pel_a, pel_b;
    reg [14:0] scale;
    reg [6:0] inv_a, inv_b, inv_c;
    reg [24:0] product;
    reg [23:0] rounding;
    reg [10:0] code_c, code_d;
    reg [17:0] inverse;
    wire [25:0] rounded = {1'b0,product}+{2'b0,rounding};
    wire [27:0] restored = (({10'd0,inverse} << exp_d)+28'd32) >> 6;
    wire [9:0] limit = ten[3] ? 10'd1023 : 10'd255;

    assign out_valid=pending[4];
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) pending<=0;
        else pending<={pending[3:0],valid && active};
    end
    always @(posedge clk) begin
        raw<={raw[2:0],bypass};
        ten<={ten[2:0],depth_code==1};
        {scale,inv_a}<=scale_pair(rem_qp);
        exp_a<=per[3:0];
        pel_a<=pel;

        pel_b<=pel_a;
        product<=pel_a*scale;
        rounding<=24'd8192 << exp_a;
        exp_b<=exp_a;
        inv_b<=inv_a;

        code_c<=raw[1] ? {1'b0,pel_b} : (rounded >> (5'd14+exp_b));
        exp_c<=exp_b;
        inv_c<=inv_b;

        code_d<=code_c;
        inverse<=code_c*inv_c;
        exp_d<=exp_c;

        level<=code_d;
        recon<=raw[3] ? code_d[9:0] : restored>{18'd0,limit} ? limit : restored[9:0];
    end
endmodule
