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

## 6G — Integrated verification

The regression scripts check both the RTL reference reconstruction and the HM 18.0 decoder output. The lossless cases also compare every sample with the source. All 19 Phase 5 cases reproduced the reference JSON and the input, bitstream, RTL and decoder SHA-256 values. The final 11 Foreman cases and six directed streams passed. XSim reproduced 1,266 CABAC bytes with no mismatch, passed both 10/10 RAL tests, completed the full AXI run, and passed the upload and configuration bench. All 14 legacy benches passed.

CSR 0x48 reports invalid START in bit 0, tagged buffer overflow in bit 1 and the Main10 CTU read limit in bit 2. The monitor counts decoder renormalization and bypass reads during coding_tree_unit(), excluding PCM sample bits and the segment termination flag. For 64×64 Main10 4:2:0 the limit is 102,400. A directed boundary test accepts 102,400 and reports 102,401. A signal in bit 2 diagnoses an out-of-profile CTU. It does not re-encode that CTU. The full encoder testbench fails on this signal.

The intermediate full AXI wrapper checkpoints used xczu7ev-ffvc1156-2-e and a 6.667 ns setup constraint. Vivado 2026.1 ran out of context. These numbers describe synthesis only.

| Stage | LUTs | FFs | BRAM tiles | DSPs | WNS (ns) | TNS (ns) | Failing / total |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 6A | 203,874 | 127,828 | 121 | 211 | +0.076 | 0 | 0 / 475,087 |
| 6C | 208,671 | 128,348 | 127 | 211 | −1.691 | −84.972 | 64 / 482,831 |
| 6E | 211,283 | 130,559 | 127 | 211 | +0.035 | 0 | 0 / 488,062 |

The 6E run used the 3b19e03 RTL snapshot and clock constraint. The 6C status driver warning had cleared and the leaf cost pipeline met setup. The snapshot option allows a checkpoint to run from a saved RTL and XDC directory while later revisions are on disk.

### Final 150 MHz OOC results

Both final builds of `hevc_encoder_axi_top` met the 6.667 ns constraint and fit xczu7ev-ffvc1156-2-e. The timing reports cover all internal endpoints. These are post-synthesis estimates. Placement, routing and board timing remain unverified.

| Size | LUTs / 230,400 | Free LUTs | FFs | BRAM tiles | DSPs | WNS (ns) | TNS (ns) | Failing / total |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 128×128 | 189,271 (82.15%) | 41,129 | 122,543 | 136.5 | 211 | +0.202 | 0 | 0 / 399,545 |
| 512×256 | 214,790 (93.22%) | 15,610 | 136,927 | 152.5 | 211 | +0.034 | 0 | 0 / 490,847 |

The tightest 512×256 setup path runs from `mc_pu_sel_reg` to `u_recon_unit/pred_sram_reg_bram_0`. The remaining 34 ps margin warrants checking after routing. The 128×128 build includes the tile controls and rejects undersized tiles. The 512×256 build supports a legal 2×2 grid.

Both synthesis logs report zero errors and zero critical warnings. Vivado's separate methodology reports flag 1,185 warnings at 128×128 and 1,951 at 512×256. These cover asynchronous drivers, RAM mapping and timing, and control set usage. The JSON breaks them down by rule for implementation review.

Selected hierarchy rows from the final reports are below. Each child includes its descendants. The local row excludes children. The [machine-readable results](phase6_integration.json) record the stream hashes, setup counts and hierarchy for instances using at least 1,000 LUTs or any block RAM. Parenthesized names mark local utilization.

| Instance | 128×128 LUTs | 512×256 LUTs | 512×256 FFs | 512×256 BRAM tiles | 512×256 DSPs |
| --- | ---: | ---: | ---: | ---: | ---: |
| u_inloop_filters | 45,173 | 52,915 | 40,486 | 10 | 9 |
| u_inter_pred | 24,672 | 23,949 | 15,593 | 4.5 | 71 |
| u_hevc_encoder_top (local) | 18,387 | 23,561 | 31,365 | 39.5 | 8 |
| u_intra_rmd | 22,287 | 22,530 | 7,981 | 0 | 24 |
| u_dct_top | 18,037 | 17,989 | 21,692 | 6 | 36 |
| u_mode_decision | 5,232 | 14,875 | 347 | 0 | 4 |
| u_intra_pred | 11,019 | 11,024 | 4,564 | 0 | 23 |
| u_cabac_enc_top | 5,966 | 6,019 | 3,806 | 72 | 0 |

### Memory mapping and device selection

The first 512×256 synthesis met setup by 0.032 ns but used 259,856 of 230,400 LUTs. Vivado rejected the xczu19eg-ffvb1517-2-e fallback because the available Enterprise synthesis license had expired. There is no timing or utilization result for that device.

The initial hierarchy assigned 65,843 LUTs to the encoder core's local logic and memories, 53,142 to the in-loop filters, 23,962 to inter prediction, 22,489 to intra RMD and 17,975 to the transform. The motion field and reconstructed sample memories alone inferred 3,072 RAM64M8 instances. The revised RTL uses synchronous block RAM reads for those memories. The motion-field availability check and intra sample selection now follow the memory read. The RMD, intra and reconstruction flush paths keep their existing latency.

The first CTU loads in 4,096 accepted transfers. Its write counter also initializes the intra prediction row and column memories before the partitioner can read them. The counter stalls with the input. This replaces a parallel reset of every sample and supports widths through 4,096 pixels.

The reconstruction store broadcasts writes to three 4,096×10 luma memories and two 1,024×10 memories per chroma component. Each reader has a dedicated registered output. The RAM test verified 12,288 cycles with simultaneous reads, address collisions and write stalls. All 17 stream tests reproduced the pre-change input, bitstream, hardware reconstruction and HM output byte for byte. The final 512×256 build saves 45,066 LUTs at the cost of 25.5 additional BRAM tiles. It retains all Phase 6 features and no longer needs the larger device.

The OOC script uses the device capacity in Vivado's utilization report. If LUT usage exceeds it, the script launches xczu19eg and retains the primary reports. To retry a failed fallback with a licensed Vivado installation, add `-ResumeFallback` to the same OOC command. It reuses the primary RTL and XDC snapshot. The summary rejects stale RTL, incomplete reports, a missing required fallback or failed setup.

### Reproduction

Run the following commands with the Vivado binaries on PATH. Set PHASE6_BUILD to an absolute directory with space for the Verilator and Vivado builds. The summary checks the actual bound dimensions in the Vivado logs and compares the RTL and XDC snapshot with the live tree.

```powershell
./scripts/phase6_integration.ps1 -Group units
./scripts/phase6_integration.ps1 -Group legacy
./scripts/phase6_integration.ps1 -Group streams
./scripts/phase6_ooc.ps1 -Stage 6g -Size 128x128
./scripts/phase6_ooc.ps1 -Stage 6g -Size 512x256
./scripts/phase6_integration.ps1 -Group summary
```
