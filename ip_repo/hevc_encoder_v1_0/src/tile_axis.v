`timescale 1ns / 1ps

// tile_axis.v
// Uniform spacing starts tile i at floor(i * extent / count). Evaluate
// the boundary test incrementally during sequence startup. No divider.
module tile_axis #(parameter EXTENT=2)(
    input wire clk,rst_n,start,input wire [7:0] minus1,
    output reg [63:0] heads,
    input wire [5:0] active_extent
);
`ifdef SYNTHESIS
    wire [6:0] eff_extent = (active_extent != 6'd0) ? {1'b0, active_extent} : EXTENT[6:0];
`else
    wire       ext_known  = (^active_extent === 1'b0) || (^active_extent === 1'b1);
    wire [6:0] eff_extent = (ext_known && (active_extent != 6'd0)) ? {1'b0, active_extent} : EXTENT[6:0];
`endif
    reg [6:0] at;
    reg [7:0] count,remainder;
    wire [8:0] sum={1'b0,remainder}+count;
    always @(posedge clk) begin
        if(!rst_n || start) begin
            heads<=64'd1; at<=1;
            count<=minus1+1'b1; remainder<=minus1;
        end else if(at<eff_extent) begin
            heads[at[5:0]]<=sum>={2'd0,eff_extent};
            remainder<=sum>={2'd0,eff_extent} ? sum-{2'd0,eff_extent} : sum;
            at<=at+1'b1;
        end
    end
endmodule
