`timescale 1ns/1ps
module tb_coeff_planes;
    reg clk=0,we=0,re=0;
    reg [13:0] addr;
    reg [14:0] raddr;
    wire [15:0] data;
    wire [15:0] even={1'b0,addr,1'b0} ^ 16'hcafe;
    wire [15:0] odd={1'b0,addr,1'b1} ^ 16'hcafe;
    coeff_buffer #(.ADDR_W(15),.DEPTH(32768),.PACK_PAIRS(1)) dut(
        .clk(clk),.we0(we),.we1(we),.waddr0(addr),.waddr1(addr),.wdata0(even),.wdata1(odd),
        .raddr(raddr),.re(re),.rdata(data));
    always #1 clk=~clk;
    integer i;
    initial begin
        for (i=0;i<16384;i=i+1) begin
            @(negedge clk);
            addr=i;
            we=1;
        end
        for (i=0;i<32768;i=i+1) begin
            @(negedge clk);
            we=0;
            raddr=(i*401)&32767;
            re=1;
            @(negedge clk);
            re=0;
            if (data!==(16'hcafe ^ raddr)) $fatal(1,"read %h got %h",raddr,data);
            @(negedge clk);
            if (data!==(16'hcafe ^ raddr)) $fatal(1,"read hold");
        end
        $display("PASS 32768 interleaved signed coefficient addresses and read stalls");
        $finish;
    end
endmodule
