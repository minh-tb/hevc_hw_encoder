"""Fast checks for the verification scripts. No simulator or video fixtures needed."""
import contextlib
from hashlib import sha256
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_phase5_timing
import extended_checks
import phase6_report
import run_all_flaw_tb as flaws
import verify
import unit_runner
from rtl_sources import FILELIST, ROOT, revision_sources, rtl_inventory, rtl_sources
from stream_cases import FOREMAN, STREAMS, SYNTHETIC
from stream_checks import check_decoder, check_reference, compare_reconstruction


class Scratch(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)


class InventoryTests(Scratch):
    def setUp(self):
        super().setUp()
        (self.root / "rtl/common").mkdir(parents=True)
        self.header = self.root / "rtl/common/table.vh"
        self.design = self.root / "rtl/core.v"
        self.header.touch()
        self.design.touch()
        self.manifest = self.root / FILELIST
        self.manifest.write_text("// rtl/ignored.v\n+incdir+rtl/common\nrtl/common/table.vh\nrtl/core.v // top\n")

    def test_headers_are_dependencies_only(self):
        self.assertEqual(rtl_inventory(self.root), [self.header, self.design])
        self.assertEqual(rtl_sources(self.root), [self.design])

    def test_missing_unlisted_and_flattened_conflicts(self):
        self.design.unlink()
        with self.assertRaisesRegex(ValueError, "missing RTL file"):
            rtl_sources(self.root)
        self.design.touch()
        (self.root / "rtl/common/core.v").touch()
        with self.assertRaisesRegex(ValueError, "Missing from"):
            rtl_inventory(self.root)
        with self.manifest.open("a") as out:
            out.write("rtl/common/core.v\n")
        with self.assertRaisesRegex(ValueError, "duplicate"):
            rtl_inventory(self.root)

    def test_archive_without_manifest(self):
        self.manifest.unlink()
        (self.root / "synth").mkdir()
        (self.root / "synth/synth_vivado.tcl").write_text('set rtl_files [list "rtl/core.v"]')
        self.assertEqual(revision_sources(self.root), [self.design])

    def test_skip_compile_rechecks_headers_and_options(self):
        (self.root / "bench.sv").touch()
        obj = self.root / "build/obj_dir"
        obj.mkdir(parents=True)
        (obj / "Vbench.exe").touch()
        tools = (Path("perl"), Path("verilator"), None, None, {})
        with (patch.object(verify, "ROOT", self.root),
              patch.object(verify, "rtl_inventory", lambda: rtl_inventory(self.root)),
              patch.object(verify.rv, "resolve_verilator_tools", return_value=tools),
              patch.object(verify, "run_cmd", return_value=0.1) as run,
              contextlib.redirect_stdout(io.StringIO())):
            def build(defines=()):
                verify.compile_verilator_tb(obj.parent, "bench.sv", "bench", defines, skip_compile=True)
            build()
            build()
            self.assertEqual(run.call_count, 1)
            self.header.write_text("changed")
            build()
            build(("QUIET_SIM",))
            self.assertEqual(run.call_count, 3)


class ExtendedTests(Scratch):
    def test_main10_pin_checks_cropped_sequence_and_suite(self):
        data = dict(name="crop", bytes=12, source_sha256="11", stream_sha256="22",
                    reconstruction_sha256="33")
        golden = self.root / "baseline.csv"
        golden.write_text("suite,case,stream_bytes,source_sha256,stream_sha256,reconstruction_sha256,max_diff\n"
                          "axi_res,crop,12,11,22,33,\n")
        extended_checks.check_baseline([], [data], golden)
        for stream, axi in (([], []), ([data], []), ([], [data, data]),
                            ([], [dict(data, stream_sha256="44")])):
            with self.assertRaises(ValueError):
                extended_checks.check_baseline(stream, axi, golden)

    def test_only_archived_extended_timing_may_miss_setup(self):
        timing = self.root / "timing.rpt"
        sample = ("hevc_encoder_axi_top\nclk {0.000 3.333} 6.667\n"
                  "WNS(ns) TNS(ns) TNS Failing Endpoints TNS Total Endpoints\n"
                  "------- ------- ------- -------\n-0.012 -0.024 2 9000\n"
                  "checking unconstrained_internal_endpoints (0)\n")
        with contextlib.redirect_stdout(io.StringIO()):
            timing.write_text(sample)
            with self.assertRaises(SystemExit):
                check_phase5_timing.check(timing)
            timing.write_text(sample.replace("hevc_encoder_axi_top", "hevc_encoder_v2_axi_top"))
            with self.assertRaises(SystemExit):
                check_phase5_timing.check(timing, extended=True)
            check_phase5_timing.check(timing, extended=True, characterize=True)
            with self.assertRaises(SystemExit):
                check_phase5_timing.check(timing)
            timing.write_text(timing.read_text().replace("(0)", "(1)"))
            with self.assertRaises(SystemExit):
                check_phase5_timing.check(timing, extended=True, characterize=True)


class ResultTests(Scratch):
    def test_catalog_matches_reference(self):
        expected = json.loads((ROOT / "docs/phase6_integration.json").read_text())["streams"]
        self.assertEqual(len(STREAMS), len(FOREMAN) + len(SYNTHETIC))
        self.assertEqual(STREAMS.keys(), expected.keys())
        for name, case in STREAMS.items():
            with self.subTest(name=name):
                self.assertEqual([case.width, case.height], expected[name]["dimensions"])
                self.assertEqual(case.frames, expected[name]["frames"])
                self.assertEqual(case.exact, expected[name]["source_exact"])

    def test_hm_requires_complete_pictures_and_correct_hashes(self):
        log = self.root / "decoder.log"
        header = "HM software: Decoder Version [18.0] (including RExt)\n"
        poc = header + "POC    0 TId: 0 [Checksum:0000,(OK)]\n"
        for invalid in ("", "HM software: Decoder Version [16.20]"):
            log.write_text(poc.replace(header.rstrip(), invalid))
            with self.assertRaisesRegex(ValueError, "HM 18.0"):
                check_decoder(self.root, 1)
        log.write_text(poc)
        check_decoder(self.root, 1)
        with self.assertRaisesRegex(ValueError, "pictures"):
            check_decoder(self.root, 2)
        log.write_text(poc.replace("(OK)", "(unk)"))
        check_decoder(self.root, 1, picture_hash=False)
        with self.assertRaisesRegex(ValueError, "SEI"):
            check_decoder(self.root, 1)
        log.write_text(poc + "MISMATCH\n")
        with self.assertRaisesRegex(ValueError, "MISMATCH"):
            check_decoder(self.root, 1)

    def test_scm_requires_its_own_decoder_version(self):
        log = self.root / "decoder.log"
        correct = ("HM software: Decoder Version [16.21_SCM8.8] (including RExt)\n"
                   "POC    0 TId: 0 [Checksum:0000,(OK)]\n")
        log.write_text(correct)
        check_decoder(self.root, 1, scm=True)
        with self.assertRaisesRegex(ValueError, "HM 18.0"):
            check_decoder(self.root, 1)
        for wrong in ("18.0", "16.21", "16.21_SCM8.7"):
            log.write_text(correct.replace("16.21_SCM8.8", wrong))
            with self.assertRaisesRegex(ValueError, "SCM8.8"):
                check_decoder(self.root, 1, scm=True)
        log.write_text(correct.replace("(OK)", "(**ERROR**)"))
        with self.assertRaisesRegex(ValueError, "ERROR"):
            check_decoder(self.root, 1, scm=True)

    def test_truncation_and_single_wrong_sample(self):
        for name in ("hw_recon.yuv", "decoded.yuv"):
            (self.root / name).write_bytes(bytes(10))
        with self.assertRaisesRegex(ValueError, "expected 12"):
            compare_reconstruction(self.root, 2, 2, 1)
        (self.root / "hw_recon.yuv").write_bytes(bytes(12))
        (self.root / "decoded.yuv").write_bytes(bytes(10) + b"\xff\x03")
        with self.assertRaisesRegex(ValueError, "max_diff=1023 at sample 5"):
            compare_reconstruction(self.root, 2, 2, 1)

    def test_input_hash_is_part_of_the_gate(self):
        def digest(data):
            return {"source_sha256": sha256(data).hexdigest()}

        with self.assertRaisesRegex(ValueError, "source_sha256"):
            check_reference("exact", digest(b"changed"), digest(b"original"))

    def test_incomplete_summary_preserves_reference(self):
        baseline = self.root / "reference.json"
        baseline.write_text("previous report")
        reference = json.loads((ROOT / "docs/phase6_integration.json").read_text())["streams"]
        argv = ["phase6_report.py", "--build", str(self.root), "--output", str(baseline)]
        with (patch.object(sys, "argv", argv),
              patch.object(phase6_report, "check_stream", side_effect=lambda _, case: reference[case.name]),
              self.assertRaisesRegex(SystemExit, "missing or inconsistent evidence")):
            phase6_report.main()
        self.assertEqual(baseline.read_text(), "previous report")

    def test_bypass_is_not_a_pass_marker(self):
        for text in ("BYPASS selected", "PASS\nERROR: unexpected result", "PASS\nFAILED"):
            with self.subTest(text=text), self.assertRaises(RuntimeError):
                unit_runner.check(self.root / "unit.log", text)

    def test_modelsim_failure_reaches_the_shell(self):
        with (patch.object(flaws, "TEST_CASES", flaws.TEST_CASES[:1]),
              patch.object(flaws.subprocess, "run") as run,
              contextlib.redirect_stdout(io.StringIO())):
            run.return_value.returncode = 1
            run.return_value.stdout = "compiler failed"
            self.assertNotEqual(flaws.main(), 0)


if __name__ == "__main__":
    unittest.main()
