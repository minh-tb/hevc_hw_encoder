module tb_phase6_tiles;
    reg clk=0,rst_n=0,start=0,advance=0;
    reg [7:0] cols,rows;
    wire [63:0] xheads,yheads;
    wire [5:0] x,y,x0,y0;
    wire [6:0] x1,y1;
    wire [11:0] next_rs;
    wire tile_last;
    integer nc,nr,i,j,u,v,left,right,top,bottom,prev,ctus;
    always #1 clk=~clk;
    tile_axis #(.EXTENT(17)) ax(clk,rst_n,start,cols,xheads,6'd0);
    tile_axis #(.EXTENT(7)) ay(clk,rst_n,start,rows,yheads,6'd0);
    tile_cursor #(.COLS(17),.ROWS(7)) dut(clk,rst_n,start,advance,
        xheads,yheads,x,y,x0,y0,x1,y1,tile_last,next_rs,6'd0,6'd0);
    initial begin
        repeat(3) @(negedge clk); rst_n=1;
        for(nc=1;nc<=4;nc=nc+1) for(nr=1;nr<=7;nr=nr+1) begin
            cols=nc-1; rows=nr-1; start=1;
            @(negedge clk); start=0;
            repeat(17) @(negedge clk);
            prev=0;ctus=0;
            for(j=0;j<nr;j=j+1) for(i=0;i<nc;i=i+1) begin
                left=i*17/nc; right=(i+1)*17/nc;
                top=j*7/nr; bottom=(j+1)*7/nr;
                for(v=top;v<bottom;v=v+1) for(u=left;u<right;u=u+1) begin
                    repeat($urandom%4) @(negedge clk);
                    if(x!==u || y!==v || prev!==v*17+u || x0!==left || x1!==right ||
                       y0!==top || y1!==bottom || tile_last!==(u==right-1 && v==bottom-1))
                        $fatal(1,"grid %0dx%0d at %0d,%0d",nc,nr,u,v);
                    prev=next_rs; ctus=ctus+1;
                    advance=1; @(negedge clk); advance=0;
                end
            end
            if(prev!=0 || x!=0 || y!=0 || ctus!=119) $fatal(1,"wrap");
        end
        $display("PASS 28 uniform grids, 3332 CTUs, random stalls and tile to raster addressing");
        $finish;
    end
    initial #100000 $fatal(1,"timeout");
endmodule
