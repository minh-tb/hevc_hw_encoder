`timescale 1ns / 1ps
// Reference uses integer pixel coordinates and a loop over the four
// partition bits, independent of the hardware corner address comparison.
module tb_ibc_vector;
    reg clk=0,rst_n=0,start=0;
    always #5 clk=~clk;
    reg [11:0] x,y,width=1920,height=1080;
    reg [6:0] size;
    reg [1:0] chroma;
    reg [5:0] first_col,last_col,first_row,last_row;
    reg signed [13:0] dx,dy;
    reg signed [15:0] pred_x,pred_y;
    wire valid,allowed,half_x,half_y;
    wire [11:0] src_x,src_y;
    wire signed [15:0] mv_x,mv_y,mvd_x,mvd_y;
    ibc_vector dut(.*);
    integer tested=0,accepted=0,odd=0;
    function automatic integer order(input integer a,b);
        integer k;
        begin
            order=(b/64)*64+(a/64);
            for(k=5;k>=2;k=k-1) order=4*order+2*((b>>k)&1)+((a>>k)&1);
        end
    endfunction
    task automatic check(input integer a,b,w,vx,vy,fmt,mx,my,input integer expect_legal);
        integer left,right,top,bottom,px,py;
        bit ok;
        begin
            px=fmt==1 && (vx&1);py=fmt==1 && (vy&1);
            left=a+vx-2*px;top=b+vy-2*py;
            right=a+vx+w-1+2*px;bottom=b+vy+w-1+2*py;
            ok=left>=0 && top>=0 && right<width && bottom<height &&
               left/64>=first_col && right/64<=last_col &&
               top/64>=first_row && bottom/64<=last_row &&
               (right<a || bottom<b) && order(left,top)<=order(a,b) &&
               order(right,bottom)<=order(a,b) && right/64-a/64<=b/64-bottom/64;
            if(expect_legal>=0 && ok!=expect_legal) $fatal(1,"bad vector fixture %d",tested);
            @(negedge clk);start=1;x=a;y=b;size=w;dx=vx;dy=vy;chroma=fmt;pred_x=mx;pred_y=my;
            @(negedge clk);start=0;
            x='x;y='x;dx='x;dy='x;pred_x='x;pred_y='x;size='x;chroma='x;
            while(!valid) @(negedge clk);
            if(allowed!==ok) $fatal(1,"availability %d,%d N=%d BV=%d,%d fmt=%d expected=%d",a,b,w,vx,vy,fmt,ok);
            if(ok) begin
                if(src_x!==a+vx || src_y!==b+vy || half_x!==px[0] || half_y!==py[0])
                    $fatal(1,"anchor or margin");
                if($signed(mv_x)!==4*vx || $signed(mv_y)!==4*vy ||
                   $signed(mvd_x)!==vx-(mx>>>2) || $signed(mvd_y)!==vy-(my>>>2))
                    $fatal(1,"integer MVD %d,%d MVP %d,%d",vx,vy,mx,my);
                accepted=accepted+1;if(px||py) odd=odd+1;
            end
            tested=tested+1;
        end
    endtask
    task automatic consecutive;
        integer u;
        begin
            @(negedge clk);
            x=128;y=64;size=8;chroma=1;pred_x=-3;pred_y=0;dy=0;
            for(u=0;u<10;u=u+1) begin
                start=u<8;dx=-16-u;
                @(negedge clk);
                if(u>=2 && (!valid || !allowed || src_x!==114-u ||
                             $signed(mv_x)!==-4*(14+u) || $signed(mvd_x)!==-13-u ||
                             half_x!==u[0])) $fatal(1,"mixed consecutive results %0d %d %d",u,src_x,mv_x);
            end
        end
    endtask
    integer i,a,b,w,vx,vy,f;
    initial begin
        repeat(4) @(negedge clk);rst_n=1;
        first_col=0;first_row=0;last_col=29;last_row=16;
        consecutive();
        check(64,64,8,-64,-64,1,-3,-7,1);
        check(64,64,8,-63,-64,1,0,0,0);
        check(64,64,8,-63,-64,3,0,0,1);
        check(64,64,8,-61,-61,1,-1,7,1);
        check(64,64,8,-61,-63,1,0,0,0);
        check(64,64,8,-9,0,1,0,0,0);
        check(64,64,8,-11,0,1,0,0,1);
        check(64,64,8,0,-9,1,0,0,0);
        check(64,64,8,0,-11,1,0,0,1);
        check(64,64,8,0,0,0,0,0,0);
        check(64,64,8,120,-8,1,0,0,1);
        check(64,64,8,119,-8,1,0,0,0);
        check(64,64,8,128,-8,3,0,0,0);
        check(64,64,8,120,-7,1,0,0,0);
        check(1912,1072,8,-1912,-1072,1,-32768,32767,1);
        check(1912,1072,8,-1,-10,1,0,0,0);
        check(1912,1072,8,-9,-1,1,0,0,0);
        check(1912,1072,8,-8,0,3,0,0,1);
        check(16,8,8,-8,8,0,0,0,0);
        check(8,16,8,8,-8,0,0,0,1);
        first_col=1;last_col=2;first_row=1;last_row=2;
        check(128,128,8,-63,-64,1,0,0,0);
        check(128,128,8,-64,-64,1,-8,8,1);
        check(128,128,8,55,-64,1,0,0,0);
        check(128,128,8,56,-64,1,0,0,1);
        check(128,128,8,0,-63,1,0,0,0);
        check(128,128,8,0,-61,1,0,0,1);
        for(i=0;i<12000;i=i+1) begin
            w=8<<($urandom_range(2,0));
            a=$urandom_range(1920/w-1,0)*w;b=$urandom_range(1080/w-1,0)*w;
            first_col=$urandom_range(a/64,0);first_row=$urandom_range(b/64,0);
            last_col=$urandom_range(29,a/64);last_row=$urandom_range(16,b/64);
            vx=$urandom_range(384,0)-256;vy=$urandom_range(320,0)-256;
            f=$urandom_range(3,0);
            check(a,b,w,vx,vy,f==2?1:f,$urandom_range(65535,0)-32768,$urandom_range(65535,0)-32768,-1);
        end
        if(accepted<1000 || odd<400) $fatal(1,"insufficient activation");
        $display("PASS IBC vectors=%0d accepted=%0d odd_420=%0d",tested,accepted,odd);
        $finish;
    end
    initial #1000000 $fatal(1,"timeout");
endmodule
