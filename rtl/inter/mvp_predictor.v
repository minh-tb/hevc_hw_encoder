//=============================================================================
// mvp_predictor.v
// Dual-List AMVP (L0 & L1) and Merge Candidate List Builder (2-Stage Pipeline)
//
// Mapped from HM source:
//   TLibCommon/TComDataCU.cpp :: fillMvpCand(), xAddMVPCandUnscaled()
//   TLibCommon/TComDataCU.cpp :: getInterMergeCandidates(), hasEqualMotion()
//   ITU-T H.265 Clause 8.5.3.2.1 - 8.5.3.2.4 (incl. Combined Bi-Pred Merge)
//
// Pipeline Architecture (Catch #4 180 MHz Timing):
//   Stage 1 (1 cycle after valid_in -> valid_out=1):
//     - Dual-list AMVP L0 & L1 (same-list first, then opposite-list same-POC)
//     - Spatial Merge candidates (A1, B1, B0, A0, B2) w/ dual-list hasEqualMotion
//     - Preserves exact 1-cycle timing on legacy valid_out / amvp_mv_* / merge_*
//   Stage 2 (2 cycles after valid_in -> merge_valid_out=1):
//     - Clause 8.5.3.2.3 12-pair combined bi-predictive merge candidates (B-slices)
//     - Clause 8.5.3.2.4 zero-MV padding (Pred_BI in B, Pred_L0 in P)
//=============================================================================

`include "parameter_pkg.vh"

module mvp_predictor #(
    parameter MV_W      = `MV_TOTAL_BITS - `MV_FRAC_BITS,
    parameter RIF_W     = 4,
    parameter N_MERGE   = 5,
    parameter N_NBR     = 5,

    parameter NBR_A1    = 0,
    parameter NBR_A0    = 1,
    parameter NBR_B1    = 2,
    parameter NBR_B0    = 3,
    parameter NBR_B2    = 4
)(
    input  wire clk,
    input  wire rst_n,
    input  wire valid_in,
    input wire two_refs,
    output reg [63:0] alt0,alt1,
    input  wire temporal_enable, no_backward, col_from_l0,
    input  wire [15:0] cur_poc, col_poc,
    input  wire [63:0] ref_pocs,
    input  wire [3:0] ref_long,
    input  wire [83:0] col_br, col_ctr,

    // Target L0 reference index for AMVP candidate matching
    input  wire [RIF_W-1:0]       target_ref_idx,

    // Spatial neighbor CU L0 / legacy motion data (5 neighbors: A1,A0,B1,B0,B2)
    input  wire [4:0]             nbr_inter,
    input  wire [MV_W*N_NBR-1:0]  nbr_mv_x_flat,
    input  wire [MV_W*N_NBR-1:0]  nbr_mv_y_flat,
    input  wire [RIF_W*N_NBR-1:0] nbr_ref_flat,

    // Stage-1 AMVP & spatial Merge outputs (1-cycle latency, legacy compatible)
    output reg                     valid_out,
    output reg  [MV_W*2-1:0]       amvp_mv_x_flat,
    output reg  [MV_W*2-1:0]       amvp_mv_y_flat,

    output reg  [N_MERGE-1:0]      merge_valid,
    output reg  [MV_W*N_MERGE-1:0] merge_mv_x_flat,
    output reg  [MV_W*N_MERGE-1:0] merge_mv_y_flat,
    output reg  [RIF_W*N_MERGE-1:0] merge_ref_flat,

    // Phase 2 optional dual-list inputs (X/Z-safe for legacy testbenches)
    input  wire                    slice_is_b,
    input  wire [RIF_W-1:0]        target_ref_idx_l1,
    input  wire                    same_ref_poc_l0_l1,
    input  wire [4:0]              nbr_pred_l0,
    input  wire [4:0]              nbr_pred_l1,
    input  wire [MV_W*N_NBR-1:0]   nbr_mv_l1_x_flat,
    input  wire [MV_W*N_NBR-1:0]   nbr_mv_l1_y_flat,
    input  wire [RIF_W*N_NBR-1:0]  nbr_ref_l1_flat,

    // Phase 4B.2 optional PU1 redundant merge suppression (Clause 8.5.3.2.2, X/Z-safe)
    input  wire                    mask_a1,
    input  wire                    mask_b1,
    // Phase 4D.1 optional 8x4/4x8 isBipredRestriction (Clause 8.5.3.2, X/Z-safe)
    input  wire                    bipred_restricted,

    // Phase 2 dual-list AMVP L1 (Stage 1) and Combined Bi-Pred Merge (Stage 2)
    output reg  [MV_W*2-1:0]       amvp_mv_l1_x_flat,
    output reg  [MV_W*2-1:0]       amvp_mv_l1_y_flat,
    output reg                     merge_valid_out,
    output reg  [N_MERGE-1:0]      merge_valid_s2,
    output reg  [2*N_MERGE-1:0]    merge_dir_s2_flat,
    output reg  [MV_W*N_MERGE-1:0] merge_mv_l0_x_s2_flat,
    output reg  [MV_W*N_MERGE-1:0] merge_mv_l0_y_s2_flat,
    output reg  [MV_W*N_MERGE-1:0] merge_mv_l1_x_s2_flat,
    output reg  [MV_W*N_MERGE-1:0] merge_mv_l1_y_s2_flat,
    output reg  [RIF_W*N_MERGE-1:0] merge_ref_l0_s2_flat,
    output reg  [RIF_W*N_MERGE-1:0] merge_ref_l1_s2_flat
);

    // =========================================================================
    // X/Z-Safe Input Conditioning & Unpacking
    // =========================================================================
    wire               eff_slice_b    = (slice_is_b === 1'b1);
    wire               eff_same_poc   = (same_ref_poc_l0_l1 === 1'b1);
    wire [RIF_W-1:0]   eff_tgt_ref1   = (^target_ref_idx_l1 === 1'bx) ? {RIF_W{1'b0}} : target_ref_idx_l1;
    wire [4:0]         eff_pred_l0_in = (^nbr_pred_l0 === 1'bx) ? nbr_inter : (nbr_inter & nbr_pred_l0);
    wire [4:0]         eff_pred_l1_in = (^nbr_pred_l1 === 1'bx) ? 5'd0      : (nbr_inter & nbr_pred_l1);
    wire [MV_W*N_NBR-1:0]  eff_mv_l1_x_flat = (^nbr_mv_l1_x_flat === 1'bx) ? {(MV_W*N_NBR){1'b0}} : nbr_mv_l1_x_flat;
    wire [MV_W*N_NBR-1:0]  eff_mv_l1_y_flat = (^nbr_mv_l1_y_flat === 1'bx) ? {(MV_W*N_NBR){1'b0}} : nbr_mv_l1_y_flat;
    wire [RIF_W*N_NBR-1:0] eff_ref_l1_flat  = (^nbr_ref_l1_flat  === 1'bx) ? {(RIF_W*N_NBR){1'b0}} : nbr_ref_l1_flat;
    wire                   eff_mask_a1      = (mask_a1 === 1'b1);
    wire                   eff_mask_b1      = (mask_b1 === 1'b1);
    wire                   eff_bipred_res   = (bipred_restricted === 1'b1);

    wire signed [MV_W-1:0] mvx0 [0:N_NBR-1];
    wire signed [MV_W-1:0] mvy0 [0:N_NBR-1];
    wire [RIF_W-1:0]       ref0 [0:N_NBR-1];
    wire signed [MV_W-1:0] mvx1 [0:N_NBR-1];
    wire signed [MV_W-1:0] mvy1 [0:N_NBR-1];
    wire [RIF_W-1:0]       ref1 [0:N_NBR-1];
    wire                   has_l0 [0:N_NBR-1];
    wire                   has_l1 [0:N_NBR-1];

    genvar gn;
    generate
        for (gn = 0; gn < N_NBR; gn = gn + 1) begin : gen_nbr_unpack
            assign has_l0[gn] = eff_pred_l0_in[gn];
            assign has_l1[gn] = eff_pred_l1_in[gn];
            assign mvx0[gn]   = nbr_mv_x_flat[MV_W*gn +: MV_W];
            assign mvy0[gn]   = nbr_mv_y_flat[MV_W*gn +: MV_W];
            assign ref0[gn]   = nbr_ref_flat [RIF_W*gn +: RIF_W];
            assign mvx1[gn]   = eff_mv_l1_x_flat[MV_W*gn +: MV_W];
            assign mvy1[gn]   = eff_mv_l1_y_flat[MV_W*gn +: MV_W];
            assign ref1[gn]   = eff_ref_l1_flat [RIF_W*gn +: RIF_W];
        end
    endgenerate

    // =========================================================================
    // Helper: Equal Motion Check (HEVC Spec Clause 8.5.3.2.1 / HM hasEqualMotion)
    // Pure function taking explicit arguments for IEEE-1800 wire sensitivity.
    // =========================================================================
    function automatic equal_motion_fn;
        input                   hl0_a, hl1_a;
        input signed [MV_W-1:0] x0_a, y0_a, x1_a, y1_a;
        input [RIF_W-1:0]       r0_a, r1_a;
        input                   hl0_b, hl1_b;
        input signed [MV_W-1:0] x0_b, y0_b, x1_b, y1_b;
        input [RIF_W-1:0]       r0_b, r1_b;
        reg l0_eq, l1_eq;
        begin
            l0_eq = (hl0_a == hl0_b) &&
                    (!hl0_a || ((x0_a == x0_b) && (y0_a == y0_b) && (r0_a == r0_b)));
            l1_eq = (hl1_a == hl1_b) &&
                    (!hl1_a || ((x1_a == x1_b) && (y1_a == y1_b) && (r1_a == r1_b)));
            equal_motion_fn = l0_eq && l1_eq;
        end
    endfunction

    // =========================================================================
    // V11 equations 8-179..183 and 8-205..209. Reciprocal constants
    // are elaborated once. Signed division by td truncates toward zero.
    function automatic signed [15:0] scale_mv;
        input signed [15:0] mv;
        input signed [16:0] diff_col,diff_cur;
        integer td,tb,tx,factor,product,value;
        begin
            td=diff_col < -128 ? -128 : diff_col>127 ? 127 : diff_col;
            tb=diff_cur < -128 ? -128 : diff_cur>127 ? 127 : diff_cur;
            case (td<0 ? -td : td)
                1: tx=16384;
                2: tx=8192;
                3: tx=5461;
                4: tx=4096;
                5: tx=3277;
                6: tx=2731;
                7: tx=2341;
                8: tx=2048;
                9: tx=1820;
                10: tx=1638;
                11: tx=1489;
                12: tx=1365;
                13: tx=1260;
                14: tx=1170;
                15: tx=1092;
                16: tx=1024;
                17: tx=964;
                18: tx=910;
                19: tx=862;
                20: tx=819;
                21: tx=780;
                22: tx=745;
                23: tx=712;
                24: tx=683;
                25: tx=655;
                26: tx=630;
                27: tx=607;
                28: tx=585;
                29: tx=565;
                30: tx=546;
                31: tx=529;
                32: tx=512;
                33: tx=496;
                34: tx=482;
                35: tx=468;
                36: tx=455;
                37: tx=443;
                38: tx=431;
                39: tx=420;
                40: tx=410;
                41: tx=400;
                42: tx=390;
                43: tx=381;
                44: tx=372;
                45: tx=364;
                46: tx=356;
                47: tx=349;
                48: tx=341;
                49: tx=334;
                50: tx=328;
                51: tx=321;
                52: tx=315;
                53: tx=309;
                54: tx=303;
                55: tx=298;
                56: tx=293;
                57: tx=287;
                58: tx=282;
                59: tx=278;
                60: tx=273;
                61: tx=269;
                62: tx=264;
                63: tx=260;
                64: tx=256;
                65: tx=252;
                66: tx=248;
                67: tx=245;
                68: tx=241;
                69: tx=237;
                70: tx=234;
                71: tx=231;
                72: tx=228;
                73: tx=224;
                74: tx=221;
                75: tx=218;
                76: tx=216;
                77: tx=213;
                78: tx=210;
                79: tx=207;
                80: tx=205;
                81: tx=202;
                82: tx=200;
                83: tx=197;
                84: tx=195;
                85: tx=193;
                86: tx=191;
                87: tx=188;
                88: tx=186;
                89: tx=184;
                90: tx=182;
                91: tx=180;
                92: tx=178;
                93: tx=176;
                94: tx=174;
                95: tx=172;
                96: tx=171;
                97: tx=169;
                98: tx=167;
                99: tx=165;
                100: tx=164;
                101: tx=162;
                102: tx=161;
                103: tx=159;
                104: tx=158;
                105: tx=156;
                106: tx=155;
                107: tx=153;
                108: tx=152;
                109: tx=150;
                110: tx=149;
                111: tx=148;
                112: tx=146;
                113: tx=145;
                114: tx=144;
                115: tx=142;
                116: tx=141;
                117: tx=140;
                118: tx=139;
                119: tx=138;
                120: tx=137;
                121: tx=135;
                122: tx=134;
                123: tx=133;
                124: tx=132;
                125: tx=131;
                126: tx=130;
                127: tx=129;
                128: tx=128;
                default: tx=0;
            endcase
            if (td<0) tx=-tx;
            factor=(tb*tx+32) >>> 6;
            if (factor < -4096) factor=-4096;
            if (factor > 4095) factor=4095;
            product=factor*mv;
            value=product<0 ? -(((-product)+127)>>>8) : ((product+127)>>>8);
            if (td==0 || diff_col==diff_cur) scale_mv=mv;
            else if (value < -32768) scale_mv=16'h8000;
            else if (value > 32767) scale_mv=16'h7fff;
            else scale_mv=value[15:0];
        end
    endfunction

    // A record contains two {valid,long_term,reference_poc,mvx,mvy} tuples.
    // For BI the collocated MV list is LX for low delay, otherwise LN where
    // N equals collocated_from_l0_flag (V11 8.5.3.2.9).
    function automatic [41:0] col_entry;
        input [83:0] pair;
        input lx;
        input nb,from0;
        reg pick1;
        begin
            pick1=!pair[41] || (pair[83] && (nb ? lx : from0));
            col_entry=pick1 ? pair[83:42] : pair[41:0];
        end
    endfunction
    function automatic [32:0] temporal_candidate;
        input [1:0] target;
        input [83:0] br,ctr;
        input nb,from0;
        input [15:0] poc,colpoc,targetpoc;
        input lt,enable;
        reg [41:0] entry;
        reg signed [16:0] td,tb;
        reg signed [15:0] x,y;
        begin
            entry=col_entry(br,target[1],nb,from0);
            if (!entry[41] || entry[40]!=lt) entry=col_entry(ctr,target[1],nb,from0);
            td=$signed({1'b0,colpoc})-$signed({1'b0,entry[39:24]});
            tb=$signed({1'b0,poc})-$signed({1'b0,targetpoc});
            x=$signed(entry[23:12]); y=$signed(entry[11:0]);
            if (!lt) begin x=scale_mv(x,td,tb); y=scale_mv(y,td,tb); end
            temporal_candidate=enable && entry[41] && entry[40]==lt ? {1'b1,x,y} : 33'd0;
        end
    endfunction
    wire t_en = temporal_enable===1'b1;
    wire [32:0] col0=temporal_candidate(0,col_br,col_ctr,no_backward,col_from_l0,
                            cur_poc,col_poc,ref_pocs[15:0],ref_long[0],t_en);
    wire [32:0] col1=temporal_candidate(2,col_br,col_ctr,no_backward,col_from_l0,
                            cur_poc,col_poc,ref_pocs[47:32],ref_long[2],t_en && eff_slice_b);

    // Exact POC matches precede scaled matches. Prefer the target list at
    // each location. HEVC sets isScaledFlagLX on A availability, even
    // when the only A motion is incompatible with the requested LT class.
    function automatic [63:0] predictor_pair;
        input [1:0] target;
        input [32:0] temporal;
        input [63:0] pocs;
        input [3:0] lt;
        input [15:0] poc;
        input [4:0] pred0,pred1;
        input [RIF_W*5-1:0] idx0,idx1;
        input [MV_W*5-1:0] x0,y0,x1,y1;
        integer k,i,list;
        reg [1:0] source,sa,sb;
        reg [15:0] goal;
        reg [31:0] a,b;
        reg va,vb,scaled_a,valid;
        reg signed [15:0] vx,vy;
        reg signed [16:0] td,tb;
        begin
            goal=pocs[16*target +: 16];
            a=0; b=0; va=0; vb=0; sa=target; sb=target;
            scaled_a=|(pred0[1:0] | pred1[1:0]);
            // A exact, A scaled, B exact, B scaled.
            for (k=0;k<20;k=k+1) begin
                case (k)
                    0,1,4,5: i=NBR_A0;
                    2,3,6,7: i=NBR_A1;
                    8,9,14,15: i=NBR_B0;
                    10,11,16,17: i=NBR_B1;
                    default: i=NBR_B2;
                endcase
                list=target[1] ^ k[0];
                source={list[0],(list ? idx1[i*RIF_W] : idx0[i*RIF_W])};
                valid=(list ? pred1[i] : pred0[i]) &&
                    ((k<4 || (k>=8 && k<14)) ? pocs[16*source +: 16]==goal : lt[source]==lt[target]);
                vx=list ? $signed(x1[i*MV_W +: MV_W]) : $signed(x0[i*MV_W +: MV_W]);
                vy=list ? $signed(y1[i*MV_W +: MV_W]) : $signed(y0[i*MV_W +: MV_W]);
                if (k==14 && !scaled_a && vb) begin a=b; sa=sb; va=1; vb=0; end
                if (valid && k<8 && !va) begin a={vx,vy}; va=1; sa=source; end
                if (valid && k>=8 && !vb && (k<14 || !scaled_a)) begin b={vx,vy}; vb=1; sb=source; end
            end
            // Only one of A or B needs a distance multiplier.
            td=$signed({1'b0,poc})-$signed({1'b0,pocs[(scaled_a ? sa : sb)*16 +: 16]});
            tb=$signed({1'b0,poc})-$signed({1'b0,goal});
            {vx,vy}=scaled_a ? a : b;
            if (!lt[target]) begin vx=scale_mv(vx,td,tb); vy=scale_mv(vy,td,tb); end
            if (scaled_a) a={vx,vy}; else b={vx,vy};
            if (va && vb && a==b) vb=0;
            if (!va && vb) begin a=b; va=1; vb=0; end
            if (!va) begin a=temporal[31:0]; b=0; end
            else if (!vb) b=temporal[31:0];
            predictor_pair={b,a};
        end
    endfunction
    wire [63:0] p0_pair=predictor_pair(0,col0,ref_pocs,ref_long,cur_poc,eff_pred_l0_in,eff_pred_l1_in,
        nbr_ref_flat,eff_ref_l1_flat,nbr_mv_x_flat,nbr_mv_y_flat,eff_mv_l1_x_flat,eff_mv_l1_y_flat);
    wire [63:0] p1_pair=predictor_pair(2,col1,ref_pocs,ref_long,cur_poc,eff_pred_l0_in,eff_pred_l1_in,
        nbr_ref_flat,eff_ref_l1_flat,nbr_mv_x_flat,nbr_mv_y_flat,eff_mv_l1_x_flat,eff_mv_l1_y_flat);

    wire multi=two_refs===1'b1;
    wire [32:0] alt_col0=temporal_candidate(1,col_br,col_ctr,no_backward,col_from_l0,
                            cur_poc,col_poc,ref_pocs[31:16],ref_long[1],t_en);
    wire [32:0] alt_col1=temporal_candidate(3,col_br,col_ctr,no_backward,col_from_l0,
                            cur_poc,col_poc,ref_pocs[63:48],ref_long[3],t_en && eff_slice_b);
    always @(posedge clk) if (valid_in) begin
        alt0<=predictor_pair(1,alt_col0,ref_pocs,ref_long,cur_poc,eff_pred_l0_in,eff_pred_l1_in,
            nbr_ref_flat,eff_ref_l1_flat,nbr_mv_x_flat,nbr_mv_y_flat,eff_mv_l1_x_flat,eff_mv_l1_y_flat);
        alt1<=predictor_pair(3,alt_col1,ref_pocs,ref_long,cur_poc,eff_pred_l0_in,eff_pred_l1_in,
            nbr_ref_flat,eff_ref_l1_flat,nbr_mv_x_flat,nbr_mv_y_flat,eff_mv_l1_x_flat,eff_mv_l1_y_flat);
    end

    // Stage 1A: Dual-List AMVP Derivation (L0 & L1)
    // Checks same list unscaled first, then opposite list unscaled when same_ref_poc
    // =========================================================================
    reg signed [MV_W-1:0] l0_c0_x, l0_c0_y, l0_c1_x, l0_c1_y;
    reg                   l0_c0_found, l0_c1_found;
    reg signed [MV_W-1:0] l1_c0_x, l1_c0_y, l1_c1_x, l1_c1_y;
    reg                   l1_c0_found, l1_c1_found;

    always @(*) begin : amvp_l0_derive
        l0_c0_x = {MV_W{1'b0}}; l0_c0_y = {MV_W{1'b0}}; l0_c0_found = 1'b0;
        if (has_l0[NBR_A0] && (ref0[NBR_A0] == target_ref_idx)) begin
            l0_c0_x = mvx0[NBR_A0]; l0_c0_y = mvy0[NBR_A0]; l0_c0_found = 1'b1;
        end else if (eff_same_poc && has_l1[NBR_A0] && (ref1[NBR_A0] == eff_tgt_ref1)) begin
            l0_c0_x = mvx1[NBR_A0]; l0_c0_y = mvy1[NBR_A0]; l0_c0_found = 1'b1;
        end else if (has_l0[NBR_A1] && (ref0[NBR_A1] == target_ref_idx)) begin
            l0_c0_x = mvx0[NBR_A1]; l0_c0_y = mvy0[NBR_A1]; l0_c0_found = 1'b1;
        end else if (eff_same_poc && has_l1[NBR_A1] && (ref1[NBR_A1] == eff_tgt_ref1)) begin
            l0_c0_x = mvx1[NBR_A1]; l0_c0_y = mvy1[NBR_A1]; l0_c0_found = 1'b1;
        end

        l0_c1_x = {MV_W{1'b0}}; l0_c1_y = {MV_W{1'b0}}; l0_c1_found = 1'b0;
        if (has_l0[NBR_B0] && (ref0[NBR_B0] == target_ref_idx)) begin
            l0_c1_x = mvx0[NBR_B0]; l0_c1_y = mvy0[NBR_B0]; l0_c1_found = 1'b1;
        end else if (eff_same_poc && has_l1[NBR_B0] && (ref1[NBR_B0] == eff_tgt_ref1)) begin
            l0_c1_x = mvx1[NBR_B0]; l0_c1_y = mvy1[NBR_B0]; l0_c1_found = 1'b1;
        end else if (has_l0[NBR_B1] && (ref0[NBR_B1] == target_ref_idx)) begin
            l0_c1_x = mvx0[NBR_B1]; l0_c1_y = mvy0[NBR_B1]; l0_c1_found = 1'b1;
        end else if (eff_same_poc && has_l1[NBR_B1] && (ref1[NBR_B1] == eff_tgt_ref1)) begin
            l0_c1_x = mvx1[NBR_B1]; l0_c1_y = mvy1[NBR_B1]; l0_c1_found = 1'b1;
        end else if (has_l0[NBR_B2] && (ref0[NBR_B2] == target_ref_idx)) begin
            l0_c1_x = mvx0[NBR_B2]; l0_c1_y = mvy0[NBR_B2]; l0_c1_found = 1'b1;
        end else if (eff_same_poc && has_l1[NBR_B2] && (ref1[NBR_B2] == eff_tgt_ref1)) begin
            l0_c1_x = mvx1[NBR_B2]; l0_c1_y = mvy1[NBR_B2]; l0_c1_found = 1'b1;
        end
    end

    always @(*) begin : amvp_l1_derive
        l1_c0_x = {MV_W{1'b0}}; l1_c0_y = {MV_W{1'b0}}; l1_c0_found = 1'b0;
        if (has_l1[NBR_A0] && (ref1[NBR_A0] == eff_tgt_ref1)) begin
            l1_c0_x = mvx1[NBR_A0]; l1_c0_y = mvy1[NBR_A0]; l1_c0_found = 1'b1;
        end else if (eff_same_poc && has_l0[NBR_A0] && (ref0[NBR_A0] == target_ref_idx)) begin
            l1_c0_x = mvx0[NBR_A0]; l1_c0_y = mvy0[NBR_A0]; l1_c0_found = 1'b1;
        end else if (has_l1[NBR_A1] && (ref1[NBR_A1] == eff_tgt_ref1)) begin
            l1_c0_x = mvx1[NBR_A1]; l1_c0_y = mvy1[NBR_A1]; l1_c0_found = 1'b1;
        end else if (eff_same_poc && has_l0[NBR_A1] && (ref0[NBR_A1] == target_ref_idx)) begin
            l1_c0_x = mvx0[NBR_A1]; l1_c0_y = mvy0[NBR_A1]; l1_c0_found = 1'b1;
        end

        l1_c1_x = {MV_W{1'b0}}; l1_c1_y = {MV_W{1'b0}}; l1_c1_found = 1'b0;
        if (has_l1[NBR_B0] && (ref1[NBR_B0] == eff_tgt_ref1)) begin
            l1_c1_x = mvx1[NBR_B0]; l1_c1_y = mvy1[NBR_B0]; l1_c1_found = 1'b1;
        end else if (eff_same_poc && has_l0[NBR_B0] && (ref0[NBR_B0] == target_ref_idx)) begin
            l1_c1_x = mvx0[NBR_B0]; l1_c1_y = mvy0[NBR_B0]; l1_c1_found = 1'b1;
        end else if (has_l1[NBR_B1] && (ref1[NBR_B1] == eff_tgt_ref1)) begin
            l1_c1_x = mvx1[NBR_B1]; l1_c1_y = mvy1[NBR_B1]; l1_c1_found = 1'b1;
        end else if (eff_same_poc && has_l0[NBR_B1] && (ref0[NBR_B1] == target_ref_idx)) begin
            l1_c1_x = mvx0[NBR_B1]; l1_c1_y = mvy0[NBR_B1]; l1_c1_found = 1'b1;
        end else if (has_l1[NBR_B2] && (ref1[NBR_B2] == eff_tgt_ref1)) begin
            l1_c1_x = mvx1[NBR_B2]; l1_c1_y = mvy1[NBR_B2]; l1_c1_found = 1'b1;
        end else if (eff_same_poc && has_l0[NBR_B2] && (ref0[NBR_B2] == target_ref_idx)) begin
            l1_c1_x = mvx0[NBR_B2]; l1_c1_y = mvy0[NBR_B2]; l1_c1_found = 1'b1;
        end
    end

    wire l0_dup = l0_c0_found && l0_c1_found && (l0_c0_x == l0_c1_x) && (l0_c0_y == l0_c1_y);
    wire l1_dup = l1_c0_found && l1_c1_found && (l1_c0_x == l1_c1_x) && (l1_c0_y == l1_c1_y);

    reg signed [MV_W-1:0] amvp_l0_out0_x, amvp_l0_out0_y, amvp_l0_out1_x, amvp_l0_out1_y;
    reg signed [MV_W-1:0] amvp_l1_out0_x, amvp_l1_out0_y, amvp_l1_out1_x, amvp_l1_out1_y;

    always @(*) begin
        amvp_l0_out0_x = {MV_W{1'b0}}; amvp_l0_out0_y = {MV_W{1'b0}};
        amvp_l0_out1_x = {MV_W{1'b0}}; amvp_l0_out1_y = {MV_W{1'b0}};
        if (l0_c0_found) begin
            amvp_l0_out0_x = l0_c0_x; amvp_l0_out0_y = l0_c0_y;
            if (l0_c1_found && !l0_dup) begin
                amvp_l0_out1_x = l0_c1_x; amvp_l0_out1_y = l0_c1_y;
            end
        end else if (l0_c1_found) begin
            amvp_l0_out0_x = l0_c1_x; amvp_l0_out0_y = l0_c1_y;
        end

        amvp_l1_out0_x = {MV_W{1'b0}}; amvp_l1_out0_y = {MV_W{1'b0}};
        amvp_l1_out1_x = {MV_W{1'b0}}; amvp_l1_out1_y = {MV_W{1'b0}};
        if (l1_c0_found) begin
            amvp_l1_out0_x = l1_c0_x; amvp_l1_out0_y = l1_c0_y;
            if (l1_c1_found && !l1_dup) begin
                amvp_l1_out1_x = l1_c1_x; amvp_l1_out1_y = l1_c1_y;
            end
        end else if (l1_c1_found) begin
            amvp_l1_out0_x = l1_c1_x; amvp_l1_out0_y = l1_c1_y;
        end
        if (t_en || multi) begin
            amvp_l0_out0_x=p0_pair[31:16]; amvp_l0_out0_y=p0_pair[15:0];
            amvp_l0_out1_x=p0_pair[63:48]; amvp_l0_out1_y=p0_pair[47:32];
            amvp_l1_out0_x=p1_pair[31:16]; amvp_l1_out0_y=p1_pair[15:0];
            amvp_l1_out1_x=p1_pair[63:48]; amvp_l1_out1_y=p1_pair[47:32];
        end
    end

    // =========================================================================
    // Stage 1B: Spatial Merge List Derivation (A1, B1, B0, A0, B2)
    // =========================================================================
    wire avl_A1 = has_l0[NBR_A1] || has_l1[NBR_A1];
    wire avl_B1 = has_l0[NBR_B1] || has_l1[NBR_B1];
    wire avl_B0 = has_l0[NBR_B0] || has_l1[NBR_B0];
    wire avl_A0 = has_l0[NBR_A0] || has_l1[NBR_A0];
    wire avl_B2 = has_l0[NBR_B2] || has_l1[NBR_B2];
    wire avl_A1_mrg = avl_A1 && !eff_mask_a1;
    wire avl_B1_mrg = avl_B1 && !eff_mask_b1;

    wire eq_B1_A1 = equal_motion_fn(
        has_l0[NBR_B1], has_l1[NBR_B1], mvx0[NBR_B1], mvy0[NBR_B1], mvx1[NBR_B1], mvy1[NBR_B1], ref0[NBR_B1], ref1[NBR_B1],
        has_l0[NBR_A1], has_l1[NBR_A1], mvx0[NBR_A1], mvy0[NBR_A1], mvx1[NBR_A1], mvy1[NBR_A1], ref0[NBR_A1], ref1[NBR_A1]
    );
    wire eq_B0_B1 = equal_motion_fn(
        has_l0[NBR_B0], has_l1[NBR_B0], mvx0[NBR_B0], mvy0[NBR_B0], mvx1[NBR_B0], mvy1[NBR_B0], ref0[NBR_B0], ref1[NBR_B0],
        has_l0[NBR_B1], has_l1[NBR_B1], mvx0[NBR_B1], mvy0[NBR_B1], mvx1[NBR_B1], mvy1[NBR_B1], ref0[NBR_B1], ref1[NBR_B1]
    );
    wire eq_A0_A1 = equal_motion_fn(
        has_l0[NBR_A0], has_l1[NBR_A0], mvx0[NBR_A0], mvy0[NBR_A0], mvx1[NBR_A0], mvy1[NBR_A0], ref0[NBR_A0], ref1[NBR_A0],
        has_l0[NBR_A1], has_l1[NBR_A1], mvx0[NBR_A1], mvy0[NBR_A1], mvx1[NBR_A1], mvy1[NBR_A1], ref0[NBR_A1], ref1[NBR_A1]
    );
    wire eq_B2_A1 = equal_motion_fn(
        has_l0[NBR_B2], has_l1[NBR_B2], mvx0[NBR_B2], mvy0[NBR_B2], mvx1[NBR_B2], mvy1[NBR_B2], ref0[NBR_B2], ref1[NBR_B2],
        has_l0[NBR_A1], has_l1[NBR_A1], mvx0[NBR_A1], mvy0[NBR_A1], mvx1[NBR_A1], mvy1[NBR_A1], ref0[NBR_A1], ref1[NBR_A1]
    );
    wire eq_B2_B1 = equal_motion_fn(
        has_l0[NBR_B2], has_l1[NBR_B2], mvx0[NBR_B2], mvy0[NBR_B2], mvx1[NBR_B2], mvy1[NBR_B2], ref0[NBR_B2], ref1[NBR_B2],
        has_l0[NBR_B1], has_l1[NBR_B1], mvx0[NBR_B1], mvy0[NBR_B1], mvx1[NBR_B1], mvy1[NBR_B1], ref0[NBR_B1], ref1[NBR_B1]
    );

    wire add_A1 = avl_A1_mrg;
    wire add_B1 = avl_B1_mrg && !(avl_A1_mrg && eq_B1_A1);
    wire add_B0 = avl_B0     && !(avl_B1_mrg && eq_B0_B1);
    wire add_A0 = avl_A0     && !(avl_A1_mrg && eq_A0_A1);
    wire add_B2 = avl_B2     && !(avl_A1_mrg && eq_B2_A1) && !(avl_B1_mrg && eq_B2_B1);

    reg signed [MV_W-1:0]  mc0_x [0:N_MERGE-1];
    reg signed [MV_W-1:0]  mc0_y [0:N_MERGE-1];
    reg [RIF_W-1:0]        mc0_r [0:N_MERGE-1];
    reg signed [MV_W-1:0]  mc1_x [0:N_MERGE-1];
    reg signed [MV_W-1:0]  mc1_y [0:N_MERGE-1];
    reg [RIF_W-1:0]        mc1_r [0:N_MERGE-1];
    reg signed [MV_W-1:0]  mc_lx [0:N_MERGE-1];
    reg signed [MV_W-1:0]  mc_ly [0:N_MERGE-1];
    reg [RIF_W-1:0]        mc_lr [0:N_MERGE-1];
    reg [N_MERGE-1:0]      mc_hl0, mc_hl1, mc_v;
    reg [2:0]              mc_cnt;

    wire signed [MV_W-1:0] leg_x [0:N_NBR-1];
    wire signed [MV_W-1:0] leg_y [0:N_NBR-1];
    wire [RIF_W-1:0]       leg_r [0:N_NBR-1];
    generate
        for (gn = 0; gn < N_NBR; gn = gn + 1) begin : gen_leg_sel
            assign leg_x[gn] = (has_l0[gn] || !has_l1[gn]) ? mvx0[gn] : mvx1[gn];
            assign leg_y[gn] = (has_l0[gn] || !has_l1[gn]) ? mvy0[gn] : mvy1[gn];
            assign leg_r[gn] = (has_l0[gn] || !has_l1[gn]) ? ref0[gn] : ref1[gn];
        end
    endgenerate

    always @(*) begin : merge_stage1_derive
        integer i;
        mc_cnt = 3'd0;
        mc_v   = {N_MERGE{1'b0}};
        mc_hl0 = {N_MERGE{1'b0}};
        mc_hl1 = {N_MERGE{1'b0}};
        for (i = 0; i < N_MERGE; i = i + 1) begin
            mc0_x[i] = {MV_W{1'b0}}; mc0_y[i] = {MV_W{1'b0}}; mc0_r[i] = {RIF_W{1'b0}};
            mc1_x[i] = {MV_W{1'b0}}; mc1_y[i] = {MV_W{1'b0}}; mc1_r[i] = {RIF_W{1'b0}};
            mc_lx[i] = {MV_W{1'b0}}; mc_ly[i] = {MV_W{1'b0}}; mc_lr[i] = {RIF_W{1'b0}};
        end

        if (add_A1) begin
            mc0_x[0] = mvx0[NBR_A1]; mc0_y[0] = mvy0[NBR_A1]; mc0_r[0] = ref0[NBR_A1];
            mc1_x[0] = mvx1[NBR_A1]; mc1_y[0] = mvy1[NBR_A1]; mc1_r[0] = ref1[NBR_A1];
            mc_lx[0] = leg_x[NBR_A1]; mc_ly[0] = leg_y[NBR_A1]; mc_lr[0] = leg_r[NBR_A1];
            mc_hl0[0] = has_l0[NBR_A1]; mc_hl1[0] = has_l1[NBR_A1]; mc_v[0] = 1'b1;
            mc_cnt = mc_cnt + 3'd1;
        end
        if (add_B1 && mc_cnt < N_MERGE) begin
            mc0_x[mc_cnt] = mvx0[NBR_B1]; mc0_y[mc_cnt] = mvy0[NBR_B1]; mc0_r[mc_cnt] = ref0[NBR_B1];
            mc1_x[mc_cnt] = mvx1[NBR_B1]; mc1_y[mc_cnt] = mvy1[NBR_B1]; mc1_r[mc_cnt] = ref1[NBR_B1];
            mc_lx[mc_cnt] = leg_x[NBR_B1]; mc_ly[mc_cnt] = leg_y[NBR_B1]; mc_lr[mc_cnt] = leg_r[NBR_B1];
            mc_hl0[mc_cnt] = has_l0[NBR_B1]; mc_hl1[mc_cnt] = has_l1[NBR_B1]; mc_v[mc_cnt] = 1'b1;
            mc_cnt = mc_cnt + 3'd1;
        end
        if (add_B0 && mc_cnt < N_MERGE) begin
            mc0_x[mc_cnt] = mvx0[NBR_B0]; mc0_y[mc_cnt] = mvy0[NBR_B0]; mc0_r[mc_cnt] = ref0[NBR_B0];
            mc1_x[mc_cnt] = mvx1[NBR_B0]; mc1_y[mc_cnt] = mvy1[NBR_B0]; mc1_r[mc_cnt] = ref1[NBR_B0];
            mc_lx[mc_cnt] = leg_x[NBR_B0]; mc_ly[mc_cnt] = leg_y[NBR_B0]; mc_lr[mc_cnt] = leg_r[NBR_B0];
            mc_hl0[mc_cnt] = has_l0[NBR_B0]; mc_hl1[mc_cnt] = has_l1[NBR_B0]; mc_v[mc_cnt] = 1'b1;
            mc_cnt = mc_cnt + 3'd1;
        end
        if (add_A0 && mc_cnt < N_MERGE) begin
            mc0_x[mc_cnt] = mvx0[NBR_A0]; mc0_y[mc_cnt] = mvy0[NBR_A0]; mc0_r[mc_cnt] = ref0[NBR_A0];
            mc1_x[mc_cnt] = mvx1[NBR_A0]; mc1_y[mc_cnt] = mvy1[NBR_A0]; mc1_r[mc_cnt] = ref1[NBR_A0];
            mc_lx[mc_cnt] = leg_x[NBR_A0]; mc_ly[mc_cnt] = leg_y[NBR_A0]; mc_lr[mc_cnt] = leg_r[NBR_A0];
            mc_hl0[mc_cnt] = has_l0[NBR_A0]; mc_hl1[mc_cnt] = has_l1[NBR_A0]; mc_v[mc_cnt] = 1'b1;
            mc_cnt = mc_cnt + 3'd1;
        end
        if (add_B2 && mc_cnt < 4) begin
            mc0_x[mc_cnt] = mvx0[NBR_B2]; mc0_y[mc_cnt] = mvy0[NBR_B2]; mc0_r[mc_cnt] = ref0[NBR_B2];
            mc1_x[mc_cnt] = mvx1[NBR_B2]; mc1_y[mc_cnt] = mvy1[NBR_B2]; mc1_r[mc_cnt] = ref1[NBR_B2];
            mc_lx[mc_cnt] = leg_x[NBR_B2]; mc_ly[mc_cnt] = leg_y[NBR_B2]; mc_lr[mc_cnt] = leg_r[NBR_B2];
            mc_hl0[mc_cnt] = has_l0[NBR_B2]; mc_hl1[mc_cnt] = has_l1[NBR_B2]; mc_v[mc_cnt] = 1'b1;
            mc_cnt = mc_cnt + 3'd1;
        end
        if ((col0[32] || col1[32]) && mc_cnt<N_MERGE) begin
            mc0_x[mc_cnt]=col0[31:16]; mc0_y[mc_cnt]=col0[15:0];
            mc1_x[mc_cnt]=col1[31:16]; mc1_y[mc_cnt]=col1[15:0];
            mc_hl0[mc_cnt]=col0[32]; mc_hl1[mc_cnt]=col1[32];
            mc_lx[mc_cnt]=col0[32] ? col0[31:16] : col1[31:16];
            mc_ly[mc_cnt]=col0[32] ? col0[15:0] : col1[15:0];
            mc_v[mc_cnt]=1'b1; mc_cnt=mc_cnt+1'b1;
        end
    end

    // =========================================================================
    // Stage 1 Pipeline Registers (1-cycle valid_out + Stage 2 inputs)
    // =========================================================================
    reg signed [MV_W-1:0]  s1_mv0_x [0:N_MERGE-1];
    reg signed [MV_W-1:0]  s1_mv0_y [0:N_MERGE-1];
    reg [RIF_W-1:0]        s1_ref0  [0:N_MERGE-1];
    reg signed [MV_W-1:0]  s1_mv1_x [0:N_MERGE-1];
    reg signed [MV_W-1:0]  s1_mv1_y [0:N_MERGE-1];
    reg [RIF_W-1:0]        s1_ref1  [0:N_MERGE-1];
    reg [N_MERGE-1:0]      s1_v, s1_hl0, s1_hl1;
    reg [2:0]              s1_cnt;
    reg                    s1_slice_b, s1_same_poc, s1_bipred_res;

    always @(posedge clk or negedge rst_n) begin : stage1_reg
        integer i;
        if (!rst_n) begin
            valid_out         <= 1'b0;
            amvp_mv_x_flat    <= {(MV_W*2){1'b0}};
            amvp_mv_y_flat    <= {(MV_W*2){1'b0}};
            amvp_mv_l1_x_flat <= {(MV_W*2){1'b0}};
            amvp_mv_l1_y_flat <= {(MV_W*2){1'b0}};
            merge_valid       <= {N_MERGE{1'b0}};
            merge_mv_x_flat   <= {(MV_W*N_MERGE){1'b0}};
            merge_mv_y_flat   <= {(MV_W*N_MERGE){1'b0}};
            merge_ref_flat    <= {(RIF_W*N_MERGE){1'b0}};
            s1_v              <= {N_MERGE{1'b0}};
            s1_hl0            <= {N_MERGE{1'b0}};
            s1_hl1            <= {N_MERGE{1'b0}};
            s1_cnt            <= 3'd0;
            s1_slice_b        <= 1'b0;
            s1_same_poc       <= 1'b0;
            s1_bipred_res     <= 1'b0;
            for (i = 0; i < N_MERGE; i = i + 1) begin
                s1_mv0_x[i] <= {MV_W{1'b0}}; s1_mv0_y[i] <= {MV_W{1'b0}}; s1_ref0[i] <= {RIF_W{1'b0}};
                s1_mv1_x[i] <= {MV_W{1'b0}}; s1_mv1_y[i] <= {MV_W{1'b0}}; s1_ref1[i] <= {RIF_W{1'b0}};
            end
        end else begin
            valid_out <= valid_in;
            if (valid_in) begin
                amvp_mv_x_flat   [MV_W*0 +: MV_W] <= amvp_l0_out0_x;
                amvp_mv_x_flat   [MV_W*1 +: MV_W] <= amvp_l0_out1_x;
                amvp_mv_y_flat   [MV_W*0 +: MV_W] <= amvp_l0_out0_y;
                amvp_mv_y_flat   [MV_W*1 +: MV_W] <= amvp_l0_out1_y;

                amvp_mv_l1_x_flat[MV_W*0 +: MV_W] <= amvp_l1_out0_x;
                amvp_mv_l1_x_flat[MV_W*1 +: MV_W] <= amvp_l1_out1_x;
                amvp_mv_l1_y_flat[MV_W*0 +: MV_W] <= amvp_l1_out0_y;
                amvp_mv_l1_y_flat[MV_W*1 +: MV_W] <= amvp_l1_out1_y;

                merge_valid <= mc_v;
                for (i = 0; i < N_MERGE; i = i + 1) begin
                    // Legacy Stage-1 bus carries L0 MV (or L1 MV when candidate is L1-only)
                    merge_mv_x_flat[MV_W*i +: MV_W]  <= mc_lx[i];
                    merge_mv_y_flat[MV_W*i +: MV_W]  <= mc_ly[i];
                    merge_ref_flat [RIF_W*i +: RIF_W]<= mc_lr[i];

                    s1_mv0_x[i] <= mc0_x[i]; s1_mv0_y[i] <= mc0_y[i]; s1_ref0[i] <= mc0_r[i];
                    s1_mv1_x[i] <= mc1_x[i]; s1_mv1_y[i] <= mc1_y[i]; s1_ref1[i] <= mc1_r[i];
                end
                s1_v        <= mc_v;
                s1_hl0      <= mc_hl0;
                s1_hl1      <= mc_hl1;
                s1_cnt      <= mc_cnt;
                s1_slice_b    <= eff_slice_b;
                s1_same_poc   <= eff_same_poc;
                s1_bipred_res <= eff_bipred_res;
            end
        end
    end

    // =========================================================================
    // Stage 2: Combined Bi-Pred Merge (Clause 8.5.3.2.3) + Zero Pad (8.5.3.2.4)
    // Priority pair scan across 12 (uiPriorityList0, uiPriorityList1) pairs
    // =========================================================================
    function automatic [1:0] comb_p0;
        input integer k;
        begin
            case (k)
                0: comb_p0 = 2'd0;  1: comb_p0 = 2'd1;
                2: comb_p0 = 2'd0;  3: comb_p0 = 2'd2;
                4: comb_p0 = 2'd1;  5: comb_p0 = 2'd2;
                6: comb_p0 = 2'd0;  7: comb_p0 = 2'd3;
                8: comb_p0 = 2'd1;  9: comb_p0 = 2'd3;
                10: comb_p0 = 2'd2; default: comb_p0 = 2'd3;
            endcase
        end
    endfunction

    function automatic [1:0] comb_p1;
        input integer k;
        begin
            case (k)
                0: comb_p1 = 2'd1;  1: comb_p1 = 2'd0;
                2: comb_p1 = 2'd2;  3: comb_p1 = 2'd0;
                4: comb_p1 = 2'd2;  5: comb_p1 = 2'd1;
                6: comb_p1 = 2'd3;  7: comb_p1 = 2'd0;
                8: comb_p1 = 2'd3;  9: comb_p1 = 2'd1;
                10: comb_p1 = 2'd3; default: comb_p1 = 2'd2;
            endcase
        end
    endfunction

    reg signed [MV_W-1:0] s2_mv0_x [0:N_MERGE-1];
    reg signed [MV_W-1:0] s2_mv0_y [0:N_MERGE-1];
    reg [RIF_W-1:0]       s2_ref0  [0:N_MERGE-1];
    reg signed [MV_W-1:0] s2_mv1_x [0:N_MERGE-1];
    reg signed [MV_W-1:0] s2_mv1_y [0:N_MERGE-1];
    reg [RIF_W-1:0]       s2_ref1  [0:N_MERGE-1];
    reg [1:0]             s2_dir   [0:N_MERGE-1];
    reg [N_MERGE-1:0]     s2_v;

    reg [11:0]            pair_ok_raw;
    reg [3:0]             pair_rank    [0:11];
    reg                   comb_valid   [0:2];
    reg [1:0]             comb_p0_idx  [0:2];
    reg [1:0]             comb_p1_idx  [0:2];
    reg [2:0]             comb_cnt;
    reg [2:0]             final_cnt;

    always @(*) begin : merge_stage2_comb
        integer i, k, r;
        reg [1:0] p0, p1;
        reg       pair_same_motion;
        reg [3:0] rank_sum;
        reg [2:0] slot_off3;
        reg [1:0] sel_p0, sel_p1;

        // Evaluate all 12 combined bi-pred pairs in parallel (independent of c_cnt)
        pair_ok_raw = 12'd0;
        if (s1_slice_b && (s1_cnt >= 3'd2)) begin
            for (k = 0; k < 12; k = k + 1) begin
                p0 = comb_p0(k);
                p1 = comb_p1(k);
                pair_same_motion = (multi ?
                    (ref_pocs[16*s1_ref0[p0][0] +: 16]==ref_pocs[32+16*s1_ref1[p1][0] +: 16]) :
                    (s1_same_poc && s1_ref0[p0]==s1_ref1[p1])) &&
                                   (s1_mv0_x[p0] == s1_mv1_x[p1]) &&
                                   (s1_mv0_y[p0] == s1_mv1_y[p1]);
                pair_ok_raw[k] = s1_v[p0] && s1_v[p1] && s1_hl0[p0] && s1_hl1[p1] && !pair_same_motion;
            end
        end

        // Prefix popcount rank per pair
        for (k = 0; k < 12; k = k + 1) begin
            rank_sum = 4'd0;
            for (i = 0; i < 12; i = i + 1) begin
                if (i < k) rank_sum = rank_sum + {3'd0, pair_ok_raw[i]};
            end
            pair_rank[k] = rank_sum;
        end

        // Select up to 3 combined bi-pred candidates (ranks 0..2; since s1_cnt >= 2 & N_MERGE == 5)
        for (r = 0; r < 3; r = r + 1) begin
            comb_valid[r]  = 1'b0;
            comb_p0_idx[r] = 2'd0;
            comb_p1_idx[r] = 2'd0;
            for (k = 0; k < 12; k = k + 1) begin
                if (pair_ok_raw[k] && (pair_rank[k] == r)) begin
                    comb_valid[r]  = 1'b1;
                    comb_p0_idx[r] = comb_p0(k);
                    comb_p1_idx[r] = comb_p1(k);
                end
            end
        end

        comb_cnt  = {2'd0, comb_valid[0]} + {2'd0, comb_valid[1]} + {2'd0, comb_valid[2]};
        final_cnt = (({1'b0, s1_cnt} + {1'b0, comb_cnt}) > N_MERGE) ? N_MERGE[2:0] : (s1_cnt + comb_cnt);

        // Assign each Stage-2 output slot in parallel (Clause 8.5.3.2.3 + 8.5.3.2.4 Zero-MV pad)
        s2_v = {N_MERGE{1'b0}};
        for (i = 0; i < N_MERGE; i = i + 1) begin
            if (i < s1_cnt) begin
                s2_mv0_x[i] = s1_mv0_x[i]; s2_mv0_y[i] = s1_mv0_y[i]; s2_ref0[i] = s1_ref0[i];
                s2_mv1_x[i] = s1_mv1_x[i]; s2_mv1_y[i] = s1_mv1_y[i]; s2_ref1[i] = s1_ref1[i];
                s2_v[i]     = s1_v[i];
                if (s1_hl0[i] && s1_hl1[i]) s2_dir[i] = 2'd2;
                else if (s1_hl1[i])         s2_dir[i] = 2'd1;
                else                        s2_dir[i] = 2'd0;
            end else if (i < final_cnt) begin
                slot_off3 = i[2:0] - s1_cnt;
                sel_p0 = (slot_off3 == 3'd0) ? comb_p0_idx[0] :
                         (slot_off3 == 3'd1) ? comb_p0_idx[1] : comb_p0_idx[2];
                sel_p1 = (slot_off3 == 3'd0) ? comb_p1_idx[0] :
                         (slot_off3 == 3'd1) ? comb_p1_idx[1] : comb_p1_idx[2];
                s2_mv0_x[i] = s1_mv0_x[sel_p0];
                s2_mv0_y[i] = s1_mv0_y[sel_p0];
                s2_ref0[i]  = s1_ref0[sel_p0];
                s2_mv1_x[i] = s1_mv1_x[sel_p1];
                s2_mv1_y[i] = s1_mv1_y[sel_p1];
                s2_ref1[i]  = s1_ref1[sel_p1];
                s2_dir[i]   = 2'd2;
                s2_v[i]     = 1'b1;
            end else begin
                s2_mv0_x[i] = {MV_W{1'b0}}; s2_mv0_y[i] = {MV_W{1'b0}}; s2_ref0[i] = {RIF_W{1'b0}};
                s2_mv1_x[i] = {MV_W{1'b0}}; s2_mv1_y[i] = {MV_W{1'b0}}; s2_ref1[i] = {RIF_W{1'b0}};
                s2_dir[i]   = s1_slice_b ? 2'd2 : 2'd0;
                // zeroIdx increments only through numRefIdx-1, then stays at 0.
                if (multi && i == final_cnt+1) begin
                    s2_ref0[i]=1;
                    s2_ref1[i]=s1_slice_b ? 1 : 0;
                end
                s2_v[i]=(i==final_cnt) || multi;
            end
            // Clause 8.5.3.2 isBipredRestriction: demote bi-pred candidates on 8x4/4x8 to Pred_L0
            if (s1_bipred_res && (s2_dir[i] == 2'd2)) begin
                s2_dir[i]   = 2'd0;
                s2_mv1_x[i] = {MV_W{1'b0}};
                s2_mv1_y[i] = {MV_W{1'b0}};
                s2_ref1[i]  = {RIF_W{1'b0}};
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin : stage2_reg
        integer i;
        if (!rst_n) begin
            merge_valid_out       <= 1'b0;
            merge_valid_s2        <= {N_MERGE{1'b0}};
            merge_dir_s2_flat     <= {(2*N_MERGE){1'b0}};
            merge_mv_l0_x_s2_flat <= {(MV_W*N_MERGE){1'b0}};
            merge_mv_l0_y_s2_flat <= {(MV_W*N_MERGE){1'b0}};
            merge_mv_l1_x_s2_flat <= {(MV_W*N_MERGE){1'b0}};
            merge_mv_l1_y_s2_flat <= {(MV_W*N_MERGE){1'b0}};
            merge_ref_l0_s2_flat  <= {(RIF_W*N_MERGE){1'b0}};
            merge_ref_l1_s2_flat  <= {(RIF_W*N_MERGE){1'b0}};
        end else begin
            merge_valid_out <= valid_out;
            if (valid_out) begin
                merge_valid_s2 <= s2_v;
                for (i = 0; i < N_MERGE; i = i + 1) begin
                    merge_dir_s2_flat    [2*i +: 2]      <= s2_dir[i];
                    merge_mv_l0_x_s2_flat[MV_W*i +: MV_W]<= s2_mv0_x[i];
                    merge_mv_l0_y_s2_flat[MV_W*i +: MV_W]<= s2_mv0_y[i];
                    merge_mv_l1_x_s2_flat[MV_W*i +: MV_W]<= s2_mv1_x[i];
                    merge_mv_l1_y_s2_flat[MV_W*i +: MV_W]<= s2_mv1_y[i];
                    merge_ref_l0_s2_flat [RIF_W*i +: RIF_W] <= s2_ref0[i];
                    merge_ref_l1_s2_flat [RIF_W*i +: RIF_W] <= s2_ref1[i];
                end
            end
        end
    end

endmodule
