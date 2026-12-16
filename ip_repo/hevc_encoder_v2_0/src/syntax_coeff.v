//=============================================================================
// syntax_coeff.v
// Transform Coefficient CABAC Syntax Encoder (4x4, 8x8, 16x16, 32x32)
// Full HEVC RQT Multi-Sub-Block Scanning Engine
//
// Compliant with HM TDecSbac / TEncSbac:
//   1. Last Significant XY (Prefix/Suffix for X and Y)
//   2. Multi-Sub-Block Loop (CG scan from last_cg down to 0)
//   3. coded_sub_block_flag (sig_coeff_group_flag)
//   4. sig_coeff_flag (reverse diagonal scan within CG)
//   5. coeff_abs_level_greater1_flag (up to 8 per CG)
//   6. coeff_abs_level_greater2_flag (at most 1 per CG)
//   7. coeff_sign_flag (EP bypass for each non-zero coeff)
//   8. coeff_abs_level_remaining (EP bypass Exp-Golomb / Rice)
//=============================================================================

`include "parameter_pkg.vh"

module syntax_coeff #(
    parameter CTX_ID_W = 8,
    parameter COEFF_W  = 16,
    parameter MAX_RICE = 4
)(
    input  wire                          clk,
    input  wire                          rst_n,

    // ── Encoding request ────────────────────────────────────────────────────
    input  wire                          coeff_valid,  // start encoding this TU
    input  wire                          cu_valid,     // start of CU (resets tu_idx)
    input  wire [1:0]                    cu_depth,     // CU depth (0=64x64, 1=32x32, 2=16x16, 3=8x8)
    output reg                           coeff_done,   // all bins sent

    // ── TU parameters ───────────────────────────────────────────────────────
    input  wire [1:0]                    comp_id,      // 0=luma, 1=Cb, 2=Cr
    input  wire                          is_intra,     // intra: affects ctx selection
    input  wire                          is_merge,     // 1=merge mode (no rqt_root_cbf coded)
    input  wire [2:0]                    tu_size_log2, // 2=4x4, 3=8x8, 4=16x16, 5=32x32
    input  wire                          tu_cbf,       // 1 if TU contains non-zero coeffs
    input  wire [9:0]                    last_sig_pos, // scan index of last non-zero coeff
    input  wire [1:0]                    scan_mode,
    input  wire                          tu_cg_mask_en,
    input  wire [63:0]                   tu_cg_nonzero_mask,

    // ── Residual coding controls (X/Z-safe: default 0 preserves legacy TBs) ──────
    input  wire                          real_cbf_en,
    input  wire                          cu_cbf_cb,
    input  wire                          cu_cbf_cr,
    input wire rqt_dual_chroma,
    input wire cu_cbf_cb_bottom, cu_cbf_cr_bottom,
    input  wire                          sdh_en,
    input  wire                          ts_en,
    input  wire                          tu_ts_flag,
    input  wire                          rdpcm_enabled, tq_bypass,
    input  wire                          ccp_present,
    input  wire [3:0]                    ccp_alpha,
    input  wire [1:0]                    rdpcm_mode, // 0 off, 1 horizontal, 2 vertical
    input  wire                          dqp_en,
    input  wire                          cu_code_dqp,
    input  wire signed [6:0]             cu_dqp_val,

    // ── RQT extensions (X/Z-safe: default 0 preserves legacy TBs) ──
    input  wire                          rqt_mode_en,
    input  wire                          rqt_emit_root_only,
    input  wire                          rqt_header_only,
    input  wire [1:0]                    rqt_tr_depth,
    input  wire                          rqt_emit_split,
    input  wire                          rqt_split_val,
    input  wire                          rqt_emit_cbf_cb,
    input  wire                          rqt_emit_cbf_cr,
    input  wire                          rqt_infer_cbf_luma,
    input  wire                          rqt_valid_cbf,

    // ── SRAM Read Port to coeff_buffer ──────────────────────────────────────
    output reg                           coeff_rd_en,
    output reg  [11:0]                   coeff_rd_addr,
    input  wire signed [COEFF_W-1:0]     coeff_rd_data,

    // ── Bin output → bin_encoder ─────────────────────────────────────────────
    output reg                           bin_valid,
    output reg                           bin_value,
    output reg  [CTX_ID_W-1:0]          bin_ctx_id,
    output reg                           bin_is_ep,
    input  wire                          bin_rdy
);

    wire [1:0] eff_scan_mode = (scan_mode === 2'd1) ? 2'd1 : (scan_mode === 2'd2) ? 2'd2 : 2'd0;

    // =========================================================================
    // Diagonal scan LUTs
    // =========================================================================
    function automatic [1:0] diag_4_row;
        input [3:0] pos;
        reg [1:0] lut [0:15];
        begin
            lut[ 0]=2'd0; lut[ 1]=2'd1; lut[ 2]=2'd0; lut[ 3]=2'd2;
            lut[ 4]=2'd1; lut[ 5]=2'd0; lut[ 6]=2'd3; lut[ 7]=2'd2;
            lut[ 8]=2'd1; lut[ 9]=2'd0; lut[10]=2'd3; lut[11]=2'd2;
            lut[12]=2'd1; lut[13]=2'd3; lut[14]=2'd2; lut[15]=2'd3;
            diag_4_row = lut[pos];
        end
    endfunction

    function automatic [1:0] diag_4_col;
        input [3:0] pos;
        reg [1:0] lut [0:15];
        begin
            lut[ 0]=2'd0; lut[ 1]=2'd0; lut[ 2]=2'd1; lut[ 3]=2'd0;
            lut[ 4]=2'd1; lut[ 5]=2'd2; lut[ 6]=2'd0; lut[ 7]=2'd1;
            lut[ 8]=2'd2; lut[ 9]=2'd3; lut[10]=2'd1; lut[11]=2'd2;
            lut[12]=2'd3; lut[13]=2'd2; lut[14]=2'd3; lut[15]=2'd3;
            diag_4_col = lut[pos];
        end
    endfunction

    function automatic [3:0] diag_8_row;
        input [5:0] pos;
        reg [3:0] lut [0:63];
        begin
            lut[ 0]=4'd0; lut[ 1]=4'd1; lut[ 2]=4'd0; lut[ 3]=4'd2;
            lut[ 4]=4'd1; lut[ 5]=4'd0; lut[ 6]=4'd3; lut[ 7]=4'd2;
            lut[ 8]=4'd1; lut[ 9]=4'd0; lut[10]=4'd4; lut[11]=4'd3;
            lut[12]=4'd2; lut[13]=4'd1; lut[14]=4'd0; lut[15]=4'd5;
            lut[16]=4'd4; lut[17]=4'd3; lut[18]=4'd2; lut[19]=4'd1;
            lut[20]=4'd0; lut[21]=4'd6; lut[22]=4'd5; lut[23]=4'd4;
            lut[24]=4'd3; lut[25]=4'd2; lut[26]=4'd1; lut[27]=4'd0;
            lut[28]=4'd7; lut[29]=4'd6; lut[30]=4'd5; lut[31]=4'd4;
            lut[32]=4'd3; lut[33]=4'd2; lut[34]=4'd1; lut[35]=4'd0;
            lut[36]=4'd7; lut[37]=4'd6; lut[38]=4'd5; lut[39]=4'd4;
            lut[40]=4'd3; lut[41]=4'd2; lut[42]=4'd1; lut[43]=4'd7;
            lut[44]=4'd6; lut[45]=4'd5; lut[46]=4'd4; lut[47]=4'd3;
            lut[48]=4'd2; lut[49]=4'd7; lut[50]=4'd6; lut[51]=4'd5;
            lut[52]=4'd4; lut[53]=4'd3; lut[54]=4'd7; lut[55]=4'd6;
            lut[56]=4'd5; lut[57]=4'd4; lut[58]=4'd7; lut[59]=4'd6;
            lut[60]=4'd5; lut[61]=4'd7; lut[62]=4'd6; lut[63]=4'd7;
            diag_8_row = lut[pos];
        end
    endfunction

    function automatic [3:0] diag_8_col;
        input [5:0] pos;
        reg [3:0] lut [0:63];
        begin
            lut[ 0]=4'd0; lut[ 1]=4'd0; lut[ 2]=4'd1; lut[ 3]=4'd0;
            lut[ 4]=4'd1; lut[ 5]=4'd2; lut[ 6]=4'd0; lut[ 7]=4'd1;
            lut[ 8]=4'd2; lut[ 9]=4'd3; lut[10]=4'd0; lut[11]=4'd1;
            lut[12]=4'd2; lut[13]=4'd3; lut[14]=4'd4; lut[15]=4'd0;
            lut[16]=4'd1; lut[17]=4'd2; lut[18]=4'd3; lut[19]=4'd4;
            lut[20]=4'd5; lut[21]=4'd0; lut[22]=4'd1; lut[23]=4'd2;
            lut[24]=4'd3; lut[25]=4'd4; lut[26]=4'd5; lut[27]=4'd6;
            lut[28]=4'd0; lut[29]=4'd1; lut[30]=4'd2; lut[31]=4'd3;
            lut[32]=4'd4; lut[33]=4'd5; lut[34]=4'd6; lut[35]=4'd7;
            lut[36]=4'd1; lut[37]=4'd2; lut[38]=4'd3; lut[39]=4'd4;
            lut[40]=4'd5; lut[41]=4'd6; lut[42]=4'd7; lut[43]=4'd2;
            lut[44]=4'd3; lut[45]=4'd4; lut[46]=4'd5; lut[47]=4'd6;
            lut[48]=4'd7; lut[49]=4'd3; lut[50]=4'd4; lut[51]=4'd5;
            lut[52]=4'd6; lut[53]=4'd7; lut[54]=4'd4; lut[55]=4'd5;
            lut[56]=4'd6; lut[57]=4'd7; lut[58]=4'd5; lut[59]=4'd6;
            lut[60]=4'd7; lut[61]=4'd6; lut[62]=4'd7; lut[63]=4'd7;
            diag_8_col = lut[pos];
        end
    endfunction

    function automatic [1:0] get_sub_col;
        input [3:0] pos;
        input [1:0] s_mode;
        begin
            case (s_mode)
                2'd1: get_sub_col = pos[1:0];               // Horiz: col = pos % 4
                2'd2: get_sub_col = pos[3:2];               // Vert:  col = pos / 4
                default: get_sub_col = diag_4_col(pos);     // Diag
            endcase
        end
    endfunction

    function automatic [1:0] get_sub_row;
        input [3:0] pos;
        input [1:0] s_mode;
        begin
            case (s_mode)
                2'd1: get_sub_row = pos[3:2];               // Horiz: row = pos / 4
                2'd2: get_sub_row = pos[1:0];               // Vert:  row = pos % 4
                default: get_sub_row = diag_4_row(pos);     // Diag
            endcase
        end
    endfunction

    function automatic [2:0] get_cg_col;
        input [2:0] log2_size;
        input [5:0] cg;
        input [1:0] s_mode;
        begin
            case (log2_size)
                3'd3: begin
                    case (s_mode)
                        2'd1: get_cg_col = {2'd0, cg[0]};   // Horiz 2x2: col = cg % 2
                        2'd2: get_cg_col = {2'd0, cg[1]};   // Vert  2x2: col = cg / 2
                        default: get_cg_col = {2'd0, cg[1]}; // Diag 2x2: col = cg[1]
                    endcase
                end
                3'd4: get_cg_col = {1'd0, diag_4_col(cg[3:0])};
                default: get_cg_col = diag_8_col(cg[5:0]);
            endcase
        end
    endfunction

    function automatic [2:0] get_cg_row;
        input [2:0] log2_size;
        input [5:0] cg;
        input [1:0] s_mode;
        begin
            case (log2_size)
                3'd3: begin
                    case (s_mode)
                        2'd1: get_cg_row = {2'd0, cg[1]};   // Horiz 2x2: row = cg / 2
                        2'd2: get_cg_row = {2'd0, cg[0]};   // Vert  2x2: row = cg % 2
                        default: get_cg_row = {2'd0, cg[0]}; // Diag 2x2: row = cg[0]
                    endcase
                end
                3'd4: get_cg_row = {1'd0, diag_4_row(cg[3:0])};
                default: get_cg_row = diag_8_row(cg[5:0]);
            endcase
        end
    endfunction

    function automatic [4:0] get_x_from_scan;
        input [9:0] scan;
        input [2:0] log2_size;
        input [1:0] s_mode;
        reg [2:0] cx;
        reg [1:0] sx;
        begin
            sx = get_sub_col(scan[3:0], s_mode);
            case (log2_size)
                3'd2: get_x_from_scan = {3'd0, sx};
                3'd3: begin
                    cx = get_cg_col(3'd3, {4'd0, scan[5:4]}, s_mode);
                    get_x_from_scan = {2'd0, cx[0], sx};
                end
                3'd4: begin
                    cx = diag_4_col(scan[7:4]);
                    get_x_from_scan = {1'd0, cx[1:0], sx};
                end
                default: begin // 32x32
                    cx = diag_8_col(scan[9:4]);
                    get_x_from_scan = {cx[2:0], sx};
                end
            endcase
        end
    endfunction

    function automatic [4:0] get_y_from_scan;
        input [9:0] scan;
        input [2:0] log2_size;
        input [1:0] s_mode;
        reg [2:0] cy;
        reg [1:0] sy;
        begin
            sy = get_sub_row(scan[3:0], s_mode);
            case (log2_size)
                3'd2: get_y_from_scan = {3'd0, sy};
                3'd3: begin
                    cy = get_cg_row(3'd3, {4'd0, scan[5:4]}, s_mode);
                    get_y_from_scan = {2'd0, cy[0], sy};
                end
                3'd4: begin
                    cy = diag_4_row(scan[7:4]);
                    get_y_from_scan = {1'd0, cy[1:0], sy};
                end
                default: begin // 32x32
                    cy = diag_8_row(scan[9:4]);
                    get_y_from_scan = {cy[2:0], sy};
                end
            endcase
        end
    endfunction

    function automatic [3:0] get_prefix;
        input [4:0] pos;
        begin
            case (pos)
                5'd0: get_prefix = 4'd0;
                5'd1: get_prefix = 4'd1;
                5'd2: get_prefix = 4'd2;
                5'd3: get_prefix = 4'd3;
                5'd4, 5'd5: get_prefix = 4'd4;
                5'd6, 5'd7: get_prefix = 4'd5;
                5'd8, 5'd9, 5'd10, 5'd11: get_prefix = 4'd6;
                5'd12, 5'd13, 5'd14, 5'd15: get_prefix = 4'd7;
                5'd16, 5'd17, 5'd18, 5'd19, 5'd20, 5'd21, 5'd22, 5'd23: get_prefix = 4'd8;
                default: get_prefix = 4'd9;
            endcase
        end
    endfunction

    function automatic [4:0] get_min_in_group;
        input [3:0] pfx;
        begin
            case (pfx)
                4'd4: get_min_in_group = 5'd4;
                4'd5: get_min_in_group = 5'd6;
                4'd6: get_min_in_group = 5'd8;
                4'd7: get_min_in_group = 5'd12;
                4'd8: get_min_in_group = 5'd16;
                4'd9: get_min_in_group = 5'd24;
                default: get_min_in_group = 5'd0;
            endcase
        end
    endfunction

    function automatic [COEFF_W-2:0] abs_coeff;
        input signed [COEFF_W-1:0] c;
        begin
            abs_coeff = c[COEFF_W-1] ? (~c[COEFF_W-2:0] + 1) : c[COEFF_W-2:0];
        end
    endfunction

    // =========================================================================
    // FSM States
    // =========================================================================
    localparam [4:0]
        S_IDLE        = 5'd0,
        S_STUB_SPLIT  = 5'd12,  // stub split_transform_flag
        S_STUB_CBFCB0 = 5'd13,  // stub cbf_cb at depth 0
        S_STUB_CBFCR0 = 5'd14,  // stub cbf_cr at depth 0
        S_STUB_CBFLUMA= 5'd15,  // stub cbf_luma
        S_STUB_ROOT   = 5'd16,  // stub rq_root_cbf
        // 5'd17 reserved (formerly unused state encoding)
        S_STUB_CBFCB1 = 5'd18,  // stub cbf_cb at depth 1
        S_STUB_CBFCR1 = 5'd19,  // stub cbf_cr at depth 1

        S_LAST_X_PRE  = 5'd1,   // last_sig_x prefix bits (ctx)
        S_LAST_X_SUF  = 5'd2,   // last_sig_x suffix bits (EP)
        S_LAST_Y_PRE  = 5'd3,   // last_sig_y prefix bits (ctx)
        S_LAST_Y_SUF  = 5'd4,   // last_sig_y suffix bits (EP)

        S_LOAD_CG_REQ = 5'd20,  // Request coefficient words from SRAM
        S_LOAD_CG_WAIT= 5'd21,  // Latch coefficient words
        S_CG_FLAG     = 5'd22,  // coded_sub_block_flag
        S_SIG_SCAN    = 5'd5,   // sig_coeff_flag
        S_GT1_SCAN    = 5'd6,   // greater1 flags
        S_GT2         = 5'd7,   // greater2 flag
        S_SIGN_SCAN   = 5'd8,   // sign flags (EP)
        S_REM_SCAN    = 5'd9,   // remaining levels
        S_REM_EG      = 5'd10,  // Exp-Golomb / Rice bins
        S_TU_DONE     = 5'd11,
        S_REM_EG_CALC = 5'd23,  // Pipeline stage for calc_rice_eg
        S_TS_FLAG     = 5'd24,  // transform_skip_flag (4x4 non-zero TU)
        S_DQP_TU      = 5'd25,  // cu_qp_delta_abs truncated unary (cMax=5)
        S_DQP_EG0     = 5'd26,  // cu_qp_delta_abs EG0 suffix
        S_DQP_SIGN    = 5'd27,  // cu_qp_delta_sign_flag
        S_RDPCM_FLAG  = 5'd28,
        S_RDPCM_DIR   = 5'd29,
        S_CCP_ABS     = 5'd30,
        S_CCP_SIGN    = 5'd31;

    reg [4:0]  state;

    // X/Z-safe residual coding controls
    wire        eff_real_cbf_en = (real_cbf_en === 1'b1);
    wire        eff_cu_cbf_cb   = (cu_cbf_cb === 1'b1);
    wire        eff_cu_cbf_cr   = (cu_cbf_cr === 1'b1);
    reg [3:0] alpha_r;
    reg [1:0] scale_bin;
    reg [1:0] rdpcm_r;
    reg explicit_r;
    reg hide_signs_r;
    wire eff_sdh_en = hide_signs_r;
    wire bypass = tq_bypass === 1'b1;
    wire eff_ts_en = (ts_en === 1'b1) && !bypass;
    wire        eff_tu_ts_flag  = (tu_ts_flag === 1'b1);
    wire rdpcm_eligible = (rdpcm_enabled === 1'b1) &&
                          (bypass || (eff_ts_en && eff_tu_ts_flag && tu_size_log2 == 2));
    wire        eff_dqp_en      = (dqp_en === 1'b1);
    wire        eff_cu_code_dqp = (cu_code_dqp === 1'b1);
    wire        dqp_val_known   = (^cu_dqp_val === 1'b0) || (^cu_dqp_val === 1'b1);
    wire signed [6:0] eff_cu_dqp_val = dqp_val_known ? cu_dqp_val : 7'sd0;

    // X/Z-safe RQT conditioning
    wire        eff_rqt_mode       = (rqt_mode_en === 1'b1);
    wire        eff_rqt_emit_root  = eff_rqt_mode && (rqt_emit_root_only === 1'b1);
    wire        eff_rqt_hdr_only   = eff_rqt_mode && (rqt_header_only === 1'b1);
    wire [1:0]  eff_rqt_tr_depth   = (eff_rqt_mode && ((^rqt_tr_depth === 1'b0) || (^rqt_tr_depth === 1'b1))) ? rqt_tr_depth : 2'd0;
    wire        eff_rqt_emit_split = eff_rqt_mode && (rqt_emit_split === 1'b1);
    wire        eff_rqt_split_val  = eff_rqt_mode && (rqt_split_val === 1'b1);
    wire        eff_rqt_emit_cb    = eff_rqt_mode && (rqt_emit_cbf_cb === 1'b1);
    wire        eff_rqt_emit_cr    = eff_rqt_mode && (rqt_emit_cbf_cr === 1'b1);
    wire        eff_rqt_infer_luma = eff_rqt_mode && (rqt_infer_cbf_luma === 1'b1);
    wire        eff_rqt_valid_cbf  = eff_rqt_mode && (rqt_valid_cbf === 1'b1);

    // Registers latched at coeff_valid
    reg        rqt_mode_r;
    reg        rqt_emit_root_r;
    reg        rqt_hdr_only_r;
    reg [1:0]  rqt_tr_depth_r;
    reg        rqt_emit_split_r;
    reg        rqt_split_val_r;
    reg        rqt_emit_cb_r;
    reg        rqt_emit_cr_r;
    reg        rqt_infer_luma_r;
    reg        rqt_valid_cbf_r;
    reg [1:0]  comp_r;
    wire [7:0] scale_ctx = comp_r == 1 ? 8'd190 : 8'd195;
    reg        is_intra_r;
    reg [2:0]  tu_size_log2_r;
    reg        cbf_r;
    reg        cbf_cb_r;
    reg        cbf_cr_r;
    reg cb_bottom_r, cr_bottom_r, dual_chroma_r, second_cbf;
    reg        any_cbf_r;
    reg        tu_ts_r;
    wire [4:0] after_ts = explicit_r ? S_RDPCM_FLAG : S_LAST_X_PRE;
    wire [4:0] start_coeff = eff_ts_en && tu_size_log2 == 2 ? S_TS_FLAG :
                             rdpcm_eligible && !is_intra ? S_RDPCM_FLAG : S_LAST_X_PRE;
    wire [4:0] resume_coeff = eff_ts_en && tu_size_log2_r == 2 ? S_TS_FLAG : after_ts;
    reg        code_dqp_r;
    reg [5:0]  dqp_abs_r;
    reg        dqp_sign_r;
    reg [2:0]  dqp_tu_cnt;
    reg [2:0]  dqp_tu_target;
    reg [11:0] dqp_eg_bits;
    reg [3:0]  dqp_eg_cnt;
    reg        cg_sdh_active;
    reg [9:0]  last_sig_pos_r;
    reg [4:0]  last_sig_x_r;
    reg [4:0]  last_sig_y_r;
    reg [3:0]  last_pfx_x;
    reg [3:0]  last_pfx_y;
    reg [3:0]  pfx_cnt;
    reg [3:0]  max_pfx_len;
    reg [2:0]  suf_cnt;
    reg [2:0]  suf_len;
    reg [4:0]  suf_val;
    reg [1:0]  scan_mode_r;
    wire [4:0] raw_last_x = get_x_from_scan(last_sig_pos, tu_size_log2, eff_scan_mode);
    wire [4:0] raw_last_y = get_y_from_scan(last_sig_pos, tu_size_log2, eff_scan_mode);
    wire [4:0] eff_last_x = (eff_scan_mode == 2'd2) ? raw_last_y : raw_last_x;
    wire [4:0] eff_last_y = (eff_scan_mode == 2'd2) ? raw_last_x : raw_last_y;

    // TU counter (for 64x64 CU containing four 32x32 TUs)
    reg [1:0]  tu_idx;
    reg        cu_root_cbf_latched;
    reg [1:0]  cu_depth_r;

    // Multi-Sub-Block CG Tracking
    reg [5:0]  last_cg_idx;
    reg [5:0]  cur_cg;
    reg [63:0] cg_flags;
    reg [3:0]  load_cnt;

    // Safeguard 4: Gate zero-subblock fast-skip with 4-state safe mask enable so
    // standalone TBs (e.g. D-03) with unconnected or disabled mask read all CGs from SRAM.
`ifdef SYNTHESIS
    wire        eff_tu_cg_mask_en = tu_cg_mask_en;
    wire [63:0] eff_tu_cg_mask    = eff_tu_cg_mask_en ? tu_cg_nonzero_mask : 64'hFFFF_FFFF_FFFF_FFFF;
    wire        cur_cg_skip       = eff_tu_cg_mask_en && (cur_cg != last_cg_idx) && !eff_tu_cg_mask[cur_cg];
`else
    wire        eff_tu_cg_mask_en = (tu_cg_mask_en === 1'b1);
    wire [63:0] eff_tu_cg_mask    = eff_tu_cg_mask_en ? tu_cg_nonzero_mask : 64'hFFFF_FFFF_FFFF_FFFF;
    wire        cur_cg_skip       = eff_tu_cg_mask_en && (cur_cg != last_cg_idx) && (eff_tu_cg_mask[cur_cg] === 1'b0);
`endif

    // Streaming CG compaction signals (reverse scan order: pos 15 -> 0)
    wire [3:0] cg_req_pos = 4'd15 - load_cnt;
    wire [3:0] cg_rx_pos  = 4'd15 - (load_cnt - 4'd1);
    reg [15:0] cg_sig_map;
    reg [4:0]  cg_num_sig;

    // Active coefficients within CG (up to 16 non-zero coeffs)
    reg [3:0]  sig_pos_list [0:15];
    reg signed [COEFF_W-1:0] sig_val_list [0:15];
    reg [3:0]  sig_idx_cnt;

    // Scan pointers
    reg [4:0]  scan_ptr;
    reg [3:0]  gt1_ptr;
    reg [3:0]  sign_ptr;
    reg [3:0]  rem_ptr;
    reg [1:0]  c1_state;
    reg        first_gt1_found;
    reg [3:0]  first_gt1_idx;
    reg        escape_data_present;
    reg [1:0]  ctx_set;
    reg        prev_cg_had_gt1;
    reg [2:0]  rice_param;

    // Exp-Golomb / Rice remaining level encoding registers
    reg [COEFF_W-1:0] rem_sym_r;
    reg [2:0]  rem_rp_r;
    reg [31:0] rem_val;
    reg [5:0]  rem_len;
    reg [5:0]  rem_cnt;

    // Pre-registered CG context for S_SIG_SCAN (breaks cur_cg -> range_coder path)
    reg [1:0]  sig_cg_pattern_r;
    reg        sig_cg_not_first_r;
    reg        sig_cg_is_zero_r;

    // Exact Context IDs matching HM
    function automatic [CTX_ID_W-1:0] get_last_x_ctx;
        input [1:0] comp;
        input [2:0] log2_size;
        input [3:0] p_idx;
        reg [3:0] offset;
        reg [1:0] shift;
        begin
            if (comp == 2'd0) begin
                offset = (log2_size == 3'd2) ? 4'd0 : (log2_size == 3'd3) ? 4'd3 : (log2_size == 3'd4) ? 4'd6 : 4'd10;
                shift  = (log2_size == 3'd2) ? 2'd0 : 2'd1;
                get_last_x_ctx = 8'd90 + {4'd0, offset} + {7'd0, (p_idx >> shift)};
            end else begin
                shift = log2_size[1:0] - 2'd2;
                get_last_x_ctx = 8'd105 + {4'd0, (p_idx >> shift)};
            end
        end
    endfunction

    function automatic [CTX_ID_W-1:0] get_last_y_ctx;
        input [1:0] comp;
        input [2:0] log2_size;
        input [3:0] p_idx;
        reg [3:0] offset;
        reg [1:0] shift;
        begin
            if (comp == 2'd0) begin
                offset = (log2_size == 3'd2) ? 4'd0 : (log2_size == 3'd3) ? 4'd3 : (log2_size == 3'd4) ? 4'd6 : 4'd10;
                shift  = (log2_size == 3'd2) ? 2'd0 : 2'd1;
                get_last_y_ctx = 8'd120 + {4'd0, offset} + {7'd0, (p_idx >> shift)};
            end else begin
                shift = log2_size[1:0] - 2'd2;
                get_last_y_ctx = 8'd135 + {4'd0, (p_idx >> shift)};
            end
        end
    endfunction

    function automatic [5:0] get_cg_raster;
        input [2:0] log2_size;
        input [2:0] x;
        input [2:0] y;
        begin
            case (log2_size)
                3'd3: get_cg_raster = {4'd0, y[0], x[0]};                     // 2x2
                3'd4: get_cg_raster = {2'd0, y[1:0], x[1:0]};                 // 4x4
                3'd5: get_cg_raster = {y[2:0], x[2:0]};                       // 8x8
                default: get_cg_raster = 6'd0;
            endcase
        end
    endfunction

    function automatic [CTX_ID_W-1:0] get_cg_ctx;
        input [1:0] comp;
        input [2:0] log2_size;
        input [5:0] cg;
        input [63:0] flags;
        input [1:0] s_mode;
        reg [2:0] cg_x, cg_y, max_cg;
        reg r_flag, b_flag;
        reg ctx_inc;
        begin
            max_cg = (log2_size == 3'd3) ? 3'd1 : (log2_size == 3'd4) ? 3'd3 : 3'd7;
            cg_x = get_cg_col(log2_size, cg, s_mode);
            cg_y = get_cg_row(log2_size, cg, s_mode);
            r_flag = (cg_x < max_cg) ? flags[get_cg_raster(log2_size, cg_x + 3'd1, cg_y)] : 1'b0;
            b_flag = (cg_y < max_cg) ? flags[get_cg_raster(log2_size, cg_x, cg_y + 3'd1)] : 1'b0;
            ctx_inc = (r_flag | b_flag);
            get_cg_ctx = (comp == 2'd0) ? (8'd42 + {7'd0, ctx_inc}) : (8'd44 + {7'd0, ctx_inc});
        end
    endfunction

    function automatic [CTX_ID_W-1:0] get_sig_ctx_fast;
        input [1:0] comp;
        input [2:0] log2_size;
        input [3:0] sub_pos;
        input [1:0] s_mode;
        input       cg_is_zero;
        input       not_first;
        input [1:0] pattern;
        reg [1:0] r, c;
        reg [1:0] cnt;
        reg [2:0] pos_total;
        reg [3:0] lut4x4 [0:15];
        begin
            lut4x4[ 0]=4'd0; lut4x4[ 1]=4'd1; lut4x4[ 2]=4'd4; lut4x4[ 3]=4'd5;
            lut4x4[ 4]=4'd2; lut4x4[ 5]=4'd3; lut4x4[ 6]=4'd4; lut4x4[ 7]=4'd5;
            lut4x4[ 8]=4'd6; lut4x4[ 9]=4'd6; lut4x4[10]=4'd8; lut4x4[11]=4'd8;
            lut4x4[12]=4'd7; lut4x4[13]=4'd7; lut4x4[14]=4'd8; lut4x4[15]=4'd8;

            r = get_sub_row(sub_pos, s_mode);
            c = get_sub_col(sub_pos, s_mode);

            if (cg_is_zero && (c == 2'd0) && (r == 2'd0)) begin
                get_sig_ctx_fast = (comp == 2'd0) ? 8'd46 : 8'd74;
            end else if (log2_size == 3'd2) begin
                get_sig_ctx_fast = (comp == 2'd0) ? (8'd46 + {4'd0, lut4x4[{r, c}]}) : (8'd74 + {4'd0, lut4x4[{r, c}]});
            end else begin
                case (pattern)
                    2'd0: begin
                        pos_total = {1'b0, c} + {1'b0, r};
                        cnt = (pos_total >= 3'd3) ? 2'd0 : ((pos_total >= 3'd1) ? 2'd1 : 2'd2);
                    end
                    2'd1: cnt = (r >= 2'd2) ? 2'd0 : ((r >= 2'd1) ? 2'd1 : 2'd2);
                    2'd2: cnt = (c >= 2'd2) ? 2'd0 : ((c >= 2'd1) ? 2'd1 : 2'd2);
                    default: cnt = 2'd2;
                endcase

                if (comp == 2'd0) begin
                    if (log2_size == 3'd3)
                        get_sig_ctx_fast = 8'd46 + (s_mode != 2'd0 ? 8'd15 : 8'd9) + (not_first ? 8'd3 : 8'd0) + {6'd0, cnt};
                    else
                        get_sig_ctx_fast = 8'd46 + 8'd21 + (not_first ? 8'd3 : 8'd0) + {6'd0, cnt};
                end else begin
                    if (log2_size == 3'd3)
                        get_sig_ctx_fast = 8'd74 + 8'd9  + {6'd0, cnt};
                    else
                        get_sig_ctx_fast = 8'd74 + 8'd12 + {6'd0, cnt};
                end
            end
        end
    endfunction

    // Pre-decoded CG neighborhood wires registered during S_LOAD_CG_REQ / S_LOAD_CG_WAIT
    wire [2:0] pre_max_cg       = (tu_size_log2_r == 3'd3) ? 3'd1 : (tu_size_log2_r == 3'd4) ? 3'd3 : 3'd7;
    wire [2:0] pre_cg_x         = (tu_size_log2_r == 3'd2) ? 3'd0 : get_cg_col(tu_size_log2_r, cur_cg, scan_mode_r);
    wire [2:0] pre_cg_y         = (tu_size_log2_r == 3'd2) ? 3'd0 : get_cg_row(tu_size_log2_r, cur_cg, scan_mode_r);
    wire       pre_r_flag       = (tu_size_log2_r > 3'd2 && pre_cg_x < pre_max_cg) ? cg_flags[get_cg_raster(tu_size_log2_r, pre_cg_x + 3'd1, pre_cg_y)] : 1'b0;
    wire       pre_b_flag       = (tu_size_log2_r > 3'd2 && pre_cg_y < pre_max_cg) ? cg_flags[get_cg_raster(tu_size_log2_r, pre_cg_x, pre_cg_y + 3'd1)] : 1'b0;
    wire [1:0] pre_cg_pattern   = {pre_b_flag, pre_r_flag};
    wire       pre_cg_not_first = (pre_cg_x + pre_cg_y > 0);
    wire       pre_cg_is_zero   = (pre_cg_x == 3'd0) && (pre_cg_y == 3'd0);

    // =========================================================================
    // Combinational Output Multiplexer
    // =========================================================================
    always @* begin
        bin_valid   = 1'b0;
        bin_value   = 1'b0;
        bin_ctx_id  = 8'd0;
        bin_is_ep   = 1'b0;
        coeff_rd_en = 1'b0;
        coeff_rd_addr = 12'd0;

        case (state)
            S_STUB_CBFCB0: begin
                bin_valid  = 1'b1;
                bin_value  = rqt_mode_r ? (second_cbf ? cb_bottom_r : cbf_cb_r) : (eff_real_cbf_en ? cbf_cb_r : 1'b1);
                bin_ctx_id = rqt_mode_r ? (8'd33 + {6'd0, rqt_tr_depth_r}) : 8'd33;
            end
            S_STUB_CBFCR0: begin
                bin_valid  = 1'b1;
                bin_value  = rqt_mode_r ? (second_cbf ? cr_bottom_r : cbf_cr_r) : (eff_real_cbf_en ? cbf_cr_r : 1'b1);
                bin_ctx_id = rqt_mode_r ? (8'd33 + {6'd0, rqt_tr_depth_r}) : 8'd33;
            end
            S_STUB_SPLIT: begin
                bin_valid  = 1'b1;
                bin_value  = rqt_mode_r ? rqt_split_val_r : 1'b0;
                bin_ctx_id = (tu_size_log2_r >= 3'd5) ? 8'd38 : (8'd38 + {5'd0, (3'd5 - tu_size_log2_r)});
            end
            S_STUB_CBFCB1: begin
                bin_valid  = 1'b1;
                bin_value  = eff_real_cbf_en ? cbf_cb_r : 1'b1;
                bin_ctx_id = 8'd34;
            end
            S_STUB_CBFCR1: begin
                bin_valid  = 1'b1;
                bin_value  = eff_real_cbf_en ? cbf_cr_r : 1'b1;
                bin_ctx_id = 8'd34;
            end
            S_STUB_CBFLUMA: begin
                bin_valid  = 1'b1;
                bin_value  = cbf_r;
                bin_ctx_id = rqt_mode_r ? ((rqt_tr_depth_r == 2'd0) ? 8'd29 : 8'd28)
                                        : ((cu_depth_r == 2'd0) ? 8'd28 : 8'd29);
            end
            S_STUB_ROOT: begin
                bin_valid  = 1'b1;
                bin_value  = rqt_mode_r ? cbf_r : (eff_real_cbf_en ? any_cbf_r : cbf_r);
                bin_ctx_id = 8'd41;
            end
            S_DQP_TU: begin
                bin_valid  = 1'b1;
                bin_value  = (dqp_tu_cnt < dqp_tu_target);
                bin_ctx_id = (dqp_tu_cnt == 3'd0) ? 8'd16 : 8'd17;
            end
            S_DQP_EG0: begin
                bin_valid  = 1'b1;
                bin_value  = dqp_eg_bits[dqp_eg_cnt];
                bin_is_ep  = 1'b1;
            end
            S_DQP_SIGN: begin
                bin_valid  = 1'b1;
                bin_value  = dqp_sign_r;
                bin_is_ep  = 1'b1;
            end
            S_TS_FLAG: begin
                bin_valid  = 1'b1;
                bin_value  = tu_ts_r;
                bin_ctx_id = (comp_r == 2'd0) ? 8'd183 : 8'd184;
            end

            S_CCP_ABS, S_CCP_SIGN: begin
                bin_valid = 1'b1;
                bin_value = state == S_CCP_ABS ? scale_bin < alpha_r[2:0] : alpha_r[3];
                bin_ctx_id = scale_ctx + (state == S_CCP_ABS ? {1'b0,scale_bin} : 3'd4);
            end

            S_RDPCM_FLAG, S_RDPCM_DIR: begin
                bin_valid = 1'b1;
                bin_value = (state == S_RDPCM_FLAG) ? |rdpcm_r : rdpcm_r[1];
                bin_ctx_id = (state == S_RDPCM_FLAG ? 8'd186 : 8'd188) + (comp_r != 0);
            end

            S_LAST_X_PRE: begin
                bin_valid  = 1'b1;
                bin_value  = (pfx_cnt < last_pfx_x);
                bin_ctx_id = get_last_x_ctx(comp_r, tu_size_log2_r, pfx_cnt);
            end
            S_LAST_X_SUF: begin
                bin_valid = 1'b1;
                bin_value = suf_val[suf_cnt];
                bin_is_ep = 1'b1;
            end
            S_LAST_Y_PRE: begin
                bin_valid  = 1'b1;
                bin_value  = (pfx_cnt < last_pfx_y);
                bin_ctx_id = get_last_y_ctx(comp_r, tu_size_log2_r, pfx_cnt);
            end
            S_LAST_Y_SUF: begin
                bin_valid = 1'b1;
                bin_value = suf_val[suf_cnt];
                bin_is_ep = 1'b1;
            end

            S_LOAD_CG_REQ: begin
                coeff_rd_en   = (load_cnt == 4'd0 && cur_cg_skip) ? 1'b0 : 1'b1;
                coeff_rd_addr = {6'd0, cur_cg, cg_req_pos};
            end
            S_LOAD_CG_WAIT: begin
                coeff_rd_en   = 1'b0;
            end

            S_CG_FLAG: begin
                bin_valid  = 1'b1;
                bin_value  = (cg_num_sig != 5'd0);
                bin_ctx_id = get_cg_ctx(comp_r, tu_size_log2_r, cur_cg, cg_flags, scan_mode_r);
            end

            S_SIG_SCAN: begin
                if (cur_cg == last_cg_idx && scan_ptr == {1'b0, last_sig_pos_r[3:0]}) begin
                    bin_valid = 1'b0; // inferred 1 at last_sig_pos
                end else if (cur_cg > 6'd0 && scan_ptr == 5'd0 && cg_sig_map[15:1] == 15'd0) begin
                    bin_valid = 1'b0; // inferred 1 at pos 0 when all higher positions in non-zero CG are 0
                end else begin
                    bin_valid  = 1'b1;
                    bin_value  = cg_sig_map[scan_ptr[3:0]];
                    bin_ctx_id = get_sig_ctx_fast(comp_r, tu_size_log2_r, scan_ptr[3:0], scan_mode_r, sig_cg_is_zero_r, sig_cg_not_first_r, sig_cg_pattern_r);
                end
            end

            S_GT1_SCAN: begin
                bin_valid  = 1'b1;
                bin_value  = (abs_coeff(sig_val_list[gt1_ptr]) > 16'd1);
                bin_ctx_id = (comp_r == 2'd0) ? (8'd150 + {4'd0, ctx_set, 2'd0} + {6'd0, c1_state}) :
                                                (8'd166 + {4'd0, ctx_set, 2'd0} + {6'd0, c1_state});
            end

            S_GT2: begin
                bin_valid  = 1'b1;
                bin_value  = (abs_coeff(sig_val_list[first_gt1_idx]) > 16'd2);
                bin_ctx_id = (comp_r == 2'd0) ? (8'd174 + {6'd0, ctx_set}) : (8'd178 + {6'd0, ctx_set});
            end

            S_SIGN_SCAN: begin
                bin_valid = 1'b1;
                bin_value = sig_val_list[sign_ptr][COEFF_W-1]; // 1=negative, 0=positive
                bin_is_ep = 1'b1;
            end

            S_REM_SCAN: begin
                bin_valid = 1'b0;
            end

            S_REM_EG: begin
                bin_valid = 1'b1;
                bin_value = rem_val[rem_cnt];
                bin_is_ep = 1'b1;
            end

            default: ;
        endcase
    end

    // =========================================================================
    // Combinational helper for Rice / Exp-Golomb encoding
    // =========================================================================
    function automatic [37:0] calc_rice_eg;
        input [15:0] symbol;
        input [2:0]  rParam;
        reg [15:0] codeNumber;
        reg [15:0] diff;
        reg [16:0] norm;
        reg [5:0]  k;
        reg [5:0]  max_k;
        reg [31:0] sub_base;
        reg [5:0]  length;
        reg [5:0]  prefix_len;
        reg [5:0]  suffix_len;
        reg [5:0]  total_len;
        reg [31:0] out_bits;
        reg [31:0] prefix_val;
        reg [15:0] suffix_val;
        begin
            codeNumber = symbol;
            if (codeNumber < (16'd3 << rParam)) begin
                length = codeNumber >> rParam;
                prefix_len = length + 6'd1;
                suffix_len = {3'd0, rParam};
                total_len = prefix_len + suffix_len;
                prefix_val = (32'd1 << prefix_len) - 32'd2;
                suffix_val = codeNumber & ((16'd1 << rParam) - 16'd1);
                out_bits = (prefix_val << suffix_len) | {{16{1'b0}}, suffix_val};
            end else begin
                diff = symbol - (16'd3 << rParam);
                norm = {1'b0, (diff >> rParam)} + 17'd1;

                // Priority encoder: find floor(log2(norm)) in [0..16]
                if      (norm[16]) k = 6'd16;
                else if (norm[15]) k = 6'd15;
                else if (norm[14]) k = 6'd14;
                else if (norm[13]) k = 6'd13;
                else if (norm[12]) k = 6'd12;
                else if (norm[11]) k = 6'd11;
                else if (norm[10]) k = 6'd10;
                else if (norm[9])  k = 6'd9;
                else if (norm[8])  k = 6'd8;
                else if (norm[7])  k = 6'd7;
                else if (norm[6])  k = 6'd6;
                else if (norm[5])  k = 6'd5;
                else if (norm[4])  k = 6'd4;
                else if (norm[3])  k = 6'd3;
                else if (norm[2])  k = 6'd2;
                else if (norm[1])  k = 6'd1;
                else               k = 6'd0;

                max_k = 6'd16 - {3'd0, rParam};
                if (k > max_k)
                    k = max_k;

                length     = {3'd0, rParam} + k;
                sub_base   = (((32'd1 << k) - 32'd1) << rParam);
                codeNumber = diff - sub_base[15:0];

                prefix_len = 6'd3 + length + 6'd1 - {3'd0, rParam};
                suffix_len = length;
                total_len  = prefix_len + suffix_len;
                prefix_val = (32'd1 << prefix_len) - 32'd2;
                suffix_val = codeNumber;
                out_bits   = (prefix_val << suffix_len) | {{16{1'b0}}, suffix_val};
            end
            calc_rice_eg = {total_len, out_bits};
        end
    endfunction

    // Pure k=0 Exp-Golomb binarization for cu_qp_delta_abs suffix (v = |dQP| - 5 >= 0)
    // Returns {len[3:0], bits[11:0]} emitted MSB-first from bits[len-1:0].
    function automatic [15:0] calc_dqp_eg0;
        input [5:0] v;
        reg [3:0]  len;
        reg [11:0] bits;
        reg [5:0]  u;
        begin
            if (v == 6'd0) begin
                len  = 4'd1;
                bits = 12'd0;
            end else if (v <= 6'd2) begin
                u    = v - 6'd1;
                len  = 4'd3;
                bits = {9'd0, 2'b10, u[0]};
            end else if (v <= 6'd6) begin
                u    = v - 6'd3;
                len  = 4'd5;
                bits = {7'd0, 3'b110, u[1:0]};
            end else if (v <= 6'd14) begin
                u    = v - 6'd7;
                len  = 4'd7;
                bits = {5'd0, 4'b1110, u[2:0]};
            end else if (v <= 6'd30) begin
                u    = v - 6'd15;
                len  = 4'd9;
                bits = {3'd0, 5'b11110, u[3:0]};
            end else begin
                u    = v - 6'd31;
                len  = 4'd11;
                bits = {1'b0, 6'b111110, u[4:0]};
            end
            calc_dqp_eg0 = {len, bits};
        end
    endfunction

    // =========================================================================
    // Main Sequential FSM
    // =========================================================================
    integer c_i;
    reg [COEFF_W-1:0] cur_abs_val;
    reg [COEFF_W-1:0] base_level_val;
    reg [37:0] eg_result;

    // CU delta-QP EG0 binarization helper (cMax = 5, EG_k = 0)
    wire [5:0] w_dqp_abs   = eff_cu_dqp_val[6] ? (~eff_cu_dqp_val[5:0] + 6'd1) : eff_cu_dqp_val[5:0];
    wire       w_dqp_sign  = eff_cu_dqp_val[6]; // HM: 0 if iDQp > 0, 1 if iDQp < 0
    wire [4:0] sign_scan_limit = cg_sdh_active ? (cg_num_sig - 5'd1) : cg_num_sig;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state               <= S_IDLE;
            coeff_done          <= 1'b0;
            tu_idx              <= 2'd0;
            cu_depth_r          <= 2'd0;
            comp_r              <= 2'd0;
            is_intra_r          <= 1'b0;
            tu_size_log2_r      <= 3'd2;
            cbf_r               <= 1'b0;
            cbf_cb_r            <= 1'b1;
            cbf_cr_r            <= 1'b1;
            dual_chroma_r <= 0;
            second_cbf <= 0;
            cb_bottom_r <= 0;
            cr_bottom_r <= 0;
            any_cbf_r           <= 1'b0;
            tu_ts_r             <= 1'b0;
            scale_bin <= 0;
            alpha_r <= 0;
            rdpcm_r <= 0;
            explicit_r <= 0;
            hide_signs_r <= 0;
            rqt_mode_r          <= 1'b0;
            rqt_emit_root_r     <= 1'b0;
            rqt_hdr_only_r      <= 1'b0;
            rqt_tr_depth_r      <= 2'd0;
            rqt_emit_split_r    <= 1'b0;
            rqt_split_val_r     <= 1'b0;
            rqt_emit_cb_r       <= 1'b0;
            rqt_emit_cr_r       <= 1'b0;
            rqt_infer_luma_r    <= 1'b0;
            rqt_valid_cbf_r     <= 1'b0;
            code_dqp_r          <= 1'b0;
            dqp_abs_r           <= 6'd0;
            dqp_sign_r          <= 1'b0;
            dqp_tu_cnt          <= 3'd0;
            dqp_tu_target       <= 3'd0;
            dqp_eg_bits         <= 12'd0;
            dqp_eg_cnt          <= 4'd0;
            cg_sdh_active       <= 1'b0;
            last_sig_pos_r      <= 10'd0;
            last_sig_x_r        <= 5'd0;
            last_sig_y_r        <= 5'd0;
            last_pfx_x          <= 4'd0;
            last_pfx_y          <= 4'd0;
            pfx_cnt             <= 4'd0;
            max_pfx_len         <= 4'd0;
            suf_cnt             <= 3'd0;
            suf_len             <= 3'd0;
            suf_val             <= 5'd0;
            last_cg_idx         <= 6'd0;
            cur_cg              <= 6'd0;
            cg_flags            <= 64'd0;
            load_cnt            <= 4'd0;
            cg_sig_map          <= 16'd0;
            cg_num_sig          <= 5'd0;
            sig_idx_cnt         <= 4'd0;
            scan_ptr            <= 5'd0;
            gt1_ptr             <= 4'd0;
            sign_ptr            <= 4'd0;
            rem_ptr             <= 4'd0;
            c1_state            <= 2'd1;
            first_gt1_found     <= 1'b0;
            first_gt1_idx       <= 4'd0;
            escape_data_present <= 1'b0;
            ctx_set             <= 2'd0;
            prev_cg_had_gt1     <= 1'b0;
            rice_param          <= 3'd0;
            rem_sym_r           <= {COEFF_W{1'b0}};
            rem_rp_r            <= 3'd0;
            rem_val             <= 32'd0;
            rem_len             <= 6'd0;
            rem_cnt             <= 6'd0;
            scan_mode_r         <= 2'd0;
            sig_cg_pattern_r    <= 2'd0;
            sig_cg_not_first_r  <= 1'b0;
            sig_cg_is_zero_r    <= 1'b0;
            for (c_i = 0; c_i < 16; c_i = c_i + 1) begin
                sig_pos_list[c_i] <= 4'd0;
                sig_val_list[c_i] <= {COEFF_W{1'b0}};
            end
        end else begin
            coeff_done <= 1'b0;
            if (cu_valid) begin
                tu_idx              <= 2'd0;
                cu_root_cbf_latched <= 1'b0;
                cu_depth_r          <= cu_depth;
            end

            case (state)
                S_IDLE: begin
                    if (coeff_valid) begin
                        // synthesis translate_off
`ifndef QUIET_SIM
                        $display("Time=%0t: [syntax_coeff] S_IDLE -> coeff_valid! comp=%0d, tu_idx=%0d, size=%0d, cbf=%0d, last_sig=%0d",
                                 $time, comp_id, tu_idx, tu_size_log2, tu_cbf, last_sig_pos);
`endif
                        // synthesis translate_on
                        comp_r          <= comp_id;
                        is_intra_r      <= is_intra;
                        tu_size_log2_r  <= tu_size_log2;
                        cbf_r           <= tu_cbf;
                        tu_ts_r         <= eff_tu_ts_flag;
                        rdpcm_r <= rdpcm_eligible ? rdpcm_mode : 2'd0;
                        explicit_r <= rdpcm_eligible && !is_intra;
                        hide_signs_r <= (sdh_en === 1'b1) && !bypass &&
                                        !(rdpcm_eligible && |rdpcm_mode);
                        last_sig_pos_r  <= last_sig_pos;
                        scan_mode_r     <= eff_scan_mode;
                        last_sig_x_r    <= eff_last_x;
                        last_sig_y_r    <= eff_last_y;
                        last_pfx_x      <= get_prefix(eff_last_x);
                        last_pfx_y      <= get_prefix(eff_last_y);
                        last_cg_idx     <= last_sig_pos >> 4;
                        cur_cg          <= last_sig_pos >> 4;
                        cg_flags        <= 64'd0;
                        max_pfx_len     <= {tu_size_log2, 1'b0};
                        pfx_cnt         <= 4'd0;
                        prev_cg_had_gt1 <= 1'b0;
                        ctx_set         <= 2'd0;
                        cg_sdh_active   <= 1'b0;
                        rqt_mode_r      <= eff_rqt_mode;
                        rqt_emit_root_r <= eff_rqt_emit_root;
                        rqt_hdr_only_r  <= eff_rqt_hdr_only;
                        rqt_tr_depth_r  <= eff_rqt_tr_depth;
                        rqt_emit_split_r<= eff_rqt_emit_split;
                        rqt_split_val_r <= eff_rqt_split_val;
                        rqt_emit_cb_r   <= eff_rqt_emit_cb;
                        rqt_emit_cr_r   <= eff_rqt_emit_cr;
                    dual_chroma_r <= eff_rqt_mode && (rqt_dual_chroma === 1'b1);
                    second_cbf <= 0;
                    cb_bottom_r <= cu_cbf_cb_bottom;
                    cr_bottom_r <= cu_cbf_cr_bottom;
                        rqt_infer_luma_r<= eff_rqt_infer_luma;
                        rqt_valid_cbf_r <= eff_rqt_valid_cbf;

                        if (eff_rqt_mode) begin
                            cbf_cb_r      <= eff_cu_cbf_cb;
                            cbf_cr_r      <= eff_cu_cbf_cr;
                            any_cbf_r     <= eff_rqt_valid_cbf;
                            code_dqp_r    <= eff_dqp_en && eff_cu_code_dqp;
                            dqp_abs_r     <= w_dqp_abs;
                            dqp_sign_r    <= w_dqp_sign;
                            dqp_tu_cnt    <= 3'd0;
                            dqp_tu_target <= (w_dqp_abs >= 6'd5) ? 3'd5 : w_dqp_abs[2:0];

                            if (eff_rqt_emit_root) begin
                                state <= S_STUB_ROOT;
                            end else if ((comp_id != 2'd0) && !eff_rqt_hdr_only) begin
                                if (ccp_present === 1'b1) begin
                                    scale_bin <= 0;
                                    alpha_r <= ccp_alpha;
                                    state <= S_CCP_ABS;
                                end else state <= start_coeff;
                            end else if (eff_rqt_emit_split) begin
                                state <= S_STUB_SPLIT;
                            end else if (eff_rqt_emit_cb) begin
                                state <= S_STUB_CBFCB0;
                            end else if (eff_rqt_emit_cr) begin
                                state <= S_STUB_CBFCR0;
                            end else if (eff_rqt_hdr_only) begin
                                coeff_done <= 1'b1;
                                state      <= S_IDLE;
                            end else if (!eff_rqt_infer_luma) begin
                                state <= S_STUB_CBFLUMA;
                            end else if (eff_dqp_en && eff_cu_code_dqp && eff_rqt_valid_cbf) begin
                                state <= S_DQP_TU;
                            end else if (tu_cbf) begin
                                state <= start_coeff;
                            end else begin
                                coeff_done <= 1'b1;
                                state      <= S_IDLE;
                            end
                        end else if (comp_id == 2'd0) begin
                            cbf_cb_r   <= eff_real_cbf_en ? eff_cu_cbf_cb : 1'b1;
                            cbf_cr_r   <= eff_real_cbf_en ? eff_cu_cbf_cr : 1'b1;
                            any_cbf_r  <= eff_real_cbf_en ? (tu_cbf | eff_cu_cbf_cb | eff_cu_cbf_cr) : tu_cbf;
                            code_dqp_r <= eff_dqp_en && eff_cu_code_dqp;
                            dqp_abs_r  <= w_dqp_abs;
                            dqp_sign_r <= w_dqp_sign;
                            dqp_tu_cnt <= 3'd0;
                            dqp_tu_target <= (w_dqp_abs >= 6'd5) ? 3'd5 : w_dqp_abs[2:0];
                            if (!is_intra && !is_merge && tu_idx == 2'd0) state <= S_STUB_ROOT;
                            else if (tu_idx == 2'd0) begin
                                cu_root_cbf_latched <= 1'b1;
                                if (cu_depth_r == 2'd0) state <= S_STUB_CBFCB0;
                                else state <= S_STUB_SPLIT;
                            end else state <= S_STUB_SPLIT;
                        end else begin
                            if ((is_intra_r || cu_root_cbf_latched) && (!eff_real_cbf_en || tu_cbf)) begin
                                state <= start_coeff;
                            end else begin
                                if (comp_id == 2'd2) tu_idx <= tu_idx + 2'd1;
                                coeff_done <= 1'b1;
                                state <= S_IDLE;
                            end
                        end
                    end
                end

                // --- Slice/CU TU Header States ---
                S_STUB_CBFCB0: if (bin_rdy) begin
                    second_cbf <= dual_chroma_r && !second_cbf;
                    if (dual_chroma_r && !second_cbf) begin
                        // Repeat the same context for the lower 4:2:2 transform.
                        state <= S_STUB_CBFCB0;
                    end else if (rqt_mode_r) begin
                        if (rqt_emit_cr_r) begin
                            state <= S_STUB_CBFCR0;
                        end else if (rqt_hdr_only_r) begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end else if (!rqt_infer_luma_r) begin
                            state <= S_STUB_CBFLUMA;
                        end else if (code_dqp_r && rqt_valid_cbf_r) begin
                            state <= S_DQP_TU;
                        end else if (cbf_r) begin
                            state <= resume_coeff;
                        end else begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end
                    end else begin
                        state <= S_STUB_CBFCR0;
                    end
                end
                S_STUB_CBFCR0: if (bin_rdy) begin
                    second_cbf <= dual_chroma_r && !second_cbf;
                    if (dual_chroma_r && !second_cbf) begin
                        // Repeat the same context for the lower 4:2:2 transform.
                        state <= S_STUB_CBFCR0;
                    end else if (rqt_mode_r) begin
                        if (rqt_hdr_only_r) begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end else if (!rqt_infer_luma_r) begin
                            state <= S_STUB_CBFLUMA;
                        end else if (code_dqp_r && rqt_valid_cbf_r) begin
                            state <= S_DQP_TU;
                        end else if (cbf_r) begin
                            state <= resume_coeff;
                        end else begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end
                    end else if (cu_depth_r == 2'd0) state <= S_STUB_SPLIT;
                    else if (eff_real_cbf_en && !is_intra_r && !cbf_cb_r && !cbf_cr_r) begin
                        // HEVC Clause 7.3.8.8: cbf_luma inferred = 1 when !intra & cbf_cb==0 & cbf_cr==0
                        if (code_dqp_r && any_cbf_r) state <= S_DQP_TU;
                        else state <= resume_coeff;
                    end else begin
                        state <= S_STUB_CBFLUMA;
                    end
                end
                S_STUB_SPLIT:  if (bin_rdy) begin
                    if (rqt_mode_r) begin
                        if (rqt_emit_cb_r) begin
                            state <= S_STUB_CBFCB0;
                        end else if (rqt_emit_cr_r) begin
                            state <= S_STUB_CBFCR0;
                        end else if (rqt_hdr_only_r) begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end else if (!rqt_infer_luma_r) begin
                            state <= S_STUB_CBFLUMA;
                        end else if (code_dqp_r && rqt_valid_cbf_r) begin
                            state <= S_DQP_TU;
                        end else if (cbf_r) begin
                            state <= resume_coeff;
                        end else begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end
                    end else if (cu_depth_r == 2'd0) state <= S_STUB_CBFCB1;
                    else state <= S_STUB_CBFCB0;
                end
                S_STUB_CBFCB1: if (bin_rdy) state <= S_STUB_CBFCR1;
                S_STUB_CBFCR1: if (bin_rdy) state <= S_STUB_CBFLUMA;
                S_STUB_CBFLUMA: begin
                    if (bin_rdy) begin
                        if ((rqt_mode_r ? rqt_valid_cbf_r : (eff_real_cbf_en && any_cbf_r)) && code_dqp_r) begin
                            state <= S_DQP_TU;
                        end else if (cbf_r) begin
                            state <= resume_coeff;
                        end else begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end
                    end
                end
                S_STUB_ROOT: begin
                    if (bin_rdy) begin
                        if (rqt_mode_r && rqt_emit_root_r) begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end else if (eff_real_cbf_en ? any_cbf_r : cbf_r) begin
                            cu_root_cbf_latched <= 1'b1;
                            if (cu_depth_r == 2'd0) state <= S_STUB_CBFCB0;
                            else state <= S_STUB_SPLIT;
                        end else begin
                            cu_root_cbf_latched <= 1'b0;
                            tu_idx     <= tu_idx + 2'd1;
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end
                    end
                end

                // --- CU Delta QP (cMax=5 TU + EG0 suffix + Sign) ---
                S_DQP_TU: begin
                    if (bin_rdy) begin
                        if (dqp_tu_cnt < dqp_tu_target) begin
                            if (dqp_tu_cnt == 3'd4) begin : dqp_eg0_prep
                                reg [15:0] dqp_eg_res;
                                dqp_eg_res  = calc_dqp_eg0(dqp_abs_r - 6'd5);
                                dqp_eg_bits <= dqp_eg_res[11:0];
                                dqp_eg_cnt  <= dqp_eg_res[15:12] - 4'd1;
                                state       <= S_DQP_EG0;
                            end else begin
                                dqp_tu_cnt <= dqp_tu_cnt + 3'd1;
                            end
                        end else begin
                            if (dqp_abs_r > 6'd0) begin
                                state <= S_DQP_SIGN;
                            end else if (cbf_r) begin
                                state <= resume_coeff;
                            end else begin
                                coeff_done <= 1'b1;
                                state      <= S_IDLE;
                            end
                        end
                    end
                end
                S_DQP_EG0: begin
                    if (bin_rdy) begin
                        if (dqp_eg_cnt > 4'd0) begin
                            dqp_eg_cnt <= dqp_eg_cnt - 4'd1;
                        end else begin
                            state <= S_DQP_SIGN;
                        end
                    end
                end
                S_DQP_SIGN: begin
                    if (bin_rdy) begin
                        if (cbf_r) begin
                            state <= resume_coeff;
                        end else begin
                            coeff_done <= 1'b1;
                            state      <= S_IDLE;
                        end
                    end
                end

                // --- transform_skip_flag (ctx 183 Luma / 184 Chroma) ---
                // Truncated unary magnitude (maximum 4), then a sign
                // for nonzero alpha. CBF gates only the residual syntax.
                S_CCP_ABS: if (bin_rdy) begin
                    if (alpha_r[2:0] == 0) begin
                        state <= cbf_r ? resume_coeff : S_IDLE;
                        coeff_done <= !cbf_r;
                    end else if (scale_bin == 3 || scale_bin == alpha_r[2:0])
                        state <= S_CCP_SIGN;
                    else scale_bin <= scale_bin + 1'b1;
                end
                S_CCP_SIGN: if (bin_rdy) begin
                    state <= cbf_r ? resume_coeff : S_IDLE;
                    coeff_done <= !cbf_r;
                end
                S_TS_FLAG:    if (bin_rdy) state <= after_ts;
                S_RDPCM_FLAG: if (bin_rdy) state <= |rdpcm_r ? S_RDPCM_DIR : S_LAST_X_PRE;
                S_RDPCM_DIR:  if (bin_rdy) state <= S_LAST_X_PRE;

                S_LAST_X_PRE: begin
                    if (bin_rdy) begin
                        if ((pfx_cnt + 4'd1 < last_pfx_x) || (pfx_cnt < last_pfx_x && last_pfx_x < (max_pfx_len - 1))) begin
                            pfx_cnt <= pfx_cnt + 4'd1;
                        end else begin
                            pfx_cnt <= 4'd0;
                            state   <= S_LAST_Y_PRE;
                        end
                    end
                end

                S_LAST_Y_PRE: begin
                    if (bin_rdy) begin
                        if ((pfx_cnt + 4'd1 < last_pfx_y) || (pfx_cnt < last_pfx_y && last_pfx_y < (max_pfx_len - 1))) begin
                            pfx_cnt <= pfx_cnt + 4'd1;
                        end else begin
                            pfx_cnt <= 4'd0;
                            if (last_pfx_x > 4'd3) begin
                                suf_len <= (last_pfx_x - 4'd2) >> 1;
                                suf_cnt <= ((last_pfx_x - 4'd2) >> 1) - 3'd1;
                                suf_val <= last_sig_x_r - get_min_in_group(last_pfx_x);
                                state   <= S_LAST_X_SUF;
                            end else if (last_pfx_y > 4'd3) begin
                                suf_len <= (last_pfx_y - 4'd2) >> 1;
                                suf_cnt <= ((last_pfx_y - 4'd2) >> 1) - 3'd1;
                                suf_val <= last_sig_y_r - get_min_in_group(last_pfx_y);
                                state   <= S_LAST_Y_SUF;
                            end else begin
                                load_cnt <= 4'd0;
                                state    <= S_LOAD_CG_REQ;
                            end
                        end
                    end
                end

                S_LAST_X_SUF: begin
                    if (bin_rdy) begin
                        if (suf_cnt > 0) suf_cnt <= suf_cnt - 3'd1;
                        else begin
                            if (last_pfx_y > 4'd3) begin
                                suf_len <= (last_pfx_y - 4'd2) >> 1;
                                suf_cnt <= ((last_pfx_y - 4'd2) >> 1) - 3'd1;
                                suf_val <= last_sig_y_r - get_min_in_group(last_pfx_y);
                                state   <= S_LAST_Y_SUF;
                            end else begin
                                load_cnt <= 4'd0;
                                state    <= S_LOAD_CG_REQ;
                            end
                        end
                    end
                end

                S_LAST_Y_SUF: begin
                    if (bin_rdy) begin
                        if (suf_cnt > 0) suf_cnt <= suf_cnt - 3'd1;
                        else begin
                            load_cnt <= 4'd0;
                            state    <= S_LOAD_CG_REQ;
                        end
                    end
                end

                // --- Load 16 Coefficients for current CG (17-cycle streaming pipeline) ---
                S_LOAD_CG_REQ: begin
                    if ((load_cnt == 4'd0) && cur_cg_skip) begin
                        // Pillar 3: Zero-subblock (CG) 1-cycle fast-skip (with all 4 safeguards)
                        for (c_i = 0; c_i < 16; c_i = c_i + 1) begin
                            sig_pos_list[c_i] <= 4'd0;
                            sig_val_list[c_i] <= {COEFF_W{1'b0}};
                        end
                        cg_sig_map <= 16'd0;
                        cg_num_sig <= 5'd0;
                        cg_sdh_active <= 1'b0;
                        ctx_set    <= (comp_r == 2'd0) ? ((cur_cg > 6'd0 ? 2'd2 : 2'd0) + {1'b0, prev_cg_had_gt1}) :
                                                         {1'b0, prev_cg_had_gt1};
                        scan_ptr   <= 5'd15;
                        if (cur_cg == 6'd0) begin
                            // Safeguard 1: DC sub-block (cur_cg==0) infers coded_sub_block_flag=1
                            // -> enter S_SIG_SCAN to emit 16 zero sig_coeff_flag bins
                            cg_flags[get_cg_raster(tu_size_log2_r,
                                get_cg_col(tu_size_log2_r, cur_cg, scan_mode_r),
                                get_cg_row(tu_size_log2_r, cur_cg, scan_mode_r))] <= 1'b1;
                            sig_cg_pattern_r   <= pre_cg_pattern;
                            sig_cg_not_first_r <= pre_cg_not_first;
                            sig_cg_is_zero_r   <= pre_cg_is_zero;
                            state <= S_SIG_SCAN;
                        end else begin
                            // cur_cg > 0 -> emit coded_sub_block_flag = 0 via S_CG_FLAG
                            state <= S_CG_FLAG;
                        end
                    end else begin
                        if (load_cnt == 4'd0) begin
                            cg_sig_map <= 16'd0;
                            cg_num_sig <= 5'd0;
                        end else begin
                            // Streaming reverse-order compaction for cg_rx_pos (15..1)
                            if ((coeff_rd_data != {COEFF_W{1'b0}}) &&
                                ((cur_cg != last_cg_idx) || (cg_rx_pos <= last_sig_pos_r[3:0]))) begin
                                cg_sig_map[cg_rx_pos]         <= 1'b1;
                                sig_pos_list[cg_num_sig[3:0]] <= cg_rx_pos;
                                sig_val_list[cg_num_sig[3:0]] <= coeff_rd_data;
                                cg_num_sig                    <= cg_num_sig + 5'd1;
                            end
                        end
                        if (load_cnt == 4'd15) begin
                            state <= S_LOAD_CG_WAIT;
                        end else begin
                            load_cnt <= load_cnt + 4'd1;
                        end
                    end
                end

                S_LOAD_CG_WAIT: begin : load_cg_wait_blk
                    reg        pos0_nz_v;
                    reg [4:0]  fin_num_sig_v;
                    reg [3:0]  fin_last_nz_v;
                    reg [3:0]  fin_first_nz_v;
                    sig_cg_pattern_r   <= pre_cg_pattern;
                    sig_cg_not_first_r <= pre_cg_not_first;
                    sig_cg_is_zero_r   <= pre_cg_is_zero;
                    state <= (cur_cg == last_cg_idx || cur_cg == 6'd0) ? S_SIG_SCAN : S_CG_FLAG;
                    cg_flags[get_cg_raster(tu_size_log2_r,
                        get_cg_col(tu_size_log2_r, cur_cg, scan_mode_r),
                        get_cg_row(tu_size_log2_r, cur_cg, scan_mode_r))] <= 1'b1;
                    scan_ptr <= (cur_cg == last_cg_idx) ? {1'b0, last_sig_pos_r[3:0]} : 5'd15;
                    ctx_set  <= (comp_r == 2'd0) ? ((cur_cg > 6'd0 ? 2'd2 : 2'd0) + {1'b0, prev_cg_had_gt1}) :
                                                     {1'b0, prev_cg_had_gt1};

                    // Final arriving coefficient at scan pos 0 + SDH active derivation
                    pos0_nz_v = (coeff_rd_data != {COEFF_W{1'b0}}) &&
                                ((cur_cg != last_cg_idx) || (4'd0 <= last_sig_pos_r[3:0]));
                    fin_num_sig_v  = pos0_nz_v ? (cg_num_sig + 5'd1) : cg_num_sig;
                    fin_last_nz_v  = (cg_num_sig != 5'd0) ? sig_pos_list[0] : 4'd0;
                    fin_first_nz_v = pos0_nz_v ? 4'd0 : ((cg_num_sig != 5'd0) ? sig_pos_list[cg_num_sig[3:0] - 4'd1] : 4'd0);
                    cg_sdh_active <= eff_sdh_en && (fin_num_sig_v >= 5'd2) && ((fin_last_nz_v - fin_first_nz_v) >= 4'd4);

                    if (pos0_nz_v) begin
                        cg_sig_map[4'd0]              <= 1'b1;
                        sig_pos_list[cg_num_sig[3:0]] <= 4'd0;
                        sig_val_list[cg_num_sig[3:0]] <= coeff_rd_data;
                        cg_num_sig                    <= cg_num_sig + 5'd1;
                    end else if (cg_num_sig == 5'd0 && cur_cg == last_cg_idx) begin
                        cg_sig_map[4'd0] <= 1'b1;
                        sig_pos_list[0]  <= 4'd0;
                        sig_val_list[0]  <= 16'd1;
                        cg_num_sig       <= 5'd1;
                    end
                end

                S_CG_FLAG: begin
                    if (bin_rdy) begin
                        if (cg_num_sig != 5'd0) begin
                            cg_flags[get_cg_raster(tu_size_log2_r,
                                get_cg_col(tu_size_log2_r, cur_cg, scan_mode_r),
                                get_cg_row(tu_size_log2_r, cur_cg, scan_mode_r))] <= 1'b1;
                            scan_ptr <= 5'd15;
                            state <= S_SIG_SCAN;
                        end else begin
                            cg_flags[get_cg_raster(tu_size_log2_r,
                                get_cg_col(tu_size_log2_r, cur_cg, scan_mode_r),
                                get_cg_row(tu_size_log2_r, cur_cg, scan_mode_r))] <= 1'b0;
                            if (cur_cg > 6'd0) begin
                                cur_cg   <= cur_cg - 6'd1;
                                load_cnt <= 4'd0;
                                state    <= S_LOAD_CG_REQ;
                            end else begin
                                state <= S_TU_DONE;
                            end
                        end
                    end
                end

                // --- Significance Map (sig_coeff_flag) ---
                S_SIG_SCAN: begin
                    if (bin_rdy || (cur_cg == last_cg_idx && scan_ptr == {1'b0, last_sig_pos_r[3:0]}) || (cur_cg > 6'd0 && scan_ptr == 5'd0 && cg_sig_map[15:1] == 15'd0)) begin
                        if (scan_ptr > 5'd0) begin
                            scan_ptr <= scan_ptr - 5'd1;
                        end else begin
                            gt1_ptr             <= 4'd0;
                            c1_state            <= (comp_r == 2'd0) ? 2'd1 : 2'd1;
                            first_gt1_found     <= 1'b0;
                            first_gt1_idx       <= 4'd0;
                            escape_data_present <= 1'b0;
                            if (cg_num_sig > 5'd0) begin
                                state <= S_GT1_SCAN;
                            end else begin
                                if (cur_cg > 6'd0) begin
                                    cur_cg   <= cur_cg - 6'd1;
                                    load_cnt <= 4'd0;
                                    state    <= S_LOAD_CG_REQ;
                                end else begin
                                    state <= S_TU_DONE;
                                end
                            end
                        end
                    end
                end

                // --- Greater 1 Flags ---
                S_GT1_SCAN: begin
                    if (bin_rdy) begin
                        if (abs_coeff(sig_val_list[gt1_ptr]) > 16'd1) begin
                            c1_state <= 2'd0;
                            if (!first_gt1_found) begin
                                first_gt1_found <= 1'b1;
                                first_gt1_idx   <= gt1_ptr;
                            end else begin
                                escape_data_present <= 1'b1;
                            end
                        end else if (c1_state > 0 && c1_state < 2'd3) begin
                            c1_state <= c1_state + 2'd1;
                        end

                        if ({1'b0, gt1_ptr} + 5'd1 < cg_num_sig && gt1_ptr < 4'd7) begin
                            gt1_ptr <= gt1_ptr + 4'd1;
                        end else begin
                            if (cg_num_sig > 5'd8) escape_data_present <= 1'b1;
                            if (first_gt1_found || abs_coeff(sig_val_list[gt1_ptr]) > 16'd1) begin
                                prev_cg_had_gt1 <= 1'b1;
                                state <= S_GT2;
                            end else begin
                                prev_cg_had_gt1 <= 1'b0;
                                sign_ptr <= 4'd0;
                                state    <= S_SIGN_SCAN;
                            end
                        end
                    end
                end

                // --- Greater 2 Flag ---
                S_GT2: begin
                    if (bin_rdy) begin
                        if (abs_coeff(sig_val_list[first_gt1_idx]) > 16'd2) begin
                            escape_data_present <= 1'b1;
                        end
                        sign_ptr <= 4'd0;
                        state    <= S_SIGN_SCAN;
                    end
                end

                // --- Signs (EP Bypass, optionally hides firstNZ sign under SDH) ---
                S_SIGN_SCAN: begin
                    if (bin_rdy) begin
                        if ({1'b0, sign_ptr} + 5'd1 < sign_scan_limit) begin
                            sign_ptr <= sign_ptr + 4'd1;
                        end else begin
                            rem_ptr    <= 4'd0;
                            rice_param <= 3'd0;
                            if (escape_data_present) begin
                                cur_abs_val    = abs_coeff(sig_val_list[0]);
                                base_level_val = (first_gt1_found && 0 == first_gt1_idx) ? 5'd3 : (0 < 4'd8) ? 5'd2 : 5'd1;
                                if (cur_abs_val >= base_level_val) begin
                                    rem_sym_r <= cur_abs_val - base_level_val;
                                    rem_rp_r  <= 3'd0;
                                    if (cur_abs_val > (16'd3 << 3'd0)) rice_param <= 3'd1;
                                    else rice_param <= 3'd0;
                                    state     <= S_REM_EG_CALC;
                                end else begin
                                    state <= S_REM_SCAN;
                                end
                            end else begin
                                if (cur_cg > 6'd0) begin
                                    cur_cg   <= cur_cg - 6'd1;
                                    load_cnt <= 4'd0;
                                    state    <= S_LOAD_CG_REQ;
                                end else begin
                                    state <= S_TU_DONE;
                                end
                            end
                        end
                    end
                end

                // --- Remaining Level (Rice / Exp-Golomb) ---
                S_REM_SCAN: begin
                    if ({1'b0, rem_ptr} + 5'd1 < cg_num_sig) begin
                        rem_ptr <= rem_ptr + 4'd1;
                        cur_abs_val = abs_coeff(sig_val_list[rem_ptr + 4'd1]);
                        base_level_val = (first_gt1_found && (rem_ptr + 4'd1) == first_gt1_idx) ? 5'd3 : ((rem_ptr + 4'd1) < 4'd8) ? 5'd2 : 5'd1;
                        if (cur_abs_val >= base_level_val) begin
                            rem_sym_r <= cur_abs_val - base_level_val;
                            rem_rp_r  <= rice_param;
                            if (cur_abs_val > (16'd3 << rice_param) && rice_param < 3'd4) rice_param <= rice_param + 3'd1;
                            state     <= S_REM_EG_CALC;
                        end
                    end else begin
                        if (cur_cg > 6'd0) begin
                            cur_cg   <= cur_cg - 6'd1;
                            load_cnt <= 4'd0;
                            state    <= S_LOAD_CG_REQ;
                        end else begin
                            state <= S_TU_DONE;
                        end
                    end
                end

                S_REM_EG_CALC: begin
                    eg_result = calc_rice_eg(rem_sym_r, rem_rp_r);
                    rem_val   <= eg_result[31:0];
                    rem_len   <= eg_result[37:32];
                    rem_cnt   <= eg_result[37:32] - 6'd1;
                    state     <= S_REM_EG;
                end

                S_REM_EG: begin
                    if (bin_rdy) begin
                        if (rem_cnt > 0) begin
                            rem_cnt <= rem_cnt - 6'd1;
                        end else begin
                            if ({1'b0, rem_ptr} + 5'd1 < cg_num_sig) begin
                                rem_ptr <= rem_ptr + 4'd1;
                                cur_abs_val = abs_coeff(sig_val_list[rem_ptr + 4'd1]);
                                base_level_val = (first_gt1_found && (rem_ptr + 4'd1) == first_gt1_idx) ? 5'd3 : ((rem_ptr + 4'd1) < 4'd8) ? 5'd2 : 5'd1;
                                if (cur_abs_val >= base_level_val) begin
                                    rem_sym_r <= cur_abs_val - base_level_val;
                                    rem_rp_r  <= rice_param;
                                    if (cur_abs_val > (16'd3 << rice_param) && rice_param < 3'd4) rice_param <= rice_param + 3'd1;
                                    state     <= S_REM_EG_CALC;
                                end else begin
                                    state <= S_REM_SCAN;
                                end
                            end else begin
                                if (cur_cg > 6'd0) begin
                                    cur_cg   <= cur_cg - 6'd1;
                                    load_cnt <= 4'd0;
                                    state    <= S_LOAD_CG_REQ;
                                end else begin
                                    state <= S_TU_DONE;
                                end
                            end
                        end
                    end
                end

                S_TU_DONE: begin
                    // synthesis translate_off
`ifndef QUIET_SIM
                    $display("Time=%0t: [syntax_coeff] TU done! comp=%0d, tu_idx=%0d", $time, comp_r, tu_idx);
`endif
                    // synthesis translate_on
                    if (comp_r == 2'd2) begin
                        tu_idx <= tu_idx + 2'd1;
                    end
                    coeff_done <= 1'b1;
                    state      <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule