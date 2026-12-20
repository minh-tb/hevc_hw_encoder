`timescale 1ns / 1ps
// Extension registers share the existing AXI-Lite write handshake.
// A capability bit represents 3 * chroma_format_idc + bit_depth_code.
module video_format_control #(
    parameter [15:0] CAPABILITIES = 16'hffff  // Formats [11:0], RDPCM, CCP, IBC, Palette
)(
    input wire clk, rst_n, soft_reset, idle,
    input wire write_format, clear_status, start_request,
    input wire [7:0] write_byte,
    input wire [4:0] errors, // capacity, memory write/read, address, framing
    output reg [7:0] reg_format,
    output wire [15:0] capabilities,
    output reg [7:0] reg_status,
    output wire invalid
);
    wire [1:0] chroma = reg_format[1:0];
    wire [1:0] depth = reg_format[3:2];
    wire [3:0] mode_index = {chroma, 1'b0} + chroma + depth;
    wire bad_format = depth == 3 || !CAPABILITIES[mode_index];
    // Annex A.3.7 permits SCC at 8/10 bits on monochrome, 4:2:0 and 4:4:4.
     wire bad_screen = |reg_format[7:6] && (chroma == 2 || depth[1]);
     wire bad_tools = bad_screen || |(reg_format[7:4] & ~CAPABILITIES[15:12]) ||
                     (reg_format[5] && chroma != 3);
    assign invalid = bad_format || bad_tools;
    assign capabilities = CAPABILITIES;
    wire [7:0] events = {write_format && !idle, errors,
                         start_request && bad_tools, start_request && bad_format};
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            reg_format <= 8'h05;
            reg_status <= 0;
        end else begin
            if (write_format && idle) reg_format <= write_byte;
            if (soft_reset) reg_status <= 0;
            else reg_status <= (reg_status & ~(clear_status ? write_byte : 8'd0)) | events;
        end
    end
endmodule
