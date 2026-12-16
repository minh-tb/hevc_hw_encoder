`timescale 1ns / 1ps
// QP' for luma and chroma. The coded luma QP is 0..51. PPS + slice offsets
// may make qPi negative. Apply QpBdOffset only after chroma mapping.
module quant_parameters (
    input wire [1:0] depth_code, chroma_format,
    input wire [1:0] tu_comp,
    input wire [5:0] qp,
    input wire signed [5:0] cb_qp_offset, cr_qp_offset,
    output wire [3:0] sample_depth,
    output wire [6:0] qp_prime,
    output reg [4:0] qp_per,
    output reg [2:0] qp_rem
);
    // Default unconnected legacy ports to Main10. Invalid configurations
    // are rejected by video_format_control before a sequence can start.
    function automatic [3:0] get_depth(input [1:0] code);
        case (code)
            0: get_depth = 8;
            2: get_depth = 12;
            default: get_depth = 10;
        endcase
    endfunction
    assign sample_depth = get_depth(depth_code);
    wire signed [7:0] bias = sample_depth == 12 ? 8'sd24 :
                             sample_depth == 8 ? 8'sd0 : 8'sd12;
    wire signed [5:0] selected_offset = tu_comp == 1 ? cb_qp_offset : cr_qp_offset;
`ifdef SYNTHESIS
    wire signed [5:0] offset = selected_offset;
`else
    wire signed [5:0] offset = (^selected_offset === 1'bx) ? 6'sd0 : selected_offset;
`endif
    wire signed [7:0] qy = $signed({2'b00,qp});
    wire signed [7:0] raw = qy + $signed({{2{offset[5]}}, offset});
    wire signed [7:0] qpi = raw < -bias ? -bias : raw > 57 ? 8'sd57 : raw;
    reg signed [7:0] chroma_qp;
    always @* begin
        // Table 8-10 only applies to 4:2:0. Keep negative qPi before bias.
        if (chroma_format[1] === 1'b1) chroma_qp = qpi > 51 ? 8'sd51 : qpi;
        else if (qpi < 30) chroma_qp = qpi;
        else if (qpi < 35) chroma_qp = qpi - 1;
        else if (qpi < 44) chroma_qp = 33 + ((qpi - 34) >>> 1);
        else chroma_qp = qpi - 6;
    end
    wire signed [7:0] effective = (tu_comp == 0 ? qy : chroma_qp) + bias;
    assign qp_prime = effective[6:0];

    // A bounded threshold decoder avoids synthesizing a general divider.
    always @* begin
        if (qp_prime >= 7'd72) begin qp_per = 5'd12; qp_rem = qp_prime - 7'd72; end
        else if (qp_prime >= 7'd66) begin qp_per = 5'd11; qp_rem = qp_prime - 7'd66; end
        else if (qp_prime >= 7'd60) begin qp_per = 5'd10; qp_rem = qp_prime - 7'd60; end
        else if (qp_prime >= 7'd54) begin qp_per = 5'd9; qp_rem = qp_prime - 7'd54; end
        else if (qp_prime >= 7'd48) begin qp_per = 5'd8; qp_rem = qp_prime - 7'd48; end
        else if (qp_prime >= 7'd42) begin qp_per = 5'd7; qp_rem = qp_prime - 7'd42; end
        else if (qp_prime >= 7'd36) begin qp_per = 5'd6; qp_rem = qp_prime - 7'd36; end
        else if (qp_prime >= 7'd30) begin qp_per = 5'd5; qp_rem = qp_prime - 7'd30; end
        else if (qp_prime >= 7'd24) begin qp_per = 5'd4; qp_rem = qp_prime - 7'd24; end
        else if (qp_prime >= 7'd18) begin qp_per = 5'd3; qp_rem = qp_prime - 7'd18; end
        else if (qp_prime >= 7'd12) begin qp_per = 5'd2; qp_rem = qp_prime - 7'd12; end
        else if (qp_prime >= 7'd6) begin qp_per = 5'd1; qp_rem = qp_prime - 7'd6; end
        else begin qp_per = 0; qp_rem = qp_prime[2:0]; end
    end
endmodule
