`timescale 1ns / 1ps

// tile_cursor.v
// Independent cursors consume the same uniform grid at source replay,
// reconstruction, filtering and delayed arithmetic coding rates.
module tile_cursor #(parameter COLS=2,ROWS=2)(
    input wire clk,rst_n,clear,advance,
    input wire [63:0] xheads,yheads,
    output reg [5:0] x,y,
    output reg [5:0] tile_start_x,tile_start_y,
    output wire [6:0] tile_end_x,tile_end_y,
    output wire tile_last,
    output wire [11:0] next_rs,
    input wire [5:0] active_cols,
    input wire [5:0] active_rows
);
`ifdef SYNTHESIS
    wire [6:0] eff_cols = (active_cols != 6'd0) ? {1'b0, active_cols} : COLS[6:0];
    wire [6:0] eff_rows = (active_rows != 6'd0) ? {1'b0, active_rows} : ROWS[6:0];
`else
    wire       cols_known = (^active_cols === 1'b0) || (^active_cols === 1'b1);
    wire       rows_known = (^active_rows === 1'b0) || (^active_rows === 1'b1);
    wire [6:0] eff_cols   = (cols_known && (active_cols != 6'd0)) ? {1'b0, active_cols} : COLS[6:0];
    wire [6:0] eff_rows   = (rows_known && (active_rows != 6'd0)) ? {1'b0, active_rows} : ROWS[6:0];
`endif
    wire end_col=({1'b0,x}==(eff_cols-7'd1)) || (xheads[x+6'd1]===1'b1);
    wire end_row=({1'b0,y}==(eff_rows-7'd1)) || (yheads[y+6'd1]===1'b1);
    assign tile_last=end_col && end_row;
    wire [5:0] nx=!end_col ? x+1'b1 : !end_row ? tile_start_x :
                         ({1'b0,x}==(eff_cols-7'd1)) ? 6'd0 : x+1'b1;
    wire [5:0] ny=!end_col ? y : !end_row ? y+1'b1 : ({1'b0,x}!=(eff_cols-7'd1)) ?
                         tile_start_y : ({1'b0,y}==(eff_rows-7'd1)) ? 6'd0 : y+1'b1;
    assign next_rs={6'd0,ny}*{5'd0,eff_cols}+{6'd0,nx};
    function automatic [6:0] end_of_tile_x;
        input [5:0] pos;
        input [63:0] heads;
        input [6:0] extent;
        integer k;
        begin
            end_of_tile_x=extent;
            for(k=COLS-1;k>0;k=k-1)
                if(k<extent && k>pos && heads[k]===1'b1) end_of_tile_x=k[6:0];
        end
    endfunction
    function automatic [6:0] end_of_tile_y;
        input [5:0] pos;
        input [63:0] heads;
        input [6:0] extent;
        integer k;
        begin
            end_of_tile_y=extent;
            for(k=ROWS-1;k>0;k=k-1)
                if(k<extent && k>pos && heads[k]===1'b1) end_of_tile_y=k[6:0];
        end
    endfunction
    assign tile_end_x=end_of_tile_x(x,xheads,eff_cols);
    assign tile_end_y=end_of_tile_y(y,yheads,eff_rows);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin x<=0;y<=0;tile_start_x<=0;tile_start_y<=0; end
        else if(clear) begin x<=0;y<=0;tile_start_x<=0;tile_start_y<=0; end
        else if(advance) begin
            x<=nx; y<=ny;
            if(tile_last) begin tile_start_x<=nx;tile_start_y<=ny; end
        end
    end
endmodule
