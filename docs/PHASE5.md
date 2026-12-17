# Phase 5 verification log

## Pre-5A baseline

Run `python scripts/phase5_gate.py --baseline --ablation` with the original Foreman HEX triplet, the matching 10-bit planar input and HM 18.0. The script extracts both RTL trees from Git, uses the runtime QP port and checks all 73,728 samples against a fresh decode for every point. Results and digests are in [phase5_baseline.json](phase5_baseline.json). The input digest covers exactly frames 0–2 of Foreman 128×128 at 30 fps. Values use the repository's luma BD calculation and the HM low-delay Main10 configuration.

| Revision or testbench exclusion | Bytes at QP 22 / 27 / 32 / 37 | BD-rate vs HM |
|---|---|---|
| 5832af8 | 4320 / 2281 / 1320 / 738 | +54.3251% |
| dd8e488 | 4426 / 2359 / 1370 / 748 | +61.0695% |
| dd8e488 excluding new 64×64 non-skip winners | 4133 / 2263 / 1319 / 736 | +54.9021% |
| dd8e488 excluding 8×8 rectangles and 16×16 AMP | 4456 / 2357 / 1369 / 748 | +60.7872% |
| dd8e488 excluding both changes | 4320 / 2281 / 1320 / 738 | +54.3251% |

Both exclusions together restore the earlier results. The same pixels and HM anchors reproduce the full 6.7444 percentage point regression. The dominant contributor is the newly eligible 64×64 non-skip branch at the root CU comparison. Its sampled motion cost competes with the sum of child costs before residual coding. The 64×64 integer search multiplies the SAD of 16 tiles by 16 and fractional search multiplies four tiles by 64. Both convert back to 10-bit units like the children. These tests isolate the candidate decision but do not establish a wrong arithmetic shift. Keep the 4D configuration intact as the comparison baseline.

## 5A

Eight DDR slots use 16-bit sample lanes and planar Y, Cb, Cr. Write responses gate reference publication. The read arbiter locks a stalled address and alternates grants at burst boundaries. AW, W and B are independent of the read grant. Cache invalidation occurs on allocation and frame start. Each deblocking reference carries an inactive flag and a 3-bit physical ID.

The QP22 gate reproduced the baseline SHA-256 digests. With +HASH +STALL_DPB, all three DDR checksums passed HM and max_diff was zero (4,492 bytes). The bidirectional deblocking unit bench passed.

## 5B

Set 0x34 bit 0 before START to enable temporal MVP. Each slot stores list validity, LT class, reference POC and both signed quarter-pel components at the 16×16 grid origins. The motion field uses committed PU decisions. The January 2026 text numbers the spatial derivation 8.5.3.2.7 and the collocated derivation 8.5.3.2.9. Products round on magnitude before restoring the sign and saturating.

Run `python scripts/phase5_gate.py --name 5b --args +P5=1 +HASH`. HM 18.0 verified the 4,461-byte stream and all checksums with max_diff zero. The 4,426-byte legacy stream remained identical. The Icarus bench tb_phase5_temporal.sv passed signed half ties, saturation, spatial A gating, both collocated list rules and LT class rejection and fallback.

## 5C

0x34 bit 1 enables two active references when available. The low-delay inline RPS retains POC−1 and POC−2. The ME engine reuses the original block and searches each reference pair serially. The selected pair follows AMVP, Merge, sub-PU, CU64, CABAC, MC and neighbor state. Deblocking compares the physical slot IDs with a separate inactive bit. The predictor bench tb_phase5_rotation.sv passed both lists with zeroIdx 0,1,0,0,0.

Run `python scripts/phase5_gate.py --name 5c --args +P5=3 +HASH`. HM 18.0 verified 4,462 bytes, checksums and max_diff zero including B-slice ref_idx_l0=1. The legacy SHA-256 checks passed. The longest observed CTU took 3,476,841 cycles. The multi-reference CTU duration watchdog allows four search pairs. Backpressure watchdogs keep the legacy limits.

## 5D

Set GOP structure 0x14 to 2 for hierarchical B. Supply CTUs in display order and respect ready continuously, including across input pictures. Hardware buffers up to 16 originals at byte offset 24×width×height. Reserve 16×16384×ceil(width/64)×ceil(height/64) additional bytes on the same master. The scheduler encodes the largest complete power-of-two group up to 16 and repeats for the tail. The generator in scripts/gen_phase5_gop.py computes ST retention from the future bracket endpoints.

0x34 bit 2 retains the first group base as an LT anchor starting in the next group. Bits 15:8 select retention in groups (0 or 1 selects two). Enable bit 1 for second-reference search on the P anchor. VPS and SPS signal five temporal layers with inferred equal buffering minus one of 7 and reorder limit 4. The level is 5.1 up to 6,684,672 luma samples and 6.0 above this threshold within the supported dimensions. Temporal layer 4 uses TRAIL_N.

- `python scripts/phase5_gate.py --name 5d --args +GOP=2 +P5=7 +HASH` passed legacy SHA-256 and HM max_diff zero (4,518 bytes, coding order 0,2,1).
- `python scripts/phase5_sequence.py --name long5d` passed all 33 HM hashes and max_diff zero on a 64×64 ramp in fast mode. HM reported L0 16,0 at POC 32.
- The Icarus tb_phase5_wrap.sv controller and header test exercised 289 POCs including 144 non-reference leaves and delta_poc_msb_present_flag=1, delta_poc_msb_cycle_lt=1 at POC 256 for anchor 224. This wrap case checks header commands separately from the two-GOP pixel decode.

## 5E

0x34 bits 3 and 4 enable weighted P and B slices independently. Either requests the same original DDR ring described for 5D. The hardware fits a bounded gain from the source means, including CTU padding, with denominator 6 and 8-bit DC offsets. It preserves means for retained pictures independently of the source ring. The table codes both B lists even with zero L1 MVD. Chroma uses the midpoint correction. MC and fractional search weight unclipped prediction values and apply the factor of four to offsets.

- `python scripts/phase5_gate.py --name 5e2 --args +P5=19 +HASH +ZERO_L1` passed both legacy hashes and all HM checksums with max_diff zero (5,460 bytes). This heuristic increased the byte count on this short sample. WP defaults off.
- `python scripts/phase5_sequence.py --name long5e --frames 17 --args +P5=1f +GOP=2 +ZERO_L1` passed all 17 hashes and max_diff zero.
- tb_phase5_weight.sv passed 4,000 directed arithmetic comparisons.

## 5F

CSR 0x00 through 0x24 retain the existing layout. Fast mode at 0x28 bit 5 keeps its legacy search and tool pruning, including disabling TS, RDOQ and SDH. It does not clear any 0x34 flags. Original buffering, active lists, header syntax, WP and scaling still follow the selected configuration. Write registers while idle before START.

| Register | Use |
|---|---|
| 0x34 bits 6:5 | 0 flat, 1 HEVC defaults, 2 uploaded PPS matrices, 3 reserved (flat) |
| 0x38 low byte write | Reset upload pointer and clear sticky error |
| 0x38 read | [9:0] count, [10] complete, [11] error, [13:12] effective mode |
| 0x3C low byte write | Append a nonzero unsigned byte while idle. Zero or overrun sets error. Incomplete or erroneous uploads select flat. |

Write 1,000 bytes to 0x3C. Use raster order per matrix, intra Y/Cb/Cr followed by inter Y/Cb/Cr. Bytes 0–95 hold six 4×4 matrices. Bytes 96–479 and 480–863 hold six 8×8 arrays each for 8×8 and 16×16. Bytes 864–991 hold two 8×8 arrays for 32×32 (matrixId 0 and 3). Append eight DC values in 16×16 then 32×32 matrix order. Only the true origin uses the separate DC. The PPS writer converts to diagonal scan and signed modulo-256 deltas.

HM 18.0 TComTrQuant.h getUseScalingList enables lists for 4×4 TS. TComTrQuant.cpp xDeQuant adjusts the shift by four and rounds only positive right shifts. Both quantizer lanes apply the selected weight, including the levels and fractions entering RDOQ and the TS commit path.

`python scripts/phase5_gate.py --name 5f --args +P5=40 +HASH` passed the legacy digests and HM with 5,625 bytes. Additional runs with default matrices at QP22 (4,214 bytes) and uploaded matrices at QP37 (1,637 bytes) passed all hashes and max_diff zero. tb_phase5_scaling.sv passed 1,040 dequantization cases across sizes and QPs and the DC replication checks.

## 5G integrated verification

The stage-5F RTL revision is `604bec0`. All 19 Foreman runs passed HM 18.0 with max_diff zero over 73,728 samples per run. The four legacy streams and reconstructions match the Phase 4D SHA-256 digests. [The integration measurements](phase5_integration.json) include the QPs, input hash, arguments, byte counts, PSNR, stream and reconstruction hashes. BD-rate uses the same luma calculation and source frames as the pre-5A baseline.

| Foreman 128×128, 3 frames | QP 22 / 27 / 32 / 37 bytes | vs HM | vs Phase 4D | Longest QP22 CTU (cycles) |
|---|---|---|---|---|
| Tools off | 4426 / 2359 / 1370 / 748 | +61.0695% | 0% | 502,433 |
| TMVP and two references, low delay | 4396 / 2390 / 1334 / 825 | +60.8620% | −0.3013% | 3,476,841 |
| Same tools, hierarchical schedule | 4452 / 2447 / 1406 / 916 | +63.3163% | +0.8772% | 5,079,443 |
| Stress test with WP, uploaded lists, SEI and stalls | 7281 / 4070 / 2696 / 1802 | +265.3698% | +128.4776% | 5,622,390 |

The stress configuration deliberately includes a 773-byte PPS with synthetic matrices, three checksum SEIs and stalled DDR responses. Its purpose is to expose syntax and reconstruction errors. The three-picture fixture can use only a two-picture group after IDR. It cannot measure the compression effect of retaining a reference across full GOPs. The serial search cost is significant. Keep the feature bits opt-in for throughput-sensitive applications.

The long test drove 257 display-order pictures (64×64 ramp, QP22, fast mode, GOP structure 2, 0x34 = 0x5F, zero L1 MVD). The decoder produced 257 successful checksums and matched all 1,579,008 samples. The independent Annex B reader checked both parameter sets for five temporal layers, level 5.1, an eight-picture DPB and a four-picture reorder limit. It reconstructed all 1,000 matrix bytes, checked every active P and B weight against the input ramp, and found 128 TRAIL_N leaves and 128 LT entries. At POC 256, L0 was [240,224]. The LT syntax carried LSB 224, MSB-present 1 and cycle 1.

| 257-picture artifact | SHA-256 |
|---|---|
| 26,714-byte Annex B stream | `70f48907372b5ad24ecce597805150f7cd6e8b3e34ed4c6bfdb72250a401963c` |
| RTL and HM display-order YUV | `d1fff8d22bc036005116b77f4f0aff0af2a6f84351d1860a241f44a8ecd40293` |

The XSim UVM run passed 1,266/1,266 CABAC bytes, 10/10 RAL reset checks and 10/10 bit-bash checks. Its AXI test completed 384/384 DDR writes and decoded the 235-byte stream successfully. The IP tree matched all 66 RTL/header files. ModelSim reproduced and cleared all 14 legacy flaw cases. The additional AXI-Lite test checked incomplete and invalid uploads, all 1,000 memory locations, configuration lockout while busy, and fast mode with Phase 5 enabled.

### Reproduction

From the repository root, with Vivado 2026.1 bin on PATH, run the UVM suite before the directed XSim test so the work library contains the current AXI top. The integration test and the 257-picture run build isolated executables.

```powershell
python -B scripts/phase5_integration.py
python -B scripts/phase5_sequence.py --name wrap5g --frames 257 --args +P5=5f +GOP=2 +ZERO_L1
python -B scripts/run_all_flaw_tb.py
python -B uvm/run_uvm_suite.py --simulator xsim --all
python -B scripts/phase5_units.py --xsim
./scripts/phase5_ooc.ps1
```

### Vivado 2026.1 OOC results

**The final post-synthesis design meets 150 MHz with 0 failing setup endpoints and 29,388 CLB LUTs free on xczu7ev.** Physical implementation, routed timing and hold timing remain unverified.

All three runs used `hevc_encoder_axi_top`, 128×128, `xczu7ev-ffvc1156-2-e`, and the unchanged `synth/hevc_encoder_top.xdc` with a 6.667 ns period and 0.200 ns setup uncertainty. No timing exception was added. The OOC report estimates routing and does not model clock insertion delay or skew. Larger picture sizes require separate builds because the memory depths depend on the dimensions.

| Metric | Original 5G | Timing fix (`b8eb149`) | Final |
|---|---:|---:|---:|
| WNS | -12.937 ns | +0.259 ns | **+0.423 ns** |
| TNS | -5,738.476 ns | 0.000 ns | **0.000 ns** |
| Failing setup endpoints | 812 / 556,310 | 0 / 560,006 | **0 / 473,497** |
| Unconstrained internal endpoints | 0 | 0 | 0 |
| CLB LUTs (230,400 available) | 249,027 | 243,887 | **201,012 (87.24%)** |
| Registers (460,800 available) | 180,888 | 182,357 | 127,659 |
| Latches | 0 | 0 | 0 |
| BRAM tiles (312 available) | 85 | 85 | 85 |
| DSPs (1,728 available) | 249 | 211 | 211 |

#### What changed

The original checkpoint had 528 failing motion predictor endpoints, 192 forward quantizer endpoints and 92 inverse quantizer endpoints. The longest path ran from the bottom-up state register through neighbor selection, distance scaling and candidate packing in 79 logic levels.

- The top issues one prediction request per search, captures neighbor and collocated records and waits for `merge_valid_out` in normal, sub-PU and bottom-up searches. `PIPELINED=1` processes four temporal and four spatial vectors through one signed X/Y scaler. Standalone users retain direct mode.
- Both quantizers prepare the per-TU multiplier one clock early. The inverse list lookup runs alongside RDOQ emission or transform-skip replay. The two-cycle coefficient interface is unchanged. Extending it changed overlapping intra decisions at QP 22, so the regression compares encoded streams as well as HM reconstructions.
- The deblocker stores one 73-bit motion tuple per PU in a 512-entry distributed RAM spanning two CTUs. Each 4×4 cell stores its owner's index. CBF and QP updates leave motion intact. Validity clears on bank retirement. The right column and bottom row remain available in parallel for neighbor snapshots. The integrated deblocker takes one additional clock per edge lookup.
- The in-loop engine writes six pre-SAO border memories as each output step advances. A bank change exposes the new column after the last output drains. The final rows replace the line samples after the top-row taps have consumed them. The previous corner is captured before each overwrite. The in-loop block fell from 83,511 to 41,756 LUTs relative to `b8eb149`.
- Fractional motion estimation captures the two list weights and enable at search issue. This keeps physical reference selection out of the blend and SAD path. The worst final setup path starts at `u_gop_controller/ref_l0_count_reg[0]` and ends at the enable of `u_inter_pred/best_amvp_cost_reg[0]`.

#### Verification

The 19-case HM 18.0 results matched `docs/phase5_integration.json` exactly. The 257-picture test reproduced the signed-off stream and all decoded samples. Over the four integrated QPs the added edge lookup increased total cycles by 0.007% to 0.019% relative to `b8eb149`, with zero in-loop stalls. These measurements cover the three-frame Foreman fixture only.

Directed tests compared 4,096 predictor requests, 4,096 quantizer input pairs and 2,816 paired motion-map reads. ModelSim checked all 6,144 golden deblock samples in both flat and indexed modes. The four-CTU in-loop test matched 24,576 samples including top, left and corner processing. All 14 legacy cases, XSim UVM, 10/10 RAL reset and bit-bash checks, and SHA-256 comparison of all 66 packaged files passed.

The synthesis summary reported zero errors, zero critical warnings and 280 synthesis warnings. The methodology report lists 893 asynchronous driver warnings (DPIR-2), 134 distributed RAM mapping warnings (SYNTH-5), 71 RAM timing advisories (SYNTH-6) and one control-set warning (ULMTCS-1).

The larger-device fallback is conditional on LUT overflow. The earlier over-capacity design triggered it, and Vivado BASIC rejected `xczu19eg-ffvb1517-2-e` at `create_project` (Device 21-9575 and Coretcl 2-106). The final design fits the xczu7ev synthesis budget, so the fallback no longer runs.

`scripts/phase5_ooc.ps1` checks the timing summary with `scripts/check_phase5_timing.py`. The local reports and checkpoint are in `build_verilator/phase5/ooc-xczu7ev-ffvc1156-2-e/`. The final run was generated under `build_verilator/timing/area02/` and the original 5G reports were preserved in `build_verilator/timing/original-5g/`. The final checkpoint SHA-256 is `7bf3248bb4f6d9e48be9840d8498aae3f4592d0d9a4786a148308493ffa48b44`.

```powershell
./scripts/phase5_ooc.ps1 -UseExistingSmall
```
