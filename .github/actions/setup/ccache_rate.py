#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""按“本次编译”的 ccache 命中率给出缓存保存/熔断状态。

`ccache -s` 的计数是缓存目录内的历史累计值，直接使用会被以往命中稀释
（成熟缓存累计命中率长期偏高，可能导致该判定时不触发）。因此：

- baseline：编译前记录 hits/misses 基线；
- evaluate：编译后取与基线的差值，得到本次编译的命中率，并结合
  SKIPPED_RESTORE（本次是否因上次低命中而跳过恢复）输出：

  verdict=ok       正常恢复且命中率 >= 阈值：save=true，滚动更新缓存；
  verdict=low      正常恢复但命中率 < 阈值：save=false，并由 workflow
                   写入 low 状态，使“下一次”运行跳过恢复、冷编译后重建；
  verdict=rebuild  本次为熔断后的冷重建（SKIPPED_RESTORE=true）：
                   冷编译命中率必然接近 0，不能再判 low，编译成功后
                   save=true 无条件建立新基线，状态重置为 rebuild；
  verdict=unknown  样本不足/统计不可用/异常：save=false，不熔断。

命中率只能在编译后得到，因此“低命中不恢复”作用于下一次运行，跨运行
状态由独立的小缓存（.ccache-state）保存，不依赖额外 token。

兼容 ccache 4.x（Hits:/Misses:）与 3.x（cache hit ... / cache miss）文本。
任何异常都输出 save=false/verdict=unknown 并以 0 退出，绝不阻断编译主流程。

环境变量：
  GITHUB_WORKSPACE    工作区根（默认当前目录）
  GITHUB_OUTPUT       Actions 输出文件（evaluate 写入）
  CCACHE_DIR          缓存目录（默认 <workspace>/openwrt/.ccache）
  CCACHE_BIN          可选，指定 ccache 可执行文件
  SKIPPED_RESTORE     本次是否跳过了 ccache 恢复（true/false，冷重建标记）
  CCACHE_LOW_RATE     低命中阈值，严格低于该值判 low（默认 30，单位 %）
  CCACHE_SAVE_HIT_RATE  旧变量名，仅在未设置 CCACHE_LOW_RATE 时作为兼容回退
  CCACHE_MIN_CALLS    本次最少可统计调用数，低于则样本不足（默认 1）
"""

import json
import os
import re
import subprocess
import sys
from pathlib import Path
from shutil import which

WORKSPACE = os.environ.get("GITHUB_WORKSPACE") or os.getcwd()
CCACHE_DIR = os.environ.get("CCACHE_DIR") or os.path.join(WORKSPACE, "openwrt", ".ccache")
BASE_FILE = os.environ.get("CCACHE_BASE_FILE") or os.path.join(
    WORKSPACE, ".ccache-stats-base.json"
)


def _threshold():
    raw = (
        os.environ.get("CCACHE_LOW_RATE")
        or os.environ.get("CCACHE_SAVE_HIT_RATE")
        or "30"
    )
    try:
        return float(raw)
    except ValueError:
        return 30.0


THRESHOLD = _threshold()
try:
    MIN_CALLS = int(os.environ.get("CCACHE_MIN_CALLS", "1"))
except ValueError:
    MIN_CALLS = 1

# ccache 4.x：  Hits:   24063 (54.76%)
RE_NEW_HITS = re.compile(r"^\s*Hits:\s*([0-9]+)", re.MULTILINE)
RE_NEW_MISSES = re.compile(r"^\s*Misses:\s*([0-9]+)", re.MULTILINE)
# ccache 3.x：
#   cache hit (direct)         123
#   cache hit (preprocessed)   456
#   cache miss                 789
RE_OLD_HIT_DIRECT = re.compile(r"cache hit\s*\(direct\)\s*([0-9]+)", re.IGNORECASE)
RE_OLD_HIT_PRE = re.compile(r"cache hit\s*\(preprocessed\)\s*([0-9]+)", re.IGNORECASE)
RE_OLD_MISS = re.compile(r"cache miss(?:es)?\s*([0-9]+)", re.IGNORECASE)


def find_ccache():
    specified = os.environ.get("CCACHE_BIN", "").strip()
    if specified and os.path.isfile(specified) and os.access(specified, os.X_OK):
        return specified
    staged = os.path.join(
        WORKSPACE, "openwrt", "staging_dir", "host", "bin", "ccache"
    )
    if os.path.isfile(staged) and os.access(staged, os.X_OK):
        return staged
    return which("ccache") or ""


def read_stats():
    """返回 {'hits': int, 'misses': int}；无法读取/解析时返回 None。"""
    binary = find_ccache()
    if not binary or not os.path.isdir(CCACHE_DIR):
        return None
    env = dict(os.environ, CCACHE_DIR=CCACHE_DIR)
    try:
        proc = subprocess.run(
            [binary, "-s"], env=env, capture_output=True, text=True, timeout=60
        )
        text = (proc.stdout or "") + (proc.stderr or "")
    except Exception:
        return None

    hits = misses = None

    match = RE_NEW_HITS.search(text)
    if match:
        hits = int(match.group(1))
    match = RE_NEW_MISSES.search(text)
    if match:
        misses = int(match.group(1))

    if hits is None:
        direct = RE_OLD_HIT_DIRECT.search(text)
        pre = RE_OLD_HIT_PRE.search(text)
        if direct or pre:
            hits = (int(direct.group(1)) if direct else 0) + (
                int(pre.group(1)) if pre else 0
            )
    if misses is None:
        match = RE_OLD_MISS.search(text)
        if match:
            misses = int(match.group(1))

    if hits is None or misses is None:
        return None
    return {"hits": hits, "misses": misses}


def write_outputs(values):
    output_path = os.environ.get("GITHUB_OUTPUT")
    if not output_path:
        return
    with open(output_path, "a", encoding="utf-8") as handle:
        for key, value in values.items():
            handle.write(f"{key}={value}\n")


def baseline():
    stats = read_stats() or {"hits": 0, "misses": 0}
    try:
        Path(BASE_FILE).write_text(json.dumps(stats), encoding="utf-8")
    except OSError as exc:
        print(f"::warning::写入 ccache 基线失败: {exc!r}")
    print(f"ccache 统计基线: hits={stats['hits']} misses={stats['misses']}")
    return 0


def _delta_rate(current, base):
    """返回 (rate, total, delta_hits, delta_misses)；计数回退时退化为累计值。"""
    base_hits = int(base.get("hits", 0))
    base_misses = int(base.get("misses", 0))
    cur_hits, cur_misses = current["hits"], current["misses"]
    delta_hits = cur_hits - base_hits
    delta_misses = cur_misses - base_misses

    # 统计被清理或 ccache 大版本迁移可能使计数回退，此时基线不可比，退化为当前累计值。
    if delta_hits < 0 or delta_misses < 0:
        delta_hits, delta_misses = cur_hits, cur_misses

    total = delta_hits + delta_misses
    if total <= 0:
        return None, 0, delta_hits, delta_misses
    rate = delta_hits * 100.0 / total
    return rate, total, delta_hits, delta_misses


def evaluate():
    skipped_restore = (
        os.environ.get("SKIPPED_RESTORE", "").strip().lower() == "true"
    )

    # 熔断后的冷重建：本次没有恢复缓存，命中率必然接近 0。不能再按 low 处理，
    # 否则会“低命中 -> 跳过 -> 冷编译低命中”无限循环；编译成功后无条件重建基线。
    if skipped_restore:
        print(
            "本次为低命中熔断后的冷重建（SKIPPED_RESTORE=true，未还原 ccache）；"
            "编译成功后将无条件保存新基线，并把状态重置为 rebuild。"
        )
        write_outputs(
            {
                "rate": "",
                "low": "false",
                "save": "true",
                "verdict": "rebuild",
                "reason": "cold-rebuild",
            }
        )
        return 0

    current = read_stats()
    base = {"hits": 0, "misses": 0}
    try:
        base = json.loads(Path(BASE_FILE).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        pass

    if current is None:
        print("::warning::无法读取/解析 ccache 统计，本次不保存、不触发熔断")
        write_outputs(
            {
                "rate": "",
                "low": "false",
                "save": "false",
                "verdict": "unknown",
                "reason": "unavailable",
            }
        )
        return 0

    rate, total, delta_hits, delta_misses = _delta_rate(current, base)

    if rate is None or total < MIN_CALLS:
        print(
            f"本次可统计 ccache 调用仅 {total} 次（< {MIN_CALLS}），"
            "样本不足，不保存、不熔断"
        )
        write_outputs(
            {
                "rate": "",
                "low": "false",
                "save": "false",
                "verdict": "unknown",
                "reason": "insufficient",
            }
        )
        return 0

    low = rate < THRESHOLD
    if low:
        verdict, save, reason = "low", "false", "low-hit"
        action = "不保存快照，标记 low；下一次运行将跳过恢复并在冷编译后重建"
    else:
        verdict, save, reason = "ok", "true", "hit-enough"
        action = "保存滚动快照"

    print(
        f"本次 ccache：调用 {total} 次，命中 {delta_hits}，未命中 {delta_misses}，"
        f"命中率 {rate:.2f}%（低命中阈值 {THRESHOLD:g}%）-> {verdict}，{action}"
    )
    write_outputs(
        {
            "rate": f"{rate:.2f}",
            "low": "true" if low else "false",
            "save": save,
            "verdict": verdict,
            "reason": reason,
        }
    )
    return 0


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "evaluate"
    if mode == "baseline":
        return baseline()
    return evaluate()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # 任何意外都不影响编译与通知
        print(f"::warning::ccache 命中率统计异常（已忽略）: {exc!r}")
        try:
            write_outputs(
                {
                    "rate": "",
                    "low": "false",
                    "save": "false",
                    "verdict": "unknown",
                    "reason": "error",
                }
            )
        except Exception:
            pass
        sys.exit(0)
