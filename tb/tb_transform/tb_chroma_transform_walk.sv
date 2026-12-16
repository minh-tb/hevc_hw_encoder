`timescale 1ns/1ps
module tb_chroma_transform_walk;
    reg [1:0] chroma_format;
    reg [2:0] cu_l2;
    reg [5:0] cu_x,cu_y;
    reg [4:0] split_mask;
    reg [3:0] walk_idx;
    reg bottom;
    wire [4:0] node;
    wire [3:0] slot,next_walk;
    wire [2:0] log2_size;
    wire [5:0] x,y;
    wire last_leaf;
    chroma_transform_walk dut(.*);

    reg [4095:0] seen;
    reg [4095:0] expected;
    integer fmt,l2,mask,ox,oy,w,h,i,j,k,n,depth,expect_node,expect_slot;
    integer leaves=0,dual=0,full_size=0,cases=0;
    initial begin
        for(fmt=1;fmt<=3;fmt=fmt+1)
        for(l2=3;l2<=6;l2=l2+1)
        for(mask=0;mask<32;mask=mask+1)
        if ((mask==0 && l2!=6) || (mask[0] && (l2>3 || mask==1))) begin
            cu_l2=l2;
            cu_x=64-(1<<l2);
            cu_y=cu_x;
            chroma_format=fmt;
            split_mask=mask;
            ox=cu_x/(fmt==3 ? 1:2);
            oy=cu_y/(fmt==1 ? 2:1);
            w=(1<<l2)/(fmt==3 ? 1:2);
            h=(1<<l2)/(fmt==1 ? 2:1);
            expected=0;
            for(i=0;i<w;i=i+1)
                for(j=0;j<h;j=j+1) expected[64*(oy+j)+ox+i]=1;
            seen=0;
            k=0;
            while(k<16) begin
                walk_idx=k;
                depth=!mask[0] ? 0 : (mask[1+k/4] ? 2:1);
                if (l2-depth==2 && fmt!=3) depth=depth-1;
                expect_node=depth==0 ? 0 : depth==1 ? 1+k/4 : 5+k;
                expect_slot=k;
                for(n=0;n<(fmt==2 ? 2:1);n=n+1) begin
                    bottom=n;
                    #1;
                    if(node!==expect_node || slot!==expect_slot || 1<<log2_size != (w>>depth) ||
                        log2_size<2 || log2_size>5 || ^{x,y,log2_size}===1'bx)
                        $fatal(1,"node/size fmt=%d CU=%d mask=%b k=%d",fmt,l2,split_mask,k);
                    for(i=x;i<x+(1<<log2_size);i=i+1)
                    for(j=y;j<y+(1<<log2_size);j=j+1) begin
                        if (i>=64 || j>=64 || seen[64*j+i] || !expected[64*j+i])
                            $fatal(1,"overlap or bounds fmt=%d CU=%d mask=%b node=%d x=%d y=%d",fmt,l2,split_mask,node,i,j);
                        seen[64*j+i]=1;
                    end
                    leaves=leaves+1;
                    if (n) dual=dual+1;
                    if (fmt==3 && log2_size==5) full_size=full_size+1;
                end
                k=k+(16>>(2*depth));
                if(last_leaf!==(k==16) || (k!=16 && next_walk!==k)) $fatal(1,"bad walk");
            end
            if(seen!==expected) $fatal(1,"incomplete chroma coverage");
            cases=cases+1;
        end
        if(dual==0 || full_size==0) $fatal(1,"missing coverage");
        $display("PASS %0d layouts %0d leaves %0d second halves %0d 32x32 chroma",cases,leaves,dual,full_size);
        $finish;
    end
endmodule
