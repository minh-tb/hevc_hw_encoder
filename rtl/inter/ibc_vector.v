`timescale 1ns / 1ps
// Screen content coding, square 2Nx2N PUs. Coordinates and block vectors
// are in luma samples. MVP and stored MV use signed quarter-sample units.
// Scope bounds are inclusive CTU coordinates of the current independent
// slice intersected with the tile. Dependent segments keep these bounds.
module ibc_vector (
    input wire clk, rst_n, start,
    input wire [11:0] x, y, width, height,
    input wire [6:0] size,
    input wire [1:0] chroma,
    input wire [5:0] first_col, last_col, first_row, last_row,
    input wire signed [13:0] dx, dy,
    input wire signed [15:0] pred_x, pred_y,
    output reg valid, allowed, half_x, half_y,
    output reg [11:0] src_x, src_y,
    output reg signed [15:0] mv_x, mv_y, mvd_x, mvd_y
);
    // Clause 6.4.1. The same-tile test permits a raster CTU comparison
    // followed by a Morton index down to MinTbLog2SizeY = 2.
    function [19:0] address_z;
        input [11:0] px,py;
        begin
            address_z={py[11:6],px[11:6],py[5],px[5],py[4],px[4],
                       py[3],px[3],py[2],px[2]};
        end
    endfunction
    reg s1,s2;
    reg signed [15:0] a_mv_x,a_mv_y,a_mvd_x,a_mvd_y;
    reg [63:0] b_motion;
    reg [25:0] b_anchor;
    reg signed [14:0] ax,ay;
    reg [11:0] cx,cy;
    reg [6:0] extent;
    reg hx,hy;
    reg [11:0] left_bound,right_bound,top_bound,bottom_bound;
    reg [11:0] pic_width,pic_height;
    reg bounds, separate, order_ok, reach;
    // 8-104, 8-105. Integer luma displacement has a half-chroma phase
    // only on an odd axis in 4:2:0. Check the enlarged footprint before
    // truncating either coordinate to the positive picture grid.
    wire signed [14:0] mx=hx ? 15'sd2 : 15'sd0;
    wire signed [14:0] my=hy ? 15'sd2 : 15'sd0;
    wire signed [14:0] left=ax-mx, top=ay-my;
    wire signed [14:0] right=ax+$signed({8'b0,extent})-15'sd1+mx;
    wire signed [14:0] bottom=ay+$signed({8'b0,extent})-15'sd1+my;
    wire [19:0] here=address_z(cx,cy);
    wire [6:0] cur_diag={1'b0,cx[11:6]}+{1'b0,cy[11:6]};
    wire [6:0] ref_diag={1'b0,right[11:6]}+{1'b0,bottom[11:6]};

    always @(posedge clk) begin
        if (!rst_n) begin
            s1<=0;
            s2<=0;
            valid<=0;
            allowed<=0;
        end else begin
            s1<=start;
            s2<=s1;
            valid<=s2;
            if (start) begin
                ax<=$signed({3'b0,x})+$signed({dx[13],dx});
                ay<=$signed({3'b0,y})+$signed({dy[13],dy});
                cx<=x;
                cy<=y;
                extent<=size;
                hx<=chroma==1 && dx[0];
                hy<=chroma==1 && dy[0];
                left_bound<={first_col,6'd0};
                right_bound<={last_col,6'd63};
                top_bound<={first_row,6'd0};
                bottom_bound<={last_row,6'd63};
                pic_width<=width;
                pic_height<=height;
                // Equations 8-98 through 8-101. The current picture uses
                // integer differences even when use_integer_mv_flag is 0.
                a_mv_x<={dx,2'b00};
                a_mv_y<={dy,2'b00};
                a_mvd_x<=$signed({{2{dx[13]}},dx})-(pred_x >>> 2);
                a_mvd_y<=$signed({{2{dy[13]}},dy})-(pred_y >>> 2);
            end
            if (s1) begin
                b_anchor<={ax[11:0],ay[11:0],hx,hy};
                b_motion<={a_mv_x,a_mv_y,a_mvd_x,a_mvd_y};
                bounds<=left>=$signed({3'b0,left_bound}) && right<=$signed({3'b0,right_bound}) &&
                        top>=$signed({3'b0,top_bound}) && bottom<=$signed({3'b0,bottom_bound}) &&
                        right<$signed({3'b0,pic_width}) && bottom<$signed({3'b0,pic_height});
                separate<=right<$signed({3'b0,cx}) || bottom<$signed({3'b0,cy});
                order_ok<=address_z(left[11:0],top[11:0])<=here &&
                          address_z(right[11:0],bottom[11:0])<=here;
                reach<=ref_diag<=cur_diag; // 8-106, nPbSw = nPbSh = nCbS
            end
            if (s2) begin
                allowed<=bounds && separate && order_ok && reach;
                {src_x,src_y,half_x,half_y}<=b_anchor;
                {mv_x,mv_y,mvd_x,mvd_y}<=b_motion;
            end
        end
    end
endmodule
