// Check the indexed motion map against independent per-position storage.
module tb_phase5_motion_store;
    reg clk=0,rst_n=0,wr=0,fill_bank=0,proc_bank=1,fill_done=0,release_bank=0;
    always #5 clk=~clk;
    reg [255:0] mask;
    reg [72:0] motion;
    reg [7:0] p_idx,q_idx;
    wire [72:0] p_motion,q_motion;
    wire [16*73-1:0] right_col,bottom_row;
    deblock_motion_store dut(.*);
    reg [72:0] golden [0:511];
    integer n,j,k,base,checks=0;
    task automatic step;
        integer i;
        begin
            @(posedge clk);
            if (release_bank)
                for (i=0;i<256;i=i+1) golden[proc_bank*256+i]=0;
            if (wr)
                for (i=0;i<256;i=i+1)
                    if (mask[i]) golden[fill_bank*256+i]=motion;
            @(negedge clk);
            base=proc_bank*256;
            if (!release_bank) begin
                if (p_motion!==golden[base+p_idx] || q_motion!==golden[base+q_idx])
                    $fatal(1,"motion mismatch on reads %d %d bank %d",p_idx,q_idx,proc_bank);
                for (i=0;i<16;i=i+1)
                    if (right_col[73*i +: 73]!==golden[base+16*i+15] ||
                        bottom_row[73*i +: 73]!==golden[base+240+i])
                        $fatal(1,"border %d bank %d",i,proc_bank);
                checks=checks+1;
            end
        end
    endtask
    initial begin
        for (n=0;n<512;n=n+1) golden[n]=0;
        repeat (3) @(negedge clk);
        rst_n=1;
        for (n=0;n<10;n=n+1) begin
            for (j=0;j<256;j=j+1) begin
                // Always walk the whole previous bank while filling the other.
                p_idx=j; q_idx=255-j;
                wr=1; mask=0;
                case (n%5)
                    0: begin wr=j==0; mask='1; end
                    1: mask[j]=1;
                    2: begin wr=j<32; mask[j%32*8 +: 8]=8'hff; end
                    3: begin
                        wr=j<16;
                        for (k=0;k<16;k=k+1) mask[16*k+j%16]=1;
                    end
                    default: begin
                        // Sparse writes and overlapping rectangles test reuse.
                        wr=j<60;
                        mask[j*2 +: 4]=4'hf;
                    end
                endcase
                motion={$urandom,$urandom,$urandom};
                fill_done=j==255;
                step();
            end
            wr=0; fill_done=0; release_bank=1;
            step();
            release_bank=0; fill_bank=~fill_bank; proc_bank=~proc_bank;
        end
        for (j=0;j<256;j=j+1) begin p_idx=j; q_idx=255-j; step(); end
        $display("PASS %d paired reads, both borders, full and sparse bank reuse",checks);
        $finish;
    end
endmodule
