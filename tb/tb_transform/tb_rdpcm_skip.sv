`timescale 1ns/1ps
module tb_rdpcm_skip;
    reg clk=0,rst_n=0,load=0,start=0,vertical,scaling;
    reg [1:0] depth_code, comp, x, y;
    reg signed [15:0] residual;
    reg [5:0] qp;
    wire [3:0] pos;
    wire [7:0] weight = scaling ? 8 + (pos*17+7)%29 : 16;
    wire signed [15:0] level;
    wire valid,done;
    always #5 clk=~clk;

    rdpcm_skip dut(.clk(clk), .rst_n(rst_n), .start(start), .vertical(vertical),
        .load(load), .x(x), .y(y), .residual(residual),
        .depth_code(depth_code), .chroma_format(2'd3), .comp(comp), .qp(qp),
        .cb_offset(-6'sd2), .cr_offset(6'sd3), .scaling(scaling), .weight(weight),
        .pos(pos), .valid(valid), .level(level), .done(done));

    integer src[0:15], rec[0:15], mf[0:5], iq[0:5];
    integer i,j,k,d,c,v,s,t,pr,q,sh,w,dl,lv,iqv,shift,n,stall,feedback;
    initial begin
        mf[0]=26214; mf[1]=23302; mf[2]=20560; mf[3]=18396; mf[4]=16384; mf[5]=14564;
        iq[0]=40; iq[1]=45; iq[2]=51; iq[3]=57; iq[4]=64; iq[5]=72;
        repeat(3) @(negedge clk); rst_n=1; n=0; feedback=0;
        for(d=0;d<3;d=d+1) for(c=0;c<3;c=c+1)
        for(v=0;v<2;v=v+1) for(s=0;s<2;s=s+1) for(t=0;t<5;t=t+1) begin
            @(negedge clk);
            vertical=v; depth_code=d; comp=c; scaling=s;
            case (t)
                0: qp=0; 1: qp=9; 2: qp=22; 3: qp=36; default: qp=51;
            endcase
            q=qp+(c==1 ? -2 : c==2 ? 3 : 0);
            if(q< -12*d) q=-12*d;
            if(q>51) q=51;
            q=q+d*12;
            sh=5-2*d;
            for(j=0;j<16;j=j+1) begin
                i=(j*5)%16;
                src[i]=((i*67+13+t*47)%487-243) * (1<<(2*d));
                @(negedge clk); load=1; x=i%4; y=i/4; residual=src[i];
            end
            @(negedge clk); load=0; start=1;
            @(negedge clk); start=0;
            k=0; stall=0;
            while(!done && stall<250) begin
                if(valid) begin
                    if(pos!==k) $fatal(1,"Expected index %0d got %0d",k,pos);
                    j = k-(v ? 4:1);
                    pr = (v ? k<4 : k%4==0) ? 0 : rec[j];
                    if (pr!=0 && pr!=src[j]) feedback=feedback+1;
                    dl=src[k]-pr;
                    w=s ? 8+(k*17+7)%29 : 16;
                    // Cancel the TS shift in the half-rounded forward equation.
                    lv=(((dl<0 ? -dl:dl)*(mf[q%6]*16/w))+(1<<(13+q/6)))>>(14+q/6);
                    if(dl<0) lv=-lv;
                    if ($signed(level)!==lv)
                        $fatal(1,"depth=%0d comp=%0d qp=%0d v=%0d w=%0d idx=%0d level=%0d want=%0d",d,c,qp,v,w,k,level,lv);
                    iqv=lv*iq[q%6]*w;
                    shift=10-q/6-sh;
                    if(shift>0) iqv=(iqv+(1<<(shift-1)))>>>shift;
                    else iqv=iqv<<<(-shift);
                    if(iqv>32767) iqv=32767;
                    if(iqv< -32768) iqv=-32768;
                    rec[k]=pr+((iqv+(1<<(sh-1)))>>>sh);
                    k=k+1; n=n+1;
                end
                @(negedge clk); stall=stall+1;
            end
            if(k!=16 || !done) $fatal(1,"Missing TS coefficients %0d",k);
        end
        if(n!=2880 || !feedback) $fatal(1,"TS coverage");
        $display("PASS RDPCM transform skip %0d levels, %0d reconstructed feedback samples",n,feedback);
        $finish;
    end
endmodule
