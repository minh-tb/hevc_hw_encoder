module tb_phase5_weight #(parameter W=10);
    localparam [1:0] CODE=(W-8)/2;
    localparam integer S=20-W, SCALE=1<<(W-8), MAX_PEL=(1<<W)-1;
    reg signed [15:0] p,q;
    reg [15:0] w0,w1;
    reg bi;
    wire [(W==10 ? 10 : 12)-1:0] sample;
    wp_blend #(.PIXEL_WIDTH(W==10 ? 10 : 12)) dut(.depth_code(CODE),.pred0(p),.pred1(q),.tap0(w0),.tap1(w1),.bi(bi),.pixel(sample));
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
            expected=bi ? (x*a+y*b+(SCALE*o+SCALE*t+1)*(1<<S))>>>(S+1) : ((x*a+(1<<(S-1)))>>>S)+SCALE*o;
            expected=expected<0 ? 0 : expected>MAX_PEL ? MAX_PEL : expected;
            #1 if(sample!==expected) $fatal(1,"case %d got %d expected %d",i,sample,expected);
        end
        $display("PASS 4000 %0d-bit uni/bi weighted predictions",W);
        $finish;
    end
endmodule
