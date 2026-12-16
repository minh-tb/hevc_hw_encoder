`timescale 1ns/1ps
// V2 uses two banks of 32768 x 72 bits. Scoreboard individual events,
// including EP expansion, across both banks and through the read pipeline.
module tb_packed_records;
    reg clk=0, rst_n=0, clear=0, seal=0, retire=0, drain=0;
    reg valid=0, ready=0;
    reg [1:0] tag_in=0;
    reg [11:0] data_in=0;
    wire in_ready, out_valid, done, overflow;
    wire [1:0] tag_out;
    wire [11:0] data_out;
    cabac_record_buffer #(.PIXEL_WIDTH(12)) dut(.*);
    always #1 clk=~clk;

    reg [13:0] expected[0:599999];
    integer wr=0, rd=0, boundary=0, bank=0;
    integer stalls=0, overlap=0, swaps=0, tails=0, coincident=0;
    integer i,j,k,latency;
    reg [15:0] lfsr=16'hace1;
    reg started=0, blocked=0;
    reg [13:0] held;
    task automatic tick;
        begin
            @(posedge clk);
            if (valid && in_ready) begin
                expected[wr]={tag_in,data_in};
                wr=wr+1;
                if (seal) coincident=coincident+1;
            end
            if (blocked && drain && (out_valid !== 1 || held !== {tag_out,data_out}))
                $fatal(1,"Lost stalled output at %0d",rd);
            blocked=out_valid && !ready;
            held={tag_out,data_out};
            if (blocked) stalls=stalls+1;
            if (seal && retire) swaps=swaps+1;
            if (drain && started && rd<boundary && out_valid !== 1)
                $fatal(1,"Bubble in packed replay at %0d",rd);
            if (out_valid) begin
                if (!drain || rd>=boundary || {tag_out,data_out} !== expected[rd])
                    $fatal(1,"Replay %0d/%0d expected %h got %h",rd,boundary,expected[rd],held);
                started=1;
                if (ready) begin
                    rd=rd+1;
                    if (valid && in_ready) overlap=overlap+1;
                end
            end
            if (done && rd!=boundary) $fatal(1,"Premature done %0d/%0d",rd,boundary);
            lfsr={lfsr[14:0],lfsr[15]^lfsr[13]^lfsr[12]^lfsr[10]};
            @(negedge clk);
        end
    endtask

    task automatic put(input [1:0] t, input [11:0] d, input last);
        begin
            tag_in=t; data_in=d; valid=1; seal=last;
            if (in_ready !== 1) $fatal(1,"Missing bank credit at event %0d",wr);
            tick();
            valid=0; seal=0;
        end
    endtask

    task automatic close_bank(input integer words, input sealed);
        begin
            if (sealed && in_ready) $fatal(1,"Accepted input during final commit");
            seal=!sealed;
            tick();
            seal=0;
            if (dut.length[bank] !== words || !dut.full[bank] || overflow)
                $fatal(1,"Bank %0d length %0d expected %0d",bank,dut.length[bank],words);
            bank=1-bank;
            tails=tails | (1<<(words%4));
        end
    endtask

    task automatic take(input integer last, input check_latency);
        begin
            boundary=last; drain=1; ready=0; latency=0;
            // Allow combinational drain gating to settle before counting clocks.
            #0.1;
            while (!out_valid && !done) begin
                tick(); latency=latency+1;
                if (latency>2) $fatal(1,"No response after registered URAM read");
            end
            if (check_latency && latency!=2)
                $fatal(1,"Expected 2 registered read clocks, observed %0d",latency);
            while (!done) begin
                ready=lfsr[0] || lfsr[1];
                if (lfsr[6:2]==0) drain=0;
                tick();
                drain=1;
                #0.1;
            end
            if (rd!=boundary) $fatal(1,"Short drain");
            retire=1; drain=0; ready=0; tick();
            retire=0; started=0;
        end
    endtask

    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        tick();
        // Both seal forms at all lane positions. Distinct high bits on PCM.
        for (i=4;i<12;i=i+1) begin
            for (j=0;j<i;j=j+1)
                put(3,12'hf00+i*12+j,i>=8 && j==i-1);
            close_bank(i,i>=8);
            take(wr,1);
        end
        close_bank(0,0); take(wr,0);
        // End in the middle of an EP record, then exactly on EP bit 12.
        for (i=1;i<=25;i=i+1) begin
            for (j=0;j<i;j=j+1) put(1,(i+j)%2,j==i-1);
            close_bank((i+11)/12,1);
            take(wr,1);
        end

        // Force the write and read banks to rotate on the very same edge.
        for (j=0;j<32;j=j+1) put(0,j,0);
        close_bank(32,0);
        boundary=wr; drain=1; ready=1;
        tick(); tick();
        for (j=0;j<32;j=j+1) put(3,4095-j,0);
        if (!done || rd!=boundary) $fatal(1,"Concurrent replay did not finish");
        retire=1; drain=0; ready=0;
        close_bank(32,0);
        retire=0; started=0;
        take(wr,1);

        // Synthetic transport stress for 3 x 64 x 64 12-bit residuals.
        // Three regular records and 25 bypass bins per level give 73728
        // packed records. The real syntax_coeff trace is checked separately.
        for (i=0;i<12288;i=i+1) begin
            put(0,i%186,0); put(0,9'h151,0); put(0,9'h17f,0);
            for (j=0;j<25;j=j+1)
                put(1,((4095^i)>>(j%12))&1,i==12287 && j==24);
        end
        close_bank(73728,1); k=wr;
        for (i=0;i<12288;i=i+1) put(3,i*37,0);
        close_bank(12288,0);
        if (in_ready) $fatal(1,"Third CTU accepted");
        take(k,0); take(wr,1);

        // Last available record can still accept EP extensions. A distinct
        // record must be rejected, set overflow, and leave replay intact.
        for (i=0;i<131071;i=i+1) put(0,i%186,0);
        for (i=0;i<12;i=i+1) put(1,i%2,0);
        valid=1; tag_in=2; data_in=1;
        tick();
        if (in_ready || !overflow) $fatal(1,"Capacity error missing");
        valid=0; seal=1; tick(); seal=0;
        if (dut.length[bank] !== 131072) $fatal(1,"Incorrect full-bank length");
        take(wr,1);
        clear=1; tick(); clear=0; bank=0;
        if (overflow || done || out_valid || !in_ready) $fatal(1,"Clear failed");
        // Abort a nonempty prefetched bank while its successor has a tail.
        put(2,1,0); close_bank(1,0); tick(); tick();
        put(3,12'hffe,0);
        clear=1; tick(); clear=0; bank=0; wr=rd;
        put(3,12'habc,1); close_bank(1,1); take(wr,1);
        if (rd!=wr || tails!=15 || overlap!=32 || swaps!=1 || !stalls || !coincident)
            $fatal(1,"Missing bank coverage");
        $display("PASS tails=%b seal_accept=%0d latency=2 stalls=%0d overlap=%0d swaps=%0d dense=73728 capacity=131072 events=%0d",
                 tails[3:0],coincident,stalls,overlap,swaps,rd);
        $finish;
    end
    initial #3000000 $fatal(1,"Timeout");
endmodule
