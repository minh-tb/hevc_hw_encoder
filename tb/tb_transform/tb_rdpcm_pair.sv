`timescale 1ns/1ps
module tb_rdpcm_pair;
    reg clk = 0, valid, inverse, vertical;
    reg [4:0] x, y;
    reg signed [15:0] a, b;
    wire signed [15:0] p, q;
    always #5 clk = ~clk;

    rdpcm_pair dut(.clk(clk), .valid(valid), .inverse(inverse), .vertical(vertical),
                   .x(x), .y(y), .a(a), .b(b), .p(p), .q(q));

    integer samples [0:1023];
    integer diffs [0:1023];
    integer n, d, t, i, j, k, base, stride, count, extremes;
    task automatic pair;
        input integer px, py, va, vb, rp, rq;
        begin
            @(negedge clk);
            valid = 1;
            x = px; y = py; a = va; b = vb;
            #1;
            if ($signed(p) !== rp || $signed(q) !== rq)
                $fatal(1, "dir=%d inverse=%d (%0d,%0d) got=%0d/%0d want=%0d/%0d",
                       vertical, inverse, px, py, p, q, rp, rq);
            count = count + 2;
            if ((count % 14) == 0) begin
                @(negedge clk); valid=0; a='x; b='x; x=0; y=1;
            end
        end
    endtask
    initial begin
        count=0; extremes=0; valid=0;
        for (n=4; n<=32; n=n*2)
        for (d=0; d<2; d=d+1)
        for (t=0; t<3; t=t+1) begin
            vertical=d;
            stride = d ? n : 1;
            for (i=0;i<n*n;i=i+1) begin
                samples[i] = t==0 ? ((i/n+i%n)%2 ? 4095 : -4095) :
                             t==1 ? ((i*517+31)%8191-4095) : -23;
                base = d ? i<n : i%n==0;
                diffs[i] = samples[i] - (base ? 0 : samples[i-stride]);
                if (diffs[i]==8190 || diffs[i]==-8190) extremes=extremes+1;
            end
            for(k=0;k<=1;k=k+1) begin
                @(negedge clk); valid=0; inverse=k;
                for(j=0;j<n;j=j+1) for(i=0;i<n;i=i+2) begin
                    base=j*n+i;
                    if (k==0) pair(i,j,samples[base],samples[base+1],diffs[base],diffs[base+1]);
                    else pair(i,j,diffs[base],diffs[base+1],samples[base],samples[base+1]);
                end
            end
        end
        // A clipped output must not clip the running accumulator.
        @(negedge clk); valid=0; inverse=1; vertical=0;
        pair(0,0,30000,30000,30000,32767);
        pair(2,0,-30000,-30000,30000,0);
        pair(0,1,-30000,-30000,-30000,-32768);
        pair(2,1,30000,30000,-30000,0);
        if (!extremes || count!=16328) $fatal(1,"coverage %0d",count);
        $display("PASS RDPCM H/V 4..32, %0d samples including %0d extreme deltas",count,extremes);
        $finish;
    end
endmodule
