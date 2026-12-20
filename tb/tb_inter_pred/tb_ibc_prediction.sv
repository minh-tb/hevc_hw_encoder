`timescale 1ns / 1ps
module tb_ibc_prediction;
    reg clk=0,rst_n=0,start=0;
    always #5 clk=~clk;
    reg [11:0] src_x,src_y;
    reg [5:0] size,cols=30;
    reg [1:0] chroma;
    reg ten_bit;
    wire busy,done,req_valid,rsp_ready;
    wire [11:0] req_ctu;
    wire [1:0] req_comp;
    wire [3:0] req_x,req_y;
    reg req_ready=0,rsp_valid=0;
    reg [159:0] rsp_data;
    wire pixel_valid;
    wire [1:0] pixel_comp;
    wire [4:0] pixel_x,pixel_y;
    wire [9:0] pixel;
    ibc_prediction dut(.*);

    integer peak,expected,count,transactions=0,odd_h=0,odd_v=0,odd_hv=0,total=0,clipped=0;
    integer x0,y0,pitch,i,c,x,y,sx,sy,p,fx,fy,offx,offy,answer,sum,a,b,hs;
    reg pending=0,stalled=0;
    reg [21:0] previous;
    reg [31:0] random_bits=32'h2a918ce5;
    reg seen[0:3071];
    function automatic integer sample(input integer comp,col,row);
        integer tmp;
        begin
            tmp=((col*181+row*253+comp*1131)^(col*row*55)^(col*29+row*47));
            sample=tmp&peak;
        end
    endfunction
    function automatic integer coeff(input integer k);
        coeff=(k==1 || k==2)?36:-4;
    endfunction
    always @(posedge clk) begin
        random_bits<={random_bits[30:0],random_bits[31]^random_bits[21]^random_bits[1]^random_bits[0]};
        req_ready<=!pending && !rsp_valid && random_bits[3];
        if(stalled && (!req_valid || previous!=={req_ctu,req_comp,req_y,req_x})) $fatal(1,"unstable request");
        stalled<=req_valid && !req_ready;
        previous<={req_ctu,req_comp,req_y,req_x};
        if(req_valid && req_ready) begin
            if(pending || rsp_valid || req_comp>2 || (req_comp && chroma==0)) $fatal(1,"invalid request");
            transactions=transactions+1;
            pitch=req_comp && chroma==1 ? 32:64;
            if(req_x*4>=pitch || req_y*4>=pitch) $fatal(1,"wrong component pitch");
            x0=(req_ctu%cols)*pitch+4*req_x;
            y0=(req_ctu/cols)*pitch+4*req_y;
            if(x0>=1920*pitch/64 || y0>=1080*pitch/64) $fatal(1,"read outside picture");
            for(i=0;i<16;i=i+1)
                rsp_data[10*i+:10]<=sample(req_comp,x0+i%4,y0+i/4);
            pending<=1;
        end
        if(pending && random_bits[8]) begin pending<=0;rsp_valid<=1;end
        if(rsp_valid && rsp_ready) rsp_valid<=0;
        if(pixel_valid) begin
            c=pixel_comp;x=pixel_x;y=pixel_y;
            p=(c!=0 && chroma==1)?2:1;
            if(c>2 || (c && chroma==0) || x>=size/p || y>=size/p || seen[1024*c+32*y+x])
                $fatal(1,"output coverage c=%d x=%d y=%d",c,x,y);
            seen[1024*c+32*y+x]=1;
            count=count+1;
            sx=src_x/p+x;sy=src_y/p+y;fx=src_x%p;fy=src_y%p;
            // 8-244, 8-251, 8-258 and 8-262. Reproduce each of the
            // specified shifts independently and clip only the final pel.
            offx=ten_bit?2:0;offy=ten_bit?4:6;sum=0;
            for(b=0;b<(fy?4:1);b=b+1) begin
                hs=0;
                if(fx) begin
                    for(a=0;a<4;a=a+1) hs=hs+sample(c,sx+a-1,sy+b-fy)*coeff(a);
                    hs=hs>>>offx;
                end else hs=sample(c,sx,sy+b-fy)<<offy;
                sum=sum+hs*(fy?coeff(b):64);
            end
            answer=((sum>>>6)+(1<<(offy-1)))>>>offy;
            if(answer<0 || answer>peak) clipped=clipped+1;
            if(answer<0) answer=0;
            if(answer>peak) answer=peak;
            if(pixel!==answer) $fatal(1,"prediction %d,%d c=%d at %d,%d got=%0d expected=%0d",src_x,src_y,c,x,y,pixel,answer);
            if(fx && fy) odd_hv=odd_hv+1;
            else if(fx) odd_h=odd_h+1;
            else if(fy) odd_v=odd_v+1;
        end
    end
    task automatic trial(input integer tx,ty,n,fmt,depth);
        integer j;
        begin
            @(negedge clk);
            for(j=0;j<3072;j=j+1) seen[j]=0;
            count=0;src_x=tx;src_y=ty;size=n;chroma=fmt;ten_bit=depth==10;peak=(1<<depth)-1;
            expected=n*n*(fmt==0?2:fmt==1?3:6)/2;
            start=1;@(negedge clk);start=0;
            if(!busy) $fatal(1,"start not accepted");
            while(!done) @(negedge clk);
            if(count!=expected || pending || rsp_valid) $fatal(1,"sample count %d vs %d",count,expected);
            total=total+count;
        end
    endtask
    integer depth,n;
    initial begin
        repeat(3) @(negedge clk);rst_n=1;
        for(depth=8;depth<=10;depth=depth+2) begin
            for(n=8;n<=32;n=n*2) begin
                trial(0,0,n,0,depth);
                trial(59,57,n,3,depth);
                trial(1920-n,1080-n,n,1,depth);
                trial(61,60,n,1,depth);
                trial(60,61,n,1,depth);
                trial(63,63,n,1,depth);
                trial(3,3,n,1,depth);
                trial(1917-n,1077-n,n,1,depth);
            end
        end
        if(!odd_h || !odd_v || !odd_hv || !clipped) $fatal(1,"inactive filter");
        $display("PASS IBC MC samples=%0d reads=%0d H=%0d V=%0d HV=%0d clipped=%0d",total,transactions,odd_h,odd_v,odd_hv,clipped);
        $finish;
    end
    initial #8000000 $fatal(1,"timeout");
endmodule
