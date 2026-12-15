// Integer, single-axis and two-axis filters against a separable integer model.
module tb_depth_interpolation;
    reg clk=0,rst_n=0,valid_in=0,is_chroma=0;
    reg [1:0] depth_code;
    reg [2:0] frac_x,frac_y;
    reg [12*64-1:0] win_luma_flat;
    reg [12*16-1:0] win_chroma_flat;
    wire valid_out;
    wire signed [15:0] interm_val;
    wire lf,cf;
    wire [11:0] lh,lv,lhv,ch,cv,chv;
    wire signed [15:0] ih,iv,ihv,jh,jv,jhv;
    always #1 clk=!clk;
    subpel_interpolation_core #(.PIXEL_WIDTH(12)) dut(.*);
    hpel_filter_luma #(.PIXEL_WIDTH(12),.BLK_SIZE(1),.FOLD_MODE(1)) search(
        .clk(clk),.rst_n(rst_n),.valid_in(valid_in&&!is_chroma),.depth_code(depth_code),
        .frac_x(frac_x[1:0]),.frac_y(frac_y[1:0]),.ref_ext_flat(win_luma_flat),
        .valid_out(lf),.h_out_flat(lh),.v_out_flat(lv),.hv_out_flat(lhv),
        .h_interm_flat(ih),.v_interm_flat(iv),.hv_interm_flat(ihv));
    hpel_filter_chroma #(.PIXEL_WIDTH(12),.BLK_SIZE(1)) chroma(
        .clk(clk),.rst_n(rst_n),.valid_in(valid_in&&is_chroma),.depth_code(depth_code),
        .frac_x(frac_x),.frac_y(frac_y),.ref_ext_flat(win_chroma_flat),
        .valid_out(cf),.h_out_flat(ch),.v_out_flat(cv),.hv_out_flat(chv),
        .h_interm_flat(jh),.v_interm_flat(jv),.hv_interm_flat(jhv));
    function automatic integer tap(input integer chroma_plane,f,k);
        reg [63:0] table_row;
        begin
            if(!chroma_plane) case(f)
                0: table_row='h0000004000000000;
                1: table_row='hff04f63a11fb0100;
                2: table_row='hff04f52828f504ff;
                3: table_row='h0001fb113af604ff;
            endcase
            else case(f)
                0: table_row='h00400000;
                1: table_row='hfe3a0afe;
                2: table_row='hfc3610fe;
                3: table_row='hfa2e1cfc;
                4: table_row='hfc2424fc;
                5: table_row='hfc1c2efa;
                6: table_row='hfe1036fc;
                7: table_row='hfe0a3afe;
            endcase
            tap=$signed(table_row[8*((chroma_plane ? 3 : 7)-k) +: 8]);
        end
    endfunction
    integer d,c,fx,fy,n,i,j,h,v,expected,result,peak,l,s,k,got,filtered,total,count,high,low;
    integer sample[0:63];
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(d=8;d<=12;d=d+2) begin
            depth_code=(d-8)/2; peak=(1<<d)-1; s=14-d;
            count=0; high=0; low=0;
            for(c=0;c<=1;c=c+1) begin
                n=c ? 4 : 8; l=c ? 8 : 4; is_chroma=c;
                for(fx=0;fx<l;fx=fx+1) for(fy=0;fy<l;fy=fy+1)
                for(k=0;k<12;k=k+1) begin
                    frac_x=fx; frac_y=fy;
                    for(i=0;i<n*n;i=i+1) begin
                        sample[i]=k==0 ? peak : k==1 ? 0 : k<5 ? (($urandom&1) ? peak : 0) : $urandom&peak;
                        if(c) win_chroma_flat[12*i+:12]=sample[i];
                        else win_luma_flat[12*i+:12]=sample[i];
                    end
                    v=0;
                    for(i=0;i<n;i=i+1) begin
                        h=0;
                        for(j=0;j<n;j=j+1) h=h+tap(c,fx,j)*sample[i*n+j];
                        v=v+tap(c,fy,i)*(h>>>(d-8));
                    end
                    expected=v>>>6;
                    result=(expected+(1<<(s-1)))>>>s;
                    if(result<0) begin low=low+1; result=0; end
                    if(result>peak) begin high=high+1; result=peak; end
                    valid_in=1; @(negedge clk); valid_in=0;
                    total=0;
                    while(total!=3) begin
                        if(valid_out) begin
                            if(interm_val!==expected) $fatal(1,"MC d=%0d c=%0d xy=%0d/%0d got=%0d exp=%0d",
                                                          d,c,fx,fy,interm_val,expected);
                            total=total|1;
                        end
                        if(lf || cf) begin
                            if(c) begin
                                got=fy==0 ? jh : fx==0 ? jv : jhv;
                                filtered=fy==0 ? ch : fx==0 ? cv : chv;
                            end else begin
                                got=fy==0 ? ih : fx==0 ? iv : ihv;
                                filtered=fy==0 ? lh : fx==0 ? lv : lhv;
                            end
                            if(got!==expected || filtered!==result)
                                $fatal(1,"FIR d=%0d c=%0d xy=%0d/%0d actual=%0d/%0d expected=%0d/%0d",
                                       d,c,fx,fy,got,filtered,expected,result);
                            total=total|2;
                        end
                        @(negedge clk);
                    end
                    count=count+1;
                end
            end
            if(!high || !low || count!=960) $fatal(1,"missing filter coverage");
            $display("PASS %0d-bit interpolation %0d vectors high=%0d low=%0d",d,count,high,low);
        end
        $finish;
    end
    initial #500000 $fatal(1,"timeout");
endmodule
