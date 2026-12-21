`timescale 1ns/1ps
module tb_palette_binarizer;
    reg clk=0,rst_n=0,start=0,bin_ready=0;
    reg [2:0] kind;
    reg [10:0] symbol,limit;
    reg [6:0] idc;
    wire bin_valid,bin_value,bin_ep,done;
    wire [7:0] bin_ctx;
    always #5 clk=~clk;
    palette_binarizer dut(.*);
    integer expected[0:63],wr,rd,tests=0,num_bins=0,stalls=0,regular=0;
    integer i,j,k;
    reg hold=0;
    reg [9:0] stable;
    task bit_ref(input integer val,ctx);
        begin
            expected[wr]=val*512+ctx;
            wr=wr+1;
        end
    endtask
    task fixed_ref(input integer val,width);
        integer n;
        for(n=width-1;n>=0;n=n-1) bit_ref((val>>n)&1,256);
    endtask
    task eg_ref(input integer val,order);
        integer n,t;
        begin
            t=val+(1<<order);
            n=$clog2(t+1)-1;
            repeat(n-order) bit_ref(1,256);
            bit_ref(0,256);
            fixed_ref(t,n);
        end
    endtask
    task tb_ref(input integer val,maximum);
        integer k,u;
        begin
            k=$clog2(maximum+2)-1;
            u=(2<<k)-maximum-1;
            if(val<u) fixed_ref(val,k);
            else fixed_ref(val+u,k+1);
        end
    endtask
    task test(input integer op,v,m,index);
        integer n,p,r,b,a,ctx;
        begin
            @(negedge clk);
            kind=op; symbol=v; limit=m; idc=index; wr=0; rd=0;
            case(op)
                0: fixed_ref(v,m);
                1: tb_ref(v,m);
                2: eg_ref(v,m);
                3: begin
                    if(v>=(4<<m)) begin
                        fixed_ref(15,4);
                        eg_ref(v-(4<<m),m+1);
                    end else begin
                        repeat(v>>m) bit_ref(1,256);
                        bit_ref(0,256);
                        fixed_ref(v,m);
                    end
                end
                4: begin
                    p=$clog2(v+1);
                    r=$clog2(m+1);
                    for(n=0;n<=p && n<r;n=n+1) begin
                        ctx=n==0 ? (index<1?203:index<3?204:205) : n<3?206:n<5?207:256;
                        bit_ref(n<p,ctx);
                    end
                    if(p>1) begin
                        b=1<<(p-1);
                        tb_ref(v-b,m<2*b ? m-b:b-1);
                    end
                end
                5: begin
                    a=v<0 ? -v:v;
                    for(n=0;n<=a && n<5;n=n+1) bit_ref(n<a,n==0?16:17);
                    if(a>=5) eg_ref(a-5,0);
                    if(a) bit_ref(v<0,256);
                end
                6: bit_ref(v,m);
            endcase
            start=1;
            @(negedge clk); start=0; kind='x; symbol='x; limit='x; idc='x;
            wait(done); @(negedge clk);
            if(rd!=wr) $fatal(1,"op=%d symbol=%d limit=%d short %d/%d",op,v,m,rd,wr);
            num_bins=num_bins+rd; tests=tests+1;
        end
    endtask
    always @(negedge clk) bin_ready<=($urandom%4)!=0;
    always @(posedge clk) if(rst_n) begin
        if(hold && (!bin_valid || {bin_ep,bin_ctx,bin_value}!==stable)) $fatal(1,"changed stalled bin");
        hold=bin_valid && !bin_ready; stable={bin_ep,bin_ctx,bin_value};
        if(hold) stalls=stalls+1;
        if(bin_valid && bin_ready) begin
            if(rd>=wr || {bin_value,bin_ep,(bin_ep ? 8'd0:bin_ctx)}!==expected[rd])
                $fatal(1,"test=%0d bin %0d/%0d got %b/%b/%d expected %d",tests,rd,wr,bin_value,bin_ep,bin_ctx,expected[rd]);
            rd=rd+1; if(!bin_ep) regular=regular+1;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(i=0;i<2048;i=i+1) test(2,i,3,0);
        for(i=0;i<=64;i=i+1)
            for(j=0;j<=i;j=j+1) test(1,j,i,0);
        for(i=3;i<=11;i=i+1)
            for(j=0;j<1024;j=j+7) test(3,j,i,0);
        for(i=0;i<1024;i=i+1) begin
            test(4,i,i,i%7);
            test(4,i/2,i,(i+2)%7);
            test(4,0,i,0);
            test(4,i,1023,3);
        end
        for(i=-51;i<=51;i=i+1) test(5,i,0,0);
        test(0,1023,10,0); test(0,179,8,0); test(6,0,201,0);
        if(!stalls || !regular) $fatal(1,"missing coverage");
        $display("PASS Palette symbols=%0d num_bins=%0d regular=%0d stalls=%0d",tests,num_bins,regular,stalls);
        $finish;
    end
    initial #10000000 $fatal(1,"binarizer timeout");
endmodule
