#!/usr/bin/env python3
"""校验 iOS 仓输入法方案包源文件与发布暂存目录，避免坏包进入 Release。"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
IOS = ROOT / "ios"

REQUIRED_SOURCE = [
    IOS / "rime.lua",
    IOS / "clover.custom.yaml",
    IOS / "default.custom.yaml",
    IOS / "clover_ai_base.tsv",
    IOS / "clover_ai_user.example.tsv",
    IOS / "predict.db",
]

REQUIRED_STAGE = [
    "rime.lua",
    "clover.custom.yaml",
    "default.custom.yaml",
    "clover_ai_base.tsv",
    "clover_ai_user.example.tsv",
    "predict.db",
    "build-info.txt",
    "clover.schema.yaml",
    "default.yaml",
]

MAX_CANDIDATES = 50


def fail(message: str) -> None:
    print(f"[FAIL] {message}", file=sys.stderr)
    raise SystemExit(1)


def validate_tsv(path: Path) -> tuple[int, int]:
    if not path.is_file():
        fail(f"联想表不存在: {path}")
    seen_context: dict[str, int] = {}
    rows = 0
    max_row_candidates = 0
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except UnicodeDecodeError as exc:
        fail(f"联想表不是 UTF-8: {path}: {exc}")
    for lineno, line in enumerate(lines, 1):
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) < 2:
            fail(f"{path}:{lineno} 缺少 Tab 分隔的候选")
        ctx = fields[0].strip()
        if not ctx:
            fail(f"{path}:{lineno} 上下文为空")
        if ctx in seen_context:
            fail(f"{path}:{lineno} 上下文重复: {ctx!r}（首见第 {seen_context[ctx]} 行）")
        seen_context[ctx] = lineno
        candidates = [field.strip() for field in fields[1:]]
        if any(not candidate for candidate in candidates):
            fail(f"{path}:{lineno} 存在空候选（多余 Tab？）")
        if len(candidates) > MAX_CANDIDATES:
            fail(f"{path}:{lineno} 候选数 {len(candidates)} 超过 {MAX_CANDIDATES}")
        if len(set(candidates)) != len(candidates):
            fail(f"{path}:{lineno} 行内候选重复: {ctx!r}")
        rows += 1
        max_row_candidates = max(max_row_candidates, len(candidates))
    if rows == 0:
        fail(f"{path} 没有任何有效条目")
    return rows, max_row_candidates


def validate_lua(path: Path) -> None:
    luac = None
    for name in ("luac5.4", "luac"):
        luac = shutil.which(name)
        if luac:
            break
    if not luac:
        print("[WARN] 未找到 luac/luac5.4，跳过 Lua 语法检查")
        return
    result = subprocess.run([luac, "-p", str(path)], capture_output=True, text=True)
    if result.returncode != 0:
        fail(f"Lua 语法检查失败: {path}\n{result.stderr.strip()}")


def validate_source() -> None:
    for path in REQUIRED_SOURCE:
        if not path.is_file() or path.stat().st_size == 0:
            fail(f"缺少源文件或文件为空: {path}")
    rows, max_candidates = validate_tsv(IOS / "clover_ai_base.tsv")
    print(f"[OK] clover_ai_base.tsv: {rows} 个上下文，单行最多 {max_candidates} 个候选")
    ex_rows, _ = validate_tsv(IOS / "clover_ai_user.example.tsv")
    print(f"[OK] clover_ai_user.example.tsv: {ex_rows} 个上下文")
    validate_lua(IOS / "rime.lua")
    print("[OK] 源文件校验通过")


def validate_stage(stage: Path) -> None:
    if not stage.is_dir():
        fail(f"暂存目录不存在: {stage}")
    for name in REQUIRED_STAGE:
        path = stage / name
        if not path.is_file() or path.stat().st_size == 0:
            fail(f"暂存目录缺少文件或文件为空: {path}")
    rows, max_candidates = validate_tsv(stage / "clover_ai_base.tsv")
    print(f"[OK] 暂存 clover_ai_base.tsv: {rows} 个上下文，单行最多 {max_candidates} 个候选")
    validate_tsv(stage / "clover_ai_user.example.tsv")
    private_user = stage / "clover_ai_user.tsv"
    if private_user.exists():
        fail(f"暂存目录不应包含用户私有联想表: {private_user}")
    gram_files = list(stage.glob("*.gram"))
    if gram_files:
        fail(f"暂存目录不应打包语法模型: {gram_files}")
    build_info = (stage / "build-info.txt").read_text(encoding="utf-8")
    for key in ("version=", "commit=", "built_at="):
        if key not in build_info:
            fail(f"build-info.txt 缺少字段 {key}")
    validate_lua(stage / "rime.lua")
    print("[OK] 暂存目录校验通过")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--stage", type=Path, help="校验发布暂存目录")
    args = parser.parse_args()
    if args.stage:
        validate_stage(args.stage)
    else:
        validate_source()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
