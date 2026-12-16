`timescale 1ns/1ps
module tb_depth_quant;
    reg clk=0, rst_n=0, valid=0, ready=1, bypass, lists, intra;
    always #5 clk=~clk;
    reg [1:0] depth, comp, chroma_format;
    reg [2:0] size;
    reg [5:0] qp;
    reg signed [5:0] cb, cr;
    reg [7:0] weight;
    reg signed [15:0] value;
    wire signed [15:0] fwd, inv;
    wire fr, ir, fv, iv;
    fwd_quant f(.clk(clk),.rst_n(rst_n),.depth_code(depth),.chroma_format(chroma_format),.qp(qp),.tu_comp(comp),
        .cb_qp_offset(cb),.cr_qp_offset(cr),.tu_size_log2(size),.is_intra(intra),
        .scaling_en(lists),.weight(weight),.tq_bypass(bypass),
        .in_valid(valid),.in_ready(fr),.in_coeff(value),.in_last(1'b1),.in_scan_idx(10'd0),
        .out_valid(fv),.out_ready(ready),.out_level(fwd));
    inv_quant i(.clk(clk),.rst_n(rst_n),.depth_code(depth),.chroma_format(chroma_format),.qp(qp),.tu_comp(comp),
        .cb_qp_offset(cb),.cr_qp_offset(cr),.tu_size_log2(size),
        .scaling_en(lists),.weight(weight),.tq_bypass(bypass),
        .in_valid(valid),.in_ready(ir),.in_level(value),.in_last(1'b1),.in_scan_idx(10'd0),
        .out_valid(iv),.out_ready(ready),.out_coeff(inv));

    integer qscale[0:5], iscale[0:5];
    integer fmt, d, n, q, test, qpi, prime, shift, bits, scale, a, b, pass=0, left=0, right=0, upper=0;
    longint signed tmp;
    function automatic integer clip(input longint signed v);
        if (v>32767) clip=32767;
        else if (v< -32768) clip=-32768;
        else clip=v;
    endfunction
    initial begin
        qscale[0]=26214; qscale[1]=23302; qscale[2]=20560;
        qscale[3]=18396; qscale[4]=16384; qscale[5]=14564;
        iscale[0]=40; iscale[1]=45; iscale[2]=51;
        iscale[3]=57; iscale[4]=64; iscale[5]=72;
        repeat (3) @(negedge clk);
        rst_n=1;
        for (fmt=1;fmt<=3;fmt=fmt+1)
        for (d=0;d<3;d=d+1)
        for (n=2;n<=5;n=n+1)
        for (q=0;q<52;q=q+1)
        for (test=0;test<10;test=test+1) begin
            chroma_format=fmt; depth=d; size=n; qp=q;
            cb=-24; cr=24;
            comp=(test==6) ? 1 : (test==7) ? 2 : 0;
            lists=test[1];
            bypass=(test==8 || test==9);
            intra=test[0];
            weight=test==2 ? 1 : test==3 ? 255 : 23;
            value=(test[0] ? -1 : 1) * (test<2 ? 32767 : test<6 ? 97 : 4095);
            qpi=q+(comp==1 ? -24 : comp==2 ? 24 : 0);
            if(qpi < -d*12) qpi=-d*12;
            if(qpi > 57) qpi=57;
            if(comp && fmt!=1 && qpi>51) qpi=51;
            else if(comp && fmt==1 && qpi>=30) begin
                if(qpi<=34) qpi=qpi-1;
                else if(qpi<=43) qpi=(qpi+32)/2;
                else qpi=qpi-6;
            end
            prime=qpi+12*d;
            bits=14+prime/6+15-(8+2*d)-n;
            scale=lists ? (qscale[prime%6]*16)/weight : qscale[prime%6];
            tmp=value<0 ? -value : value;
            tmp=(tmp*scale+((intra ? 171 : 85) << (bits-9))) >> bits;
            a=bypass ? $signed(value) : clip(value<0 ? -tmp : tmp);
            shift=6-prime/6-(15-(8+2*d)-n)+(lists ? 4 : 0);
            tmp=$signed(value);
            tmp=tmp*iscale[prime%6]*(lists ? weight : 1);
            if (shift>0) begin tmp=(tmp+(1<<(shift-1))) >>> shift; right=right+1; end
            else begin tmp=tmp <<< -shift; left=left+1; end
            b=bypass ? $signed(value) : clip(tmp);
            if(prime>63) upper=upper+1;
            valid=1;
            @(posedge clk);
            if(!fr || !ir) $fatal(1,"Input not accepted");
            @(negedge clk);
            valid=0;
            ready=0;
            repeat(2) @(negedge clk);
            if (!fv || !iv || $signed(fwd)!==a || $signed(inv)!==b)
                $fatal(1,"d=%d size=%d qp=%d test=%d prime=%d expected=%d/%d actual=%d/%d",d,n,q,test,prime,a,b,fwd,inv);
            ready=1;
            @(negedge clk);
            pass=pass+1;
        end
        if (!upper || !left || !right) $fatal(1,"Missing quant coverage");
        $display("PASS %0d quant vectors, %0d high QP, %0d left and %0d right shifts",pass,upper,left,right);
        $finish;
    end
endmodule
