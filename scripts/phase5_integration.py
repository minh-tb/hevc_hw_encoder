"""Phase 5G. Rebuild the live testbench and check the signed-off Foreman fixture."""
import argparse
import concurrent.futures
import json

from phase5_gate import ROOT, BUILD, QPS, compile_sim, measure, metrics, sha, stage
from phase5_headers import check as check_headers


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--build-jobs', type=int, default=10)
    parser.add_argument('--jobs', type=int, default=2)
    parser.add_argument('--name', default='5g')
    parser.add_argument('--extended', action='store_true', help='Use the v2 memory layout at reset format')
    opts = parser.parse_args()
    folder = BUILD / opts.name
    folder.mkdir(exist_ok=True, parents=True)
    golden = json.loads((ROOT/'docs/phase5_baseline.json').read_text())
    assert stage(folder) == golden['input_sha256'], 'Foreman input changed'
    exe, env = compile_sim(ROOT, folder, build_jobs=opts.build_jobs,
                           defines=('EXTENDED_PROFILE',) if opts.extended else ())
    cases = [
        ('all', '+P5=5f +GOP=2 +HASH +ZERO_L1 +STALL_DPB', QPS),
        ('legacy', '', QPS),
        ('low_delay', '+P5=3b +GOP=1 +HASH', (27,)),
        ('multi_p', '+P5=3 +GOP=0 +HASH', (32,)),
        ('single_b', '+P5=1 +GOP=2 +HASH', (32,)),
        # Keep measurement overhead and synthetic upload data out of these curves.
        ('temporal', '+P5=3 +GOP=1', QPS),
        ('hierarchical', '+P5=7 +GOP=2', QPS),
    ]
    report = {'input_sha256': golden['input_sha256'], 'results': {}}

    def check(item):
        name, args, qp = item
        path = folder / (name + str(qp))
        row = measure(path, qp, exe, env, args.split())
        assert sha((path/'input.yuv').read_bytes()) == golden['input_sha256']
        if name == 'legacy':
            assert row == golden['dd8e488']['sweep'][QPS.index(qp)], (qp, row)
        if name == 'all':
            row['headers'] = check_headers(path/'str_b_frame.bin', 3, qp)
        return row

    work = [(name, args, qp) for name, args, points in cases for qp in points]
    with concurrent.futures.ThreadPoolExecutor(opts.jobs) as workers:
        rows = list(workers.map(check, work))
    for name, args, points in cases:
        sweep = [row for job, row in zip(work, rows) if job[0] == name]
        result = dict(args=args, sweep=sweep)
        if len(points) == len(QPS):
            result.update(metrics(golden['hm'], sweep))
            result['vs_phase4d'] = metrics(golden['dd8e488']['sweep'], sweep)
        report['results'][name] = result
    (folder/'results.json').write_text(json.dumps(report, indent=2)+'\n')
    print(f'PASS {len(work)} HM comparisons, including all four Phase 4D digests')


if __name__ == '__main__':
    main()
