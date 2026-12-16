`timescale 1ns/1ps
module tb_chroma_filter;
    reg clk=0,rst_n=0,in_valid=0,in_last=0,chroma_444=0;
    reg [7:0] in_idx;
    reg [11:0] in_sample;
    reg [2:0] pu_size_log2;
    reg [5:0] intra_mode;
    wire in_ready,out_valid,out_last;
    wire [11:0] out_sample;
    wire [7:0] out_idx;
    wire [1:0] depth_code=2;
    wire is_luma=0;
    integer ticks=0;
    wire out_ready=ticks%5!=2;
    always #1 clk=~clk;
    always @(posedge clk) ticks<=ticks+1;
    ref_sample_filter #(.PIXEL_WIDTH(12)) dut(.*);
    integer i,j,n,sz,f,m,filtered,count=0;
    // The middle and endpoints meet the strong-smoothing threshold.
    // A single interior peak distinguishes strong from normal smoothing.
    function integer ref_value(input integer idx);
        ref_value=(idx==2 || idx==2*n+2) ? 3552 : 2048;
    endfunction
    integer expected;
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        for(f=0;f<2;f=f+1) for(sz=2;sz<=5;sz=sz+1) for(m=0;m<=2;m=m+1) begin
            chroma_444=f;
            pu_size_log2=sz;
            intra_mode=m;
            n=1<<sz;
            filtered=f && sz>=3 && m!=1;
            for(i=0;i<=4*n;i=i+1) begin
                in_valid=1; in_idx=i; in_last=i==4*n; in_sample=ref_value(i);
                @(posedge clk);
                while(!in_ready) @(posedge clk);
                @(negedge clk);
            end
            in_valid=0; in_last=0;
            j=0;
            while(j<=4*n) begin
                @(posedge clk);
                if(out_valid && out_ready) begin
                    expected=ref_value(j);
                    if(filtered && j!=0 && j!=2*n && j!=4*n)
                        expected=(ref_value(j-1)+2*expected+ref_value(j+1)+2)>>2;
                    if(out_sample!==expected || out_idx!==j || out_last!==(j==4*n))
                        $fatal(1,"444=%b n=%0d mode=%0d idx=%0d got=%0d expected=%0d",chroma_444,n,m,j,out_sample,expected);
                    j=j+1;
                    count=count+1;
                end
            end
            @(negedge clk);
        end
        $display("PASS %0d chroma reference taps, no chroma strong smoothing",count);
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
