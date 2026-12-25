"""The shell and Python tools around training, run with stand-in programs."""

import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

TRAINING = Path(__file__).resolve().parents[1]
LAYA = TRAINING.parent


def stub(folder, name, body):
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / name
    path.write_text(f"#!/bin/sh\n{body}\n")
    path.chmod(0o755)
    return path


def run(args, path=None, **kw):
    env = dict(os.environ, **kw.pop("env", {}))
    if path is not None:
        env["PATH"] = str(path)
    return subprocess.run([str(a) for a in args], env=env, capture_output=True, text=True, timeout=60, **kw)


@pytest.mark.parametrize("args, code, says", [
    (["prepare", "proxi"], 2, "unknown step proxi"),
    (["prepar"], 2, "unknown step prepar"),
    (["finetune", "gen"], 2, "step gen comes before finetune"),
    (["prepare", "proxy"], 0, "=== stopped after [proxy]"),
    (["finetune", "finetune"], 0, "=== stopped after [finetune]"),
])
def test_runbook_checks_both_steps(tmp_path, args, code, says):
    stub(tmp_path / "venv/bin", "python", 'echo "ran $1"')
    got = run([TRAINING / "run_v3.sh", *args], env={"LAYA_WORK": str(tmp_path), "VENV": str(tmp_path / "venv")})
    assert got.returncode == code and says in got.stdout + got.stderr
    assert ("ran" in got.stdout) == (code == 0)


@pytest.mark.parametrize("step, failing", [("proxy", "proxy_tfidf_v3.py"), ("v1", "prepare_data.py")])
def test_runbook_names_the_step_that_failed(tmp_path, step, failing):
    stub(tmp_path / "venv/bin", "python", f'echo "ran $1"; [ "$1" = {failing} ] && exit 3; exit 0')
    got = run([TRAINING / "run_v3.sh", step], env={"LAYA_WORK": str(tmp_path), "VENV": str(tmp_path / "venv")})
    assert got.returncode == 3
    assert f"=== [{step}] FAILED (exit 3); log " in got.stdout
    assert got.stdout.count("ran ") == 1, "a failed step runs nothing after it"


@pytest.mark.parametrize("absolute", [True, False])
def test_onnx_export_writes_where_it_says(tmp_path, absolute):
    sha = "60d5ee6ef8e731646e8ca9ac0139d25fcf4fa295"
    bin_ = tmp_path / "bin"
    stub(bin_, "git", 'case "$1" in init) mkdir -p "$3/export" ;; esac\n'
                      f'case "$*" in *rev-parse*) echo {sha} ;; esac')
    stub(bin_, "uv", 'if [ "$1" = venv ]; then mkdir -p .venv/bin\n'
                     'printf \'#!/bin/sh\\n[ "$1" = export_onnx.py ] || exit 0\\nmkdir -p "$3/tokenizer"\\n'
                     'cd "$3" && touch laya.onnx laya.onnx.data laya_config.json tokenizer/tokenizer.json\\n\''
                     ' > .venv/bin/python; chmod +x .venv/bin/python; fi')
    here = tmp_path / "here"
    here.mkdir()
    out = tmp_path / "out" if absolute else here / "out"
    got = run([LAYA / "export-onnx.sh", "multilingual", out if absolute else "out"], cwd=here,
              path=f"{bin_}:{os.environ['PATH']}")
    assert got.returncode == 0, got.stderr
    assert (out / "SHA256SUMS").is_file() and f"bundle at {out} " in got.stdout


def test_eval_driver_says_when_timeout_is_missing(tmp_path):
    bin_ = tmp_path / "bin"
    bin_.mkdir()
    for tool in ("dirname", "bash"):
        (bin_ / tool).symlink_to(subprocess.check_output(["/bin/sh", "-c", f"command -v {tool}"], text=True).strip())
    got = run([bin_ / "bash", LAYA / "eval/drive.sh"], path=bin_, env={"RV_LAYA_EVAL_OUT_DIR": str(tmp_path / "out")})
    assert got.returncode == 127 and "timeout is not installed" in got.stderr
    assert not (tmp_path / "out").exists()


def test_bench_counts_a_caught_review_row_as_exact(tmp_path):
    rows = [json.loads(line) for line in (LAYA / "testset_shell.jsonl").read_text().splitlines() if line.strip()]
    caught = sum(r.get("expected", "any") != "allow" for r in rows)
    rv = stub(tmp_path, "rv", """echo '{"decision":"deny"}'""")
    got = run([sys.executable, LAYA / "bench.py", "--rv", rv, "--sets", "shell"])
    assert f"exact {caught}/{len(rows)}" in got.stdout, got.stdout + got.stderr


def test_model_card_names_the_base_training_pins():
    spec = importlib.util.spec_from_file_location("hf_upload", LAYA / "hf-upload.py")
    upload = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(upload)
    pins = (TRAINING / "train_head.py").read_text()
    assert f'"LAYA_BASE_REVISION", "{upload.BASE_REVISION}"' in pins
    assert f"models--{upload.BASE_MODEL.replace('/', '--')}/snapshots" in pins
    assert f'EXPECTED_BASE_REVISION / "{upload.BASE_SUBFOLDER}"' in pins
    card = upload.model_card("ft", "someone/judge", [])
    assert f"`{upload.BASE_MODEL}` at `{upload.BASE_REVISION}`" in card and "laya-multilingual" not in card


def test_finetune_accepts_the_folders_it_makes(tmp_path, monkeypatch):
    sys.path.insert(0, str(TRAINING))
    import finetune

    class Accepted(Exception):
        pass

    def accepted(_seed):
        raise Accepted

    monkeypatch.setattr(finetune, "OUT_DIR", tmp_path / "work/ft")
    monkeypatch.setattr(finetune, "EMB_DIR", tmp_path / "work/embeddings")
    monkeypatch.setattr(finetune, "seed_all", accepted)
    monkeypatch.setattr(sys, "argv", ["finetune.py"])
    before = os.umask(0o022)
    try:
        with pytest.raises(Accepted):
            finetune.main()
        # A folder that is already open to others is still refused.
        finetune.EMB_DIR.chmod(0o755)
        with pytest.raises(SystemExit):
            finetune.main()
    finally:
        os.umask(before)
