`timescale 1ns/1ps
module tb_palette_predictor;
    reg clk=0, rst_n=0;
    always #5 clk=~clk;
    reg clear=0, save=0, restore=0, put=0, commit=0;
    reg [6:0] read_idx=0;
    reg [5:0] write_idx=0;
    reg [29:0] new_entry=0;
    reg [6:0] current_size=0;
    reg [127:0] reused=0;
    wire [7:0] size;
    wire [29:0] entry;
    wire busy;
    palette_predictor dut(.*);

    reg [29:0] live[0:127], snap[0:127], tmp[0:127];
    integer count=0, saved=0, next_id=1, checks=0, full=0, restores=0, hits=0;
    integer k;
    task verify;
        integer j;
        begin
            if(size!==count) $fatal(1,"predictor size %0d expected %0d",size,count);
            if(count==128) full=full+1;
            for(j=0;j<count;j=j+1) begin
                read_idx=j; #1;
                if(entry!==live[j]) $fatal(1,"entry %0d got %h expected %h",j,entry,live[j]);
                checks=checks+1;
            end
        end
    endtask
    task snapshot;
        integer i;
        begin
            saved=count;
            for(i=0;i<count;i=i+1) snap[i]=live[i];
        end
    endtask
    task change(input integer total,step,accept,sync);
        integer i,n;
        begin
            n=0; reused=0;
            if(step!=0)
                for(i=step-1;i<count && n<total;i=i+step) begin
                    reused[i]=1; tmp[n]=live[i]; n=n+1; hits=hits+1;
                end
            for(i=n;i<total;i=i+1) begin
                tmp[i]=(next_id*529381)&30'h3fffffff; next_id=next_id+1;
            end
            current_size=total;
            for(i=0;i<total;i=i+1) begin
                @(negedge clk);
                put=1; write_idx=i; new_entry=tmp[i];
            end
            if(total==0) @(negedge clk);
            commit=accept; save=sync;
            if(accept) begin
                n=total;
                for(i=0;i<count && n<128;i=i+1)
                    if(!reused[i]) begin tmp[n]=live[i]; n=n+1; end
                count=n;
                for(i=0;i<count;i=i+1) live[i]=tmp[i];
            end
            if(sync) snapshot();
            @(negedge clk); put=0; commit=0; save=0;
            current_size='x; reused='x;
            while(busy) @(negedge clk);
            verify();
        end
    endtask
    task row_start;
        integer i;
        begin
            @(negedge clk); restore=1;
            @(negedge clk); restore=0;
            count=saved;
            for(i=0;i<count;i=i+1) live[i]=snap[i];
            restores=restores+1;
            verify();
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        verify();
        row_start();
        change(64,0,1,0);
        change(64,0,1,1);
        change(64,2,1,0); // includes predictor 127
        change(63,3,0,0); // rejected CU must not enter history
        change(27,5,1,0);
        row_start();
        change(0,0,1,0);
        for(k=1;k<=100;k=k+1) begin
            change((k*39)%65,k%8,k%7!=0,k%9==0);
            if(k%5==0) row_start();
        end
        change(0,0,0,1); // CTU x=1 ends with a non-Palette CU
        change(43,0,1,0);
        row_start();
        @(negedge clk); clear=1; restore=1;
        @(negedge clk); clear=0; restore=0; count=0; saved=0;
        verify();
        change(7,0,1,0);
        row_start();
        if(!hits || !full || !checks || !restores) $fatal(1,"missing coverage");
        $display("PASS Palette predictor checks=%0d full=%0d reuses=%0d restores=%0d",
                 checks,full,hits,restores);
        $finish;
    end
    initial #1000000 $fatal(1,"predictor deadlock");
endmodule
