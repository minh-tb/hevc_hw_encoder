`timescale 1ns/1ps
module tb_ibc_lists;
    reg clk=0,rst_n=0,go=0;
    always #1 clk=~clk;
    reg [1:0] kind;
    reg dual,mono,palette;
    reg [1:0] format;
    reg [191:0] weights;
    integer i,ref_num,component,field,expect_value;
    wire ctu_start;
    integer cycle=0,fields,lists,overrides,maps,col,denom,slices,k;
    wire ready=cycle%5!=2;
    wire idr=kind==2;
    slice_controller dut(.clk(clk),.rst_n(rst_n),.cfg_ibc_en(1'b1),.cfg_palette_en(palette),
        .depth_code(2'd1),.chroma_format(format),.frame_start(go),.frame_poc(idr?16'd0:16'd2),
        .frame_slice_type(kind),.frame_qp(6'd27),.temporal_id(3'd0),.nal_type(idr?6'd19:6'd1),
        .sao_enable(1'b1),.cfg_mvd_l1_zero(1'b1),.wp_p(1'b1),.wp_b(1'b1),.wp_table(weights),
        .cfg_multi(dual),.two_refs(dual),.hierarchy(1'b0),.lt_enable(1'b0),.cfg_tmvp_en(1'b1),.col_from_l0(1'b1),
        .staged(1'b0),.wpp_enable(1'b0),.tile_config(16'd0),
        .nal_ready(1'b1),.rbsp_ready(ready),.ctu_frame_start(ctu_start),.ctu_frame_done(1'b0));
    always @(posedge clk) begin
        cycle<=cycle+1;
        if (rst_n && dut.hdr_bp_cmd_valid && dut.hdr_bp_cmd_ready) begin
            case (dut.hdr_step)
                2: begin
                    if(dut.hdr_bp_cmd_val!==(idr?1:kind)) $fatal(1,"IDR must carry P syntax");
                    slices=slices+1;
                end
                6: begin
                    if(idr) begin
                        if(dut.hdr_bp_cmd_nbits!==1 || dut.hdr_bp_cmd_val!==0) $fatal(1,"IDR L0 override");
                    end else if(kind==1) begin
                        if(dut.hdr_bp_cmd_nbits!==4 || dut.hdr_bp_cmd_val!==(dual?11:10)) $fatal(1,"P L0 count");
                    end else if(dut.hdr_bp_cmd_nbits!==(dual?7:5) || dut.hdr_bp_cmd_val!==(dual?90:21))
                        $fatal(1,"asymmetric B reference counts");
                    overrides=overrides+1;
                end
                29: begin
                    // Modification flags zero, then B mvd_l1_zero=1 and collocated_from_l0=1.
                    if(idr || dut.hdr_bp_cmd_nbits!==(kind==0?4:1) || dut.hdr_bp_cmd_val!==(kind==0?3:0))
                        $fatal(1,"implicit currPic order");
                    maps=maps+1;
                end
                17: begin
                    if(dut.hdr_bp_cmd_val!==0) $fatal(1,"wrong collocated index");
                    col=col+1;
                end
                21: begin
                    if(dut.hdr_bp_cmd_val!==6) $fatal(1,"missing WP denominator");
                    denom=denom+1;
                end
                23: begin
                    if(idr || dut.hdr_bp_cmd_nbits!==((mono?1:2)*(dual?2:1))) $fatal(1,"unexpected weight flags");
                    lists=lists+1;
                end
                24: begin
                    // Distinct gains and offsets expose an extra currPic
                    // field, wrong reference or a lost L1 when mvd_l1_zero=1.
                    if (idr || lists==0) $fatal(1,"currPic received a weight");
                    field=fields%(mono?2:6);
                    ref_num=(lists-1)*2+(dual ? (fields/(mono?2:6))%2 : 0);
                    component=3*ref_num+field/2;
                    expect_value=field%2 ? -12+component+(field>1 ? 2*(component+1) : 0) : component+1;
                    if ($signed(dut.hdr_bp_cmd_val)!==expect_value)
                        $fatal(1,"weight ref=%0d field=%0d got=%0d expected=%0d",
                               ref_num,field,$signed(dut.hdr_bp_cmd_val),expect_value);
                    fields=fields+1;
                end
            endcase
        end
    end
    initial begin
        for(i=0;i<12;i=i+1) begin
            weights[16*i+:8]=65+i;
            weights[16*i+8+:8]=i-12;
        end
        for(k=0;k<30;k=k+1) begin
            format=k%3==2 ? 3 : k%3;
            mono=format==0;kind=(k/3)%5;
            dual=(k/3)%5>=3;
            if(dual) kind=((k/3)%5)-3;
            palette=k>=15;
            rst_n=0;slices=0;overrides=0;maps=0;lists=0;fields=0;col=0;denom=0;
            repeat(4) @(negedge clk);rst_n=1;
            @(negedge clk);go=1;@(negedge clk);go=0;
            while(ctu_start!==1) @(negedge clk);
            if(slices!=1 || overrides!=1 || maps!=!idr || lists!=2-kind || denom!=1 ||
               fields!=lists*(dual?2:1)*(mono?2:6) || col!=(!idr && (kind!=0 || dut.col_from_l0 || dual)))
                $fatal(1,"header coverage case=%d lists=%d weights=%d maps=%d col=%d",k,lists,fields,maps,col);
        end
        $display("PASS IBC headers 30 cases, Palette on/off, mono/420/444, L0 1..3, L1 1..2, temporal WP only, TMVP, IDR");
        $finish;
    end
    initial #260000 $fatal(1,"timeout");
endmodule
