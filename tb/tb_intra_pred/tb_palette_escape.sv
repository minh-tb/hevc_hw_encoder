`timescale 1ns/1ps
// Compare a streaming mixture of component/format/QP changes with the SCM
// integer equations. Keep the test's chroma QP table independent of the DUT.
module tb_palette_escape;
    reg clk=0, rst_n=0, valid, bypass;
    always #5 clk=~clk;
    reg [1:0] depth_code, chroma_format, comp;
    reg [5:0] qp;
    reg signed [5:0] cb_qp_offset, cr_qp_offset;
    reg [4:0] x, y;
    reg [9:0] pel;
    wire out_valid;
    wire [10:0] level;
    wire [9:0] recon;
    palette_escape dut(.*);
    integer qmul[0:5], inv[0:5], chroma[30:57];
    integer expected_level[0:15], expected_recon[0:15];
    integer issued=0, received=0, suppressed=0, clipped=0, wide=0, raw=0;
    integer a,b,c,i,j,k,p,q,r,v,cap,idx,off,qt,n;
    task send(input integer fmt,bd,plane,qy,ofs,value,skip,xy);
        begin
            @(negedge clk);
            valid=1; depth_code=bd; chroma_format=fmt; comp=plane;
            qp=qy; cb_qp_offset=ofs; cr_qp_offset=-ofs;
            x=xy&1; y=xy>>1; pel=value; bypass=skip;
            if (plane!=0 && (fmt==0 || (fmt==1 && xy!=0))) suppressed=suppressed+1;
            else begin
                cap=bd ? 1023:255;
                off=bd ? 12:0;
                q=qy;
                if (plane!=0) begin
                    q=q+((plane==1)?ofs:-ofs);
                    if(q< -off) q=-off;
                    if(q>57) q=57;
                    if(fmt==1 && q>=30) q=chroma[q];
                    else if(q>51) q=51;
                end
                q=q+off;
                r=q%6; p=q/6;
                qt=skip ? value:((value*qmul[r]+(1<<(13+p)))>>(14+p));
                v=skip ? value:(((qt*inv[r]<<p)+32)>>6);
                if(skip) raw=raw+1;
                if(v>cap) begin v=cap; clipped=clipped+1; end
                if(qt>1023) wide=wide+1;
                idx=issued%16;
                expected_level[idx]=qt; expected_recon[idx]=v;
                issued=issued+1;
            end
        end
    endtask
    always @(posedge clk) if(rst_n && out_valid) begin
        if(received>=issued || level!==expected_level[received%16] ||
           recon!==expected_recon[received%16])
            $fatal(1,"escape %0d got %0d/%0d expected %0d/%0d",received,
                level,recon,expected_level[received%16],expected_recon[received%16]);
        received=received+1;
    end
    initial begin
        valid=0;
        qmul[0]=26214; qmul[1]=23302; qmul[2]=20560; qmul[3]=18396;
        qmul[4]=16384; qmul[5]=14564;
        inv[0]=40; inv[1]=45; inv[2]=51; inv[3]=57; inv[4]=64; inv[5]=72;
        for(i=30;i<=57;i=i+1) chroma[i]=i-6;
        chroma[30]=29;chroma[31]=30;chroma[32]=31;chroma[33]=32;chroma[34]=33;
        chroma[35]=33;chroma[36]=34;chroma[37]=34;chroma[38]=35;chroma[39]=35;
        chroma[40]=36;chroma[41]=36;chroma[42]=37;chroma[43]=37;
        repeat(3) @(negedge clk); rst_n=1;
        for(a=0;a<2;a=a+1)
        for(b=0;b<4;b=b+1) if(b!=2)
        for(c=0;c<3;c=c+1)
        for(i=0;i<52;i=i+1)
        for(j=-12;j<=12;j=j+3)
        for(k=0;k<4;k=k+1) begin
            n=a ? 1023:255;
            send(b,a,c,i,j,n,0,k);
            send(b,a,c,i,j,(i*439+j*101+k*3)&n,0,k);
            send(b,a,c,i,j,n-i,1,k);
        end
        for(i=0;i<1024;i=i+1) send(1,1,1,0,-12,i,0,0);
        @(negedge clk); valid=0;
        repeat(10) @(negedge clk);
        if(received!=issued || !wide || !raw || !clipped || !suppressed)
            $fatal(1,"missing escape coverage %0d/%0d",received,issued);
        $display("PASS Palette escapes=%0d masked=%0d bypass=%0d clipped=%0d level>1023=%0d",
                 received,suppressed,raw,clipped,wide);
        $finish;
    end
endmodule
