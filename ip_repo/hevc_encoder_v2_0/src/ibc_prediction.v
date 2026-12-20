`timescale 1ns / 1ps
// Single-list current-picture prediction for 8, 16 and 32 sample square
// PUs. The caller validates the footprint before start. Each request is
// one raster 4x4 block of the pre-filter surface, local or remote.
module ibc_prediction (
    input wire clk, rst_n, start,
    input wire [11:0] src_x, src_y,
    input wire [5:0] size, cols,
    input wire [1:0] chroma,
    input wire ten_bit,
    output wire busy,
    output reg done,
    output wire req_valid,
    input wire req_ready,
    output reg [11:0] req_ctu,
    output wire [1:0] req_comp,
    output wire [3:0] req_x, req_y,
    input wire rsp_valid,
    output wire rsp_ready,
    input wire [159:0] rsp_data,
    output reg pixel_valid,
    output reg [1:0] pixel_comp,
    output reg [4:0] pixel_x, pixel_y,
    output reg [9:0] pixel
);
    localparam IDLE=0, PLANE=1, REGION=2, ROW=3, ADDRESS=4, ISSUE=5,
               RECEIVE=6, WRITE_TILE=7, READ=8, FLUSH=9;
    reg [3:0] state;
    reg [1:0] comp,fmt;
    reg [11:0] origin_x,origin_y;
    reg [5:0] side,stride,extent;
    reg depth10,fx,fy;
    reg [11:0] first_x,first_y;
    reg [9:0] bx,by,last_x,last_y;
    reg [11:0] row_base;
    reg [3:0] lane;
    reg [159:0] tile;
    wire sub = comp!=0 && fmt==1;
    wire [5:0] col_id = sub ? bx[8:3] : bx[9:4];
    wire [5:0] row_id = sub ? by[8:3] : by[9:4];
    assign busy = state!=IDLE;
    assign req_comp = comp;
    assign req_valid = state==ISSUE;
    assign req_x = sub ? {1'b0,bx[2:0]} : bx[3:0];
    assign req_y = sub ? {1'b0,by[2:0]} : by[3:0];
    assign rsp_ready = state==RECEIVE;
    // A half-phase samples positions -1,0,+1,+2. Fetch just the tiles
    // covering this support, with no extension on either integer axis.
    wire [11:0] end_x = first_x + {6'd0,extent} + (fx ? 12'd2 : 12'hfff);
    wire [11:0] end_y = first_y + {6'd0,extent} + (fy ? 12'd2 : 12'hfff);
    wire [3:0] local_bx = bx[3:0] - first_x[5:2];
    wire [3:0] local_by = by[3:0] - first_y[5:2];
    reg [4:0] out_x,out_y;
    reg [1:0] tap_x,tap_y;
    wire last_h = !fx || tap_x==3;
    wire last_v = !fy || tap_y==3;
    wire final_sample = {1'b0,out_x}+6'd1==extent && {1'b0,out_y}+6'd1==extent;
    wire [5:0] ix = {1'b0,out_x}+{4'd0,first_x[1:0]}+{4'd0,tap_x};
    wire [5:0] iy = {1'b0,out_y}+{4'd0,first_y[1:0]}+{4'd0,tap_y};
    (* ram_style="block" *) reg [9:0] patch [0:4095];
    reg [9:0] sample_q;
    reg read_q,end_h_q,end_v_q;
    reg [1:0] tx_q,ty_q;
    reg [4:0] x_q,y_q;
    always @(posedge clk) begin
        if (state==WRITE_TILE)
            patch[{local_by,lane[3:2],local_bx,lane[1:0]}] <= tile[9:0];
        sample_q <= patch[{iy,ix}];
        read_q <= rst_n && state==READ;
        tx_q <= tap_x;
        ty_q <= tap_y;
        x_q <= out_x;
        y_q <= out_y;
        end_h_q <= last_h;
        end_v_q <= last_v;
    end

    // H.265 equations 8-244, 8-251, 8-258 and 8-262. Divide each
    // half-phase coefficient by four: [-1,9,9,-1]. At 8/10 bits the
    // horizontal first-stage shift is 0/2, so this drops no information.
    // The final rounded normalization combines the two factors of 16.
    reg signed [15:0] h_acc,h_q;
    wire signed [15:0] u = {6'd0,sample_q};
    wire signed [15:0] h_term = !fx ? (u <<< 4) :
        (tx_q[1]^tx_q[0]) ? (u <<< 3)+u : -u;
    wire signed [15:0] h_sum = (tx_q==0 ? 16'sd0 : h_acc)+h_term;
    reg h_valid,last_q;
    reg [1:0] row_q;
    reg [4:0] hx_q,hy_q;
    reg signed [20:0] v_acc;
    wire signed [20:0] h = {{5{h_q[15]}},h_q};
    wire signed [20:0] v_term = !fy ? (h <<< 4) :
        (row_q[1]^row_q[0]) ? (h <<< 3)+h : -h;
    wire signed [20:0] v_sum = (row_q==0 ? 21'sd128 : v_acc)+v_term;
    reg finish_pixel;
    reg [4:0] vx_q,vy_q;
    wire [9:0] peak = depth10 ? 10'd1023 : 10'd255;
    always @(posedge clk) begin
        h_valid <= rst_n && read_q && end_h_q;
        if (read_q) begin
            h_acc <= h_sum;
            h_q <= h_sum;
            row_q <= ty_q;
            last_q <= end_v_q;
            hx_q <= x_q;
            hy_q <= y_q;
        end
        finish_pixel <= rst_n && h_valid && last_q;
        if (h_valid) begin
            v_acc <= v_sum;
            vx_q <= hx_q;
            vy_q <= hy_q;
        end
        pixel_valid <= rst_n && finish_pixel;
        pixel_x <= vx_q;
        pixel_y <= vy_q;
        pixel_comp <= comp;
        pixel <= v_acc[20] ? 10'd0 : v_acc[19:8] > {2'b0,peak} ? peak : v_acc[17:8];
    end

    always @(posedge clk) begin
        done <= 0;
        if (!rst_n) begin
            state <= IDLE;
            comp <= 0;
        end else case (state)
            IDLE: if (start) begin
                origin_x <= src_x;
                origin_y <= src_y;
                fmt <= chroma;
                depth10 <= ten_bit;
                side <= size;
                stride <= cols;
                comp <= 0;
                state <= PLANE;
            end
            PLANE: begin
                fx <= sub && origin_x[0];
                fy <= sub && origin_y[0];
                first_x <= sub ? {1'b0,origin_x[11:1]}-origin_x[0] : origin_x;
                first_y <= sub ? {1'b0,origin_y[11:1]}-origin_y[0] : origin_y;
                extent <= sub ? side>>1 : side;
                state <= REGION;
            end
            REGION: begin
                bx <= first_x[11:2];
                by <= first_y[11:2];
                last_x <= end_x[11:2];
                last_y <= end_y[11:2];
                state <= ROW;
            end
            ROW: begin
                row_base <= row_id*stride;
                state <= ADDRESS;
            end
            ADDRESS: begin
                req_ctu <= row_base+{6'd0,col_id};
                state <= ISSUE;
            end
            ISSUE: if (req_ready) state <= RECEIVE;
            RECEIVE: if (rsp_valid) begin
                lane <= 0;
                tile <= rsp_data;
                state <= WRITE_TILE;
            end
            WRITE_TILE: begin
                tile <= tile>>10;
                lane <= lane+1'b1;
                if (lane==15) begin
                    if (bx!=last_x) begin
                        bx <= bx+1'b1;
                        state <= ADDRESS;
                    end else if (by!=last_y) begin
                        bx <= first_x[11:2];
                        by <= by+1'b1;
                        state <= ROW;
                    end else begin
                        out_x <= 0;
                        out_y <= 0;
                        tap_x <= 0;
                        tap_y <= 0;
                        state <= READ;
                    end
                end
            end
            READ: begin
                if (!last_h) tap_x <= tap_x+1'b1;
                else begin
                    tap_x <= 0;
                    if (!last_v) tap_y <= tap_y+1'b1;
                    else begin
                        tap_y <= 0;
                        if ({1'b0,out_x}+6'd1==extent) begin
                            out_x <= 0;
                            out_y <= out_y+1'b1;
                        end else out_x <= out_x+1'b1;
                        if (final_sample) state <= FLUSH;
                    end
                end
            end
            FLUSH: if (pixel_valid && {1'b0,pixel_x}+6'd1==extent &&
                       {1'b0,pixel_y}+6'd1==extent) begin
                if (comp==2 || fmt==0) begin
                    done <= 1;
                    state <= IDLE;
                end else begin
                    comp <= comp+1'b1;
                    state <= PLANE;
                end
            end
            default: state <= IDLE;
        endcase
    end
endmodule
