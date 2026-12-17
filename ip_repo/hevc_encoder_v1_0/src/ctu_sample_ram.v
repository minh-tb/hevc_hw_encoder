`timescale 1ns / 1ps
`include "parameter_pkg.vh"

// ctu_sample_ram.v
// One read and one write per cycle, with read-before-write semantics.
// Keep separate instances for the concurrent RMD, intra and flush readers.
(* keep_hierarchy = "yes" *)
module ctu_sample_ram #(parameter ADDR_W=12) (
    input wire clk,we,
    input wire [ADDR_W-1:0] waddr,
    input wire [9:0] wdata,
    input wire [ADDR_W-1:0] raddr,
    output reg [9:0] rdata
);
    (* ram_style="block" *) reg [9:0] pixels [0:(1<<ADDR_W)-1];
    // synthesis translate_off
    integer i;
    initial for (i=0;i<(1<<ADDR_W);i=i+1) pixels[i]=`MID_GRAY_SAMPLE;
    // synthesis translate_on
    always @(posedge clk) begin
        if (we) pixels[waddr] <= wdata;
        rdata <= pixels[raddr];
    end
endmodule
