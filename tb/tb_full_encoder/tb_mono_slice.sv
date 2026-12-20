`timescale 1ns/1ps
// Observe packer handshakes. Exercise list 1 with zero MVD, two refs and
// deliberately nonzero chroma settings that cannot be present in 4:0:0.
module tb_mono_slice #(parameter IBC=0);
    reg clk=0, rst_n=0, start=0;
    reg [1:0] kind;
    wire ctu_start;
    integer maps, lists, fields, sao, cycle=0, n;
    always #1 clk=~clk;
    wire ready=cycle%5!=1;
    slice_controller dut(.cfg_ibc_en(IBC!=0),.cfg_palette_en(1'b0),.clk(clk),.rst_n(rst_n),.depth_code(2'd1),.chroma_format(2'd0),
        .frame_start(start),.frame_poc(16'd2),.frame_slice_type(kind),.frame_qp(6'd27),
        .temporal_id(3'd0),.nal_type(6'd1),.sao_enable(1'b1),.cfg_mvd_l1_zero(1'b1),
        .cfg_slice_chroma_qp_en(1'b1),.cfg_slice_cb_qp_off(5'sd4),.cfg_slice_cr_qp_off(-5'sd4),
        .wp_p(1'b1),.wp_b(1'b1),.wp_table({12{16'h0140}}),
        .cfg_multi(1'b1),.two_refs(1'b1),.hierarchy(1'b0),.lt_enable(1'b0),
        .cfg_tmvp_en(1'b0),.staged(1'b0),.wpp_enable(1'b0),.tile_config(16'd0),
        .nal_ready(1'b1),.rbsp_ready(ready),.ctu_frame_start(ctu_start),.ctu_frame_done(1'b0));
    always @(posedge clk) begin
        cycle<=cycle+1;
        if (rst_n && dut.hdr_bp_cmd_valid && dut.hdr_bp_cmd_ready) begin
            case (dut.hdr_step)
                5: begin
                    if (dut.hdr_bp_cmd_nbits!==1 || !dut.hdr_bp_cmd_val[0]) $fatal(1,"luma SAO only");
                    sao=sao+1;
                end
                29: begin
                    // Both temporal refs must remain selected. L1 is unmodified.
                    if (!IBC || kind==2 || dut.hdr_bp_cmd_nbits!==(kind==0 ? 7 : 5) ||
                        dut.hdr_bp_cmd_val!==(kind==0 ? 7'b1000101 : 5'b10001))
                        $fatal(1,"unexpected temporary list selection");
                    maps=maps+1;
                end
                13,14,22: $fatal(1,"unexpected chroma syntax");
                23: begin
                    if (dut.hdr_bp_cmd_nbits!==2 || dut.hdr_bp_cmd_val[1:0]!==3) $fatal(1,"luma weight flags");
                    lists=lists+1;
                end
                24: begin
                    if (dut.hdr_bp_cmd_val!==(fields%2)) $fatal(1,"gain/offset");
                    fields=fields+1;
                end
            endcase
        end
    end
    initial begin
        for(n=0;n<=2;n=n+1) begin
            kind=n; maps=0; lists=0; fields=0; sao=0; rst_n=0;
            repeat(4) @(negedge clk); rst_n=1;
            @(negedge clk); start=1; @(negedge clk); start=0;
            while(ctu_start!==1) @(negedge clk);
            if(maps!=(IBC && n!=2) || lists!=2-n || fields!=4*lists || sao!=1) $fatal(1,"type %d lists %d fields %d SAO %d",n,lists,fields,sao);
        end
        $display("PASS mono I/P/B, 1 SAO flag, 2 refs, L1 with zero MVD, no chroma offsets");
        $finish;
    end
    initial #50000 $fatal(1,"header timeout");
endmodule
