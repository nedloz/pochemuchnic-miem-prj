#!/usr/bin/env python3
"""Проверка compose ps: JSON-массив и JSON Lines, включая отсутствующие сервисы."""
import json
import sys


def ready(text, expected):
    try:
        rows = json.loads(text)
    except ValueError:
        rows = [json.loads(line) for line in text.splitlines() if line.strip()]
    if isinstance(rows, dict):
        rows = [rows]
    if not isinstance(rows, list) or not rows:
        return False
    found = set()
    for row in rows:
        service = row.get("Service")
        if service not in expected:
            continue
        found.add(service)
        if service in {"minio-init", "ollama-init"}:
            if row.get("State") != "exited" or str(row.get("ExitCode")) != "0":
                return False
        elif row.get("State") != "running" or row.get("Health") not in (None, "", "healthy"):
            return False
    return found == expected


if __name__ == "__main__":
    try:
        sys.exit(0 if ready(sys.stdin.read(), set(sys.argv[1].splitlines())) else 1)
    except (ValueError, TypeError, KeyError):
        sys.exit(1)
