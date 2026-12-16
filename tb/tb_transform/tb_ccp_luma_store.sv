`timescale 1ns/1ps
module tb_ccp_luma_store;
    reg clk=0, rst_n=0, start_cu=0, wr=0, rd=0, update=0, cbf=0;
    reg [2:0] wr_log2,rd_log2;
    reg [5:0] wr_x,wr_y,rd_x,rd_y;
    reg large_cu=0;
    reg [3:0] slot,update_slot;
    reg signed [15:0] sample;
    wire signed [15:0] luma;
    wire available;
    ccp_luma_store dut(.*);
    always #1 clk=~clk;
    integer i,j,k,n,checks=0;
    initial begin
        repeat(2) @(negedge clk); rst_n=1; start_cu=1; slot=0; @(negedge clk); start_cu=0;
        // Overlay all speculative levels at the same CU-relative locations.
        for(k=2;k<=5;k=k+1) begin
            wr_log2=k; wr=1;
            for(i=0;i<1024;i=i+1) begin
                wr_x=i%32;wr_y=i/32;sample=k*1024+i-4096;
                @(negedge clk);
            end
        end
        wr=0;
        for(i=0;i<16;i=i+1) begin
            slot=i;update_slot=i;cbf=i[0];update=1;
            @(negedge clk); update=0;
            if(available!==i[0]) $fatal(1,"cbf %d",i);
        end
        slot=0;update_slot=0;cbf=1;update=1; @(negedge clk);update=0;
        if(!available) $fatal(1,"restored CBF");
        for(k=5;k>=2;k=k-1) begin
            rd=1;rd_log2=k;
            for(i=0;i<1024;i=i+1) begin
                rd_x=i%32;rd_y=i/32;
                @(negedge clk);
                if($signed(luma)!==k*1024+i-4096) $fatal(1,"luma mismatch %0d %0d",k,i);
                checks=checks+1;
            end
        end
        // A 64x64 inter CU evaluates every 32x32 and 16x16 partition
        // before any chroma TU. Retain all four quadrants at both sizes.
        rd=0; large_cu=1;
        for(k=4;k<=5;k=k+1) begin
            wr_log2=k; wr=1;
            for(i=0;i<4096;i=i+1) begin
                wr_x=i%64; wr_y=i/64; sample=(k-5)*4096+i;
                @(negedge clk);
            end
        end
        wr=0;
        for(k=5;k>=4;k=k-1) begin
            rd=1; rd_log2=k;
            for(i=0;i<4096;i=i+1) begin
                rd_x=i%64; rd_y=i/64;
                @(negedge clk);
                if($signed(luma)!==(k-5)*4096+i) $fatal(1,"quadrant alias size=%0d index=%0d got=%0d",k,i,luma);
                checks=checks+1;
            end
        end
        start_cu=1;rd=0;@(negedge clk);start_cu=0;
        for(i=0;i<16;i=i+1) begin
            slot=i; @(negedge clk); if(available!==0) $fatal(1,"stale slot");
        end
        $display("PASS CCP %0d signed samples and 16 CBF slots, restore and clear",checks);
        $finish;
    end
endmodule
