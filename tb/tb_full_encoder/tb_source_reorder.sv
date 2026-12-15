module tb_source_reorder;
    parameter EXTENDED=1;
    localparam W=EXTENDED ? 12 : 10;
    localparam [W-1:0] MID = 1 << (W-1);
    localparam LANES=EXTENDED ? 4 : 8;
    localparam BEATS=8192/LANES;
    reg clk=0,rst_n=0,start=0,enable=1,request=0,play=0,in_valid=0,out_ready=0;
    wire [63:0] xheads=1,yheads=1;
    reg [15:0] poc=0;
    wire [5:0] active_cols=2,active_rows=1;
    wire [11:0] active_total_ctus=2;
    wire [32:0] active_orig_base=33'd98304;
    wire ready,in_ready,out_valid,capturing,awvalid,wvalid,bready,arvalid,rready;
    wire [32:0] awaddr,araddr;
    wire [255:0] wdata;
    wire [3*W-1:0] mean,sample;
    reg awready=0,wready=0,bvalid=0,arready=0,rvalid=0;
    reg [255:0] rdata,mem[0:BEATS-1];
    reg got_a=0,got_d=0;
    integer sent=0,received=0,writes=0,reads=0;
    function automatic [3*W-1:0] vector(input integer i);
        vector={i[W-1:0], ~i[W-1:0], i[12 -: W]};
    endfunction
    wire [3*W-1:0] pixel=vector(sent);
    source_reorder #(.EXTENDED_PROFILE_EN(EXTENDED)) dut(.*);
    always #1 clk=~clk;
    always @(negedge clk) begin
        awready=$urandom%3!=0;wready=$urandom%3!=0;
        arready=$urandom%3!=0;out_ready=$urandom%3!=0;
        in_valid=sent<8192 && $urandom%3!=0;
    end
    always @(posedge clk) if(rst_n) begin
        if(in_valid && in_ready) sent<=sent+1;
        if(awvalid && awready) begin
            if(awaddr!==active_orig_base+writes*32 || got_a) $fatal(1,"address");
            got_a<=1;
        end
        if(wvalid && wready) begin
            if(got_d || writes>=BEATS) $fatal(1,"data");
            if(EXTENDED && |(wdata & {4{64'hffff_f000_f000_f000}})) $fatal(1,"reserved");
            got_d<=1; mem[writes]<=wdata;
        end
        if(got_a && got_d) bvalid<=1;
        if(bready && bvalid) begin
            got_a<=0;got_d<=0;bvalid<=0;writes<=writes+1;
        end
        if(arvalid && arready) begin
            if(araddr!==active_orig_base+reads*32) $fatal(1,"replay address");
            rvalid<=1;rdata<=mem[reads]; reads<=reads+1;
        end
        if(rvalid && rready) rvalid<=0;
        if(out_ready && out_valid) begin
            if(sample!==vector(received)) $fatal(1,"sample %d",received);
            received<=received+1;
        end
    end
    initial begin
        repeat(4) @(negedge clk);rst_n=1;start=1;
        @(negedge clk);start=0; request=1;
        @(negedge clk);request=0;
        wait(ready);@(negedge clk);
        if(sent!=8192 || writes!=BEATS || mean!={3{MID}}) $fatal(1,"mean or count");
        play=1; @(negedge clk);play=0;
        wait(received==8192);@(negedge clk);
        if(reads!=BEATS) $fatal(1,"read beats");
        $display("PASS source reorder %0d lanes, %0d DDR beats",LANES,BEATS);
        $finish;
    end
    initial #500000 $fatal(1,"timeout");
endmodule
