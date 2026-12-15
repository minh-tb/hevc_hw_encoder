`timescale 1ns / 1ps
`include "parameter_pkg.vh"

// ctu_sample_ram.v
// One read and one write per cycle, with read-before-write semantics.
// Keep separate instances for the concurrent RMD, intra and flush readers.
(* keep_hierarchy = "yes" *)
module ctu_sample_ram #(parameter ADDR_W=12, parameter PIXEL_WIDTH=10) (
    input wire clk,we,
    input wire [ADDR_W-1:0] waddr,
    input wire [PIXEL_WIDTH-1:0] wdata,
    input wire [ADDR_W-1:0] raddr,
    output reg [PIXEL_WIDTH-1:0] rdata
);
    (* ram_style="block" *) reg [PIXEL_WIDTH-1:0] pixels [0:(1<<ADDR_W)-1];
    // synthesis translate_off
    integer i;
    initial for (i=0;i<(1<<ADDR_W);i=i+1) pixels[i]=1 << (PIXEL_WIDTH-1);
    // synthesis translate_on
    always @(posedge clk) begin
        if (we) pixels[waddr] <= wdata;
        rdata <= pixels[raddr];
    end
endmodule
