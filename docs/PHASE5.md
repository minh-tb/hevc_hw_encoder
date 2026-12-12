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
