`timescale 1ns/1ps
module tb_transpose_ram;
    reg clk=0, rst_n=0, wr_en=0;
    reg [2:0] log_size;
    reg [4:0] wr_row, rd_col;
    reg [511:0] wr_vec;
    wire [511:0] base_col, folded_col;
    wire busy, base_busy;
    always #5 clk=~clk;
    transpose_ram_32x32 base (
        .clk(clk), .rst_n(rst_n), .tu_size_log2(log_size), .wr_en(wr_en), .busy(base_busy),
        .wr_row(wr_row), .wr_vec(wr_vec), .rd_col(rd_col), .rd_vec(base_col));
    transpose_ram_32x32 #(.FOLD_WRITE(1)) folded (
        .clk(clk), .rst_n(rst_n), .tu_size_log2(log_size), .wr_en(wr_en), .busy(busy),
        .wr_row(wr_row), .wr_vec(wr_vec), .rd_col(rd_col), .rd_vec(folded_col));

    integer a,b,c,r,k,size,delay,checked,waits;
    reg [15:0] expected [0:31][0:31];
    reg [31:0] seed;
    initial begin
        seed=32'h5628acba; checked=0; waits=0;
        repeat(4) @(negedge clk); rst_n=1;
        // Interrupt a multi-cycle write before starting a clean block.
        log_size=5; wr_en=1; wr_row=12; wr_vec=0; rd_col=0;
        @(negedge clk); wr_en=0;
        @(negedge clk); rst_n=0;
        @(negedge clk); rst_n=1;
        for(a=0;a<32;a=a+1) begin
            log_size=5-(a%4); size=1<<log_size;
            for(b=0;b<size;b=b+1) begin
                r=(b*11+a)%size;
                if(busy!==0 || base_busy!==0) $fatal(1,"unexpected busy");
                wr_row=r;
                wr_en=1;
                for(c=0;c<32;c=c+1) begin
                    seed={seed[30:0],seed[31]^seed[29]^seed[25]^seed[24]};
                    wr_vec[c*16+:16]=seed[23:8];
                    expected[r][c]=wr_vec[c*16+:16];
                end
                @(negedge clk); wr_en=0; delay=0;
                while(busy && delay<10) begin
                    delay=delay+1; waits=waits+1;
                    @(negedge clk);
                end
                if(delay!=size/4-1) $fatal(1,"drain length size=%0d delay=%0d",size,delay);
                // Read the word at the end of the row with no idle bubble.
                rd_col=size-1;
                @(negedge clk);
                if(folded_col[r*16+:16]!==expected[r][size-1]) $fatal(1,"last word");
            end
            for(k=0;k<2*size;k=k+1) begin
                c=(k*13+a)%size;
                rd_col=c;
                @(negedge clk);
                for(r=0;r<size;r=r+1) begin
                    if(base_col[r*16+:16]!==expected[r][c] || folded_col[r*16+:16]!==expected[r][c])
                        $fatal(1,"size=%0d row=%0d col=%0d",size,r,c);
                    checked=checked+1;
                end
            end
        end
        if(checked!=21760 || waits==0) $fatal(1,"coverage");
        $display("PASS transpose: %0d signed words, %0d drain cycles",checked,waits);
        $finish;
    end
endmodule
