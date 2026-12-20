`timescale 1ns / 1ps
module tb_ibc_directory;
    reg clk=0, rst_n=0, frame_start=0, enable=0, ctu_start=0, scope_start=0;
    reg [1:0] chroma=0,pixel_comp;
    reg [5:0] ctu_x=0,ctu_y=0,pixel_x,pixel_y;
    reg pixel_valid=0,query=0;
    reg [9:0] pixel;
    reg [39:0] query_samples;
    wire ready,result_valid,hit;
    wire [8:0] ref_x,ref_y;
    always #5 clk=~clk;
    ibc_directory dut(.*);
    localparam [39:0] A={10'd500,10'd300,10'd100,10'd123};
    localparam [39:0] B={10'd501,10'd300,10'd100,10'd123};
    integer hits=0,misses=0;
    task automatic check(input [39:0] key,input bit expected,input integer x,y);
        begin
            @(negedge clk);while(!ready) @(negedge clk);
            query_samples=key;query=1;@(negedge clk);query=0;
            while(!result_valid) @(negedge clk);
            if(hit!==expected || (hit && (ref_x!==x || ref_y!==y)))
                $fatal(1,"directory key=%h hit=%b ref=%d,%d",key,hit,ref_x,ref_y);
            if(hit) hits=hits+1;else misses=misses+1;
        end
    endtask
    task automatic start(input integer x,y,input bit independent);
        begin
            @(negedge clk);ctu_x=x;ctu_y=y;ctu_start=1;scope_start=independent;
            @(negedge clk);ctu_start=0;scope_start=0;
        end
    endtask
    task automatic fill(input integer bx,by,input [39:0] key,input bit check_early);
        integer c,k,n,x,y;
        begin
            // Complete the first luma row last, in reverse order.
            for(c=chroma==0?0:2;c>=0;c=c-1) begin
                n=(c>0 && chroma==1)?4:8;
                for(k=n*n-1;k>=0;k=k-1) begin
                    if(c==0 && k==0 && check_early) check(key,0,0,0);
                    x=k%n;y=k/n;pixel_comp=c;pixel_x=bx*n+x;pixel_y=by*n+y;
                    pixel=c==0 && k<4?key[10*k+:10]:10'd999;
                    pixel_valid=1;@(negedge clk);pixel_valid=0;
                end
            end
        end
    endtask
    task automatic reset_picture;
        begin
            @(negedge clk);frame_start=1;@(negedge clk);frame_start=0;
            while(!ready) @(negedge clk);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1; enable=1;
        reset_picture();start(0,0,1);check(A,0,0,0);
        fill(1,2,A,1);check(A,1,1,2);
        // The fourth tap changes only the tag, never the ten-bit bucket.
        check(B,0,0,0);fill(3,5,B,1);check(A,0,0,0);check(B,1,3,5);
        start(1,0,0);check(B,1,3,5);
        fill(6,7,B,0);check(B,1,14,7);
        // Same picture, independent scope. A dependent segment retains hits.
        start(1,3,1);check(B,0,0,0);
        chroma=1;fill(0,0,A,1);check(A,1,8,24);
        start(2,3,0);check(A,1,8,24);
        chroma=3;fill(7,7,A,0);check(A,1,23,31);
        reset_picture();start(1,3,1);check(A,0,0,0);check(B,0,0,0);
        enable=0;query=1;repeat(5) @(negedge clk);
        if(result_valid || hits!=7 || misses!=9) $fatal(1,"coverage %d %d",hits,misses);
        $display("PASS IBC directory hits=%0d misses=%0d including collision, scope, frame and incomplete tiles",hits,misses);
        $finish;
    end
    initial #120000 $fatal(1,"timeout");
endmodule
