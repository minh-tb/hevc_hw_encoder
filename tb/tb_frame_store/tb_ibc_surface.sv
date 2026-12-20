`timescale 1ns / 1ps
module tb_ibc_surface;
    reg clk=0,rst_n=0,enable=0,frame_start=0,ctu_start=0,seal=0;
    always #5 clk=~clk;
    reg [1:0] chroma=1;
    reg [32:0] base=33'h100002000;
    reg [11:0] ctu_addr=0;
    reg [6:0] width=16,height=8;
    reg pixel_valid=0;
    reg [1:0] pixel_comp;
    reg [5:0] pixel_x,pixel_y;
    reg [9:0] pixel;
    reg req_valid=0,rsp_ready=0;
    reg [11:0] req_ctu;
    reg [1:0] req_comp;
    reg [3:0] req_x,req_y;
    wire req_ready,rsp_valid,rsp_local,ctu_ready,idle;
    wire [159:0] rsp_data;
    wire awvalid,wvalid,bready,arvalid,rready;
    wire [32:0] awaddr,araddr;
    wire [255:0] wdata;
    reg awready=0,wready=0,bvalid=0,arready=0,rvalid=0;
    reg [255:0] rdata;
    ibc_surface dut(.*);

    function automatic [9:0] sample(input integer id,c,x,y);
        sample=(id*71+c*317+y*53+x*3+29)&1023;
    endfunction
    function automatic [255:0] word(input integer id,c,x,y);
        integer i;
        for(i=0;i<16;i=i+1) word[16*i+:16]={6'b0,sample(id,c,4*x+(i%4),4*y+i/4)};
    endfunction
    reg [255:0] mem [0:16383];
    reg written [0:16383];
    reg hold_b=0,got_aw=0,got_w=0,got_ar=0;
    reg [32:0] wa,ra,prev_aw,prev_ar;
    reg [255:0] wd,prev_w;
    reg aw_stall=0,w_stall=0,ar_stall=0;
    integer ticks=0,writes=0,reads=0,hits=0,stalled=0,aw_first=0,w_first=0;
    integer ix,id,co,xx,yy;
    reg [31:0] lfsr=32'h5e4f9a2d;
    always @(posedge clk) begin
        ticks<=ticks+1;
        if(ticks>400000) $fatal(1,"timeout");
        lfsr<={lfsr[30:0],lfsr[31]^lfsr[21]^lfsr[1]^lfsr[0]};
        if(!enable && (arvalid || awvalid || wvalid || req_ready || rsp_valid)) $fatal(1,"disabled traffic");
        if(aw_stall && (!awvalid || awaddr!==prev_aw)) $fatal(1,"AW unstable");
        if(w_stall && (!wvalid || wdata!==prev_w)) $fatal(1,"W unstable");
        if(ar_stall && (!arvalid || araddr!==prev_ar)) $fatal(1,"AR unstable");
        aw_stall<=awvalid && !awready; prev_aw<=awaddr;
        w_stall<=wvalid && !wready; prev_w<=wdata;
        ar_stall<=arvalid && !arready; prev_ar<=araddr;
        awready<=lfsr[1] && !got_aw;
        wready<=lfsr[7] && !got_w;
        arready<=lfsr[11] && !got_ar;
        if(awvalid && awready) begin
            if(got_aw) $fatal(1,"duplicate AW");
            wa<=awaddr; got_aw<=1;
            if(!got_w && !(wvalid && wready)) aw_first<=aw_first+1;
        end
        if(wvalid && wready) begin
            if(got_w) $fatal(1,"duplicate W");
            wd<=wdata; got_w<=1;
            if(!got_aw && !(awvalid && awready)) w_first<=w_first+1;
        end
        if(got_aw && got_w && !hold_b && lfsr[8]) bvalid<=1;
        if(bready && bvalid) begin
            ix=(wa-base)>>5; id=ix>>10; co=(ix>>8)&3; xx=ix&15; yy=(ix>>4)&15;
            if(wa<base || wa[4:0] || id>=16 || co==3 || written[ix]===1 ||
               (co!=0 && chroma==0) || xx*4>=(co!=0 && chroma==1 ? width/2:width) ||
               yy*4>=(co!=0 && chroma==1 ? height/2:height)) $fatal(1,"bad address %h",wa);
            if(wd!==word(id,co,xx,yy)) $fatal(1,"wrong prefilter pixels %h %h",wa,wd);
            mem[ix]<=wd; written[ix]<=1; writes<=writes+1;
            bvalid<=0;got_aw<=0;got_w<=0;
        end
        if(arvalid && arready) begin
            if(got_ar || written[(araddr-base)>>5]!==1) $fatal(1,"stale DDR read %h",araddr);
            ra<=araddr;got_ar<=1;reads<=reads+1;
        end
        if(got_ar && lfsr[12]) begin rvalid<=1;rdata<=mem[(ra-base)>>5];end
        if(rvalid && rready) begin rvalid<=0;got_ar<=0;end
    end
    task automatic begin_ctu(input integer tag);
        begin
            @(negedge clk);while(!ctu_ready) @(negedge clk);
            ctu_addr=tag;ctu_start=1;@(negedge clk);ctu_start=0;
        end
    endtask
    task automatic fill(input integer tag);
        integer c,x,y;
        begin
            // Reverse order and insert bubbles, independent of the drain order.
            for(c=(chroma==0?0:2);c>=0;c=c-1)
                for(y=(c!=0 && chroma==1 ? height/2:height)-1;y>=0;y=y-1)
                    for(x=(c!=0 && chroma==1 ? width/2:width)-1;x>=0;x=x-1) begin
                        pixel_valid=1;pixel_comp=c;pixel_x=x;pixel_y=y;pixel=sample(tag,c,x,y);
                        @(negedge clk);pixel_valid=0;
                        if(lfsr[21]) @(negedge clk);
                    end
        end
    endtask
    task automatic finish_ctu;
        begin seal=1;@(negedge clk);seal=0;end
    endtask
    task automatic fetch(input integer tag,c,x,y,input bit expected_local);
        integer i,k;
        reg [255:0] refword;
        begin
            @(negedge clk);req_valid=1;req_ctu=tag;req_comp=c;req_x=x;req_y=y;
            do @(posedge clk);while(!req_ready);
            @(negedge clk);req_valid=0;while(!rsp_valid) @(negedge clk);
            refword=word(tag,c,x,y);
            for(k=0;k<4+lfsr[2:0];k=k+1) begin
                if(!rsp_valid || rsp_local!==expected_local) $fatal(1,"wrong response origin %d",tag);
                for(i=0;i<16;i=i+1)
                    if(rsp_data[10*i+:10]!==refword[16*i+:10]) $fatal(1,"stale response %d lane %d",tag,i);
                @(negedge clk);stalled=stalled+1;
            end
            if(expected_local) hits=hits+1;
            rsp_ready=1;@(negedge clk);rsp_ready=0;
        end
    endtask
    integer n;
    initial begin
        repeat(4) @(negedge clk);rst_n=1;
        req_valid=1;ctu_start=1;pixel_valid=1;seal=1;repeat(20) @(negedge clk);
        req_valid=0;ctu_start=0;pixel_valid=0;seal=0;
        if(!idle || !ctu_ready) $fatal(1,"disabled stalls");
        enable=1;frame_start=1;@(negedge clk);frame_start=0;
        begin_ctu(7);fill(7);fetch(7,2,1,0,1);
        hold_b=1;finish_ctu();
        wait(got_aw && got_w);
        fetch(7,0,0,0,1);
        begin_ctu(3);fill(3);fetch(3,1,1,0,1);fetch(7,2,0,0,1);
        finish_ctu();repeat(12) @(negedge clk);
        if(ctu_ready || idle || writes!=0 || reads!=0) $fatal(1,"overwrote pending bank");
        hold_b=0;
        wait(ctu_ready);fetch(7,2,1,0,0);wait(idle);
        if(writes!=24) $fatal(1,"420 writes %d",writes);
        for(n=0;n<12;n=n+1) fetch(3,n<8?0:(n<10?1:2),n<8?n%4:n%2,n<8?n/4:0,0);
        @(negedge clk);chroma=0;width=8;height=8;
        begin_ctu(9);fill(9);finish_ctu();
        // Issue a read on the exact clock that retires the final DDR tile.
        // The gather must keep its source bank until the BRAM tail returns.
        wait(writes==27);@(negedge clk);hold_b=1;
        wait(got_aw && got_w);@(negedge clk);hold_b=0;
        wait(bvalid);@(negedge clk);
        req_valid=1;req_ctu=9;req_comp=0;req_x=1;req_y=1;
        if(!req_ready || !bready) $fatal(1,"last B collision not exercised");
        @(negedge clk);req_valid=0;
        while(!rsp_valid) begin
            if(ctu_ready || idle || arvalid) $fatal(1,"last B allowed premature reuse");
            @(negedge clk);
        end
        if(!rsp_local) $fatal(1,"last B lost forwarding");
        for(n=0;n<16;n=n+1)
            if(rsp_data[10*n+:10]!==sample(9,0,4+n%4,4+n/4)) $fatal(1,"last B lane %d",n);
        hits=hits+1;rsp_ready=1;@(negedge clk);rsp_ready=0;wait(idle);
        if(writes!=28) $fatal(1,"mono writes");
        fetch(9,0,1,1,0);
        @(negedge clk);chroma=3;width=64;height=64;
        begin_ctu(13);fill(13);finish_ctu();wait(idle);
        fetch(13,2,15,15,0);
        if(writes!=796 || hits!=5 || reads!=15 || !aw_first || !w_first || !stalled) $fatal(1,"coverage");
        $display("PASS IBC surface writes=%0d local=%0d DDR=%0d AW-first=%0d W-first=%0d stalls=%0d",writes,hits,reads,aw_first,w_first,stalled);
        $finish;
    end
endmodule
