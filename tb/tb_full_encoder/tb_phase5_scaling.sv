module tb_phase5_scaling;
    reg clk=0,rst_n=0;
    always #5 clk=~clk;
    reg [4:0] x,y;
    reg [1:0] comp=0;
    reg [2:0] l;
    reg [5:0] qp;
    reg [7:0] w;
    reg signed [15:0] level;
    wire signed [15:0] result;
    wire [9:0] addr;
    reg intra;
    scaling_list_lookup look(.mode(2'd2),.log2_size(l),.comp(comp),.intra(intra),
        .x(x),.y(y),.addr(addr),.data(w));
    inv_quant dut(.clk(clk),.rst_n(rst_n),.qp(qp),.tu_size_log2(l),
        .scaling_en(1'b1),.weight(w),.tu_comp(2'd0),.out_coeff(result),.in_level(level),.in_valid(1'b1),
        .out_ready(1'b1),.in_last(1'b0),.in_scan_idx(10'd0));
    integer i,j,k,m,s,p,expected;
    integer scale[0:5];
    initial begin
        scale[0]=40; scale[1]=45; scale[2]=51; scale[3]=57; scale[4]=64; scale[5]=72;
        for (i=4;i<=5;i=i+1) for (j=0;j<2;j=j+1) for (k=0;k<4;k=k+1) begin
            l=i; intra=j; x=k%2; y=k/2;
            expected=k==0 ? (i==4 ? j ? 992 : 995 : j ? 998 : 999) :
                            (i==4 ? j ? 480 : 672 : j ? 864 : 928);
            #1 if (addr!==expected) $fatal(1,"DC or upsampled AC address");
        end
        // Matrix IDs 1,2,4,5 at sizeId 3 derive the coefficients and DC
        // from the 16x16 matrix with the same ID, expanded in 4x4 groups.
        for (i=0;i<6;i=i+1) for (j=0;j<1024;j=j+1) begin
            l=5; intra=i<3; comp=i%3; x=j%32; y=j/32;
            expected=(i%3==0 ? 864+64*(i/3) : 480+64*i) + (y/4)*8 + x/4;
            if (j==0) expected=i%3==0 ? 998+(i/3) : 992+i;
            #1;
            if (addr!==expected) $fatal(1,"Matrix %d pos=%d got %d expected %d",i,j,addr,expected);
        end
        comp=0;
        @(negedge clk);
        rst_n=1;
        for (i=2;i<=5;i=i+1) for (j=0;j<=51;j=j+1) for (k=0;k<5;k=k+1) begin
            l=i; qp=j; w=k==0 ? 255 : k==1 ? 1 : k==2 ? 16 : 33;
            level=k<3 ? -7 : k==3 ? 3 : -1;
            s=10-(5-i)-((j+12)/6);
            p=level*scale[j%6]*$signed({1'b0,w});
            expected=s>0 ? (p+(1<<(s-1)))>>>s : p<<<(-s);
            expected=expected< -32768 ? -32768 : expected>32767 ? 32767 : expected;
            repeat(2) @(negedge clk);
            if (result!==expected) $fatal(1,"log2 %d qp %d weight %d expected %d got %d",i,j,w,expected,result);
        end
        $display("PASS 1040 dequant cases and DC/AC lookup");
        $finish;
    end
endmodule
