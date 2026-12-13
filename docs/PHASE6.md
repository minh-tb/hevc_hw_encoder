# Phase 6 Main10 implementation log

## 6A — CABAC storage and control

The reference is 8ca0897. The pre6a and gate6a runs each reproduced all 19 results in [the Phase 5 fixture](phase5_integration.json) including the input, bitstream and both reconstruction hashes. HM 18.0 max_diff was zero in every case.

Each of the two 65,536-entry banks stores 18-bit records. Bits 17:16 select regular context, bypass run, termination or PCM in that order. Bits 15:12 hold the bypass run length minus one. Bypass bits replay from bit zero upwards. Regular records store an 8-bit context and its bin. PCM records carry one unsigned 10-bit sample. A pending register coalesces up to twelve bypass bits. Sealing commits its tail. The 17-bit length permits a completely full bank.

- The synthetic test replayed 243,717 events including three regular and 25 bypass bins per coefficient, four complete 32×32 PCM blocks, stalls and full-bank wrap.
- The real coefficient generator encoded 6,144 levels of magnitude 1023 in 130,779 bins using 20,527 records. This tests capacity independently of profile limits.
- The arithmetic restart test preserved all 186 contexts. The new CSR addresses are 0x40 for coding mode, 0x44 for layout and 0x48 for sticky errors. The controls reset to zero. Reserved mode 3 and tiles with WPP reject START. At this checkpoint only transport and configuration are implemented.
- XSim passed 1,266 CABAC bytes, 10/10 reset and 10/10 bit-bash checks. The separate CSR bench verified old addresses, byte strobes, busy lockout and invalid START. All 14 legacy tests passed and all 66 IP copies matched.
- Vivado 2026.1 full AXI wrapper OOC at 128×128, xczu7ev, 6.667 ns. WNS +0.076 ns, TNS 0, 0/475,087 failing setup endpoints, zero unconstrained internal endpoints. 203,874 LUTs, 127,828 registers, 121 BRAM tiles and 211 DSPs. These are post-synthesis measurements.

### Reproduction

Run the first integration command on the reference revision and the second on 6A. Keep the same Foreman input and use Vivado 2026.1 on PATH.

```powershell
python -B scripts/phase5_integration.py --name pre6a
python -B scripts/phase5_integration.py --name gate6a
python -B scripts/phase6_checks.py --units --reference pre6a gate6a
python -B scripts/run_all_flaw_tb.py
python -B uvm/run_uvm_suite.py --simulator xsim --all
python -B scripts/phase5_units.py --xsim
./scripts/phase6_ooc.ps1 -Stage 6a
```

## 6B — Transquant bypass

Set 0x40 bits 1:0 to 2 for exact coding. Context 185 precedes skip on every leaf. The raw pair path covers 4×4 through 32×32 TUs in both directions. Protected CUs retain ordinary Main10 intra reference preparation and delta-QP syntax. Transform skip, scaling, rounding, sign hiding and rate-based coefficient suppression are inactive on those CUs. A protected Merge can promote to skip only after its Y, Cb and Cr residuals are all zero.

Each reconstruction bank carries one protection flag per 8×8 CU region. Deblocking computes the full two-sided result and masks destinations by sample owner. Current, left, top and corner masks follow deferred border updates. SAO leaves protected centres unchanged and excludes them from the histogram and EO distortion sums. They still enter the sliding window as neighbor samples.

The 128×128 Foreman I/P/B test at QP22 produced 54,277 bytes and reproduced all 73,728 source samples in both RTL and HM. The four disabled-feature QPs retained their legacy hashes. A directed policy override alternated protected 32×32 regions to test the filter and syntax paths independently of adaptive selection. With AQ, hierarchical B, two references, LT, WP, uploaded scaling lists and DDR stalls, HM matched the entire reconstruction. All 36,864 protected samples matched the input. The alternating 0/1023 fast test was source-exact. The Rice/EG oracle checked 30,660 symbol, base-level and Rice parameter combinations over signed magnitudes up to 1023.

Run these commands from the repository root. Set PHASE6_BUILD to relocate the stream and Foreman build directories.

```powershell
python -B scripts/phase6_checks.py --units
python -B scripts/phase6_foreman.py --name check6b
python -B scripts/phase6_stream.py --fast --name fast6b
python -B scripts/phase6_stream.py --fast --name edges6b --pattern edges --args +P5=5f +GOP=2 +ZERO_L1 +STALL_DPB
python -B scripts/phase6_stream.py --mixed --mode 1 --width 128 --height 128 --name mixed3 --qp 32 --args +P5=5f +GOP=2 +STALL_DPB +ZERO_L1
```

## 6C — Intra PCM

Exact mode (0x40 bits 1:0 equal to 2) now permits both PCM and transquant bypass. Bit 2 also enables PCM in ordinary or adaptive mode. The leaf selector estimates costs with planar first differences and the current Q8 lambda. This is a rate and distortion proxy. In exact mode it excludes ordinary lossy coding. PCM uses DC mode 1 for subsequent MPM derivation and sends original samples through the protected reconstruction path.

The delayed CABAC bank records the terminating bin and the raw 10-bit samples. On a one, the backend finishes and byte-aligns the arithmetic code, emits Y, Cb and Cr in planar MSB-first order and restarts only the arithmetic engine. The picture bin counter excludes raw samples. Padding follows the local HM 18.0 TEncGOP.cpp routine. The NAL writer counts escaped VCL bytes including headers and excluding start codes and emits complete 00 00 03 words on the final VCL NAL.

- Random stalls passed for 8, 16 and 32 square PCM blocks, arithmetic restart and two-segment VCL padding.
- Mixed noise and ramp over three pictures selected 96 PCM and six bypass CUs. HM and the input both matched all 18,432 reconstructed samples.
- The Foreman exact stream measured 54,278 bytes. HM matched the exact and adaptive reconstructions and all four disabled-feature QPs retained their hashes. The exact reconstruction also matched all 73,728 input samples.
- The 14 legacy benches, Phase 5 units and XSim UVM passed, including 1,266/1,266 CABAC bytes, both 10/10 RAL tests and 66/66 IP hashes. The OOC script takes a local source snapshot to keep Vivado constraint validation on one drive.

```powershell
python -B scripts/phase6_foreman.py --name check6c --jobs 3
python -B scripts/phase6_stream.py --fast --name split6c --pattern split --args +GOP=2 +P5=5f +STALL_DPB
./scripts/phase6_ooc.ps1 -Stage 6c
```

## 6D — Row slices and dependent segments

CSR 0x44 bits 7:0 select rows per independent slice. Bits 15:8 select rows per dependent segment, counted afresh at each independent head. Zero uses the whole enclosing picture or slice. Segment addresses use the fixed bit width of the raster CTU address. An independent header restarts context initialization, QP prediction and spatial availability. A dependent header restarts the arithmetic coder and retains the other state. The CABAC backend can close the current segment while the next CTU is buffered. Only the final segment triggers picture completion and suffix SEI.

The 6C synthesis snapshot exposed a second driver of the sticky status register in the AXI handshake process. This revision leaves only the CSR process as owner. Check the next synthesis log for multi-driven nets.

All nine Foreman cases passed HM with zero maximum difference, including independent, dependent, exact dependent and four unchanged legacy streams. The 128×192 test had three VCL NALs per picture with three-bit addresses 0, 2 (dependent), 4 (independent). With AQ, alternating protected regions, hierarchical B, WP and stalls, the same layout matched HM for all 110,592 samples. The protected half reproduced all 55,296 original samples. XSim RAL, CABAC, AXI, upload, all 14 legacy checks, the unit tests and 66 IP hashes passed.

```powershell
python -B scripts/phase6_foreman.py --name check6d --jobs 3
python -B scripts/phase6_stream.py --fast --name drows --height 192 --width 128 --mode 0 --layout 102 --args +STALL_DPB
python -B scripts/phase6_stream.py --name dmix --height 192 --width 128 --mode 1 --layout 102 --mixed --qp 32 --args +GOP=2 +P5=5f +ZERO_L1 +STALL_DPB
```

## 6E — Wavefront synchronization and entry points

Set 0x40 bit 3 for WPP. Each row ends with an arithmetic flush. Rows inside a segment first encode end_of_slice_segment_flag zero and end_of_subset_one_bit one. The backend snapshots 186 context states just after termination of column 1. A dependent segment starting on the next row restores that snapshot in preference to the preceding end-of-row state. A new independent slice or an unavailable donor requests ordinary initialization.

Each framed segment is collected before writing its header. The DDR staging region starts at byte offset 24 × width × height + 16 × CTU count × 16,384. Reserve an additional 32,768 bytes per CTU. Payloads are stored unescaped. The size accumulator tracks emulation prevention separately so replay through the NAL writer inserts each EPB once. The write owner stays locked through AW, W and B, with round robin between staging and ordinary traffic. The SAO FIFO pops only on command acceptance, including when a later CTU is ready while a prior segment is replaying.

The 6C full-wrapper synthesis used 208,671/230,400 LUTs, with WNS −1.691 ns and TNS −84.972 ns across 64/482,831 failing endpoints. The worst path ran from the leaf chroma BRAM through the cost arithmetic. This revision registers magnitude, rounded level, squared error and final cost separately. A direct sum oracle checked the pipeline over 54 size/QP combinations.

The directed byte test covered 18 EPBs and independent address, data and response stalls. The 192×192 exact WPP test produced six entry offsets, four EPBs and 165,888 source-exact samples. The test compares each raw pre-DDR substream, the independently escaped payload, the actual header suffix, and the instrumented HM parser's offsets. The zero-entry case omits offset_len_minus1.

```powershell
python -B scripts/phase6_checks.py --units
python -B scripts/phase6_foreman.py --name gate6e_pipe
python -B scripts/phase6_stream.py --fast --name ewpppcm --height 192 --width 192 --mode 10 --pattern split --args +STALL_DPB +STALL_OUT
python -B scripts/phase6_stream.py --fast --name edep_pipe --height 192 --width 192 --mode 10 --layout 102 --pattern split --args +STALL_DPB +STALL_OUT +GOP=2 +P5=5f
./scripts/phase6_ooc.ps1 -Stage 6e
```

All eleven Foreman cases matched HM, including the four legacy hashes. The 192×192 dependent-segment test was source-exact across 165,888 samples with 77 EPBs, 864 PCM CUs and 96 bypass CUs. The single-column fallback decoded with zero mismatch. All 14 legacy benches, XSim UVM including both 10/10 RAL checks, the upload bench, Phase 5 units and the 66-file SHA-256 comparison passed.

## 6F — Uniform tiles

CSR 0x44 bits 23:16 and 31:24 are the tile column and row counts minus one. Zero in both fields preserves row-based slice intervals. When either is nonzero, the low two fields count whole tiles in tile-scan order. The PPS specifies uniform spacing and disables filtering across tile edges. Layouts requesting WPP and tiles together, or a grid below the Main10 minimum width of 256 samples or height of 64 samples per tile, reject START and set 0x48 bit 0.

The input stays in raster CTU order. Tiles use the existing original-picture staging region to read CTUs in tile order. Prediction, deblocking, SAO statistics, deferred EO and sample emission use the current tile bounds. Each pipeline consumer advances a separate cursor on its own handshake. DPB coordinates and header addresses remain in raster order. A tile boundary starts a new arithmetic substream and reinitializes contexts. The address of a new slice segment comes from the next tile's raster position.

The scan oracle verified 3,332 CTUs across 28 grids with stalls. HM matched 196,608 samples for each 512×256 single-picture grid (2×1, 1×2, 2×2). The uneven 576×192 grid emitted four segments at raster addresses 0, 4, 9 and 13. The dependent flags were 0, 1, 0 and 1 respectively. The 864 PCM and 138 bypass CUs reproduced all 165,888 input samples. The 128×128 wrapper supports tile configuration and rejects grids smaller than the required size.

```powershell
python -B scripts/phase6_stream.py --fast --name tile512 --width 512 --height 256 --frames 1 --mode 0 --layout 01010000 --args +STALL_DPB +STALL_OUT
python -B scripts/phase6_stream.py --fast --name uneven --width 576 --height 192 --frames 1 --mode 2 --pattern split --layout 01010102 --args +STALL_DPB +STALL_OUT
python -B scripts/phase6_stream.py --fast --name tiles3 --width 512 --height 256 --frames 3 --mode 0 --layout 01010001 --args +STALL_DPB +STALL_OUT +P5=17 +GOP=2
```

The three-picture 512×256 test matched HM across 589,824 samples and all 12 VCL headers. All 11 Foreman cases passed with the four baseline digests unchanged. The XSim suite, both 10/10 RAL checks, invalid grid and upload bench, 14 legacy benches, unit tests and 66 SHA-256 comparisons passed.
