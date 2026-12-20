`timescale 1ns / 1ps
// Fair independent read and write arbitration for two single-beat clients.
// Each client keeps just one transaction outstanding in each direction.
// Ownership starts at the first VALID, including W before AW, and lasts
// through the corresponding response handshake.
module axi_word_arbiter (
    input wire clk, rst_n,
    input wire [1:0] p_awvalid, p_wvalid, p_bready, p_arvalid, p_rready,
    output wire [1:0] p_awready, p_wready, p_bvalid, p_arready, p_rvalid,
    input wire [65:0] p_awaddr, p_araddr,
    input wire [511:0] p_wdata,
    output wire [255:0] p_rdata,
    output wire awvalid, wvalid, bready, arvalid, rready,
    output wire [32:0] awaddr, araddr,
    output wire [255:0] wdata,
    input wire awready, wready, bvalid, arready, rvalid,
    input wire [255:0] rdata
);
    reg wlock, wowner, wnext;
    reg rlock, rowner, rnext;
    wire [1:0] writes = p_awvalid | p_wvalid;
    wire ws = wlock ? wowner : writes[1] && (wnext || !writes[0]);
    wire rs = rlock ? rowner : p_arvalid[1] && (rnext || !p_arvalid[0]);
    assign awvalid = p_awvalid[ws];
    assign wvalid = p_wvalid[ws];
    assign awaddr = ws ? p_awaddr[65:33] : p_awaddr[32:0];
    assign wdata = ws ? p_wdata[511:256] : p_wdata[255:0];
    assign p_awready = ws ? {awready,1'b0} : {1'b0,awready};
    assign p_wready = ws ? {wready,1'b0} : {1'b0,wready};
    assign bready = p_bready[ws];
    assign p_bvalid = ws ? {bvalid,1'b0} : {1'b0,bvalid};
    assign arvalid = p_arvalid[rs];
    assign araddr = rs ? p_araddr[65:33] : p_araddr[32:0];
    assign p_arready = rs ? {arready,1'b0} : {1'b0,arready};
    assign rready = p_rready[rs];
    assign p_rvalid = rs ? {rvalid,1'b0} : {1'b0,rvalid};
    assign p_rdata = rdata;
    always @(posedge clk) begin
        if (!rst_n) begin
            wlock <= 0;
            rlock <= 0;
            wowner <= 0;
            rowner <= 0;
            wnext <= 0;
            rnext <= 0;
        end else begin
            if (bvalid && bready) begin
                wlock <= 0;
                wnext <= !ws;
            end else if (awvalid || wvalid) begin
                wlock <= 1;
                wowner <= ws;
            end
            if (rvalid && rready) begin
                rlock <= 0;
                rnext <= !rs;
            end else if (arvalid) begin
                rlock <= 1;
                rowner <= rs;
            end
        end
    end
endmodule
