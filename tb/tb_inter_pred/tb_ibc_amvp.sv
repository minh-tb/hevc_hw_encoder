`timescale 1ns / 1ps
module tb_ibc_amvp;
    reg clk=0,rst_n=0,start=0;
    always #2 clk=~clk;
    reg [4:0] p0=0,p1=0;
    reg [19:0] i0=0,i1=0;
    reg [59:0] x0=0,y0=0,x1=0,y1=0;
    reg [3:0] lt=2;
    reg [83:0] br=0,ctr=0;
    reg tmvp=1,nb=1,from0=1;
    wire valid;
    wire signed [15:0] px,py;
    ibc_amvp dut(.clk(clk),.rst_n(rst_n),.start(start),.l0(p0),.l1(p1),.idx0(i0),.idx1(i1),
        .x0(x0),.y0(y0),.x1(x1),.y1(y1),.ref_long(lt),
        .temporal_enable(tmvp),.col_br(br),.col_ctr(ctr),.col_poc(16'd5),
        .no_backward(nb),.col_from_l0(from0),.valid(valid),.pred_x(px),.pred_y(py));
    integer tests=0;
    task automatic check(input integer exp);
        begin
            @(negedge clk); start=1;
            @(negedge clk); start=0;
            while(!valid) @(negedge clk);
            if(px!==exp || py!==-exp) $fatal(1,"test %0d expected %0d actual %0d %0d",tests,exp,px,py);
            tests=tests+1;
        end
    endtask
    initial begin
        repeat(3) @(negedge clk);rst_n=1;
        check(0);
        ctr[41:0]={2'b11,16'd5,-12'sd1700,12'd1700};
        br[41:0]={2'b10,16'd4,12'd56,-12'sd56};
        check(-6800); // short-term BR cannot be scaled to currPic
        br[83:42]={2'b11,16'd1,12'd53,-12'sd53};
        nb=0;check(53);from0=0;check(-6800);
        nb=1;tmvp=0;check(0);
        p0[2]=1;i0[11:8]=1;x0[35:24]=51;y0[35:24]=-51;check(51);
        p0[1]=1;check(0); // A exists, no compatible A, B scaling forbidden
        i0[11:8]=8;check(204); // exact B remains available
        p0[0]=1;i0[3:0]=1;x0[11:0]=-11;y0[11:0]=11;check(-11);
        i0[3:0]=8;check(-44);
        i0[7:4]=8;x0[23:12]=-1900;y0[23:12]=1900;check(-7600);
        i0=0;p1[1]=1;i1[7:4]=1;lt[3]=1;x1[23:12]=73;y1[23:12]=-73;check(73);
        p1=0;p0=5'b11100;i0=20'h88800;
        x0[59:36]={12'd11,12'd23};y0[59:36]={-12'sd11,-12'sd23};check(92);
        p0[3]=0;check(204);p0[2]=0;check(44);
        $display("PASS IBC AMVP %0d cases, LT isolation, signed wide displacement, temporal fallback",tests);
        $finish;
    end
    initial #20000 $fatal(1,"timeout");
endmodule
