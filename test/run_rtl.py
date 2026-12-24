"""Run RTL tests from any checkout path, including paths containing spaces."""
from pathlib import Path
import os
from cocotb_tools.runner import get_runner, get_results

test = Path(__file__).resolve().parent
os.chdir(test)
src = test.parent / "src"
sources = next(line.split("=", 1)[1].split() for line in
               (test / "Makefile").read_text().splitlines()
               if line.startswith("PROJECT_SOURCES ="))
runner = get_runner("icarus")
build = test / "sim_build" / "local"
runner.build(sources=[src / name for name in sources] + [test / "tb.v"],
             hdl_toplevel="tb", build_dir=build, always=True)
results = runner.test(hdl_toplevel="tb", test_module="test", test_dir=test,
                      build_dir=build, plusargs=["-fst"])
total, failed = get_results(results)
if not total or failed:
    raise SystemExit(f"{failed} failures in {total} tests")
