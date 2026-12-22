"""Exhaustive snapshot lifecycle checks with separate live and safety mutations."""
import os
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = ROOT / "specs/tla/SnapshotRestore.tla"
JAR = Path(os.getenv("TLA2TOOLS_JAR", Path.home() / ".cache/model-check-design/tla2tools-1.7.4.jar")).resolve()


def check(text, config, violation=None):
    with tempfile.TemporaryDirectory() as temp:
        (Path(temp) / SPEC.name).write_text(text)
        cmd = [os.getenv("JAVA", "java"), "-XX:+UseParallelGC", "-cp", str(JAR),
               "tlc2.TLC", "-workers", "1", "-lncheck", "final", "-config", str(config)]
        if violation:
            cmd.append("-continue")
        proc = subprocess.run(cmd + [SPEC.name], cwd=temp, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, timeout=180)
    log = proc.stdout
    states = re.search(r"^[1-9][\d,]* states generated, [1-9][\d,]* distinct states found, 0 states left on queue\.$", log, re.M)
    if not violation:
        ok = proc.returncode == 0 and "Model checking completed. No error has been found." in log
    else:
        ok = violation in log and "State 1:" in log
        if "Temporal" in violation:
            ok = ok and "counter-example" in log
        else:
            ok = ok and "behavior up to this point" in log
    if not ok or not states or "Deadlock reached" in log or "Exception" in log:
        raise SystemExit(log[-2400:])
    print(config.name, violation or "valid", states[0], flush=True)


def main():
    text = SPEC.read_text()
    for suffix, workers in [(".cfg", "{1, 2, 3}"), (".large.cfg", "{1, 2, 3, 4}")]:
        config = SPEC.with_suffix(suffix)
        expected = ("SPECIFICATION Spec\nCONSTANT Workers = " + workers +
                    "\nINVARIANT PinnedHandle\nINVARIANT OnlyVerifiedImages\nPROPERTY EventualRelease\n")
        if config.read_text() != expected:
            raise ValueError("snapshot model configuration drift")
        check(text, config)
        for old, new, violation in [
            ("close_pending\n    /\\ owner = 0", "close_pending\n    /\\ TRUE", "Invariant PinnedHandle is violated"),
            ('ELSE {image}', 'ELSE {"invalid"}', "Invariant OnlyVerifiedImages is violated"),
            ('phase[w] = "release"\n    /\\ owner\' = 0\n    /\\ phase\' = [phase EXCEPT ![w] = "done"]',
             'phase[w] = "release"\n    /\\ UNCHANGED <<owner, phase>>', "Temporal properties were violated"),
        ]:
            if text.count(old) != 1:
                raise ValueError(old)
            check(text.replace(old, new), config, violation)


if __name__ == "__main__":
    main()
