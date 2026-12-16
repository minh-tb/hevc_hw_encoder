module tb_mc_chroma_window;
    reg clk=0,rst_n=0,start=0;
    reg [2:0] frac_x,frac_y;
    wire [11:0] rd_addr_a,rd_addr_b;
    reg [11:0] rd_data_a,rd_data_b;
    wire win_last,win_valid,busy;
    wire [5:0] win_x,win_y;
    wire [767:0] win_flat;
    always #1 clk=!clk;
    always @(posedge clk) begin
        rd_data_a<=rd_addr_a;
        rd_data_b<=rd_addr_b;
    end
    mc_window_fetch #(.PW(12),.FRAME_W_Y(64),.FRAME_H_Y(64),.ADDR_W(12),.FRAME_W_C(64),.FRAME_H_C(64)) dut(
        .clk(clk),.rst_n(rst_n),.start(start),.comp(2'd2),.tu_size_log2(3'd5),
        .base_x(13'sd1),.base_y(13'sd1),.frac_x(frac_x),.frac_y(frac_y),
        .rd_addr_a(rd_addr_a),.rd_addr_b(rd_addr_b),.rd_data_a(rd_data_a),.rd_data_b(rd_data_b),
        .rd_hold(1'b0),.rect_en(1'b0),.win_w(6'd0),.win_h(6'd0),
        .win_valid(win_valid),.win_last(win_last),.busy(busy),.win_flat(win_flat),.win_x(win_x),.win_y(win_y));
    integer phase,i,x,y,dx,dy,addr,taps=0;
    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        for (phase=0;phase<16;phase=phase+1) begin
            frac_x=(phase%4)*2; frac_y=(phase/4)*2;
            @(negedge clk); start=1;
            @(negedge clk); start=0;
            i=0;
            while (i<1024) begin
                if (win_valid) begin
                    x=i%32; y=i/32;
                    if (win_x!==x || win_y!==y || win_last!==(i==1023)) $fatal(1,"Raster %d",i);
                    for (dy=0;dy<4;dy=dy+1) for (dx=0;dx<4;dx=dx+1)
                        if ((frac_x!=0 || dx==1) && (frac_y!=0 || dy==1)) begin
                            addr=(y+dy)*64+x+dx;
                            if (win_flat[12*(dy*4+dx)+:12]!==addr)
                                $fatal(1,"Window %d (%d,%d) expected %d",phase,x,y,addr);
                            taps=taps+1;
                        end
                    i=i+1;
                end
                @(negedge clk);
            end
        end
        if (taps!=173056) $fatal(1,"Missing taps");
        $display("PASS 35x35 chroma fetch, %0d taps, 16 phase pairs",taps);
        $finish;
    end
    initial #500000 $fatal(1,"Fetch timeout");
endmodule
