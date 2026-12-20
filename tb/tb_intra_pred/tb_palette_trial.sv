`timescale 1ns/1ps
module tb_palette_trial;
    reg clk=0, rst_n=0, start=0, accept=0, choose=0, consumed=0;
    always #5 clk=~clk;
    reg clear=0, restore=0, save=0, bypass;
    reg [1:0] depth_code, chroma_format;
    reg [5:0] side, qp=6;
    reg signed [5:0] cb_qp_offset=-6, cr_qp_offset=6;
    wire idle, decided, orig_read;
    reg orig_ready=0;
    integer blocked=0;
    always @(negedge clk) orig_ready<=($urandom%4)!=0;
    always @(posedge clk) begin
        if(orig_read && !orig_ready) $fatal(1,"source port still in use");
        if(dut.state==1 && !orig_ready) blocked=blocked+1;
    end
    wire [4:0] orig_x, orig_y;
    reg [9:0] orig_y_q, orig_u_q, orig_v_q;
    wire [6:0] size, num_reused;
    wire [7:0] pred_size;
    wire [127:0] reused;
    wire [10:0] run_count;
    wire [11:0] escape_count;
    wire [21:0] sad;
    reg [5:0] entry_addr;
    reg [9:0] run_addr;
    reg [11:0] escape_addr;
    wire [29:0] entry_data;
    wire [16:0] run_data;
    wire [10:0] escape_data;
    wire out_valid, out_last;
    wire [1:0] out_comp;
    wire [4:0] out_x,out_y;
    wire [9:0] out_pixel;
    palette_trial dut(.*);

    integer pattern,shift,errors=0,trials=0,seen=0,words=0,spans=0,reads=0;
    integer lev[0:3071],ref_pixel[0:4095],run_id[0:1023],len[0:1023];
    integer expect_sad, nr, ne, ns, n;
    function integer esc(input integer x,y);
        esc=(pattern==1 && ((x==4 && y==4)||(x==7 && y==5))) || pattern==3;
    endfunction
    function integer area(input integer x,y);
        area=pattern==2 ? 0 : ((x/2+y/2)%2);
    endfunction
    function integer pixel(input integer x,y,c);
        begin
            pixel=(19+area(x,y)*30+c*60+shift)*(depth_code==1 ? 4:1);
            if(c==0 && esc(x,y)) pixel=pattern==3 ? y*8+x : x==4 ? 217:171;
        end
    endfunction
    always @(posedge clk) if(orig_read) begin
        orig_y_q<=pixel(orig_x,orig_y,0);
        orig_u_q<=pixel(orig_x,orig_y,1);
        orig_v_q<=pixel(orig_x,orig_y,2);
        reads=reads+1;
    end
    task prepare;
        integer x,y,k,c,id,orig,qt,v,r,addr;
        begin
            ne=0; nr=0; ns=0; expect_sad=0;
            for(c=0;c<(chroma_format==0 ? 1:3);c=c+1)
            for(y=0;y<side;y=y+1)
            for(k=0;k<side;k=k+1) begin
                x=(y%2) ? side-1-k:k;
                if(!c) begin
                    id=esc(x,y) ? (pattern==3 ? 0:2) : area(x,y);
                    if(!nr || run_id[nr-1]!=id) begin
                        run_id[nr]=id; len[nr]=0; nr=nr+1;
                    end else len[nr-1]=len[nr-1]+1;
                end
                if(c==0 || chroma_format==3 || (!(x%2) && !(y%2))) begin
                    orig=pixel(x,y,c); v=orig;
                    if(esc(x,y)) begin
                        r=(c==0 ? 1:c==1 ? 0:2)+(depth_code==1 ? 2:0);
                        qt=bypass ? orig:((orig*26214+(8192<<r))>>(14+r));
                        lev[ne]=qt; ne=ne+1;
                        if(!bypass) v=((qt*40<<r)+32)>>6;
                        expect_sad=expect_sad+(orig>=v ? orig-v:v-orig);
                    end
                    addr=c*1024+(c!=0 && chroma_format==1 ? (y/2)*32+x/2:y*32+x);
                    ref_pixel[addr]=v; ns=ns+1;
                end
            end
        end
    endtask
    task trial(input integer fmt,depth,width,mode,raw,delta,reset_pred,sync,load,want,old_count,reuse_count);
        integer k,addr,total;
        begin
            wait(idle); @(negedge clk);
            bypass=raw; side=width; depth_code=depth; chroma_format=fmt;
            pattern=mode; shift=delta; reads=0; prepare();
            start=1; clear=reset_pred; restore=load;
            @(negedge clk); start=0; clear=0; restore=0;
            wait(decided); @(negedge clk);
            if(reads!=side*side || size!==(mode==2 ? 1:mode==3 ? 0:2) ||
               run_count!==nr || escape_count!==ne || sad!==expect_sad ||
               pred_size!==old_count || num_reused!==reuse_count)
                $fatal(1,"trial=%0d size=%0d reads=%0d runs=%0d/%0d escapes=%0d/%0d SAD=%0d/%0d old=%0d/%0d reuse=%0d/%0d",
                       trials,size,reads,run_count,nr,escape_count,ne,sad,expect_sad,pred_size,old_count,num_reused,reuse_count);
            for(k=0;k<size;k=k+1) begin
                entry_addr=k; repeat(2) @(negedge clk);
                if(entry_data[9:0]!==pixel(k*2,0,0) ||
                   entry_data[19:10]!==(fmt==0 ? 0:pixel(k*2,0,1)) ||
                   entry_data[29:20]!==(fmt==0 ? 0:pixel(k*2,0,2)))
                    $fatal(1,"entry %0d value %h",k,entry_data);
            end
            for(k=0;k<nr;k=k+1) begin
                run_addr=k; @(negedge clk);
                if(run_data[16:10]!==run_id[k] || run_data[9:0]!==len[k])
                    $fatal(1,"run %0d got %h, want %0d len-1=%0d",k,run_data,run_id[k],len[k]);
                spans=spans+1;
            end
            for(k=0;k<ne;k=k+1) begin
                escape_addr=k; @(negedge clk);
                if(escape_data!==lev[k]) $fatal(1,"level %0d got %0d expected %0d",k,escape_data,lev[k]);
                words=words+1;
            end
            save=sync; accept=1; choose=want;
            @(negedge clk); save=0; accept=0; choose=0;
            total=0;
            if(want) begin
                while(total<ns) begin
                    if(out_valid) begin
                        addr=out_comp*1024+out_y*32+out_x;
                        if(out_pixel!==ref_pixel[addr] || out_last!==(total==ns-1))
                            $fatal(1,"replay plane %0d at %0d,%0d got %d expected %d",out_comp,out_x,out_y,out_pixel,ref_pixel[addr]);
                        ref_pixel[addr]=-1;
                        seen=seen+1; total=total+1;
                    end
                    @(negedge clk);
                end
                repeat(20) begin
                    if(idle || out_valid) $fatal(1,"premature release");
                    @(negedge clk);
                end
                consumed=1; @(negedge clk); consumed=0;
            end else if(out_valid) $fatal(1,"replay on reject");
            trials=trials+1;
        end
    endtask
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(n=0;n<8;n=n+1) if(n%4!=2) begin
            trial(n%4,n/4,8,1,0,0,1,1,0,1,0,0);
            trial(n%4,n/4,16,1,1,0,0,0,0,1,2,2);
            trial(n%4,n/4,32,0,0,3,0,0,0,1,2,0);
            trial(n%4,n/4,8,2,1,5,0,0,0,0,4,0);
            trial(n%4,n/4,8,2,0,0,0,0,1,1,2,1);
            trial(n%4,n/4,8,3,0,0,0,0,0,0,2,0);
        end
        if(blocked==0) $fatal(1,"no source-port stalls");
        $display("PASS Palette trials=%0d runs=%0d escape levels=%0d replay samples=%0d",trials,spans,words,seen);
        $finish;
    end
    initial #20000000 $fatal(1,"trial timeout");
endmodule
