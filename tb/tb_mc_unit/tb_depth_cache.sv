module tb_depth_cache #(parameter W=12);
    reg clk=0,rst_n=0,cache_invalidate=0,req_valid=0,req_is_4x4=0;
    reg signed [11:0] req_x,req_y;
    reg [2:0] req_slot;
    wire req_ready,resp_valid,axi_arvalid,axi_rready,buf_req_valid;
    wire [W*144-1:0] resp_y_flat;
    wire [32:0] axi_araddr;
    wire [7:0] axi_arlen;
    reg [255:0] axi_rdata;
    reg axi_rvalid=0,axi_rlast=0;
    integer ticks=0,beats=0,addr,left=0,i,j,base=0,checks=0;
    wire axi_arready=ticks%7!=1;
    always #1 clk=~clk;
    function automatic integer value(input integer sample_idx);
        value=(base+sample_idx*353+sample_idx/16384*13+1757)&((1<<W)-1);
    endfunction
    ref_search_cache #(.PIXEL_WIDTH(W)) dut(
        .clk(clk),.rst_n(rst_n),.cache_invalidate(cache_invalidate),
        .ctu_base_x(12'd0),.ctu_base_y(12'd0),.req_valid(req_valid),.req_ready(req_ready),
        .req_comp(2'd0),.req_slot(req_slot),.req_x(req_x),.req_y(req_y),
        .req_is_4x4(req_is_4x4),.req_force_bypass(1'b0),.resp_valid(resp_valid),.resp_y_flat(resp_y_flat),
        .buf_req_valid(buf_req_valid),.buf_resp_valid(1'b0),.buf_req_ready(1'b0),
        .active_frame_w(12'd128),.active_frame_h(12'd128),.active_slot_stride(32'd49152),
        .axi_arready(axi_arready),.axi_arvalid(axi_arvalid),.axi_arlen(axi_arlen),.axi_araddr(axi_araddr),
        .axi_rvalid(axi_rvalid),.axi_rready(axi_rready),.axi_rlast(axi_rlast),.axi_rdata(axi_rdata));
    always @(posedge clk) begin
        ticks<=ticks+1;
        if(buf_req_valid) $fatal(1,"unexpected cache bypass");
        if(axi_arready && axi_arvalid) begin addr=axi_araddr/2; left=axi_arlen+1; end
        if(axi_rready && axi_rvalid) begin
            left=left-1; addr=addr+16; beats=beats+1;
        end
    end
    always @(negedge clk) begin
        axi_rvalid=left>0 && ticks%5!=1; axi_rlast=left==1;
        for(i=0;i<16;i=i+1) axi_rdata[16*i+:16]=value(addr+i);
    end
    task automatic fetch(input integer slot,x,y,n);
        integer u,v,a,b,expected;
        begin
            req_slot=slot; req_x=x; req_y=y; req_is_4x4=n==4; req_valid=1;
            @(posedge clk); while(!req_ready) @(posedge clk);
            @(negedge clk); req_valid=0;
            while(!resp_valid) @(negedge clk);
            for(v=0;v<n;v=v+1) for(u=0;u<n;u=u+1) begin
                a=x+u; b=y+v;
                a=a<0 ? 0 : a>127 ? 127 : a;
                b=b<0 ? 0 : b>127 ? 127 : b;
                expected=value(slot*24576+b*128+a);
                if(resp_y_flat[W*(12*v+u)+:W]!==expected)
                    $fatal(1,"xy=%0d/%0d got=%0d expected=%0d",a,b,resp_y_flat[W*(12*v+u)+:W],expected);
                checks=checks+1;
            end
            @(negedge clk);
        end
    endtask
    initial begin
        repeat(4) @(negedge clk); rst_n=1; @(negedge clk);
        fetch(0,0,0,4); fetch(0,15,7,4); fetch(0,13,11,12);
        fetch(0,-3,-1,12); fetch(0,121,122,12);
        fetch(2,15,7,12);
        base=323; cache_invalidate=1; @(negedge clk); cache_invalidate=0;
        fetch(2,15,7,12);
        if(beats!=3072) $fatal(1,"fill count %0d",beats);
        $display("PASS %0d-bit cache %0d checks %0d beats",W,checks,beats);
        $finish;
    end
    initial #40000 $fatal(1,"timeout");
endmodule
