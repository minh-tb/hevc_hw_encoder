module tb_phase6_entries #(parameter EXTENDED=0);
    reg clk=0, rst_n=0, clear=0, enable=1, valid=0, boundary=0, finish=0;
    reg play=0, out_ready=0;
    reg [11:0] index=0;
    reg [7:0] data;
    wire ready,staged,out_valid,done;
    wire [7:0] out_byte;
    wire [11:0] entries;
    wire [31:0] offset;
    wire [4:0] length_m1;
    wire awvalid,wvalid,bready,arvalid,rready;
    wire [32:0] awaddr,araddr;
    wire [255:0] wdata;
    reg awready=0,wready=0,bvalid=0,arready=0,rvalid=0;
    reg [255:0] rdata,mem[0:2];
    reg got_aw=0,got_w=0;
    integer n=0,wr=0,rd=0,i;
    localparam BASE=24*128*128+16*4*16384;
    reg [32:0] active_stage_base = EXTENDED ? BASE : 0;
    reg [7:0] raw[0:72];
    wire [32:0] active_memory_end = EXTENDED ? BASE+96 : 0;
    wire segment_overflow;
    segment_store #(.EXTENDED_PROFILE_EN(EXTENDED)) dut(.*);
    always #1 clk=~clk;
    always @(negedge clk) begin
        awready=$urandom%3==0;
        wready=$urandom%3==0;
        arready=$urandom%3==0;
        out_ready=$urandom%3!=0;
    end
    always @(posedge clk) begin
        if(awvalid && awready) begin
            if(awaddr!=BASE+32*wr || got_aw) $fatal(1,"write address");
            got_aw<=1;
        end
        if(wvalid && wready) begin
            if(got_w) $fatal(1,"duplicate W");
            mem[wr]<=wdata; got_w<=1;
        end
        if(got_aw && got_w && !bvalid && $urandom%2) bvalid<=1;
        if(bvalid && bready) begin
            wr<=wr+1; got_aw<=0; got_w<=0; bvalid<=0;
        end
        if(arvalid && arready) begin
            if(araddr!=BASE+32*rd || wr!=3) $fatal(1,"read address");
            rvalid<=1; rdata<=mem[rd]; rd<=rd+1;
        end
        if(rvalid && rready) rvalid<=0;
        if(out_valid && out_ready) begin
            if(out_byte!==raw[n]) $fatal(1,"replay mismatch %0d",n);
            n<=n+1;
        end
    end
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(i=0;i<73;i=i+1) begin
            raw[i] = i==31 || i==40 || i==72 ? 128 :
                     i==34 ? 2 : i==39 ? 3 : i<41 ? 0 : i;
            data=raw[i]; valid=1;
            @(posedge clk); while(!ready) @(posedge clk);
            @(negedge clk); valid=0;
            if(i==31 || i==40) begin
                boundary=1; @(negedge clk); boundary=0;
            end
        end
        finish=1; @(negedge clk); finish=0;
        while(!staged) @(negedge clk);
        if(entries!==2 || offset!==46 || length_m1!==5) $fatal(1,"32 raw + 15 EPBs");
        index=1; @(negedge clk);
        if(offset!==11) $fatal(1,"9 raw + 3 EPBs, offset=%d",offset);
        play=1;
        while(!done) @(negedge clk);
        if(n!=73 || rd!=3) $fatal(1,"length");
        if (EXTENDED) begin
            play=0; clear=1;
            @(negedge clk); clear=0; valid=1; data=8'h51; wr=0;
            wait(segment_overflow);
            repeat(6) @(negedge clk);
            if(ready || awvalid || wvalid || !segment_overflow || wr!=3)
                $fatal(1,"segment escaped reservation");
            $display("PASS bounded segment writes");
        end
        $display("PASS 18 EPBs, aligned and partial writes, independent AXI stalls");
        $finish;
    end
    initial #5000 $fatal(1,"timeout");
endmodule
