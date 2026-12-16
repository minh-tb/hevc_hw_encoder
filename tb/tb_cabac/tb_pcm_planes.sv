module tb_pcm_planes;
    reg clk=0,rst_n=0,request=0,accept=0,load=0,wr_bank=0,rd_bank=0;
    reg [11:0] wr_addr, y_in,u_in,v_in;
    reg [1:0] chroma_format, depth_code;
    reg [6:0] size;
    wire use_pcm, valid, last, decided;
    wire [11:0] pel;
    wire [5:0] x,y;
    wire [1:0] comp;
    always #1 clk=!clk;
    cu_bypass_pcm_policy #(.PIXEL_WIDTH(12)) dut(
        .clk(clk),.rst_n(rst_n),.depth_code(depth_code),.chroma_format(chroma_format),
        .load(load),.wr_addr(wr_addr),.wr_bank(wr_bank),.rd_bank(rd_bank),
        .y_in(y_in),.u_in(u_in),.v_in(v_in),.request(request),.accept(accept),
        .exact(1'b1),.allow_bypass(1'b1),.allow_pcm(1'b1),.lambda(28'd137),
        .x0(6'd32),.y0(6'd32),.size(size),.qp(6'd22),.decided(decided),
        .use_pcm(use_pcm),.valid(valid),.last(last),.comp(comp),.x(x),.y(y),.pel(pel));

    integer f,d,dx,dy,b,i,n,c,row,col,w,h,total,seen=0,cases=0;
    // Neighboring values alternate across the range so exact mode chooses PCM.
    function automatic [11:0] sample(input integer bank, plane, px, py);
        integer code;
        begin
            code=(px*13+py*17+plane*19+bank*31)&63;
            sample=(px&1) ? ((1<<d)-1-code) : code;
        end
    endfunction
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for (f=0;f<4;f=f+1) for (d=8;d<=12;d=d+2) begin
            chroma_format=f; depth_code=(d-8)/2;
            dx=(f==3)?1:2;
            dy=(f==1)?2:1;
            load=1;
            for (b=0;b<2;b=b+1) for (i=0;i<4096;i=i+1) begin
                wr_bank=b; wr_addr=i;
                y_in=sample(b,0,i%64,i/64);
                u_in=sample(b,1,(i%64)/dx,(i/64)/dy);
                v_in=sample(b,2,(i%64)/dx,(i/64)/dy);
                @(negedge clk);
            end
            load=0;
            for (b=0;b<2;b=b+1) for (n=8;n<=32;n=n*2) begin
                rd_bank=b; size=n;
                total=n*n+((f==0)?0:2*(n/dx)*(n/dy));
                request=1; @(negedge clk); request=0;
                while (!decided) @(negedge clk);
                if (!use_pcm || dut.raw_bits !== total*d+16)
                    $fatal(1,"PCM cost format=%d d=%d n=%d expected=%d got=%d",f,d,n,total*d+16,dut.raw_bits);
                accept=1; @(negedge clk); accept=0;
                i=0;
                for (c=0;c<(f==0?1:3);c=c+1) begin
                    w=(c==0)?1:dx; h=(c==0)?1:dy;
                    for (row=32/h;row<(32+n)/h;row=row+1)
                        for (col=32/w;col<(32+n)/w;col=col+1) begin
                            @(negedge clk);
                            i=i+1;
                            if (valid!==1 || comp!==c || x!==col || y!==row ||
                                pel!==sample(b,c,col,row) || last!==(i==total))
                                $fatal(1,"Replay bank=%d f=%d d=%d n=%d c=%d x=%d y=%d pel=%d",b,f,d,n,c,col,row,pel);
                        end
                end
                seen=seen+i; cases=cases+1;
                @(negedge clk);
                if (valid || last) $fatal(1,"Extra sample after last");
            end
        end
        $display("PASS PCM scan and Y/Cb/Cr replay %0d cases %0d samples",cases,seen);
        $finish;
    end
    initial #1400000 $fatal(1,"PCM timeout");
endmodule
