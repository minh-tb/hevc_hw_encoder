`timescale 1ns / 1ps
// Pre-filter picture copy. One AXI word holds a 4x4 tile, in raster order.
// Each raster CTU reserves 32 KiB. Planes are 8 KiB apart with a 16-tile
// pitch. Only complete, in-picture tiles are issued, including 4:2:0 edges.
module ibc_surface (
    input wire clk, rst_n, enable, frame_start,
    input wire [32:0] base,
    input wire [1:0] chroma,
    input wire ctu_start, seal,
    output wire ctu_ready, idle,
    input wire [11:0] ctu_addr,
    input wire [6:0] width, height,
    input wire pixel_valid,
    input wire [1:0] pixel_comp,
    input wire [5:0] pixel_x, pixel_y,
    input wire [9:0] pixel,
    // Request only a committed block in the current picture. The directory
    // and availability check precede this port. Coordinates are in 4x4 units.
    input wire req_valid,
    output wire req_ready,
    input wire [11:0] req_ctu,
    input wire [1:0] req_comp,
    input wire [3:0] req_x, req_y,
    output reg rsp_valid,
    input wire rsp_ready,
    output reg rsp_local,
    output reg [159:0] rsp_data,
    output reg awvalid, wvalid,
    output reg [32:0] awaddr,
    output wire [255:0] wdata,
    input wire awready, wready, bvalid,
    output wire bready,
    output reg arvalid,
    output reg [32:0] araddr,
    input wire arready, rvalid,
    input wire [255:0] rdata,
    output wire rready
);
    reg fill_bank, drain_bank, filling;
    reg [1:0] sealed;
    reg [11:0] tag [0:1];
    reg [6:0] cols [0:1], rows [0:1];
    reg [3:0] tile_x, tile_y;
    reg [1:0] plane;
    reg writing, reading;
    reg gathering, forwarding;
    reg [10:0] block_addr;
    reg [3:0] lane;
    reg [149:0] gathered;
    reg [159:0] payload;
    wire [1:0] resident = sealed | (filling ? (fill_bank ? 2'b10 : 2'b01) : 2'b00);
    wire hit0 = resident[0] && tag[0] == req_ctu;
    wire hit1 = resident[1] && tag[1] == req_ctu;
    wire drain = sealed[drain_bank] && !writing && !gathering;
    assign ctu_ready = !enable || (!filling && !sealed[fill_bank] && !gathering && !frame_start);
    assign idle = !enable || (!(|resident) && !gathering && !writing && !reading && !rsp_valid);
    assign req_ready = enable && !frame_start && !gathering && !drain && !reading && !rsp_valid;
    assign bready = writing && !awvalid && !wvalid;
    assign rready = reading && !arvalid;
    wire subsampled = chroma == 1 && plane != 0;
    wire [4:0] tiles_x = subsampled ? {1'b0,cols[drain_bank][6:3]} : cols[drain_bank][6:2];
    wire [4:0] tiles_y = subsampled ? {1'b0,rows[drain_bank][6:3]} : rows[drain_bank][6:2];
    wire row_end = {1'b0,tile_x} + 5'd1 == tiles_x;
    wire plane_end = row_end && {1'b0,tile_y} + 5'd1 == tiles_y;
    wire last_tile = plane_end && (plane == 2 || chroma == 0);

    // One synchronous RAM read per cycle. Gathering never consumes the
    // capture port and can forward from either bank while AW, W or B stalls.
    (* ram_style = "block" *) reg [9:0] pixels [0:32767];
    wire [14:0] wr_index = {fill_bank,pixel_comp,pixel_y[5:2],pixel_x[5:2],pixel_y[1:0],pixel_x[1:0]};
    reg [9:0] sample_q;
    reg issued;
    reg [3:0] lane_q;
    wire [159:0] assembled = {sample_q,gathered};
    always @(posedge clk) begin
        if (enable && filling && pixel_valid)
            pixels[wr_index] <= pixel;
        sample_q <= pixels[{block_addr,lane}];
        lane_q <= lane;
        if (issued) gathered <= {sample_q,gathered[149:10]};
    end

    genvar i;
    generate for (i=0;i<16;i=i+1) begin : pack
        assign wdata[16*i+:16] = {6'b0,payload[10*i+:10]};
    end endgenerate
    integer k;
    always @(posedge clk) begin
        if (!rst_n || frame_start || !enable) begin
            fill_bank <= 0;
            drain_bank <= 0;
            filling <= 0;
            sealed <= 0;
            tile_x <= 0;
            tile_y <= 0;
            plane <= 0;
            gathering <= 0;
            forwarding <= 0;
            lane <= 0;
            issued <= 0;
            writing <= 0;
            reading <= 0;
            awvalid <= 0;
            wvalid <= 0;
            arvalid <= 0;
            rsp_valid <= 0;
            rsp_local <= 0;
        end else begin
            if (ctu_start && ctu_ready) begin
                tag[fill_bank] <= ctu_addr;
                cols[fill_bank] <= width;
                rows[fill_bank] <= height;
                filling <= 1;
            end
            if (seal && filling) begin
                sealed[fill_bank] <= 1;
                filling <= 0;
                fill_bank <= !fill_bank;
            end

            issued <= gathering && !(issued && lane_q == 15);
            if (gathering) lane <= lane + 1'b1;
            if (drain) begin
                block_addr <= {drain_bank,plane,tile_y,tile_x};
                lane <= 0;
                gathering <= 1;
                forwarding <= 0;
                awaddr <= base + {6'b0,tag[drain_bank],plane,tile_y,tile_x,5'b0};
            end
            if (req_valid && req_ready) begin
                if (hit0 || hit1) begin
                    block_addr <= {hit1,req_comp,req_y,req_x};
                    lane <= 0;
                    gathering <= 1;
                    forwarding <= 1;
                end else begin
                    reading <= 1;
                    arvalid <= 1;
                    araddr <= base + {6'b0,req_ctu,req_comp,req_y,req_x,5'b0};
                end
            end
            if (issued && lane_q == 15) begin
                gathering <= 0;
                if (forwarding) begin
                    rsp_valid <= 1;
                    rsp_local <= 1;
                    rsp_data <= assembled;
                end else begin
                    payload <= assembled;
                    awvalid <= 1;
                    wvalid <= 1;
                    writing <= 1;
                end
            end
            if (awvalid && awready) awvalid <= 0;
            if (wvalid && wready) wvalid <= 0;
            if (bvalid && bready) begin
                writing <= 0;
                tile_x <= row_end ? 0 : tile_x + 1'b1;
                if (row_end) tile_y <= plane_end ? 0 : tile_y + 1'b1;
                if (plane_end) plane <= last_tile ? 0 : plane + 1'b1;
                // Keep the whole bank available through the last B handshake.
                // A concurrent local gather prevents reuse until its tail.
                if (last_tile) begin
                    sealed[drain_bank] <= 0;
                    drain_bank <= !drain_bank;
                end
            end
            if (arvalid && arready) arvalid <= 0;
            if (rvalid && rready) begin
                reading <= 0;
                rsp_valid <= 1;
                rsp_local <= 0;
                for (k=0;k<16;k=k+1) rsp_data[10*k+:10] <= rdata[16*k+:10];
            end
            if (rsp_valid && rsp_ready) rsp_valid <= 0;
        end
    end
endmodule
