#!/usr/bin/env python3
"""작업 보드: 상태 저장과 명령줄 도구. 사용법은 `board.py --help`."""
import argparse
import fcntl
import json
import os
import sys
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
PLAN = HERE / "plan.json"
STATE = Path(os.environ.get("BOARD_STATE", HERE / "state.json"))
MAX_EVENTS = 300


class BoardError(Exception):
    pass


def now():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def load_plan():
    return json.loads(PLAN.read_text(encoding="utf-8"))


def load_state():
    try:
        return json.loads(STATE.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {"tasks": {}, "agents": {}, "events": []}


@contextmanager
def edit_state():
    """여러 에이전트가 동시에 써도 기록이 사라지지 않도록 잠근다."""
    with open(STATE.with_suffix(".lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = load_state()
        yield state
        state["events"] = state["events"][-MAX_EVENTS:]
        tmp = STATE.with_suffix(".tmp")
        tmp.write_text(json.dumps(state, ensure_ascii=False, indent=1), encoding="utf-8")
        os.replace(tmp, STATE)


def add_event(state, agent, text):
    state["events"].append({"at": now(), "agent": agent, "text": text})


def agent_entry(state, agent):
    return state["agents"].setdefault(
        agent, {"active": {}, "runs": 0, "last": None, "files": []})


def task_state(state, tid):
    return state["tasks"].setdefault(
        tid, {"status": "todo", "progress": 0, "note": "", "updated": None})


# 명령: (허용되는 현재 상태, 바뀔 상태, 표시 이름)
MOVES = {
    "start": ({"todo", "blocked"}, "doing", "시작"),
    "progress": ({"doing"}, "doing", "진행"),
    "block": ({"todo", "doing"}, "blocked", "차단"),
    "review": ({"doing"}, "review", "리뷰 요청"),
    "approve": ({"review"}, "done", "승인·완료"),
    "reject": ({"review", "done"}, "doing", "수정 요청"),
}


def move(tid, action, percent=None, note=None):
    tasks = {t["id"]: t for t in load_plan()["tasks"]}
    if tid not in tasks:
        raise BoardError(f"없는 작업입니다: {tid}")
    allowed, target, label = MOVES[action]
    if action in ("block", "reject") and not note:
        raise BoardError(f"{action}에는 --note로 이유를 적어야 합니다")
    if percent is not None and not 0 <= percent <= 99:
        raise BoardError("진행률은 0~99입니다. 끝났으면 review를 사용하세요")
    with edit_state() as state:
        task = task_state(state, tid)
        if task["status"] not in allowed:
            raise BoardError(f"{tid}의 현재 상태({task['status']})에서는 {action}할 수 없습니다")
        if action == "start":
            waiting = [d for d in tasks[tid]["deps"]
                       if state["tasks"].get(d, {}).get("status") != "done"]
            if waiting:
                raise BoardError(f"선행 작업이 끝나지 않았습니다: {', '.join(waiting)}")
        task["status"] = target
        if percent is not None:
            task["progress"] = percent
        elif action in ("review", "approve"):
            task["progress"] = 100
        elif action == "reject":
            task["progress"] = 80
        if note is not None:
            task["note"] = note
        elif action == "start":
            task["note"] = ""
        task["updated"] = now()
        agent = "team-lead" if action in ("approve", "reject") else tasks[tid]["agent"]
        agent_entry(state, agent)["last"] = now()
        suffix = f" {percent}%" if percent is not None else ""
        add_event(state, agent, f"{tid} {label}{suffix}" + (f": {note}" if note else ""))


def snapshot():
    plan, state = load_plan(), load_state()
    blank = {"status": "todo", "progress": 0, "note": "", "updated": None}
    idle = {"active": {}, "runs": 0, "last": None, "files": []}
    for t in plan["tasks"]:
        t.update(state["tasks"].get(t["id"], blank))
    for a in plan["agents"]:
        a.update(state["agents"].get(a["id"], idle))
        a["active"] = len(a["active"])
    plan["events"] = state["events"][::-1]
    plan["generated"] = now()
    return plan


def main():
    p = argparse.ArgumentParser(description="작업 보드 상태 변경")
    sub = p.add_subparsers(dest="action", required=True)
    sub.add_parser("list", help="작업 목록")
    for action, (_, _, label) in MOVES.items():
        s = sub.add_parser(action, help=label)
        s.add_argument("task")
        s.add_argument("percent", type=int, **({} if action == "progress" else {"nargs": "?"}))
        s.add_argument("--note")
    a = p.parse_args()
    if a.action == "list":
        for t in snapshot()["tasks"]:
            print(f"{t['id']:4} {t['status']:8} {t['progress']:3}%  {t['agent']:15} "
                  f"{t['title']}  [선행: {','.join(t['deps']) or '-'}] {t['note']}")
        return
    try:
        move(a.task, a.action, a.percent, a.note)
    except BoardError as e:
        sys.exit(f"오류: {e}")
    print(f"{a.task}: {a.action} 반영")


if __name__ == "__main__":
    main()
