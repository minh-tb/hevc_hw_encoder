`timescale 1ns/1ps
module tb_palette_header;
    reg clk=0, rst_n=0, start=0, mono, ten_bit, escapes, bin_ready=0;
    always #5 clk=~clk;
    reg [7:0] pred_size;
    reg [6:0] size,num_reused;
    reg [127:0] reused;
    wire [5:0] entry_addr;
    reg [29:0] entry_data, mem[0:63];
    wire bin_valid, bin_value, done;
    palette_header dut(.*);
    integer i,k,j,tag,run,wr,rd,bits=0,cases=0,stalls=0;
    reg expect_bin[0:3999];
    reg hold=0,held;
    always @(posedge clk) begin
        entry_data<=mem[entry_addr];
        if(hold && (bin_valid!==1 || bin_value!==held)) $fatal(1,"header changed on stall");
        hold=bin_valid && !bin_ready;
        held=bin_value;
        if(hold) stalls=stalls+1;
        if(bin_valid && bin_ready) begin
            if(rd>=wr || bin_value!==expect_bin[rd])
                $fatal(1,"case %d bin %d got %b want %b",cases,rd,bin_value,expect_bin[rd]);
            rd=rd+1;
        end
    end
    always @(negedge clk) bin_ready<=($urandom%3)!=0;
    task fixed_bits(input integer v,width);
        integer n;
        begin
            for(n=width-1;n>=0;n=n-1) begin
                expect_bin[wr]=(v>>n)&1; wr=wr+1;
            end
        end
    endtask
    task eg(input integer v);
        integer n;
        begin
            n=0;
            while(v>=(1<<n)) begin
                fixed_bits(1,1); v=v-(1<<n); n=n+1;
            end
            fixed_bits(0,1); fixed_bits(v,n);
        end
    endtask
    task test(input integer old,cur,input [127:0] mask,input integer bd,one,esc);
        integer n,c,gap;
        begin
            @(negedge clk);
            wr=0; rd=0; pred_size=old; size=cur; reused=mask;
            mono=one; ten_bit=bd; escapes=esc;
            gap=0; num_reused=0;
            for(n=0;n<old && num_reused<64;n=n+1) begin
                if(mask[n]) begin
                    eg(gap==0 ? 0:gap+1); gap=0; num_reused=num_reused+1;
                end else gap=gap+1;
            end
            if(gap && num_reused<64) eg(1);
            if(num_reused<64) eg(size-num_reused);
            for(n=0;n<64;n=n+1) mem[n]=$urandom;
            for(c=0;c<(mono ? 1:3);c=c+1)
                for(n=num_reused;n<cur;n=n+1) fixed_bits(mem[n]>>(10*c),bd ? 10:8);
            if(cur) fixed_bits(esc,1);
            start=1; @(negedge clk); start=0;
            wait(done); @(negedge clk);
            if(wr!=rd) $fatal(1,"short header %0d/%0d",rd,wr);
            bits=bits+wr; cases=cases+1;
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        test(0,1,0,0,1,0);
        test(1,1,1,1,0,0);
        test(128,1,128'd1<<127,1,0,0);
        test(128,64,{64'd0,64'hffffffffffffffff},1,0,1);
        test(128,64,{64'hffffffffffffffff,64'd0},1,0,0);
        test(128,0,0,0,1,1);
        test(0,64,0,1,0,0);
        for(i=0;i<36;i=i+1)
            test(128,6+i,128'd1|(128'd1<<(i+1))|(128'd1<<(126-i)),i&1,i&2?1:0,i%3==0);
        if(!stalls) $fatal(1,"no stalls");
        $display("PASS Palette headers=%0d EP bins=%0d stalls=%0d",cases,bits,stalls);
        $finish;
    end
    initial #10000000 $fatal(1,"header timeout");
endmodule
