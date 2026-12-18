`timescale 1ns/1ps
// Source acceptance precedes the GOP frame-start pulse by one clock. Exercise
// the boundary between the source ring, the DPB means and the slice weights.
module tb_wp_frame;
    reg clk=0,accept=0,commit=0;
    always #5 clk=~clk;
    reg [35:0] current, captured, reference[0:7];
    reg [191:0] expected, previous;
    reg [5:0] list0,list1;
    reg [2:0] write_slot;
    reg [3:0] depth;
    wire [191:0] weights, direct;
    integer d,t,i,c,j,slot,pel,limit,unit_size,step,checked=0,saturated=0;

    wp_estimator #(.PIXEL_WIDTH(12)) dut(
        .clk(clk),.accept(accept),.frame_start(commit),.sample_depth(depth),
        .source_mean(current),.write_slot(write_slot),.ref_l0(list0),.ref_l1(list1),.weights(weights));
    wp_estimator #(.PIXEL_WIDTH(12),.PREPARE_MEANS(0)) baseline(
        .clk(clk),.accept(accept),.frame_start(commit),.sample_depth(depth),
        .source_mean(captured),.write_slot(write_slot),.ref_l0(list0),.ref_l1(list1),.weights(direct));

    task frame;
        input [35:0] mean;
        input [2:0] dest;
        begin
            previous=weights;
            current=mean; captured=mean; write_slot=dest; accept=1;
            @(negedge clk);
            if(weights!==previous) $fatal(1,"table published before frame start");
            // The source-ring RAM may move on after the handshake.
            accept=0; current='x; commit=1;
            @(negedge clk); commit=0;
        end
    endtask
    // Independent integer model. Work in eight-bit offsets, clipping only
    // after the luma gain or chroma midpoint correction has been applied.
    function automatic [15:0] tap;
        input integer sample,anchor,chroma,scale;
        integer delta,g,offset;
        begin
            delta=sample-anchor;
            if(delta>2*scale) g=68;
            else if(delta< -2*scale) g=60;
            else if(delta>0) g=65;
            else if(delta<0) g=63;
            else g=64;
            if(chroma)
                offset=$floor((delta+scale/2.0)/scale)+128-2*g;
            else
                offset=$floor((sample*64.0-anchor*g+32*scale)/(64*scale));
            if(offset>127) offset=127;
            if(offset< -128) offset=-128;
            tap={offset[7:0],g[7:0]};
        end
    endfunction

    initial begin
        repeat(2) @(negedge clk);
        for(d=0;d<3;d=d+1) for(t=0;t<64;t=t+1) begin
            depth=8+2*d; unit_size=1<<(2*d); limit=256*unit_size-1;
            list0={3'd5,3'd2}; list1={3'd6,3'd1};
            current='x;
            @(negedge clk);
            for(c=0;c<3;c=c+1) begin
                pel=t==0 ? 0 : t==1 ? limit : (t*997+193*c+71)&limit;
                reference[7][12*c+:12]=pel;
                for(i=0;i<7;i=i+1) begin
                    step=(i+t)%7-3;
                    j=t<2 ? limit-pel : t<32 ? pel+step*unit_size : (i*341+t*907+c*41)&limit;
                    reference[i][12*c+:12]=j<0 ? 0 : j>limit ? limit : j;
                end
            end
            for(i=0;i<7;i=i+1) frame(reference[i],i);
            // Overwrite a referenced slot. The table must use its old value.
            if(t[0]) list0[2:0]=3'd4;
            for(i=0;i<4;i=i+1) begin
                slot=i<2 ? list0[3*i+:3] : list1[3*(i-2)+:3];
                for(c=0;c<3;c=c+1) begin
                    expected[48*i+16*c+:16]=tap(reference[7][12*c+:12],reference[slot][12*c+:12],c,unit_size);
                    if(expected[48*i+16*c+8+:8]==127 || expected[48*i+16*c+8+:8]==128)
                        saturated=saturated+1;
                end
            end
            frame(reference[7],list0[2:0]);
            if(weights!==expected || direct!==expected)
                $fatal(1,"depth=%0d t=%0d actual=%h expected=%h",depth,t,weights,expected);
            checked=checked+12;
        end
        if(!saturated || checked!=2304) $fatal(1,"missing table coverage");
        $display("PASS %0d frame weights, %0d clipped offsets",checked,saturated);
        $finish;
    end
endmodule