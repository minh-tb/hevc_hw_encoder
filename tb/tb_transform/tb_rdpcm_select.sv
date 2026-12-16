`timescale 1ns/1ps
module tb_rdpcm_select;
    reg clk=0,valid=0,enabled,intra;
    reg [5:0] angle;
    reg signed [15:0] sample;
    reg [4:0] x,y;
    wire [1:0] mode;
    integer i,j,t,n,d,checks=0;
    always #1 clk=~clk;
    rdpcm_select dut(.*);
    initial begin
        for(d=0;d<2;d=d+1) begin
            enabled=d; intra=1;
            for(i=0;i<35;i=i+1) begin
                angle=i; #1;
                if(mode !== (!d ? 0 : i==10 ? 1 : i==26 ? 2 : 0))
                    $fatal(1,"implicit angle %0d",i);
                checks=checks+1;
            end
            intra=0;
            for(n=4;n<=32;n=n*2) for(t=0;t<3;t=t+1) begin
                for(j=0;j<n;j=j+1) for(i=0;i<n;i=i+1) begin
                    @(negedge clk); valid=1; x=i; y=j;
                    sample = ((t==1 ? j : t==2 ? i : i+j) & 1) ? (n==16 ? 8192 : 16383) : (n==16 ? -8192 : -16383);
                    if ((i+j)%5==0) begin @(negedge clk); valid=0; sample='x; end
                end
                @(negedge clk); valid=0;
                if(mode !== (d ? t:0)) $fatal(1,"explicit n=%d t=%d mode=%d",n,t,mode);
                checks=checks+1;
            end
        end
        $display("PASS %0d RDPCM selections, implicit all modes and explicit off/H/V at 4..32",checks);
        $finish;
    end
endmodule
