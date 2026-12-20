`timescale 1ns / 1ps
// Candidate zero for an explicit currPic PU. Current-picture vectors
// occupy signed luma-pel fields in the neighbour and collocated stores.
// All other vectors use quarter-pel units. currPic is always long term.
module ibc_amvp (
    input wire clk,rst_n,start,
    input wire [4:0] l0,l1,
    input wire [19:0] idx0,idx1,
    input wire [59:0] x0,y0,x1,y1,
    input wire [3:0] ref_long,
    input wire temporal_enable,no_backward,col_from_l0,
    input wire [83:0] col_br,col_ctr,
    input wire [15:0] col_poc,
    output reg valid,
    output reg signed [15:0] pred_x,pred_y
);
    // 8.5.3.2.6 tests exact A before compatible A, then exact B.
    // A short-term neighbour on the left also blocks the scaled B search.
    function [41:0] col;
        input [83:0] pair;
        input other;
        begin
            col=(!pair[41] || (pair[83] && other)) ? pair[83:42] : pair[41:0];
        end
    endfunction
    wire [41:0] br=col(col_br,!no_backward && col_from_l0);
    wire [41:0] ctr=col(col_ctr,!no_backward && col_from_l0);
    wire [41:0] chosen=(&br[41:40]) ? br : ctr;
    wire [4:0] exact,lt0,lt1;
    genvar j;
    generate for(j=0;j<5;j=j+1) begin : neighbours
        assign exact[j]=l0[j] && idx0[4*j+3];
        assign lt0[j]=l0[j] && ref_long[{1'b0,idx0[4*j]}];
        assign lt1[j]=l1[j] && ref_long[{1'b1,idx1[4*j]}];
    end endgenerate

    // Scan in priority order, sharing the bus selector. A1,A0,B1,B0,B2
    // have physical indices 0,1,2,3,4 in the common neighbour query.
    reg [3:0] step;
    reg [4:0] direct,a,b;
    reg [24:0] fallback,pick;
    reg [2:0] k;
    always @* begin
        case(step)
            1,3: k=1;
            2,4: k=0;
            5,8: k=3;
            6,9: k=2;
            default: k=4;
        endcase
    end
    wire current=step<=2 || (step>=5 && step<=7);
    wire other=!current && !a[k];
    wire found=current ? direct[k] : a[k] || b[k];
    wire [23:0] motion=other ? {x1[k*12+:12],y1[k*12+:12]} : {x0[k*12+:12],y0[k*12+:12]};
    always @(posedge clk) begin
        valid<=0;
        if (!rst_n) step<=0;
        else if (start) begin
            direct<=exact;
            a<={lt0[4:2] & {3{!(|(l0[1:0] | l1[1:0]))}},lt0[1:0]};
            b<={lt1[4:2] & {3{!(|(l0[1:0] | l1[1:0]))}},lt1[1:0]};
            fallback<=temporal_enable && (&chosen[41:40]) ?
                      {chosen[39:24]==col_poc,chosen[23:0]} : 25'd0;
            step<=1;
        end else if (step==11) begin
            pred_x<=pick[24] ? {{2{pick[23]}},pick[23:12],2'b0} : {{4{pick[23]}},pick[23:12]};
            pred_y<=pick[24] ? {{2{pick[11]}},pick[11:0],2'b0} : {{4{pick[11]}},pick[11:0]};
            valid<=1;
            step<=0;
        end else if (step!=0) begin
            pick<=found ? {current,motion} : fallback;
            step<=found ? 11 : step+1'b1;
        end
    end
endmodule
