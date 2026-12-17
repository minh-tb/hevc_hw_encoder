// Phase 5 extensions on the existing AXI-Lite interface. Keep video stopped
// so busy remains asserted during the attempted writes after START.
module tb_phase5_upload;
    reg clk=0,rst_n=0;
    always #5 clk=~clk;
    reg write_valid=0, read_valid=0;
    reg [11:0] addr;
    reg [31:0] data;
    reg [3:0] lanes;
    wire awready,wready,bvalid,arready,rvalid;
    wire [31:0] rdata;
    wire [1:0] rresp,bresp;

    hevc_encoder_axi_top #(.FRAME_WIDTH(64),.FRAME_HEIGHT(64)) dut(
        .clk(clk),.rst_n(rst_n),
        .s_axi_lite_awvalid(write_valid),.s_axi_lite_awaddr(addr),
        .s_axi_lite_awready(awready),.s_axi_lite_awprot(3'd0),
        .s_axi_lite_wvalid(write_valid),.s_axi_lite_wready(wready),
        .s_axi_lite_wdata(data),.s_axi_lite_wstrb(lanes),
        .s_axi_lite_bvalid(bvalid),.s_axi_lite_bready(1'b1),.s_axi_lite_bresp(bresp),
        .s_axi_lite_arvalid(read_valid),.s_axi_lite_arready(arready),
        .s_axi_lite_araddr(addr),.s_axi_lite_arprot(3'd0),
        .s_axi_lite_rvalid(rvalid),.s_axi_lite_rready(1'b1),
        .s_axi_lite_rresp(rresp),.s_axi_lite_rdata(rdata));

    task automatic wr(input [11:0] a,input [31:0] value,input [3:0] bytes);
        begin
            @(negedge clk);
            addr=a; data=value; write_valid=1; lanes=bytes;
            @(posedge clk);
            while (!(awready && wready)) @(posedge clk);
            if (!bvalid || bresp!==0) $fatal(1,"AXI write %h",a);
            @(negedge clk);
            write_valid=0;
        end
    endtask
    task automatic check(input [11:0] a,input [31:0] expected);
        begin
            @(negedge clk);
            addr=a; read_valid=1;
            @(posedge clk);
            while (!arready) @(posedge clk);
            if (!rvalid || rresp!==0 || rdata!==expected)
                $fatal(1,"AXI read %h expected %h got %h",a,expected,rdata);
            @(negedge clk);
            read_valid=0;
        end
    endtask
    integer i;
    reg [31:0] before6 [0:15];
    task automatic snapshot(input integer idx);
        begin
            @(negedge clk);
            addr=idx*4; read_valid=1;
            @(posedge clk);
            while (!arready) @(posedge clk);
            before6[idx]=rdata;
            @(negedge clk);
            read_valid=0;
        end
    endtask
    initial begin
        repeat(4) @(negedge clk);
        rst_n=1;
        check('h34,0);
        check('h38,0);
        wr('h34,'h0200,2);
        wr('h34,'h005f,1);
        check('h34,'h025f);
        wr('h3c,0,2);
        check('h38,0);
        wr('h3c,0,1);
        check('h38,'h800);
        wr('h38,0,1);
        for (i=0;i<1000;i=i+1) begin
            if (i==999) check('h38,999);
            wr('h3c,1+(i%255),1);
        end
        check('h38,'h27e8);
        for (i=0;i<1000;i=i+1) begin
            if (dut.u_hevc_encoder_top.sl_mem[i]!==1+(i%255)) $fatal(1,"byte %d",i);
        end
        // Non-aliasing, byte lanes and status for Phase 6.
        for (i=0;i<16;i=i+1) snapshot(i);
        check('h40,0); check('h44,0); check('h48,0);
        wr('h40,8,1);
        wr('h44,'h01010002,15);
        wr('h44,'h00000100,2);
        check('h40,8); check('h44,'h01010102);
        wr(0,1,1); // tiles + WPP is forbidden
        check('h48,1);
        wr('h40,0,1);
        wr('h44,'h00010000,15); // two columns cannot fit in this small wrapper
        wr(0,1,1);
        check('h48,1);
        wr('h40,3,1);
        wr('h44,0,15);
        wr(0,1,1);
        check('h48,1);
        wr('h40,0,1);
        for (i=0;i<16;i=i+1) begin
            wr('h080+i*4,'hffffffff,15);
            check(i*4,before6[i]);
        end
        wr('h28,'h20,1);
        wr('h0c,1,1);
        wr(0,1,1);
        wr('h40,7,1);
        wr('h44,1,1);
        check('h40,0); check('h44,0); check('h48,0);
        wr('h34,0,3);
        wr('h38,0,1);
        wr('h3c,100,1);
        check('h34,'h025f);
        check('h38,'h27e8);
        if (dut.u_hevc_encoder_top.pred_scaling_tools!==16'h025f) $fatal(1,"fast mode or START");
        $display("PASS AXI-Lite non-alias, invalid START, upload, busy lockout, fast-mode interaction");
        $finish;
    end
    initial #100000 $fatal(1,"AXI-Lite test timed out");
endmodule
