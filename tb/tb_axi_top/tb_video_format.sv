module tb_video_format;
    reg clk=0, rst_n=0, soft_reset=0, idle=1;
    reg write_format=0, clear_status=0, start_request=0;
    reg [7:0] write_byte=0;
    reg [4:0] errors=0;
    wire [7:0] reg_format,reg_status;
    wire [15:0] capabilities;
    wire invalid;
    always #1 clk=~clk;
    video_format_control u_control(.*);

    reg [3:0] cfg_format=5;
    reg [11:0] width=64,height=64;
    reg start=0,accept=0,first=0,last=0;
    reg [63:0] data=0;
    wire [11:0] y,cb,cr;
    wire framing_error;
    video_ingress u_ingress(.*);
    wire [23:0] luma_samples=width*height;
    wire [11:0] total_ctus=((width+63)/64)*((height+63)/64);
    wire [1:0] cfg_chroma_format=cfg_format[1:0];
    wire [31:0] cb_offset,cr_offset,slot_stride;
    wire [32:0] source_base,segment_base,memory_end;
    picture_memory_layout #(.EXTENDED_PROFILE_EN(1)) u_layout(.*);
    integer i,f,n,beats,accepted=0,scc=0,upgrades=0;
    reg unsupported;
    // Independent enumeration of the permitted base-format nibbles.
    function automatic integer valid_screen(input integer code);
        case (code & 15)
            0,1,3,4,5,7: valid_screen=1;
            default: valid_screen=0;
        endcase
    endfunction
    task check_picture(input integer w,h);
        integer pix,ctus,k,c;
        begin
            @(negedge clk); width=w; height=h; start=1;
            pix=w*h; ctus=((w+63)/64)*((h+63)/64);
            for(k=0;k<4;k=k+1) begin
                cfg_format=k+4;
                @(negedge clk);
                c=(k==0)?0:(k==1)?pix/4:(k==2)?pix/2:pix;
                if (cb_offset!=pix*2 || cr_offset!=(pix+c)*2 ||
                    slot_stride!=2*(pix+2*c) || source_base!=8*slot_stride ||
                    segment_base!=source_base+16*ctus*32768 ||
                    memory_end!=segment_base+ctus*65536) $fatal(1,"geometry");
            end
            cfg_format=5; start=0; beats=ctus*4096;
            for(k=0;k<=beats;k=k+1) begin
                first=(k==0 || k==beats); last=(k%4096==4095);
                data={16'd0,16'd883,16'd722,16'd319};
                if (k%991==0) begin
                    accept=0;
                    @(negedge clk);
                end
                accept=1;
                @(posedge clk);
                if (framing_error!==0 || y!=319 || cb!=722 || cr!=883) $fatal(1,"framing %0d",k);
                @(negedge clk);
            end
            first=0; last=1;
            @(posedge clk); if(!framing_error) $fatal(1,"missing TLAST error");
            @(negedge clk); accept=0; last=0;
            $display("PASS %0dx%0d beats=%0d",w,h,beats);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk);
        rst_n=1;
        if (reg_format!==5 || reg_status!==0 || capabilities!=16'hffff) $fatal(1,"reset");
        for(i=0;i<256;i=i+1) begin
            write_byte=i; write_format=1;
            @(negedge clk); write_format=0; start_request=1;
            @(negedge clk); start_request=0;
            unsupported=(i[5] && (i&3)!=3) || (i>=64 && !valid_screen(i));
            if (invalid!==((i&12)==12 || unsupported) || reg_status[0]!==((i&12)==12) ||
                reg_status[1]!==unsupported || reg_format!==i[7:0]) $fatal(1,"config %0h",i);
            if (!invalid) begin
                accepted=accepted+1;
                if (i>=64) begin
                    scc=scc+1;
                    if (i[4] && !i[1]) upgrades=upgrades+1;
                end
            end
            clear_status=1;write_byte=255;
            @(negedge clk);clear_status=0;
        end
        if (accepted!=78 || scc!=48 || upgrades!=12) $fatal(1,"SCC coverage");
        $display("PASS 78 accepted (48 SCC), 178 rejected, 12 RDPCM upgrades");
        idle=0; write_format=1;write_byte=5;errors=31;
        @(negedge clk);write_format=0;errors=0;
        if(reg_format!=255 || reg_status!=8'hfc) $fatal(1,"busy/errors");
        clear_status=1;write_byte=8'hf0;
        @(negedge clk);clear_status=0;
        if(reg_status!=12) $fatal(1,"w1c");
        soft_reset=1;
        @(negedge clk);soft_reset=0;
        if(reg_status!=0) $fatal(1,"soft reset");
        check_picture(64,64);check_picture(136,136);check_picture(1920,1080);
        accept=1; data[15]=1;
        @(posedge clk); if(!framing_error) $fatal(1,"bad lane");
        $display("PASS 256 format codes, memory maps, stalls, W1C and framing");
        $finish;
    end
endmodule
