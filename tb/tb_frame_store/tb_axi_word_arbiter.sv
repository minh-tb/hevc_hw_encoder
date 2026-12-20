`timescale 1ns / 1ps
module tb_axi_word_arbiter;
    reg clk=0,rst_n=0;
    always #5 clk=~clk;
    reg [1:0] p_awvalid=0,p_wvalid=0,p_bready=0,p_arvalid=0,p_rready=0;
    wire [1:0] p_awready,p_wready,p_bvalid,p_arready,p_rvalid;
    reg [65:0] p_awaddr,p_araddr;
    reg [511:0] p_wdata;
    wire [255:0] p_rdata;
    reg awready=0,wready=0,bvalid=0,arready=0,rvalid=0;
    wire awvalid,wvalid,bready,arvalid,rready;
    wire [32:0] awaddr,araddr;
    wire [255:0] wdata;
    reg [255:0] rdata;
    axi_word_arbiter dut(.*);
    reg [31:0] random_bits=32'h68bcb41e;
    reg aw=0,wd=0,ar=0;
    integer wc=0,rc=0,clocks=0;
    reg [1:0] wsel,rsel;
    always @(posedge clk) begin
        if(!rst_n) begin
            p_awvalid<=3;p_wvalid<=3;p_arvalid<=3;
            p_awaddr<={33'h1ffffffc0,33'h0};
            p_araddr<={33'h1ffffff80,33'h40};
            p_wdata<={{8{32'h11113333}},{8{32'h4444aaaa}}};
        end else begin
            clocks<=clocks+1;
            if(clocks>50000) $fatal(1,"arbiter timeout");
            random_bits<={random_bits[30:0],random_bits[31]^random_bits[21]^random_bits[1]^random_bits[0]};
            {awready,wready,arready,p_bready,p_rready}<=random_bits[8:2];
            // Both queues remain saturated. Under arbitrary stalls the grant
            // must alternate independently at B and R boundaries.
            wsel=wc[0]?2:1;rsel=rc[0]?2:1;
            if(wc<256) begin
                if(!aw && (!awvalid || awaddr!==p_awaddr[33*wc[0]+:33])) $fatal(1,"AW owner");
                if(!wd && (!wvalid || wdata!==p_wdata[256*wc[0]+:256])) $fatal(1,"W owner");
                if((p_awready & ~wsel) || (p_wready & ~wsel) || (p_bvalid & ~wsel)) $fatal(1,"cross write");
                if(awvalid && awready) begin aw<=1;p_awvalid<=p_awvalid & ~wsel;end
                if(wvalid && wready) begin wd<=1;p_wvalid<=p_wvalid & ~wsel;end
                if(aw && wd && random_bits[14]) bvalid<=1;
                if(bvalid && bready) begin
                    if(!(p_bvalid & p_bready & wsel)) $fatal(1,"B owner");
                    bvalid<=0;aw<=0;wd<=0;wc<=wc+1;
                    p_awvalid<=wc==255?0:3;p_wvalid<=wc==255?0:3;
                end
            end
            if(rc<256) begin
                if(!ar && (!arvalid || araddr!==p_araddr[33*rc[0]+:33])) $fatal(1,"AR owner");
                if((p_arready & ~rsel) || (p_rvalid & ~rsel)) $fatal(1,"cross read");
                if(arvalid && arready) begin
                    ar<=1;p_arvalid<=p_arvalid & ~rsel;rdata<={223'd0,araddr};
                end
                if(ar && random_bits[21]) rvalid<=1;
                if(rvalid && rready) begin
                    if(!(p_rvalid & p_rready & rsel) || p_rdata!==rdata) $fatal(1,"R owner");
                    rvalid<=0;ar<=0;rc<=rc+1;p_arvalid<=rc==255?0:3;
                end
            end
            if(rc==256 && wc==256) begin
                $display("PASS single-beat arbitration 256 reads and 256 writes, both clients saturated");
                $finish;
            end
        end
    end
    initial begin repeat(4) @(negedge clk);rst_n=1;end
endmodule
