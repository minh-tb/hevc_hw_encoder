`timescale 1ns/1ps
module tb_palette_dictionary;
    reg clk=0, rst_n=0, start=0, valid=0, last=0, luma_only=0;
    always #5 clk=~clk;
    reg [29:0] colour, prev[0:127], emitted[0:63];
    reg [7:0] pred_size;
    wire [6:0] pred_idx, local_id, size, num_reused, mapped;
    wire [29:0] pred_colour=prev[pred_idx];
    wire [127:0] reused;
    wire ready, id_valid, put, done;
    wire [5:0] write_idx;
    wire [29:0] new_entry;
    reg [6:0] lookup;
    integer i,received,expected,entries,checks=0;
    palette_dictionary dut(.*);
    always @(posedge clk) begin
        if(id_valid) begin
            if(local_id!==expected) $fatal(1,"local id %0d expected %0d",local_id,expected);
            received=received+1;
        end
        if(put) begin
            if(write_idx!==entries) $fatal(1,"nonsequential table");
            emitted[write_idx]=new_entry; entries=entries+1;
        end
    end
    task begin_cu(input integer n);
        begin
            @(negedge clk); start=1; pred_size=n; received=0; entries=0;
            @(negedge clk); start=0;
        end
    endtask
    task send(input integer pixel,id,odd,tail);
        integer wanted;
        begin
            wanted=received+1;
            while(!ready) @(negedge clk);
            valid=1; colour=pixel; luma_only=odd; last=tail; expected=id;
            @(negedge clk); valid=0; colour='x; last=0; luma_only=0;
            while(received<wanted) @(negedge clk);
        end
    endtask
    task check(input integer id,idx);
        begin
            lookup=id; #1;
            if(mapped!==idx) $fatal(1,"remap %0d got %0d expected %0d",id,mapped,idx);
            checks=checks+1;
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(i=0;i<128;i=i+1) prev[i]=1023-i;
        prev[0]=9; prev[5]=2; prev[127]=1;
        begin_cu(128);
        send(1,0,0,0); send(2,1,0,0); send(3,2,0,0); send(9,3,0,0);
        send(3,2,0,0); send(2,1,0,0); send(1025,0,1,0); send(1025,4,0,1);
        wait(done); #1;
        if(entries!=3 || size!==3 || num_reused!==2 || reused!==((128'd1<<127)|32) ||
           emitted[0]!==2 || emitted[1]!==1 || emitted[2]!==3) $fatal(1,"predictor ordering");
        check(0,1); check(1,0); check(2,2); check(3,3); check(4,3);
        begin_cu(0);
        for(i=0;i<128;i=i+1) send(i%64,i%64,0,0);
        send(65,64,0,1);
        wait(done); #1;
        if(size!==64 || num_reused!==0 || reused!==0 || entries!=64) $fatal(1,"full table");
        for(i=0;i<65;i=i+1) check(i,i);
        for(i=0;i<128;i=i+1) prev[i]=127-i;
        begin_cu(128);
        for(i=0;i<128;i=i+1) send(i%64,i%64,0,i==127);
        wait(done); #1;
        if(size!==64 || num_reused!==64 || reused!=={64'hffffffffffffffff,64'd0})
            $fatal(1,"64-entry reuse");
        for(i=0;i<64;i=i+1) check(i,63-i);
        begin_cu(128);
        for(i=0;i<64;i=i+1) send(i,i,0,i==63);
        wait(done); #1;
        if(size!==0 || entries!=0 || reused!==0) $fatal(1,"singleton suppression");
        for(i=0;i<64;i=i+1) check(i,0);
        $display("PASS Palette dictionary %0d remaps, 64 reused, singleton and overflow escapes",checks);
        $finish;
    end
    initial #1000000 $fatal(1,"dictionary timeout");
endmodule
