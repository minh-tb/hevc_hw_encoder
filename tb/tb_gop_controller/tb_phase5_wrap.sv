module tb_phase5_wrap;
    reg clk=0,rst_n=0,start=0;
    always #5 clk=~clk;
    wire launch,alloc,drop,done,lt,used;
    wire [2:0] victim,tid;
    wire [15:0] poc,anchor;
    wire [5:0] nal;
    wire [14:0] l0,l1;
    reg [7:0] busy=0;
    reg [15:0] slot[0:7];
    reg [2:0] free_id;
    integer i;
    always @* begin
        free_id=0;
        for (i=7;i>=0;i=i-1) if (!busy[i]) free_id=i;
    end
    always @(posedge clk) begin
        if (alloc && !(&busy)) begin busy[free_id]<=1; slot[free_id]<=poc; end
        if (drop) begin
            if (!busy[victim]) $fatal(1,"double free");
            busy[victim]<=0;
        end
    end
    gop_controller dut(.clk(clk),.rst_n(rst_n),.encode_start(start),.encode_done(done),
        .cfg_gop_structure(2'd2),.total_frames(16'd289),.multi_ref(1'b1),.lt_enable(1'b1),
        .lt_interval(8'd2),.source_ready(1'b1),.lt_present(lt),.lt_used(used),.lt_poc(anchor),
        .frame_start(launch),.frame_done(launch),.frame_poc(poc),.temporal_id(tid),.nal_type(nal),
        .alloc_slot(free_id),.alloc_ready(!(&busy)),.alloc_valid(alloc),
        .free_slot(victim),.free_valid(drop),.ref_l0(l0),.ref_l1(l1));
    slice_controller hdr(
        .chroma_format(2'd1),.clk(clk),.rst_n(rst_n),.frame_start(launch),.frame_poc(poc),
        .lt_poc(anchor),.lt_present(lt),.lt_used(used),.lt_enable(1'b1),.hierarchy(1'b1));
    reg [288:0] seen=0;
    integer wraps=0,leaves=0;
    always @(negedge clk) if(launch) begin
        if (seen[poc] || poc>=289) $fatal(1,"POC");
        seen[poc]=1;
        if ((tid==4)!=(nal==0)) $fatal(1,"TRAIL_N");
        if (tid==4) leaves=leaves+1;
        if (tid>0 && !(slot[l0[2:0]]<poc && slot[l1[2:0]]>poc &&
             l0[5:3]==l1[2:0] && l1[5:3]==l0[2:0])) $fatal(1,"list order");
        if (lt!== (poc!=0 && ((poc-1)%32)>=16)) $fatal(1,"retention POC=%d",poc);
        if (lt) begin
            if (anchor!==((poc-1)/32)*32 || (used && slot[l0[5:3]]!=anchor))
                $fatal(1,"anchor");
            force hdr.latched_poc=poc;
            force hdr.hdr_step=19;
            #1 if (hdr.hdr_next_nbits!=10 || hdr.hdr_next_val!=={22'd0,anchor[7:0],used,1'b1})
                $fatal(1,"delta_poc_msb_present_flag");
            force hdr.hdr_step=20;
            #1 if (hdr.hdr_next_val!==((poc>>8)-(anchor>>8))) $fatal(1,"delta_poc_msb_cycle_lt");
            if (poc==256 && anchor==224 && hdr.hdr_next_val==1) wraps=wraps+1;
            release hdr.latched_poc;
            release hdr.hdr_step;
        end
    end
    initial begin
        #20 rst_n=1; start=1; #10 start=0;
        wait(done);
        if (!(&seen) || wraps!=1 || leaves!=144) $fatal(1,"missing POC or wrap");
        $display("PASS 289 POCs, 144 TRAIL_N, LT 224 at POC 256, cycle 1");
        $finish;
    end
    initial #60000 $fatal(1,"timeout");
endmodule
