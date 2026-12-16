module tb_depth_sao #(parameter MONO=0, FORMAT=1);
    reg clk=0,rst_n=0,start=0,req=0,send=0;
    reg [1:0] depth_code;
    reg [11:0] rec,orig,pixel,neigh;
    reg [63:0] protect_map;
    reg [4:0] band,magnitude;
    wire [11:0] bo,eo;
    wire [59:0] offsets;
    wire [14:0] positions;
    wire [5:0] types;
    wire done,bv,ev,bin_valid,bin_value,sao_done;
    integer chroma_expected;
    integer ticks=0,d,peak,lim,k,j,b,expected,passes,got,band_idx;
    wire ready=ticks%4!=0;
    always #1 clk=!clk;
    always @(posedge clk) ticks<=ticks+1;
    sao_stats #(.PIXEL_WIDTH(12),.SINGLE_PASS_CAUSAL_SYNC(1),.PARALLEL_YCBCR_MODE(1)) stats(
        .chroma_format(FORMAT[1:0]),
        .clk(clk),.rst_n(rst_n),.depth_code(depth_code),.ctu_x(6'd0),.ctu_y(6'd0),
        .tile_start_x(6'd0),.tile_start_y(6'd0),.tile_end_x(7'd1),.tile_end_y(7'd1),
        .frame_width_px(12'd64),.frame_height_px(12'd64),.ctu_qp(6'd0),.start(start),.done(done),
        .protect_map(protect_map),.rec_resp_data(rec),.org_resp_data(orig),
        .rec_cb_resp_data(rec),.rec_cr_resp_data(rec),.org_u_resp_data(orig),.org_v_resp_data(orig),
        .left_sao_valid(1'b0),.top_sao_valid(1'b0),.sao_type(types),.bo_offset(offsets),.band_pos(positions));
    sao_band_offset #(.PIXEL_WIDTH(12)) band_unit(.clk(clk),.rst_n(rst_n),.depth_code(depth_code),
        .band_position(band),.offset({15'b0,magnitude}),.in_valid(send),.pixel_in(pixel),.in_last(1'b1),
        .out_valid(bv),.out_ready(1'b1),.pixel_out(bo));
    sao_edge_offset #(.PIXEL_WIDTH(12)) edge_unit(.clk(clk),.rst_n(rst_n),.depth_code(depth_code),
        .edge_type(2'd0),.offset({-magnitude,15'b0,magnitude}),.in_valid(send),.pixel_in(pixel),
        .neigh0(neigh),.neigh1(neigh),.in_last(1'b1),.out_valid(ev),.out_ready(1'b1),.pixel_out(eo));
    syntax_sao writer(.monochrome(MONO != 0),.clk(clk),.rst_n(rst_n),.depth_code(depth_code),.ctu_x(6'd0),.ctu_y(6'd0),
        .sao_req(req),.sao_done(sao_done),.sao_type(6'd2),.eo_class(6'd0),.eo_offset(75'd0),
        .band_pos(15'd0),.bo_offset({55'd0,magnitude}),.sao_merge_left(1'b0),.sao_merge_up(1'b0),
        .bin_valid(bin_valid),.bin_value(bin_value),.bin_rdy(ready));
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for(d=8;d<=12;d=d+2) begin
            depth_code=(d-8)/2; peak=(1<<d)-1; lim=d==8 ? 7 : 15;
            passes=0;
            for(k=0;k<4;k=k+1) begin
                rec=k[0] ? peak : 0; orig=k[0] ? 0 : peak;
                protect_map=k[1] ? 64'd1 : 0; start=1; @(negedge clk); start=0;
                while(!done) @(negedge clk);
                expected=k[1] ? 4032 : 4096;
                band_idx=k[0] ? 31 : 0;
                chroma_expected=expected/(FORMAT==3 ? 1 : FORMAT==2 ? 2:4);
                if(stats.bo_cnt_cb[band_idx]!==chroma_expected || stats.bo_cnt_cr[band_idx]!==chroma_expected ||
                   $signed(stats.bo_diff_cb[band_idx])!==(k[0] ? -peak : peak)*chroma_expected ||
                   $signed(stats.bo_diff_cr[band_idx])!==(k[0] ? -peak : peak)*chroma_expected)
                    $fatal(1,"chroma protected sums fmt=%0d got=%0d need=%0d",FORMAT,stats.bo_cnt_cb[band_idx],chroma_expected);
                if(stats.bo_cnt[band_idx]!==expected || $signed(stats.bo_diff[band_idx])!==(k[0] ? -peak : peak)*expected)
                    $fatal(1,"accum d=%0d cnt=%0d sum=%0d",d,stats.bo_cnt[band_idx],$signed(stats.bo_diff[band_idx]));
                if(types!==6'b101010) $fatal(1,"expected BO in all planes, types=%h",types);
                for(j=0;j<3;j=j+1) begin
                    b=(band_idx-positions[j*5+:5])&31;
                    if(b>3 || $signed(offsets[20*j+5*b+:5])!==(k[0] ? -lim : lim))
                        $fatal(1,"BO d=%0d k=%0d plane=%0d band=%0d offset=%0d",d,k,j,b,$signed(offsets[20*j+5*b+:5]));
                    passes=passes+1;
                end
                @(negedge clk);
            end
            magnitude=lim;
            for(k=0;k<=peak;k=k+1) begin
                pixel=k; band=k>>(d-5); neigh=k>peak/2 ? 0 : peak;
                send=1; @(negedge clk);
                if(!bv || !ev || bo!==(k+lim>peak ? peak : k+lim) || eo!==(k>peak/2 ? k-lim : k+lim))
                    $fatal(1,"SAO d=%0d pixel=%0d BO=%0d EO=%0d",d,k,bo,eo);
            end
            send=0;
            for(k=1;k<=lim;k=k+1) begin
                magnitude=k; req=1; @(negedge clk); req=0; got=0;
                while(!sao_done) begin
                    @(posedge clk);
                    if(bin_valid && ready) begin
                        if(bin_value!==(got==0 || (got>=2 && got<k+2))) $fatal(1,"syntax bit %0d",got);
                        got=got+1;
                    end
                    @(negedge clk);
                end
                // Type (2), truncated unary, three zero magnitudes, sign, band, chroma OFF.
                if(got!==(MONO ? 11 : 12)+k+((d==8 && k==7) ? 0 : 1)) $fatal(1,"d=%0d offset=%0d bins=%0d",d,k,got);
                @(negedge clk);
            end
            $display("PASS %0d-bit SAO %0d decisions %0d pixels offsets 1..%0d",d,passes,peak+1,lim);
        end
        $finish;
    end
    initial #500000 $fatal(1,"timeout");
endmodule
