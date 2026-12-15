"""Compile a separate XSim snapshot for the 64-bit wrapper register audit."""
from run_uvm_suite import (build_vivado_env, compile_xsim_tier2_axi_top,
                           get_repo_root, run_xsim_tier2_ral_audit)


def main():
    root = get_repo_root()
    directory = root / "uvm/uvm_axi_top/build_xsim_v2"
    directory.mkdir(parents=True, exist_ok=True)
    env = build_vivado_env()
    ok, message, _, details = compile_xsim_tier2_axi_top(root, directory, env, False, extended=True)
    if not ok:
        raise RuntimeError(message + "\n" + "\n".join(details))
    result = run_xsim_tier2_ral_audit(directory, env, False, extended=True)
    print(result.status, result.metrics, result.errors_fatals)
    if result.status != "PASS":
        raise RuntimeError("\n".join(result.details))


if __name__ == "__main__":
    main()
