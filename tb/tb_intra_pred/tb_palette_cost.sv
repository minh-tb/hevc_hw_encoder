`timescale 1ns/1ps
module tb_palette_cost;
    reg clk=0,rst_n=0,decided=0,accept=0;
    reg bypass,ten_bit;
    reg [1:0] chroma;
    reg [5:0] side;
    reg [6:0] size,reuse_count;
    reg [10:0] runs;
    reg [11:0] escapes;
    reg [21:0] sad;
    reg [27:0] lambda_q8;
    reg [31:0] normal_cost;
    wire valid,win;
    always #1 clk=~clk;
    palette_cost dut(.*);
    integer i,wins=0;
    longint unsigned rate,raw,cost;
    task automatic check_cost;
        integer depth,components;
        reg expected;
        begin
            depth=ten_bit ? 10 : 8;
            components=chroma==0 ? 1 : 3;
            rate=12+(size-reuse_count)*components*depth+2*reuse_count+
                 runs*(3+$clog2(size+(escapes!=0)))+escapes*(depth+2);
            raw=side*side*depth*(chroma==3 ? 6 : chroma==1 ? 3 : 2)/2;
            cost=(ten_bit ? sad : sad*4)+((rate*lambda_q8+128)>>8);
            expected=size!=0 && rate<raw && (bypass || cost<normal_cost);
            decided=1;
            while(!valid) @(negedge clk);
            repeat(4) begin
                if(valid!==1 || win!==expected)
                    $fatal(1,"cost %0d rate %0d raw %0d expected %b got %b",cost,rate,raw,expected,win);
                @(negedge clk);
            end
            wins=wins+win;
            accept=1; @(negedge clk); accept=0; decided=0;
            if(valid) $fatal(1,"stale cost after release");
        end
    endtask
    initial begin
        repeat(2) @(negedge clk); rst_n=1;
        for(i=0;i<480;i=i+1) begin
            side=8<<(i%3); chroma=i%5==0 ? 0 : i%5==1 ? 1 : 3;
            size=i%65; reuse_count=i%2 ? size/2 : 0;
            sad=i*19; ten_bit=i[1]; bypass=i[2]; lambda_q8=253+i;
            runs=1+(i%side); escapes=i%7 ? i%side : 0;
            normal_cost=32'hffffffff;
            check_cost();
            normal_cost=cost;
            check_cost();
            normal_cost=cost+1;
            check_cost();
        end
        bypass=0; ten_bit=1; chroma=3; side=32; size=64;
        reuse_count=0; escapes=1024; runs=1024; sad=1047552;
        lambda_q8=28'hfffffff; normal_cost=32'hffffffff;
        check_cost();
        bypass=1; escapes=3072; check_cost();
        if(wins==0 || wins>=1440) $fatal(1,"no cost discrimination");
        $display("PASS 1442 Palette RD decisions, %0d wins, lossless cap, ties and stalls",wins);
        $finish;
    end
    initial #60000 $fatal(1,"timeout");
endmodule
