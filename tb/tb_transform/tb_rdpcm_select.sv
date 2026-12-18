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
    // Compare the running sums and the same-cycle mode, including the
    // last input of a block, stalls, ties and full signed excursions.
    integer acc[0:2],above[0:31],last_in,cur,delta,goal,totals=0;
    task check_sums;
        begin
            enabled=1; intra=0;
            for (n=4;n<=32;n=n*2) for(t=0;t<5;t=t+1) begin
                for (i=0;i<3;i=i+1) acc[i]=0;
                for(j=0;j<n;j=j+1) for(i=0;i<n;i=i+1) begin
                    case (t)
                        0: cur=0;
                        1: cur=((i+j)&1) ? -32768 : 32767;
                        2: cur=(j==0 && i==0) ? -32768 : 0;
                        3: cur=(i==n-1 && j==n-1) ? 32767 : 41;
                        default: cur=$signed($urandom % 65536)-32768;
                    endcase
                    valid=1; x=i; y=j; sample=cur;
                    acc[0]=acc[0]+(cur<0 ? -cur : cur);
                    delta=cur-(i ? last_in : 0);
                    acc[1]=acc[1]+(delta<0 ? -delta : delta);
                    delta=cur-(j ? above[i] : 0);
                    acc[2]=acc[2]+(delta<0 ? -delta : delta);
                    last_in=cur; above[i]=cur;
                    goal=acc[0]<=acc[1] && acc[0]<=acc[2] ? 0 : acc[1]<=acc[2] ? 1 : 2;
                    @(negedge clk);
                    if(dut.raw!==acc[0][26:0] || dut.horizontal!==acc[1][26:0] ||
                       dut.vertical!==acc[2][26:0] || mode!==goal[1:0])
                        $fatal(1,"accumulation at %d,%d n=%d t=%d",i,j,n,t);
                    if((i+3*j)%7==1) begin
                        valid=0; sample='x; x='x; y='x;
                        @(negedge clk);
                        if(mode!==goal[1:0]) $fatal(1,"stalled mode changed");
                    end
                    totals=totals+1;
                end
            end
            valid=0;
        end
    endtask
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
        check_sums;
        if(totals!=6800) $fatal(1,"missing running sums");
        $display("PASS 6800 sample prefixes and %0d RDPCM selections, implicit all modes and explicit off/H/V at 4..32",checks);
        $finish;
    end
endmodule
