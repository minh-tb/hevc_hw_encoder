module tb_cu_bypass_pcm_policy #(parameter W=10, MONO=0, FORMAT=MONO ? 0 : 1);
    localparam [1:0] CODE=(W-8)/2;
    reg clk=0,rst_n=0,request=0,accept=0;
    reg [5:0] qp;
    reg [6:0] size;
    wire decided;
    cu_bypass_pcm_policy #(.PIXEL_WIDTH(W==10 && FORMAT<2 ? 10 : 12)) dut(.depth_code(CODE),.chroma_format(FORMAT[1:0]),.clk(clk),.rst_n(rst_n),.request(request),.accept(accept),
        .load(1'b0),.rd_bank(1'b0),.allow_pcm(1'b0),.allow_bypass(1'b1),.exact(1'b0),
        .lambda(28'd137),.x0(6'd0),.y0(6'd0),.qp(qp),.size(size),.decided(decided));
    always #1 clk=~clk;
    integer i,q,n,c,r,h,x,y,p,prev,mag,rounded,sse,nb,eb,shift;
    localparam CW=FORMAT==3 ? 64 : 32;
    localparam CH=FORMAT==1 ? 32 : 64;
    initial begin
        repeat(4) @(negedge clk);
        rst_n=1;
        for(i=0;i<4096;i=i+1) begin
            dut.lum[i]=$urandom & ((1<<W)-1);
            if(i<CW*CH && FORMAT!=0) begin dut.cb[i]=$urandom & ((1<<W)-1); dut.cr[i]=$urandom & ((1<<W)-1); end
        end
        for(n=8;n<=32;n=n*2) for(q=0;q<=51;q=q+3) begin
            size=n; qp=q; shift=q/6+1;
            nb=12; eb=13; sse=0;
            for(c=0;c<(FORMAT==0 ? 1 : 3);c=c+1) begin
                r=(c==0 || FORMAT==3) ? n : n/2;
                h=(c==0 || FORMAT!=1) ? n : n/2;
                for(y=0;y<h;y=y+1) for(x=0;x<r;x=x+1) begin
                    if(!x) prev=1<<(W-1);
                    p=c==0 ? dut.lum[y*64+x] : c==1 ? dut.cb[y*CW+x] : dut.cr[y*CW+x];
                    mag=p>=prev ? p-prev : prev-p;
                    prev=p;
                    rounded=(mag+(1<<(shift-1)))>>shift;
                    nb=nb+dut.rate(rounded);
                    eb=eb+dut.rate(mag);
                    sse=sse+((rounded<<shift)-mag)*((rounded<<shift)-mag);
                end
            end
            request=1; @(negedge clk); request=0;
            while(!decided) @(negedge clk);
            if(dut.raw_bits!==n*n*(FORMAT==0 ? 2 : FORMAT==1 ? 3 : FORMAT==2 ? 4 : 6)/2*W+16 || dut.distortion!==sse || dut.normal_bits!==nb || dut.exact_bits!==eb ||
                dut.normal_cost!==sse*48'd256+nb*137 || dut.exact_cost!==eb*48'd137)
                $fatal(1,"cost mismatch qp=%0d n=%0d expected %0d actual %0d",q,n,sse,dut.distortion);
            accept=1; @(negedge clk); accept=0;
        end
        $display("PASS pipelined distortion and rate over 54 block/QP cases, %0d bits",W);
        $finish;
    end
    initial #360000 $fatal(1,"timeout");
endmodule
