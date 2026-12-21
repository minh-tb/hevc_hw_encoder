`timescale 1ns/1ps
// Fixed descriptors driven through synchronous memories. Compare bin values,
// context IDs and order across escape, delta-QP and copy flag boundaries.
module tb_syntax_palette;
    reg clk=0, rst_n=0, start=0;
    always #5 clk=~clk;
    reg [6:0] size;
    reg [10:0] run_count;
    reg [11:0] escape_count;
    reg [2:0] log2_size=3;
    reg ten_bit, bypass, dqp_pending, chroma_pending;
    reg signed [6:0] delta_qp;
    reg bin_ready=0;
    reg [16:0] run_data, mem[0:1023];
    reg [10:0] escape_data;
    wire [9:0] run_addr;
    wire [11:0] escape_addr;
    wire bin_valid,bin_ep,bin_value,done;
    wire [7:0] bin_ctx;
    syntax_palette dut(.*);
    reg [9:0] ref_bin[0:65535];
    integer wr,rd,i,k,t,tests=0,seen=0,raw_delta=0,adjust=0;
    always @(posedge clk) begin
        run_data<=mem[run_addr];
        escape_data<=bypass ? escape_addr[7:0] : 11'd3;
        if(bin_valid && bin_ready) begin
            if(rd>=wr || {bin_value,bin_ep,(bin_ep ? 8'd0:bin_ctx)}!==ref_bin[rd])
                $fatal(1,"case %0d bin %0d/%0d got %d/%d/%0d expected %h",tests,rd,wr,bin_value,bin_ep,bin_ctx,ref_bin[rd]);
            if(!bin_ep && bin_ctx==16 && bypass) raw_delta=raw_delta+1;
            if(!bin_ep && bin_ctx==208) adjust=adjust+1;
            rd=rd+1;
        end
    end
    always @(negedge clk) bin_ready<=($urandom%3)!=0;
    task regular(input integer v,c);
        begin
            ref_bin[wr]={v[0],1'b0,c[7:0]}; wr=wr+1;
        end
    endtask
    task ep(input integer v,n);
        integer j;
        for(j=n-1;j>=0;j=j-1) begin
            ref_bin[wr]={v[j],1'b1,8'd0}; wr=wr+1;
        end
    endtask
    task check;
        begin
            @(negedge clk); start=1;
            @(negedge clk); start=0;
            wait(done); @(negedge clk);
            if(rd!=wr) $fatal(1,"short %d/%d",rd,wr);
            seen=seen+rd; tests=tests+1; wr=0; rd=0;
            @(negedge clk);
        end
    endtask
    initial begin
        wr=0; rd=0; repeat(3) @(negedge clk); rst_n=1;
        for(k=0;k<16;k=k+1) begin
            bypass=k[0]; ten_bit=k[1]; dqp_pending=k[2]; chroma_pending=k[3];
            delta_qp=-1;
            size=1; escape_count=30; run_count=3;
            mem[0]={7'd0,10'd19}; mem[1]={7'd1,10'd29}; mem[2]={7'd0,10'd13};
            ep(2,4); ep(0,1); // count minus one, then first index
            regular(0,201); regular(0,202);
            if(dqp_pending) begin regular(1,16); regular(0,17); ep(1,1); end
            if(chroma_pending && !bypass) regular(0,208);
            for(t=0;t<2;t=t+1) begin
                if(t) regular(0,201);
                regular(1,203); regular(1,206); regular(1,206);
                regular(1,207); regular(1,207); ep(0,1);
                ep(t ? 13:3,4);
            end
            regular(0,201);
            for(i=0;i<30;i=i+1)
                if(bypass) ep(i,ten_bit ? 10:8);
                else ep(3,4);
            check();
        end
        // No escapes. Both QP commands must be omitted even when pending.
        size=1; escape_count=0; run_count=1; check();
        // Four singletons followed by a long run. Adjusted indices 0,2,1,0,1.
        size=4; run_count=5;
        mem[0]=0; mem[1]=3<<10; mem[2]=1<<10; mem[3]=0; mem[4]=(2<<10)+59;
        ep(4,4); ep(0,2); ep(3,2); ep(2,2); ep(0,1); ep(2,2);
        regular(0,201); regular(0,202);
        regular(0,203); regular(0,204); regular(0,204); regular(0,203);
        check();
        // All 1024 positions change index. The final index is inferred,
        // prefixes have maximum 0 and the last copy flag is absent.
        log2_size=5; size=2; run_count=1024;
        for(i=0;i<1024;i=i+1) mem[i]=(i&1)<<10;
        ep(15,4); ep(62,6); ep(495,9); ep(0,1);
        regular(0,201); regular(0,202);
        for(i=32;i<1023;i=i+1) regular(0,201);
        check();
        if(raw_delta!=4 || adjust!=4) $fatal(1,"wrong QP syntax counts");
        $display("PASS Palette syntax cases=%0d bins=%0d bypass_delta=%0d chroma_adjust=%0d",tests,seen,raw_delta,adjust);
        $finish;
    end
    initial #3000000 $fatal(1,"syntax timeout");
endmodule
