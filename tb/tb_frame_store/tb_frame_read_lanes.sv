module tb_frame_read_lanes #(parameter W=10, FORMAT=1);
    reg clk = 0, rst_n = 0;
    always #5 clk = ~clk;
    reg request = 0, accept = 0, arready = 0, rvalid = 0;
    reg [255:0] rdata;
    wire ready, valid, last, arvalid, rready;
    wire [32:0] addr;
    wire [W-1:0] sample;
    reg [11:0] w, h;
    reg [2:0] slot;
    reg signed [12:0] sx, sy;
    reg [6:0] bw, bh;
    reg [1:0] plane;
    wire [31:0] pixels = w*h;
    wire [31:0] cpixels = FORMAT==3 ? pixels : FORMAT==2 ? pixels/2 : pixels/4;
    reg [11:0] wx, wy;
    frame_store #(.PIXEL_WIDTH(W),.FRAME_WIDTH(1920),.FRAME_HEIGHT(1080)) dut(
        .clk(clk),.rst_n(rst_n),.chroma_format(FORMAT[1:0]),.active_frame_width(w),.active_frame_height(h),
        .active_cb_off(pixels*2),.active_cr_off((pixels+cpixels)*2),.active_slot_stride((pixels+2*cpixels)*2),
        .wr_x(wx),.wr_y(wy),.wr_slot(slot),.wr_comp(plane),.wr_valid(1'b0),
        .rd_req_valid(request),.rd_req_ready(ready),.rd_x(sx),.rd_y(sy),
        .rd_slot(slot),.rd_comp(plane),.rd_blk_w(bw),.rd_blk_h(bh),
        .rd_resp_valid(valid),.rd_resp_ready(accept),.rd_resp_pixel(sample),.rd_resp_last(last),
        .axi_arvalid(arvalid),.axi_arready(arready),.axi_araddr(addr),
        .axi_rvalid(rvalid),.axi_rready(rready),.axi_rdata(rdata),.axi_rlast(1'b1));

    integer cycle = 0, stalls = 0, beats = 0, received = 0, i;
    reg [15:0] seen = 0;
    function automatic [W-1:0] pattern(input integer pos);
        pattern = (pos * 29) ^ (pos >> 9);
    endfunction
    always @(posedge clk) begin
        cycle <= cycle + 1;
        accept <= cycle%5 > 1;
        arready <= cycle%3 != 0;
        if (arvalid && arready) begin
            if (addr[4:0] !== 0 || rvalid) $fatal(1, "Read address");
            for (i=0; i<16; i=i+1) rdata[i*16 +: 16] <= {{(16-W){1'b0}}, pattern((addr>>1)+i)};
            rvalid <= 1;
            beats <= beats + 1;
        end else if (rready && rvalid) rvalid <= 0;
    end

    task automatic check_block(input integer x0, y0, width, height, c, index);
        integer k, x, y, pw, ph, base, pos;
        begin
            @(negedge clk);
            sx=x0; sy=y0; bw=width; bh=height; plane=c; slot=index;
            pw=c && FORMAT!=3 ? w/2 : w;
            ph=c && FORMAT==1 ? h/2 : h;
            base=index*(w*h + 2*(FORMAT==3 ? w*h : FORMAT==2 ? w*h/2 : w*h/4));
            if (c!=0) base=base+w*h+(c-1)*pw*ph;
            wx=pw-1; wy=ph-1;
            #1;
            if (dut.wr_pixel_addr!==2*(base+pw*ph-1))
                $fatal(1,"Last write address format=%d component=%d",FORMAT,c);
            request=1;
            @(posedge clk);
            if (!ready) $fatal(1,"Unexpected request stall");
            @(negedge clk);
            request=0;
            k=0;
            while(k<width*height) begin
                @(posedge clk);
                if(valid) begin
                    x=x0+k%width;
                    y=y0+k/width;
                    x=x<0 ? 0 : x>=pw ? pw-1 : x;
                    y=y<0 ? 0 : y>=ph ? ph-1 : y;
                    pos=base+y*pw+x;
                    if(sample!==pattern(pos) || last!==(k==width*height-1))
                        $fatal(1,"Bad sample at %0d,%0d plane %d, actual %h expected %h",x,y,c,sample,pattern(pos));
                    if(accept) begin
                        k=k+1;
                        received=received+1;
                        seen[pos%16]=1;
                    end else stalls=stalls+1;
                end
            end
        end
    endtask

    integer c;
    initial begin
        w=136; h=136;
        repeat(3) @(negedge clk);
        rst_n=1;
        for(c=0; c<3; c=c+1) begin
            check_block(-4,-2,64,9,c,7);
            check_block(61,64,32,8,c,2);
            check_block(127,134,17,4,c,1);
        end
        w=1920; h=1080;
        check_block(1879,1074,64,9,0,5);
        check_block(919,534,64,9,1,4);
        check_block(0,539,64,1,2,3);
        if (FORMAT>=2) check_block(937,1073,64,12,2,7);
        if (FORMAT==3) check_block(1905,1073,35,9,1,7);
        if(seen!==16'hffff || stalls==0 || beats>=received) $fatal(1,"No coverage");
        $display("PASS all 16 lanes, %0d samples, %0d stalled cycles, %0d DDR reads",received,stalls,beats);
        $finish;
    end
    initial #500000 $fatal(1,"Timeout");
endmodule
