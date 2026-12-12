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
