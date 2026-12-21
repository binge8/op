#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
编译失败时，从 build.log 中截取“报错那一步”的日志，写入文本文件，
供 qw-nf 的 file-path 作为企业微信文件附件发送。

只负责“截取什么”，不负责网络发送（发送统一由 qw-nf 完成）。

截取策略：
- 并行 make 输出多包交错；失败后工作流会用 `make -j1 V=s` 串行重试，
  其输出顺序清晰、失败即停，优先只截取该重试段（SERIAL_RETRY_BEGIN 之后）。
- 范围：失败包/目标的递归 make 入口（找不到时退化为错误诊断前若干行）
  到该段末尾，并对行数与字节数设上限，避免产出整份巨型日志。
- 任何异常都只告警并以 0 退出，避免影响后续通知步骤。

环境变量：
  GITHUB_WORKSPACE  工作区根（build.log 与输出文件所在目录）
  FIRENAME          变体名（用于输出文件名）
"""

import os
import re
import sys
from datetime import datetime, timedelta, timezone

MAX_BYTES = 900_000        # 片段正文上限（约 0.9MB，远低于企微素材 20MB 限制）
MAX_LINES = 6000          # 片段最大行数
BACK_LINES = 4000         # 向前寻找“步骤入口”的最大回溯行数
CONTEXT_BEFORE = 200      # 找不到步骤入口时，错误诊断前保留的行数
SERIAL_MARK = "===== SERIAL_RETRY_BEGIN ====="

# make 递归错误：make[2]: *** [package/foo/compile] Error 2
RE_MAKE_TARGET_ERR = re.compile(r"\*\*\*\s*\[([^\]]+)\]\s*Error\s*\d+")
RE_MAKE_ERR = re.compile(r"\*\*\*.*Error\s*\d+")
# OpenWrt 包失败：ERROR: package/foo failed to build.
RE_PKG_FAIL = re.compile(r"ERROR:\s*package/(\S+?)\s+(?:.*)?failed", re.IGNORECASE)
# 编译器/构建工具诊断
RE_DIAG = re.compile(r"(?:fatal error\s*:|error\s*:|FAILED\s*:|ninja:\s*build stopped)", re.IGNORECASE)
# 递归 make 进入某一步：Entering directory '...' 或 make[3] -C package/foo compile
RE_ENTRY = re.compile(
    r"(?:Entering directory\s+['\"]?.+?['\"]?\s*$)"
    r"|(?:make\[\d+\]\s+-C\s+\S+)"
)
# 工作流写入的阶段分隔：===== STAGE: 下载 dl =====
STAGE_MARK = "===== STAGE:"
RE_STAGE = re.compile(r"^=+\s*STAGE:\s*(.+?)\s*=+\s*$")


def read_lines(path):
    if not path or not os.path.exists(path):
        return []
    with open(path, "rb") as fp:
        return fp.read().decode("utf-8", "replace").splitlines()


def locate_segment(lines):
    """返回用于分析的 (行列表, 该段在原日志中的起始下标)。优先串行重试段。"""
    mark = -1
    for i, line in enumerate(lines):
        if SERIAL_MARK in line:
            mark = i
    if mark >= 0:
        return lines[mark + 1:], mark + 1
    return lines, 0


def last_stage(lines):
    """整份日志中最后一个 STAGE 标记的阶段名（编译串行重试段内不含该标记）。"""
    name = ""
    for x in lines:
        m = RE_STAGE.match(x)
        if m:
            name = m.group(1).strip()
    return name


def find_anchor(seg):
    """确定错误锚点行号与失败目标名。"""
    target = ""

    target_hits = [i for i, x in enumerate(seg) if RE_MAKE_TARGET_ERR.search(x)]
    pkg_hits = [i for i, x in enumerate(seg) if RE_PKG_FAIL.search(x)]
    err_hits = [i for i, x in enumerate(seg) if RE_MAKE_ERR.search(x)]
    diag_hits = [i for i, x in enumerate(seg) if RE_DIAG.search(x)]

    if target_hits:
        idx = target_hits[-1]
        m = RE_MAKE_TARGET_ERR.search(seg[idx])
        if m:
            target = m.group(1).strip()
    elif pkg_hits:
        idx = pkg_hits[-1]
        m = RE_PKG_FAIL.search(seg[idx])
        if m:
            target = "package/" + m.group(1).strip()
    elif err_hits:
        idx = err_hits[-1]
    elif diag_hits:
        idx = diag_hits[-1]
    else:
        idx = len(seg) - 1 if seg else 0

    # 编译器诊断通常位于 make Error 汇总行之前；以最后一个诊断为锚点，
    # 向前找“步骤入口”时更可能定位到真正产出错误的编译步骤。
    anchor = diag_hits[-1] if diag_hits else idx
    return max(0, min(anchor, len(seg) - 1)), target


def extract(lines):
    """截取失败步骤正文，返回 (正文, 元信息 dict)。"""
    total = len(lines)
    stage = last_stage(lines)
    seg, base = locate_segment(lines)
    if not seg:
        return "", {"target": "", "range": (0, 0), "total": total, "empty": True}

    anchor, target = find_anchor(seg)

    # 从错误锚点向上找最近的阶段起点或递归 make 入口，作为截取起点
    start = max(0, anchor - CONTEXT_BEFORE)
    lo = max(0, anchor - BACK_LINES)
    for i in range(anchor, lo - 1, -1):
        if STAGE_MARK in seg[i] or RE_ENTRY.search(seg[i]):
            start = i
            break

    # 串行模式失败即停，保留到段尾（通常只剩若干父 make 的 Error 汇总）
    end = len(seg)
    chosen = seg[start:end]

    if len(chosen) > MAX_LINES:
        chosen = chosen[-MAX_LINES:]
        start = end - MAX_LINES

    body = "\n".join(chosen).strip("\n")
    raw = body.encode("utf-8", "replace")
    if len(raw) > MAX_BYTES:
        body = raw[-MAX_BYTES:].decode("utf-8", "ignore")

    meta = {
        "target": target,
        "range": (base + start + 1, base + end),
        "total": total,
        "empty": False,
        "serial": base > 0,
        "stage": stage,
    }
    return body, meta


def build_file(variant, body, meta, out_path):
    now = datetime.now(timezone(timedelta(hours=8))).strftime("%Y-%m-%d %H:%M:%S UTC+8")
    rng = meta["range"]
    stage = meta.get("stage") or "未识别"
    if meta.get("serial"):
        source = "编译串行 V=s 重试段"
    elif meta.get("stage"):
        source = f"{meta['stage']} 阶段"
    else:
        source = "构建日志"
    header = (
        "===== OpenWrt 构建报错日志（自动截取） =====\n"
        f"变体: {variant}\n"
        f"时间: {now}\n"
        f"失败阶段: {stage}\n"
        f"失败目标: {meta['target'] or '未识别（请参考下方错误上下文）'}\n"
        f"来源: {source} 第 {rng[0]}-{rng[1]} 行（整份日志共 {meta['total']} 行）\n"
        "说明: 仅截取失败阶段/步骤附近输出；完整实时日志见对应 GitHub Actions 运行。\n"
        "============================================\n\n"
    )
    with open(out_path, "w", encoding="utf-8") as fp:
        fp.write(header + body + "\n")
    return os.path.getsize(out_path)


def main():
    # 任何意外都不让该步骤以非零码影响后续通知
    try:
        workspace = os.getenv("GITHUB_WORKSPACE", ".")
        variant = re.sub(r"[^A-Za-z0-9_.-]", "_", os.getenv("FIRENAME", "firmware"))
        src = os.path.join(workspace, "build.log")
        out_path = os.path.join(workspace, f"error-step-{variant}.txt")

        lines = read_lines(src)
        if not lines:
            print("::warning::未找到 build.log 或内容为空，无法截取报错步骤")
            return 0

        body, meta = extract(lines)
        if not body:
            print("::warning::未能从日志中提取有效错误片段")
            return 0

        size = build_file(variant, body, meta, out_path)
        print(f"已截取报错步骤: {out_path}（{size} 字节，目标={meta['target'] or '未知'}）")
    except Exception as exc:  # noqa: BLE001
        print(f"::warning::截取报错步骤异常（已忽略）: {exc!r}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
