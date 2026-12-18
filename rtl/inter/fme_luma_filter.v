`timescale 1ns/1ps

// One 4x4 luma candidate per request. FME defers its next issue until SAD
// completes. Shift fixed taps past four shared FIR lanes instead of indexing
// the whole 11x11 patch on every lane. Only the selected phase is returned.
module fme_luma_filter (
    input  wire clk, rst_n, valid_in,
    input  wire [1:0] depth_code, frac_x, frac_y,
    input  wire [1451:0] ref_ext_flat,
    output reg valid_out,
    output reg [191:0] pixels,
    output reg [255:0] interm
);
    localparam IDLE=3'd0, ROWS=3'd1, COLS=3'd2, HFIRST=3'd3, VLAST=3'd4, DRAIN=3'd5;
    reg [2:0] state;
    reg [3:0] row;
    reg [1:0] fx, fy, depth;
    reg [1451:0] window;
    reg [703:0] history; // Eleven rows of four signed, 14-bit precision samples.
    wire issue = state != IDLE && state != DRAIN;
    wire last = row == (state == HFIRST ? 10 : 3);
    wire [1:0] phase = state == COLS || state == VLAST ? fy : fx;

    // H.265 8.5.3.3.3.2. Tap 0 is packed at the least significant end.
    function automatic [63:0] coefficients;
        input [1:0] fraction;
        begin
            case (fraction)
                1: coefficients = {8'd0,8'd1,-8'sd5,8'd17,8'd58,-8'sd10,8'd4,-8'sd1};
                2: coefficients = {-8'sd1,8'd4,-8'sd11,8'd40,8'd40,-8'sd11,8'd4,-8'sd1};
                3: coefficients = {-8'sd1,8'd4,-8'sd10,8'd58,8'd17,-8'sd5,8'd1,8'd0};
                default: coefficients = {32'd0,8'd64,24'd0};
            endcase
        end
    endfunction

    reg [63:0] taps;
    reg [3:0] valid_pipe, first_pipe, diag_pipe, last_pipe;
    wire store = valid_pipe[3];
    wire first_pass = first_pipe[3];
    wire [63:0] raw_row;
    wire [47:0] pixel_row;
    wire [11:0] ceiling = depth==0 ? 12'd255 : depth==1 ? 12'd1023 : 12'd4095;

    genvar j, k;
    generate for (j=0; j<4; j=j+1) begin : lanes
        wire signed [23:0] product [0:7];
        for (k=0; k<8; k=k+1) begin : fir
            reg signed [15:0] sample;
            wire signed [7:0] coeff = taps[8*k+:8];
            (* use_dsp = "yes" *) reg signed [23:0] mul;
            always @(posedge clk) begin
                if (issue) begin
                    case (state)
                        VLAST: sample <= history[(4*k+j)*16+:16];
                        COLS: sample <= {4'b0,window[(11*k+3+j)*12+:12]};
                        ROWS: sample <= {4'b0,window[(33+j+k)*12+:12]};
                        default: sample <= {4'b0,window[(j+k)*12+:12]};
                    endcase
                end
                if (valid_pipe[0]) mul <= sample * coeff;
            end
            assign product[k] = mul;
        end

        // Maximum absolute sum is bounded by 112 * 32768, within 23 signed bits.
        reg signed [23:0] lo, hi, sum;
        always @(posedge clk) begin
            if (valid_pipe[1]) begin
                lo <= product[0]+product[1]+product[2]+product[3];
                hi <= product[4]+product[5]+product[6]+product[7];
            end
            if (valid_pipe[2]) sum <= lo+hi;
        end

        // Round only at the final pixel. Keep enough bits to clip positive
        // diagonal overshoot before narrowing the signed weighting intermediate.
        wire signed [17:0] normalized = diag_pipe[3] ? (sum >>> 6) :
            depth==0 ? sum : depth==1 ? (sum >>> 2) : (sum >>> 4);
        wire signed [17:0] rounded = depth==0 ? ((normalized+18'sd32) >>> 6) :
            depth==1 ? ((normalized+18'sd8) >>> 4) : ((normalized+18'sd2) >>> 2);
        assign raw_row[16*j+:16] = normalized[15:0];
        assign pixel_row[12*j+:12] = rounded[17] ? 12'd0 :
            rounded > $signed({6'd0,ceiling}) ? ceiling : rounded[11:0];
    end endgenerate

    // No data resets are needed. Every output row is overwritten before valid_out.
    always @(posedge clk) begin
        if (state == IDLE && valid_in) begin
            fx <= frac_x;
            fy <= frac_y;
            depth <= depth_code;
            window <= ref_ext_flat;
        end else if (issue) begin
            window <= window >> 132;
            taps <= coefficients(phase);
        end
        if (store && first_pass)
            history <= {raw_row, history[703:64]};
        else if (state == VLAST)
            history <= history >> 64;
        if (store && !first_pass) begin
            pixels <= {pixel_row,pixels[191:48]};
            interm <= {raw_row,interm[255:64]};
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
            row <= 0;
            valid_out <= 0;
            valid_pipe <= 0;
            last_pipe <= 0;
            first_pipe <= 0;
            diag_pipe <= 0;
        end else begin
            valid_pipe <= {valid_pipe[2:0],issue};
            last_pipe <= {last_pipe[2:0],last};
            first_pipe <= {first_pipe[2:0],state==HFIRST};
            diag_pipe <= {diag_pipe[2:0],state==VLAST};
            valid_out <= store && last_pipe[3] && !first_pass;
            if (state == IDLE && valid_in) begin
                row <= 0;
                state <= frac_y==0 ? ROWS : frac_x==0 ? COLS : HFIRST;
            end else if (issue) begin
                row <= row+1'b1;
                if (last) state <= DRAIN;
            end else if (store && last_pipe[3]) begin
                row <= 0;
                state <= first_pass ? VLAST : IDLE;
            end
        end
    end
endmodule
