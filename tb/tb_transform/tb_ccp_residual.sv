`timescale 1ns/1ps
module tb_ccp_residual;
    reg clk=0, rst_n=0, in_valid=0, in_last=0;
    reg [4:0] x,y;
    reg [2:0] log2_size;
    reg signed [15:0] luma, chroma, decoded;
    wire signed [15:0] residual, reconstructed;
    wire [4:0] out_x,out_y;
    wire out_valid,out_last;
    wire [3:0] alpha;
    always #1 clk=~clk;
    ccp_residual dut(.*);
    integer yy[0:1023], cc[0:1023];
    integer i,j,k,n,d,sign,a,want,expected,zero=0,total=0,active=0,clipped=0;
    function automatic integer sat(input integer s);
        sat = s>32767 ? 32767 : s < -32768 ? -32768 : s;
    endfunction

    task automatic block(input integer code, input integer noise);
        begin
            n=1<<log2_size;
            a=(code==0) ? 0 : (1<<((code&7)-1)) * ((code&8) ? -1 : 1);
            for(i=0;i<n*n;i=i+1) begin
                if(i%11==5) begin in_valid=0; @(negedge clk); end
                x=i%n; y=i/n; in_valid=1; in_last=(i+1==n*n);
                yy[i]=((i*793+535)%8001)-4000;
                cc[i]=((yy[i]*a)>>>3)+(noise ? i%13-6 : 0);
                chroma=cc[i]; luma=yy[i];
                @(negedge clk);
                if(out_valid) $fatal(1,"early result");
            end
            in_valid=0; in_last=0; x=0; y=0;
            while(!out_valid) @(negedge clk);
            if(alpha!==code[3:0]) $fatal(1,"alpha=%d expected=%d",alpha,code);
            for(i=0;i<n*n;i=i+1) begin
                expected=cc[i]-((yy[i]*a)>>>3);
                if(!out_valid || out_x!=i%n || out_y!=i/n || residual!==expected[15:0] ||
                   out_last!==(i==n*n-1)) $fatal(1,"forward n=%0d pos=%0d",n,i);
                total=total+1;
                @(negedge clk);
            end
            if(out_valid) $fatal(1,"long replay");
            // The inverse path receives zeros when there was no IDCT.
            for(i=0;i<n*n;i=i+1) begin
                luma=yy[i]; decoded=noise ? i%13-6 : 0;
                @(negedge clk);
                if($signed(reconstructed)!==cc[i]) $fatal(1,"inverse %0d + %0d * %0d / 8",decoded,luma,a);
                if(code!=0 && !noise && cc[i]!=0) zero=zero+1;
                if(code!=0 && noise) active=active+1;
            end
            for(i=0;i<4;i=i+1) begin
                luma=i[0] ? -32768 : 32767; decoded=i[1] ? -32768 : 32767;
                want=$signed(decoded)+(($signed(luma)*a)>>>3);
                @(negedge clk);
                if($signed(reconstructed)!==sat(want)) $fatal(1,"inverse clip %d %d",want,reconstructed);
                if(want!=sat(want)) clipped=clipped+1;
            end
        end
    endtask

    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(d=2;d<=5;d=d+1) begin
            log2_size=d;
            for(k=0;k<2;k=k+1) begin
                block(0,k);
                for(sign=0;sign<2;sign=sign+1)
                    for(j=1;j<5;j=j+1) block(sign*8+j,k);
            end
        end
        if(!zero || !active || !clipped) $fatal(1,"coverage");
        $display("PASS CCP all scales 4..32 samples=%0d zero-CBF corrections=%0d coded=%0d clipped=%0d",
                 total,zero,active,clipped);
        $finish;
    end
    initial #600000 $fatal(1,"timeout");
endmodule
