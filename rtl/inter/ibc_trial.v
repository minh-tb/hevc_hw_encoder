`timescale 1ns / 1ps
// Evaluate a full 2Nx2N current-picture prediction against the latched
// normal-mode cost. No candidate reads are issued until the complete
// interpolation footprint and signed syntax range have been checked.
module ibc_trial (
    input wire clk,rst_n,enable,request,accept,
    input wire [11:0] x,y,width,height,
    input wire [5:0] cols,
    input wire [6:0] size,
    input wire [63:0] xheads,yheads,
    input wire [1:0] chroma,
    input wire ten_bit,match,
    input wire [8:0] candidate_x,candidate_y,
    output wire query,
    input wire pred_valid,
    input wire signed [15:0] pred_x,pred_y,
    input wire [27:0] lambda_q8,
    input wire [31:0] normal_cost,
    output wire decided,
    output reg win,exact_copy,
    output wire signed [11:0] dx,dy,mvd_x,mvd_y,
    output wire req_valid,
    input wire req_ready,
    output wire [11:0] req_ctu,
    output wire [1:0] req_comp,
    output wire [3:0] req_x,req_y,
    input wire rsp_valid,
    output wire rsp_ready,
    input wire [159:0] rsp_data,
    output wire orig_read,
    output wire [5:0] orig_x,orig_y,
    input wire [9:0] orig_y_q,orig_u_q,orig_v_q,
    input wire tu_start,
    input wire [1:0] tu_comp,
    input wire [4:0] tu_x,tu_y,
    input wire [2:0] tu_log2,
    output reg out_valid,out_last,
    output reg [4:0] out_x,out_y,
    output reg [9:0] out_pixel
);
    localparam IDLE=0,SCOPE=1,ISSUE=2,CHECK=3,FETCH=4,SCORE=5,COMPARE=6,HOLD=7;
    reg [2:0] state;
    reg [5:0] scan,first_col,last_col,first_row,last_row;
    reg have_pred;
    reg signed [15:0] px,py;
    reg signed [13:0] vx,vy;
    reg [31:0] normal;
    wire legal,checked;
    wire [11:0] sx,sy;
    wire signed [15:0] mx,my,ex,ey;
    assign dx=mx[13:2];
    assign dy=my[13:2];
    assign mvd_x=ex[11:0];
    assign mvd_y=ey[11:0];
    // The existing CABAC FIFO uses a signed 12-bit MVD. Reject an
    // unrepresentable difference rather than truncating its high bits.
    wire fits=ex[15:11]=={5{ex[11]}} && ey[15:11]=={5{ey[11]}};
    assign decided=!enable || state==HOLD;
    assign query=enable && state==IDLE && request && size<=32;
    ibc_vector u_vector (
        .clk(clk),.rst_n(rst_n),.start(state==ISSUE),.x(x),.y(y),.width(width),.height(height),
        .size(size),.chroma(chroma),.first_col(first_col),.last_col(last_col),
        .first_row(first_row),.last_row(last_row),.dx(vx),.dy(vy),.pred_x(px),.pred_y(py),
        .valid(checked),.allowed(legal),.half_x(),.half_y(),.src_x(sx),.src_y(sy),
        .mv_x(mx),.mv_y(my),.mvd_x(ex),.mvd_y(ey)
    );

    wire fetched;
    wire [1:0] pc;
    wire [4:0] ux,uy;
    wire [9:0] sample;
    ibc_prediction u_prediction (
        .clk(clk),.rst_n(rst_n),.start(state==CHECK && checked && legal && fits),
        .src_x(sx),.src_y(sy),.size(size[5:0]),.cols(cols),.chroma(chroma),.ten_bit(ten_bit),
        .busy(),.done(fetched),.req_valid(req_valid),.req_ready(req_ready),
        .req_ctu(req_ctu),.req_comp(req_comp),.req_x(req_x),.req_y(req_y),
        .rsp_valid(rsp_valid),.rsp_ready(rsp_ready),.rsp_data(rsp_data),
        .pixel_valid(orig_read),.pixel_comp(pc),.pixel_x(ux),.pixel_y(uy),.pixel(sample)
    );

    // One synchronous original-sample read per predicted pixel. Weight
    // all planes equally and normalize 8-bit SAD to the 10-bit cost scale.
    wire sub=pc!=0 && chroma==1;
    assign orig_x=(sub ? {1'b0,x[5:1]} : x[5:0])+{1'b0,ux};
    assign orig_y=(sub ? {1'b0,y[5:1]} : y[5:0])+{1'b0,uy};
    reg [9:0] pred_q;
    reg [1:0] pc_q;
    reg accumulate;
    wire [9:0] original=pc_q==0 ? orig_y_q : pc_q==1 ? orig_u_q : orig_v_q;
    wire [9:0] diff=original>pred_q ? original-pred_q : pred_q-original;
    reg [21:0] sad;
    // Estimate the two MVD lengths (greater-than-zero, greater-than-one,
    // sign and EG1 suffix) plus seven bins for mode, list and MVP.
    function [4:0] bits;
        input signed [11:0] v;
        integer k;
        reg [11:0] mag;
        begin
            mag=v[11] ? -v : v;
            bits=mag==0 ? 1 : 3;
            for(k=1;k<12;k=k+1)
                if(mag[k]) bits=3+2*k;
        end
    endfunction
    reg [5:0] rate;
    reg [33:0] price;
    reg [31:0] total;
    always @(posedge clk) begin
        rate<=6'd7+bits(mvd_x)+bits(mvd_y);
        price<=lambda_q8*rate;
        accumulate<=orig_read;
        pred_q<=sample;
        pc_q<=pc;
        if (!rst_n || !enable) begin
            state<=IDLE;
            win<=0;
            exact_copy<=0;
            accumulate<=0;
        end else case(state)
            IDLE: if(request) begin
                win<=0;
                sad<=0;
                normal<=normal_cost;
                scan<=0;
                first_col<=0;last_col<=63;
                first_row<=0;last_row<=63;
                have_pred<=0;
                // A hash miss still tests the nearest odd horizontal
                // displacement with room for the four chroma taps.
                vx<=match ? $signed({2'b0,candidate_x,3'b0})-$signed({2'b0,x}) :
                            -$signed({7'b0,size})-14'sd3;
                vy<=match ? $signed({2'b0,candidate_y,3'b0})-$signed({2'b0,y}) : 14'sd0;
                state<=size<=32 ? SCOPE : HOLD;
            end
            SCOPE: begin
                if(pred_valid) begin
                    have_pred<=1;
                    px<=pred_x;
                    py<=pred_y;
                end
                if(xheads[scan]) begin
                    if(scan<=x[11:6]) first_col<=scan;
                    else if(last_col==63) last_col<=scan-1'b1;
                end
                if(yheads[scan]) begin
                    if(scan<=y[11:6]) first_row<=scan;
                    else if(last_row==63) last_row<=scan-1'b1;
                end
                if(scan!=63) scan<=scan+1'b1;
                else if(have_pred) state<=ISSUE;
            end
            ISSUE: state<=CHECK;
            CHECK: if(checked) state<=legal && fits ? FETCH : HOLD;
            FETCH: begin
                if(accumulate) sad<=sad+diff;
                if(fetched) state<=SCORE;
            end
            SCORE: begin
                total<=(ten_bit ? {10'd0,sad} : {8'd0,sad,2'd0})+price[33:8];
                state<=COMPARE;
            end
            COMPARE: begin
                win<=total<normal;
                exact_copy<=sad==0;
                state<=HOLD;
            end
            HOLD: if(accept) begin
                win<=0;
                state<=IDLE;
            end
        endcase
    end

    // The selected prediction remains resident across the complete RQT
    // walk, including repeated TUs. The read port is synchronous.
    (* ram_style="block" *) reg [9:0] prediction [0:3071];
    reg [1:0] component;
    reg [4:0] u,v,x0,y0,limit;
    reg replay;
    wire [4:0] rx=x0+u,ry=y0+v;
    always @(posedge clk) begin
        if(orig_read) prediction[{pc,uy,ux}]<=sample;
        if(replay) out_pixel<=prediction[{component,ry,rx}];
        out_x<=u;
        out_y<=v;
        out_last<=replay && u==limit && v==limit;
        out_valid<=replay;
        if(!rst_n || !enable) begin
            replay<=0;
            out_valid<=0;
            out_last<=0;
        end else if(tu_start) begin
            replay<=1;
            component<=tu_comp;
            x0<=tu_x;y0<=tu_y;
            u<=0;v<=0;
            limit<=(6'd1<<tu_log2)-1'b1;
        end else if(replay) begin
            if(u!=limit) u<=u+1'b1;
            else begin
                u<=0;
                v<=v+1'b1;
                if(v==limit) replay<=0;
            end
        end
    end
endmodule
