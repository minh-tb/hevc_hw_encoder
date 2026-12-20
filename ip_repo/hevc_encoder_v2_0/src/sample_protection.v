`timescale 1ns/1ps
// Protect the destination of a filter write, never the source taps.
// A Palette CU disables deblock writes (8.7.2.5.7/8), but only PCM with
// filtering disabled or transquant bypass suppresses SAO restoration.
module sample_protection (
    input wire clk, clear, update, fill_bank, proc_bank, save,
    input wire lossless, palette,
    input wire [255:0] mask,
    input wire [5:0] col, db_owner, eo_owner,
    input wire neighbour, above, left,
    input wire [1:0] eo_region,
    output wire [63:0] sao_map,
    output wire db_protected, eo_protected
);
    reg [63:0] keep_sao[0:1], keep_db[0:1];
    reg [7:0] left_sao, left_db, top_sao[0:63], top_db[0:63];
    reg corner_sao, corner_db;
    wire [63:0] db_map=keep_db[proc_bank];
    assign sao_map=keep_sao[proc_bank];
    integer x,y;
    always @(posedge clk) begin
        if(clear) begin
            keep_sao[0]<=0; keep_sao[1]<=0;
            keep_db[0]<=0; keep_db[1]<=0;
            left_sao<=0; left_db<=0;
            corner_sao<=0; corner_db<=0;
        end else begin
            if(update)
                for(y=0;y<8;y=y+1)
                    for(x=0;x<8;x=x+1)
                        if(mask[y*32+x*2]) begin
                            keep_sao[fill_bank][y*8+x]<=lossless;
                            keep_db[fill_bank][y*8+x]<=lossless || palette;
                        end
            if(save) begin
                top_sao[col]<=sao_map[63:56];
                top_db[col]<=db_map[63:56];
                corner_sao<=top_sao[col][7];
                corner_db<=top_db[col][7];
                for(y=0;y<8;y=y+1) begin
                    left_sao[y]<=sao_map[y*8+7];
                    left_db[y]<=db_map[y*8+7];
                end
            end
        end
    end
    assign db_protected=!neighbour ? db_map[db_owner] :
                        above && left ? corner_db :
                        above ? top_db[col][db_owner[2:0]] : left_db[db_owner[5:3]];
    assign eo_protected=eo_region==0 ? corner_sao :
                        eo_region==1 ? top_sao[col][eo_owner[2:0]] : left_sao[eo_owner[5:3]];
endmodule
