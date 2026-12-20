`timescale 1ns / 1ps
module tb_ibc_trial;
    reg clk=0,rst_n=0,enable=0,request=0,accept=0,hit=1,tu=0;
    always #1 clk=~clk;
    reg [11:0] x=72,y=0;
    reg [8:0] cx=0,cy=0;
    reg [63:0] hx=1,hy=1;
    reg [6:0] size=8;
    reg [1:0] chroma=1,plane=0;
    reg [4:0] tx=0,ty=0;
    reg [2:0] log2n=2;
    reg [31:0] cost=1000;
    wire query,decided,win,exact_copy,rv,rr,oq,out_valid,last;
    reg ready=0,resp=0,pv=0;
    wire [11:0] id;
    wire [3:0] bx,by;
    wire [5:0] ox,oy;
    wire [1:0] comp;
    wire [4:0] rx,ry;
    wire [9:0] pel;
    reg [9:0] orig,level=0;
    reg [159:0] data;
    wire signed [11:0] dx,dy,mvdx,mvdy;
    reg signed [15:0] predx=-256;
    ibc_trial dut(.clk(clk),.rst_n(rst_n),.enable(enable),.request(request),.accept(accept),
        .x(x),.y(y),.width(12'd1920),.height(12'd1080),.cols(6'd30),.size(size),
        .xheads(hx),.yheads(hy),.chroma(chroma),.ten_bit(1'b1),
        .match(hit),.candidate_x(cx),.candidate_y(cy),.query(query),.pred_valid(pv),
        .pred_x(predx),.pred_y(16'sd0),.lambda_q8(28'd256),.normal_cost(cost),
        .decided(decided),.win(win),.exact_copy(exact_copy),.dx(dx),.dy(dy),.mvd_x(mvdx),.mvd_y(mvdy),
        .req_valid(rv),.req_ready(ready),.req_ctu(id),.req_comp(comp),.req_x(bx),.req_y(by),
        .rsp_valid(resp),.rsp_ready(rr),.rsp_data(data),
        .orig_read(oq),.orig_x(ox),.orig_y(oy),.orig_y_q(orig),.orig_u_q(10'd300),.orig_v_q(10'd400),
        .tu_start(tu),.tu_comp(plane),.tu_x(tx),.tu_y(ty),.tu_log2(log2n),
        .out_valid(out_valid),.out_x(rx),.out_y(ry),.out_last(last),.out_pixel(pel));
    integer n=0,i,j,requests=0,cycles=0,samples=0;
    reg [2:0] delay_q=0;
    always @(posedge clk) begin
        cycles<=cycles+1;
        ready<=cycles%5!=0;
        pv<=query;
        if(oq) orig<=level+((ox-x[5:0])&31)+((oy-y[5:0])&31)*16;
        if(rv && ready) begin
            requests<=requests+1;
            delay_q<=cycles%4+1;
            for(i=0;i<16;i=i+1)
                data[i*10+:10]<=comp==1?300:comp==2?400:bx*4+i%4+(by*4+i/4)*16;
        end
        if(delay_q!=0) begin
            delay_q<=delay_q-1;
            if(delay_q==1) resp<=1;
        end else if(resp && rr) resp<=0;
    end
    task automatic run(input bit expected,input bit fetch);
        integer old;
        begin
            old=requests;request=1;
            @(negedge clk);request=0;
            while(!decided) @(negedge clk);
            repeat(3) @(negedge clk);
            if ((expected && exact_copy!==(n!=8)) || win!==expected || (requests>old)!=fetch) $fatal(1,"case %d win %b requests %0d",n,win,requests-old);
            accept=1;@(negedge clk);accept=0;
            n=n+1;
        end
    endtask
    task automatic replay(input integer p,input integer u,input integer v,input integer l);
        integer k,side,expectation;
        begin
            side=1<<l;plane=p;tx=u;ty=v;log2n=l;tu=1;@(negedge clk);tu=0;
            for(k=0;k<side*side;k=k+1) begin
                @(negedge clk);
                expectation=p==1?300:p==2?400:u+k%side+16*(v+k/side);
                if(!out_valid || rx!==k%side || ry!==k/side || pel!==expectation || last!==(k==side*side-1))
                    $fatal(1,"replay sample %d expected %d got %d at %d %d",k,expectation,pel,rx,ry);
                samples=samples+1;
            end
            @(negedge clk);
            if(out_valid) $fatal(1,"extra sample");
        end
    endtask
    initial begin
        repeat(5) @(negedge clk);rst_n=1;
        repeat(3) @(negedge clk);
        if(!decided || win || rv || query) $fatal(1,"disabled");
        enable=1;@(negedge clk);
        run(1,1);
        if(dx!==-72 || dy!==0 || mvdx!==-8 || mvdy!==0) $fatal(1,"vector");
        replay(0,4,0,2);replay(0,0,4,2);replay(1,0,0,2);replay(2,0,0,2);
        hx=3;run(0,0);hx=1;
        y=64;hy=3;run(0,0);hy=1;y=0;
        cost=0;run(0,1);cost=1000;
        level=80;run(0,1);level=0;
        size=32;chroma=3;x=1856;run(1,1);replay(0,0,0,5);replay(2,0,0,5);
        if(dx!==-1856 || mvdx!==-1792) $fatal(1,"wide vector");
        predx=2044;run(0,0);predx=0;
        chroma=0;run(1,1);
        x=16;size=8;chroma=1;hit=0;cost=999999;run(1,1);
        if(dx!==-11) $fatal(1,"odd fallback");
        x=8;run(0,0);
        size=64;run(0,0);
        $display("PASS IBC trials %d cases %d reads %d replay samples",n,requests,samples);
        $finish;
    end
    initial #1000000 $fatal(1,"timeout");
endmodule
