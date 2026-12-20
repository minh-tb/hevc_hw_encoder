// Parse actual accepted bytes, including stalled packer output.
module tb_depth_headers #(parameter MONO=0, FORMAT=MONO ? 0 : 1, RDPCM=0, CCP=0, TS=0, IBC=0, PALETTE=0);
    localparam SCC=IBC || PALETTE, RANGE=RDPCM || (CCP && FORMAT==3);
    reg clk=0,rst_n=0,vps_req=0,sps_req=0,pcm=0;
    reg [1:0] depth_code;
    wire vps_done,sps_done,pps_done,sei_done,rbsp_valid;
    reg pps_req=0,sei_req=0;
    wire [7:0] rbsp_byte;
    integer cycle=0,bytes=0,pos,depth,which,profile;
    reg [7:0] data [0:255];
    wire ready=cycle%5!=1 && cycle%5!=2;
    always #1 clk=~clk;
    always @(posedge clk) begin
        cycle<=cycle+1;
        if(rbsp_valid && ready) begin data[bytes]<=rbsp_byte; bytes<=bytes+1; end
    end
    param_set_writer dut(.cfg_ibc_en(IBC!=0),.cfg_palette_en(PALETTE!=0),
        .cfg_rdpcm_en(RDPCM!=0),.cfg_ccp_en(CCP!=0),.cfg_ts_en(TS!=0),.clk(clk),.rst_n(rst_n),.depth_code(depth_code),.chroma_format(FORMAT[1:0]),
        .vps_req(vps_req),.sps_req(sps_req),.pps_req(pps_req),.aud_req(1'b0),.sei_req(sei_req),
        .pps_done(pps_done),.sei_done(sei_done),.sei_hash_y(32'h546180a7),
        .sei_hash_cb(32'hbadbad01),.sei_hash_cr(32'hbadbad02),
        .cfg_crop_right_px(FORMAT==2 ? 12'd6 : FORMAT==1 ? 12'd0 : 12'd3),.cfg_crop_bottom_px(FORMAT==1 ? 12'd0 : 12'd5),
        .cfg_slice_chroma_qp_en(1'b1),.cfg_cb_qp_off(5'sd3),.cfg_cr_qp_off(-5'sd4),
        .vps_done(vps_done),.sps_done(sps_done),.cfg_frame_width(12'd64),.cfg_frame_height(12'd64),
        .cfg_sao_en(1'b1),.cfg_pcm_en(pcm),.cfg_max_th_intra(3'd2),.cfg_max_th_inter(3'd2),
        .rbsp_ready(ready),.rbsp_valid(rbsp_valid),.rbsp_byte(rbsp_byte));
    function automatic integer take(input integer width);
        integer k;
        begin
            take=0;
            for(k=0;k<width;k=k+1) begin
                if(pos>=8*bytes) $fatal(1,"short header");
                take=(take<<1)|data[pos/8][7-pos%8];
                pos=pos+1;
            end
        end
    endfunction
    task automatic bits(input integer width,expected);
        integer got;
        begin
            got=take(width);
            if(got!==expected) $fatal(1,"depth=%0d SPS=%0d end bit=%0d got=%h expected=%h",
                                       depth,which,pos,got,expected);
        end
    endtask
    task automatic ue(input integer expected);
        integer k,got;
        begin
            k=0;
            while(take(1)==0) k=k+1;
            got=(1<<k)-1+take(k);
            if(got!==expected) $fatal(1,"ue at %0d got=%0d expected=%0d",pos,got,expected);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(depth=8;depth<=(SCC ? 10 : 12);depth=depth+2) begin
            depth_code=(depth-8)/2;
            profile=SCC ? 9 : RDPCM || FORMAT!=1 ? 4 : depth==8 ? 1 : depth==10 ? 2 : 4;
            for(which=0;which<3;which=which+1) begin
                bytes=0; pcm=which==2; vps_req=which==0; sps_req=which!=0;
                @(negedge clk); vps_req=0; sps_req=0;
                while(!(vps_done || sps_done)) @(negedge clk);
                pos=which==0 ? 32 : 8;
                bits(8,profile);
                bits(32,!SCC && !RDPCM && FORMAT==1 && depth==8 ? 'h60000000 : 1<<(31-profile));
                bits(4,9);
                if (SCC) begin
                    bits(3,depth==8 ? 7 : 6);
                    bits(3,FORMAT==1 && !RDPCM ? 6 : 0);
                    bits(3,1);
                end else if (RDPCM) bits(9,depth==8 ? 9'b111000001 : depth==10 ? 9'b110000001 : 9'b100000001);
                else if (FORMAT==2) bits(9,depth==12 ? 9'b100100001 : 9'b110100001);
                else if (FORMAT==3) bits(9,depth==8 ? 9'b111000001 : depth==10 ? 9'b110000001 : 9'b100000001);
                else if (FORMAT==0) bits(9,depth==8 ? 9'b111111001 : depth==10 ? 9'b110111001 : 9'b100111001);
                else bits(9,depth==12 ? 9'b100110001 : 0);
                bits(1,SCC); bits(30,0); bits(4,0);
                bits(8,!SCC && !RDPCM && FORMAT==1 && depth==10 ? 0 : 153);
                if(which!=0) begin
                    ue(0); ue(FORMAT);
                    if (FORMAT==3) bits(1,0);
                    ue(64); ue(64); bits(1,FORMAT!=1);
                    if (FORMAT!=1) begin ue(0); ue(3); ue(0); ue(5); end
                    ue(depth-8); ue(depth-8); ue(4); bits(1,1);
                    ue(IBC ? 7 : 1); ue(0); ue(0); ue(0); ue(3); ue(0); ue(3); ue(2); ue(2);
                    bits(3,1); bits(1,pcm);
                    if(pcm) begin bits(4,depth-1); bits(4,depth-1); ue(0); ue(2); bits(1,1); end
                    ue(1); ue(1); ue(0); ue(0); bits(1,1);
                    bits(5,4+(SCC || RANGE));
                    if (SCC || RANGE) bits(8,128*RANGE+16*SCC);
                    if (RANGE) bits(9,RDPCM ? 9'b001100000 : 0);
                    if (SCC) begin
                        bits(1,IBC); bits(1,PALETTE);
                        if (PALETTE) begin ue(64); ue(64); bits(1,0); end
                        bits(2,0); bits(1,0);
                    end
                    bits(1,1); // trailing bit
                    if(8*bytes-pos>7) $fatal(1,"unexpected syntax");
                    bits(8*bytes-pos,0);
                end
            end
            if (FORMAT==3 || SCC) begin
                bytes=0; pps_req=1; @(negedge clk); pps_req=0;
                while(!pps_done) @(negedge clk);
                pos=0;
                ue(0); ue(0); pos=pos+7; ue(0); ue(0); ue(0);
                bits(3,2*TS); ue(FORMAT==0 ? 0 : 5); ue(FORMAT==0 ? 0 : 8);
                bits(8,FORMAT==0 ? 2 : 8'h82);
                bits(2,IBC); ue(0); bits(2,CCP || SCC);
                if (SCC || CCP) bits(8,128*CCP+16*SCC);
                if (CCP) begin
                    if (TS) ue(0);
                    bits(2,2); ue(0); ue(0);
                end
                if (SCC) begin bits(1,IBC); bits(2,0); end
                bits(1,1);
                if (8*bytes-pos>7) $fatal(1,"unexpected PPS syntax");
                bits(8*bytes-pos,0);
            end
            if (FORMAT==0) begin
                bytes=0; pps_req=1; @(negedge clk); pps_req=0;
                while(!pps_done) @(negedge clk);
                pos=0;
                ue(0); ue(0); pos=pos+7; ue(0); ue(0); ue(0);
                pos=pos+2; bits(1,0); ue(0); ue(0); bits(1,0);
                bytes=0; sei_req=1; @(negedge clk); sei_req=0;
                while(!sei_done) @(negedge clk);
                pos=0;
                bits(8,132); bits(8,5); bits(8,2); bits(32,'h546180a7);
                bits(8,128);
                if (bytes!=8) $fatal(1,"extra chroma checksums");
            end
            $display("PASS depth=%0d profile=%0d format=%0d VPS/SPS and PCM syntax",depth,profile,FORMAT);
        end
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
