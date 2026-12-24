#!/usr/bin/env python3
"""Claude Code 훅: 에이전트 실행 상태와 수정 파일을 기록한다.

기록에 실패해도 개발 작업을 막지 않도록 항상 정상 종료한다.
파일 내용과 명령은 저장하지 않고 프로젝트 안의 상대 경로만 남긴다.
"""
import json
import sys
from pathlib import Path

import board


def handle(data):
    event = data.get("hook_event_name")
    agent = data.get("agent_type") or "team-lead"
    if agent not in {a["id"] for a in board.load_plan()["agents"]}:
        return
    agent_id = data.get("agent_id")
    with board.edit_state() as state:
        entry = board.agent_entry(state, agent)
        entry["last"] = board.now()
        if event == "SubagentStart":
            entry["active"][agent_id] = board.now()
            entry["runs"] += 1
            board.add_event(state, agent, "에이전트 실행 시작")
        elif event == "SubagentStop":
            entry["active"].pop(agent_id, None)
            board.add_event(state, agent, "에이전트 실행 종료")
        elif event == "PostToolUse":
            path = (data.get("tool_input") or {}).get("file_path")
            if path:
                try:
                    rel = str(Path(path).resolve().relative_to(board.HERE.parent))
                except ValueError:
                    return
                entry["files"] = ([rel] + [f for f in entry["files"] if f != rel])[:8]


if __name__ == "__main__":
    try:
        handle(json.load(sys.stdin))
    except Exception as e:
        print(f"dashboard hook: {e}", file=sys.stderr)
    sys.exit(0)
