`timescale 1ns/1ps
module tb_chroma_edges;
    reg clk=0,rst_n=0,start=0,resp=0;
    reg [1:0] fmt;
    reg [11:0] width,height;
    wire rd,wr,done,vertical;
    wire [5:0] wx,wy;
    wire [1:0] wc;
    wire [7:0] q_idx;
    always #1 clk=~clk;
    integer cycle=0;
    wire wr_ready=cycle%7!=3;
    deblock_top #(.PIXEL_WIDTH(12)) dut(
        .clk(clk),.rst_n(rst_n),.depth_code(2'd2),.monochrome(1'b0),.chroma_format(fmt),
        .ctu_valid(start),.ctu_done(done),.ctu_x(10'd0),.ctu_y(10'd0),.ctu_addr(16'd0),
        .frame_width_px(width),.frame_height_px(height),.cu_map_pred_mode({256{1'b1}}),
        .cu_map_edge_ver({256{1'b1}}),.cu_map_edge_hor({256{1'b1}}),
        .cu_map_tu_edge_ver({256{1'b1}}),.cu_map_tu_edge_hor({256{1'b1}}),
        .cu_map_qp({256{6'd42}}),.pps_cb_qp_offset(5'sd1),.pps_cr_qp_offset(5'sd0),
        .tc_offset_div2(4'sd0),.beta_offset_div2(4'sd0),
        .pix_rd_ready(1'b1),.pix_rd_valid(rd),.pix_resp_valid(resp),.pix_resp_data(12'd2016),
        .pix_wr_ready(wr_ready),.pix_wr_valid(wr),.pix_wr_x(wx),.pix_wr_y(wy),
        .pix_wr_comp(wc),.pix_wr_is_vert(vertical),.motion_q_idx(q_idx));
    integer f,t,rows,cols,sx,sy,x,y,c,d,ex,ey,idx,expected,checks=0;
    reg [16383:0] seen;
    always @(posedge clk) begin
        resp<=rd;
        cycle<=cycle+1;
        if(wr && wr_ready && wc!=0) begin
            idx=(wc-1)*8192+vertical*4096+wy*64+wx;
            if (wx>=cols || wy>=rows || seen[idx]) $fatal(1,"duplicate/bounds");
            ex=vertical ? ((wx+1)/8)*8 : (wx/4)*4;
            ey=vertical ? (wy/4)*4 : ((wy+1)/8)*8;
            if(q_idx!==16*(ey*sy/4)+(ex*sx/4)) $fatal(1,"map address");
            seen[idx]=1;
        end
    end
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        for(f=1;f<=3;f=f+1) for(t=0;t<3;t=t+1) begin
            fmt=f;
            sx=f==3 ? 1:2; sy=f==1 ? 2:1;
            width=t==0 ? 64 : t==1 ? 40:8;
            height=t==0 ? 64 : t==1 ? 24:16;
            rows=height/sy; cols=width/sx;
            seen=0;
            start=1;
            @(negedge clk);
            start=0;
            while(!done) @(negedge clk);
            for(c=1;c<=2;c=c+1) for(d=0;d<2;d=d+1)
            for(y=0;y<rows;y=y+1) for(x=0;x<cols;x=x+1) begin
                expected=d ? (x>0 && x+1<cols && (x%8==7 || x%8==0)) :
                             (y>0 && y+1<rows && (y%8==7 || y%8==0));
                if(seen[(c-1)*8192+d*4096+y*64+x]!==expected)
                    $fatal(1,"miss f=%d dims=%dx%d c=%d vertical=%d x=%d y=%d",f,cols,rows,c,d,x,y);
                checks=checks+expected;
            end
            @(negedge clk);
        end
        $display("PASS %0d chroma deblock write positions and luma map indices",checks);
        $finish;
    end
    initial #1500000 $fatal(1,"timeout");
endmodule
