#!/usr/bin/env python3
"""Read and update the fork's Markdown roadmap. No network or Git operations."""

import argparse
from collections import Counter
from dataclasses import dataclass
from datetime import date
from pathlib import Path
import re
import sys
import tempfile

ROADMAP = Path(__file__).resolve().parents[1] / "ROADMAP.md"
ACTIVE = {"进行中", "待验收"}
TRANSITIONS = {
    "start": ({"待办", "阻塞", "待验收"}, "进行中"),
    "block": ({"待办", *ACTIVE}, "阻塞"),
    "review": ({"进行中"}, "待验收"),
    "done": ({"待验收"}, "完成"),
}


@dataclass
class Batch:
    line: int
    key: str
    week: str
    state: str
    needs: str
    title: str
    acceptance: str

    def missing(self, items):
        if self.needs == "—":
            return []
        return [key for key in self.needs.split(",") if items[key].state != "完成"]


def parse(text):
    plan, sep, log = text.partition('<a id="history"></a>')
    if not sep or "| 日期 | 编号 | 状态 |" not in log:
        raise ValueError("未找到执行记录表")
    items = {}
    weeks = Counter()
    reading_batches = False
    for line, row in enumerate(plan.splitlines()):
        if row.startswith("| 编号 | 周次 |"):
            reading_batches = True
            continue
        if not row.startswith("|"):
            reading_batches = False
        if not reading_batches or row.startswith("| --- "):
            continue
        fields = [cell.strip() for cell in row.strip("| ").split("|")]
        if len(fields) != 6 or not all(fields) or not re.fullmatch(r"[BR]\d{3}", fields[0]):
            raise ValueError(f"第 {line + 1} 行格式有误")
        b = Batch(line, *fields)
        if b.key in items:
            raise ValueError(f"{b.key} 编号重复")
        if b.state == "暂缓":
            if b.week != "—":
                raise ValueError(f"{b.key} 暂缓项不能占用周次")
        else:
            if b.state not in {"待办", "阻塞", "完成", *ACTIVE}:
                raise ValueError(f"{b.key} 未知状态 {b.state}")
            if not re.fullmatch(r"W\d{2}", b.week) or b.week == "W00":
                raise ValueError(f"{b.key} 周次格式有误")
            if weeks and b.week < max(weeks):
                raise ValueError(f"{b.key} 周次未按时间顺序排列")
            weeks[b.week] += 1
            if weeks[b.week] > 2:
                raise ValueError(f"{b.week} 已超过两批")
        # Earlier rows only, so no cycle or forward reference can be scheduled.
        if b.needs != "—":
            for dep in b.needs.split(","):
                if dep not in items or (items[dep].state == "暂缓" and b.state != "暂缓"):
                    raise ValueError(f"{b.key} 前置批次不可用 {dep}")
        if b.state in ACTIVE | {"完成"} and b.missing(items):
            raise ValueError(f"{b.key} 前置未完成 {', '.join(b.missing(items))}")
        items[b.key] = b
    if not weeks:
        raise ValueError("未找到排期")
    if sum(b.state in ACTIVE for b in items.values()) > 1:
        raise ValueError("请先完成或标记阻塞当前批次")
    latest = {}
    for row in log.splitlines():
        if not row.startswith("|") or row.startswith(("| 日期 ", "| --- ")):
            continue
        fields = [cell.strip() for cell in row.strip("| ").split("|")]
        if len(fields) != 5 or not all(fields):
            raise ValueError("执行记录需包含日期、编号、状态、记录人和说明")
        day, key, state, _, message = fields
        date.fromisoformat(day)
        if key == "基线":
            continue
        if key not in items:
            raise ValueError(f"执行记录含未知编号 {key}")
        latest[key] = (state, message)
    for b in items.values():
        recorded = latest.get(b.key, (None,))[0]
        if recorded != b.state and (recorded or b.state not in {"待办", "暂缓"}):
            raise ValueError(f"{b.key} 状态与执行记录不一致")
    return items, latest


def show(b, items):
    missing = b.missing(items)
    print(f"{b.key}  {b.week}  {b.state}  {b.title}")
    print(f"  验收  {b.acceptance}")
    if missing:
        print("  等待  " + ", ".join(missing))


def status(items, latest):
    counts = Counter(b.state for b in items.values())
    print(f"已完成 {counts['完成']}/{len(items) - counts['暂缓']} 批  "
          f"阻塞 {counts['阻塞']}  暂缓 {counts['暂缓']}")
    for b in items.values():
        if b.state == "阻塞":
            print(f"阻塞  {b.key}  {latest[b.key][1]}")
    active = next((b for b in items.values() if b.state in ACTIVE), None)
    if active:
        show(active, items)
        print("  记录  " + latest[active.key][1])
        return
    for b in items.values():
        if b.state == "待办" and not b.missing(items):
            print("下一批")
            show(b, items)
            return
    print("请先解除阻塞" if counts["阻塞"] else "已排期批次全部完成")


def update(text, items, args):
    if args.key not in items:
        raise ValueError(f"未知编号 {args.key}")
    b = items[args.key]
    allowed, target = TRANSITIONS[args.action]
    if b.state not in allowed:
        raise ValueError(f"{b.key} 当前为{b.state}，不能切换为{target}")
    note = args.note.strip()
    if not note and args.action == "start" and b.state == "待办":
        note = b.title
    author = args.by.strip()
    if not note or not author or any(c in note + author for c in "|\r\n"):
        raise ValueError("请填写单行说明和记录人，不能含竖线")
    rows = text.rstrip().splitlines()
    rows[b.line] = f"| {b.key} | {b.week} | {target} | {b.needs} | {b.title} | {b.acceptance} |"
    rows.append(f"| {date.today()} | {b.key} | {target} | {author} | {note} |")
    changed = "\n".join(rows) + "\n"
    parse(changed)
    return changed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action")
    commands.add_parser("status")
    commands.add_parser("check")
    commands.add_parser("week").add_argument("week")
    for action in TRANSITIONS:
        command = commands.add_parser(action)
        command.add_argument("key")
        command.add_argument("note", nargs="?", default="")
        command.add_argument("--by", default="Codex")
    args = parser.parse_args()
    text = ROADMAP.read_text(encoding="utf-8")
    items, latest = parse(text)
    if args.action == "check":
        print(f"校验通过，共 {len(items)} 批")
    elif args.action == "week":
        matches = [b for b in items.values() if b.week == args.week]
        if not matches:
            raise ValueError(f"未找到周次 {args.week}")
        for b in matches:
            show(b, items)
    elif args.action in TRANSITIONS:
        changed = update(text, items, args)
        with tempfile.TemporaryDirectory(dir=ROADMAP.parent) as folder:
            draft = Path(folder) / ROADMAP.name
            draft.write_text(changed, encoding="utf-8")
            if ROADMAP.read_text(encoding="utf-8") != text:
                raise ValueError("路线图已被其他操作更新，请重新读取")
            draft.replace(ROADMAP)
        print(f"{args.key} 已更新为{TRANSITIONS[args.action][1]}")
        status(*parse(changed))
    else:
        status(items, latest)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        sys.exit(str(error))
