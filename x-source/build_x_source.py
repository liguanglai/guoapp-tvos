#!/usr/bin/env python3
"""x-source 构建：grok bot 的 inbox JSON → x-source/x.m3u8。

规则见 x-source/README.md：
- 读 inbox/*.json（对象带 items，或纯数组），可加 --samples 用 samples/ 兜底；
- 按 tweetId 去重，fetchedAt（缺省用文件 mtime）新的覆盖旧的；
- kind == "ai" 剔除；kind 缺失保留并告警（--drop-unknown 改为剔除）；
- 顺序沿用 bot 给的顺序；
- --commit 时 git add/commit/push x.m3u8（与现有文件相比仅更新时间戳不同则跳过）。

只用标准库。幂等：同样的输入永远得到同样的 x.m3u8（除了 UPDATED 时间戳）。
"""

import argparse
import json
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_INBOX = ROOT / "x-source" / "inbox"
DEFAULT_SAMPLES = ROOT / "x-source" / "samples"
DEFAULT_OUT = ROOT / "x-source" / "x.m3u8"
LIST_URL = "https://x.com/i/lists/1900202714682056769"

VALID_KINDS = {"live", "ai"}


def read_items(path: Path):
    """返回 (items, fetchedAt, listId)。items 是 list[dict]。"""
    data = json.loads(path.read_text(encoding="utf-8"))
    fetched_at = ""
    list_id = ""
    if isinstance(data, dict):
        items = data.get("items")
        fetched_at = str(data.get("fetchedAt") or "").strip()
        list_id = str(data.get("listId") or "").strip()
        if items is None:
            raise ValueError(f"{path.name}: 对象里缺 items 数组")
    elif isinstance(data, list):
        items = data
    else:
        raise ValueError(f"{path.name}: 既不是对象也不是数组")
    if not isinstance(items, list):
        raise ValueError(f"{path.name}: items 不是数组")
    return items, fetched_at, list_id


def collect(inboxes: list[Path]):
    """合并所有 inbox 文件，按 tweetId 去重，保留最新。返回 (ordered_items, stats)。"""
    stats = {"files": 0, "records": 0, "invalid": 0, "ai": 0, "unknown": 0, "kept": 0}
    seen: dict[str, tuple[float, dict]] = {}
    order: list[str] = []
    for inbox in inboxes:
        if not inbox.is_dir():
            continue
        for path in sorted(inbox.glob("*.json")):
            try:
                items, fetched_at, list_id = read_items(path)
            except (ValueError, json.JSONDecodeError) as exc:
                print(f"  跳过 {path}: {exc}", file=sys.stderr)
                stats["invalid"] += 1
                continue
            stats["files"] += 1
            if list_id and list_id != "1900202714682056769":
                print(f"  警告 {path.name}: listId={list_id} 与约定不符", file=sys.stderr)
            mtime = path.stat().st_mtime
            stamp = fetched_at or datetime.fromtimestamp(mtime, tz=timezone.utc).isoformat()
            for item in items:
                if not isinstance(item, dict):
                    stats["invalid"] += 1
                    continue
                stats["records"] += 1
                tweet_id = str(item.get("tweetId") or "").strip()
                video_url = str(item.get("videoUrl") or "").strip()
                if not tweet_id or not video_url.startswith(("http://", "https://")):
                    stats["invalid"] += 1
                    continue
                kind = str(item.get("kind") or "").strip().lower()
                if kind not in VALID_KINDS:
                    kind = ""
                entry = dict(item)
                entry["tweetId"] = tweet_id
                entry["videoUrl"] = video_url
                entry["_kind"] = kind
                entry["_stamp"] = stamp
                if tweet_id in seen:
                    old_stamp, old = seen[tweet_id]
                    if stamp >= old_stamp:
                        order.remove(tweet_id)
                        order.append(tweet_id)
                        seen[tweet_id] = (stamp, entry)
                else:
                    seen[tweet_id] = (stamp, entry)
                    order.append(tweet_id)
    return [seen[tid] for tid in order], order, stats


def fallback_title(item: dict) -> str:
    title = str(item.get("title") or "").strip()
    if title:
        return title
    text = " ".join(str(item.get("text") or "").split())
    if text:
        return text[:60]
    author = str(item.get("author") or "").strip().lstrip("@")
    return f"@{author} 的视频" if author else "X 视频"


def one_line(value: str, limit: int = 120) -> str:
    text = " ".join(str(value or "").split())
    return text[:limit]


def render_m3u8(entries: list[dict], updated: str, list_id: str) -> str:
    lines = [
        "#EXTM3U",
        f"#EXT-X-LIST:{list_id or '1900202714682056769'}",
        f"#EXT-X-UPDATED:{updated}",
        f"#EXT-X-COUNT:{len(entries)}",
        f"#EXT-X-SOURCE:{LIST_URL}",
    ]
    for item in entries:
        duration = item.get("durationSec")
        try:
            seconds = max(0.0, float(duration))
        except (TypeError, ValueError):
            seconds = 0.0
        title = fallback_title(item)
        author = str(item.get("author") or "").strip().lstrip("@")
        label = f"{title} | @{author}" if author else title
        lines.append(f"#EXTINF:{seconds:g},{label}")
        lines.append(f"#EXT-X-VIDEO-ID:{item['tweetId']}")
        if author:
            lines.append(f"#EXT-X-AUTHOR:{author}")
        author_name = one_line(item.get("authorName"), 60)
        if author_name:
            lines.append(f"#EXT-X-AUTHOR-NAME:{author_name}")
        poster = str(item.get("poster") or "").strip()
        if poster.startswith(("http://", "https://")):
            lines.append(f"#EXT-X-POSTER:{poster}")
        tweet_url = str(item.get("tweetUrl") or "").strip()
        if not tweet_url:
            tweet_url = f"https://x.com/i/status/{item['tweetId']}"
        lines.append(f"#EXT-X-TWEET:{tweet_url}")
        text = one_line(item.get("text"))
        if text:
            lines.append(f"#EXT-X-TEXT:{text}")
        lines.append(str(item["videoUrl"]))
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="x-source：inbox → x.m3u8")
    parser.add_argument("--inbox", action="append", type=Path, help="inbox 目录（可多次）")
    parser.add_argument("--samples", action="store_true", help="合并 samples/ 目录（inbox 为空时兜底）")
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--drop-unknown", action="store_true", help="kind 缺失的视频也剔除（默认保留）")
    parser.add_argument("--commit", action="store_true", help="构建后 git add/commit/push x.m3u8")
    args = parser.parse_args()

    inboxes = args.inbox or [DEFAULT_INBOX]
    pairs, order, stats = collect(inboxes)
    if args.samples:
        sample_inbox = DEFAULT_SAMPLES
        sample_pairs, _, sample_stats = collect([sample_inbox])
        have = {entry["tweetId"] for _, entry in pairs}
        for _, entry in sample_pairs:
            if entry["tweetId"] not in have:
                pairs.append((entry["_stamp"], entry))
        for key in ("records", "invalid", "ai", "unknown"):
            stats[key] += sample_stats[key]
        stats["files"] += sample_stats["files"]

    if not pairs:
        print(f"inbox 为空：{', '.join(str(p) for p in inboxes)}"
              + (" 与 samples" if args.samples else "（加 --samples 用示例数据）"), file=sys.stderr)
        return 1

    kept: list[dict] = []
    for _, entry in pairs:
        kind = entry["_kind"]
        if kind == "ai":
            stats["ai"] += 1
            continue
        if kind == "":
            stats["unknown"] += 1
            if args.drop_unknown:
                continue
        stats["kept"] += 1
        kept.append(entry)

    if not kept:
        print("全部被剔除，x.m3u8 会是空的", file=sys.stderr)

    now = datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds")
    body = render_m3u8(kept, now, "1900202714682056769")
    if args.out.exists():
        old = args.out.read_text(encoding="utf-8")
        strip = lambda text: "\n".join(
            line for line in text.splitlines() if not line.startswith("#EXT-X-UPDATED:"))
        if strip(old) == strip(body):
            print(f"{args.out} 实质无变化（忽略更新时间戳），不落盘不提交")
            return 0
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(body, encoding="utf-8")
    print(f"写入 {args.out}：收录 {stats['kept']} 条"
          f"（AI 短剧剔除 {stats['ai']} 条，未分类保留 {stats['unknown']} 条，"
          f"无效记录 {stats['invalid']} 条，读取 {stats['files']} 个文件）")

    if args.commit:
        rel = args.out.relative_to(ROOT)
        subprocess.run(["git", "-C", str(ROOT), "add", str(rel)], check=True)
        diff = subprocess.run(["git", "-C", str(ROOT), "diff", "--cached", "--quiet"])
        if diff.returncode == 0:
            print("x.m3u8 无变化，不提交")
            return 0
        message = f"chore(x-source): 更新 X 源 M3U8（{stats['kept']} 条，{now}）"
        subprocess.run(["git", "-C", str(ROOT), "commit", "-m", message], check=True)
        subprocess.run(["git", "-C", str(ROOT), "push", "origin", "main"], check=True)
        print("已提交并推送")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
