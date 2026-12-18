`timescale 1ns/1ps
// Compare the single selected prediction, including signed weighting intermediates,
// against the original four-lane FME filter for every luma phase and bit depth.
module tb_fme_luma_filter;
    reg clk=0, rst_n=0, launch=0;
    reg [1:0] depth, fx, fy;
    reg [1451:0] src;
    wire ref_done, done;
    wire [191:0] hp, vp, dp, pixels;
    wire [255:0] hi, vi, di, interm;
    always #5 clk=~clk;
    hpel_filter_luma #(.PIXEL_WIDTH(12),.BLK_SIZE(4),.FOLD_MODE(1)) golden (
        .clk(clk),.rst_n(rst_n),.depth_code(depth),.valid_in(launch),.ref_ext_flat(src),
        .frac_x(fx),.frac_y(fy),.valid_out(ref_done),.h_out_flat(hp),.v_out_flat(vp),
        .hv_out_flat(dp),.h_interm_flat(hi),.v_interm_flat(vi),.hv_interm_flat(di));
    fme_luma_filter dut (
        .clk(clk),.rst_n(rst_n),.depth_code(depth),.valid_in(launch),.ref_ext_flat(src),
        .frac_x(fx),.frac_y(fy),.valid_out(done),.pixels(pixels),.interm(interm));
    integer d,x,y,n,i,limit,age,gold,actual,total,negative,upper;
    reg [191:0] ref_px,out_px;
    reg [255:0] ref_i,out_i;
    reg [31:0] rand_state;
    initial begin
        total=0; negative=0; upper=0; rand_state=32'h328af012;
        repeat(3) @(negedge clk);
        // A reset in flight must discard partial rows.
        rst_n=1; depth=1; fx=3; fy=2; src=0; launch=1;
        @(negedge clk); launch=0;
        repeat(5) @(negedge clk); rst_n=0;
        repeat(2) @(negedge clk); rst_n=1;
        for(d=0;d<3;d=d+1) for(x=0;x<4;x=x+1)
        for(y=0;y<4;y=y+1) for(n=0;n<40;n=n+1) begin
            depth=d; fx=x; fy=y;
            limit=(1<<(8+2*d))-1;
            for(i=0;i<121;i=i+1) begin
                rand_state={rand_state[30:0],rand_state[31]^rand_state[21]^rand_state[1]^rand_state[0]};
                case (n)
                    0: src[12*i+:12]=0;
                    1: src[12*i+:12]=limit;
                    2: src[12*i+:12]=(i%2)*limit;
                    3: src[12*i+:12]=((i/11)%2)*limit;
                    4: src[12*i+:12]=(i==60)?limit:0;
                    default: src[12*i+:12]=rand_state & limit;
                endcase
            end
            launch=1;
            @(negedge clk); launch=0;
            src='x; fx='x; fy='x;
            gold=0; actual=0; age=0;
            while ((gold==0 || actual==0) && age<50) begin
                if (ref_done) begin
                    gold=gold+1;
                    ref_px=y==0?hp:x==0?vp:dp;
                    ref_i=y==0?hi:x==0?vi:di;
                end
                if (done) begin
                    actual=actual+1;
                    out_px=pixels;
                    out_i=interm;
                end
                age=age+1;
                @(negedge clk);
            end
            if (gold!=1 || actual!=1 || done || ref_done || (^out_i === 1'bx) ||
                (^out_px === 1'bx) || out_i!==ref_i || out_px!==ref_px)
                $fatal(1,"d=%0d fx=%0d fy=%0d pattern=%0d at %0d: %h/%h expect %h/%h",
                        d,x,y,n,age,out_px,out_i,ref_px,ref_i);
            for(i=0;i<16;i=i+1) begin
                if (out_i[i*16+15]) negative=negative+1;
                if (out_px[i*12+:12]>1023) upper=upper+1;
            end
            total=total+1;
        end
        if (total!=1920 || negative==0 || upper==0) $fatal(1,"coverage");
        $display("PASS %0d FME phase blocks, negative=%0d above_1023=%0d",total,negative,upper);
        $finish;
    end
endmodule
