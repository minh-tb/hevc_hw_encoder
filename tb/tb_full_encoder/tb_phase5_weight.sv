module tb_phase5_weight;
    reg signed [15:0] p,q;
    reg [15:0] w0,w1;
    reg bi;
    wire [9:0] sample;
    wp_blend dut(.pred0(p),.pred1(q),.tap0(w0),.tap1(w1),.bi(bi),.pixel(sample));
    integer i,x,y,a,b,o,t,expected;
    initial begin
        for (i=0;i<4000;i=i+1) begin
            bi=i[0];
            x=(i*2317)%22000-2400;
            y=(i*1941)%22000-2400;
            a=60+i%9;
            b=68-i%9;
            o=i%256-128;
            t=100-i%200;
            if(i==0) begin x=512<<4; o=-4; a=64; end
            p=x; q=y; w0={o[7:0],a[7:0]}; w1={t[7:0],b[7:0]};
            expected=bi ? (x*a+y*b+(4*o+4*t+1)*1024)>>>11 : ((x*a+512)>>>10)+4*o;
            expected=expected<0 ? 0 : expected>1023 ? 1023 : expected;
            #1 if(sample!==expected) $fatal(1,"case %d got %d expected %d",i,sample,expected);
        end
        $display("PASS 4000 Main10 uni/bi weighted predictions");
        $finish;
    end
endmodule
