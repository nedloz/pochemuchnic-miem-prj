#!/usr/bin/env python3
"""Объединить старые services/*/.env в корневой .env без вывода секретов.

По умолчанию — только отчёт. --apply сохраняет резервные копии в secrets/,
переносит настройки, дополняет значения из .env.example и удаляет старые .env.
Корневые значения имеют приоритет. Docker и сторонние Python-пакеты не нужны.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import shutil
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OBSOLETE_ROOT = {"GRAPH_RAG_WITH_LOCAL_LLM"}
# Эти параметры уже перекрывались Compose; их локальные значения не были активны.
MANAGED = {
    "DATABASE_URL", "POSTGRES_URL", "POSTGRES_HOST", "POSTGRES_PORT", "POSTGRES_DB",
    "POSTGRES_USER", "POSTGRES_PASSWORD", "REDIS_URL", "SERVICE_NAME", "APP_HOST", "APP_PORT",
    "INTERNAL_AUTH_MODE", "EMBEDDER_MODEL_NAME", "EMBEDDING_DIM", "EMBEDDING_SVC_URL",
    "GRAPH_RAG_URL", "AUTH_PROFILE_URL", "LLM_STREAM_URL", "LLM_CANCEL_URL", "LLM_BASE_URL",
    "CHAT_WS_URL", "S3_ENDPOINT", "S3_ACCESS_KEY", "S3_SECRET_KEY",
}


def read_env(path):
    """Сохраняем правую часть буквально: кавычки, $, # и интерполяцию Compose.

    Многострочные значения намеренно не переписываем автоматически.
    """
    values = {}
    if not path.exists():
        return values
    for number, line in enumerate(path.read_text(encoding="utf-8-sig").splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        match = re.fullmatch(r"\s*(?:export\s+)?([A-Za-z_]\w*)\s*=(.*)", line)
        if not match:
            raise ValueError(f"{path}:{number}: неподдерживаемый формат; перенесите многострочные значения вручную")
        key, raw = match.groups()
        if raw.startswith(("'", '"')):
            quote = raw[0]
            if not re.search(r"(?<!\\)" + re.escape(quote) + r"(?:\s*(?:#.*)?)$", raw[1:]):
                raise ValueError(f"{path}:{number}: незакрытая/многострочная строка; требуется ручной перенос")
        values[key] = raw
    return values


def mappings(compose):
    """Названия корневых переменных берём из Compose, без второй таблицы соответствий."""
    result = {}
    service = None
    for line in compose.splitlines():
        match = re.fullmatch(r"  ([a-z][a-z0-9-]*):", line)
        if match:
            service = match[1]
            result.setdefault(service, {})
        match = re.fullmatch(r"      ([A-Z][A-Z0-9_]*): \$\{([A-Z][A-Z0-9_]*)(?::-[^\n]*)?\}", line)
        if match and service:
            result[service][match[1]] = match[2]
    return result


def migrate(root, apply=False):
    target = root / ".env"
    if not target.is_file():
        raise ValueError("Нет основного .env: сначала скопируйте .env.example в .env")
    example = read_env(root / ".env.example")
    current = read_env(target)
    table = mappings((root / "docker-compose.yml").read_text())
    sources = {root / "services" / name / ".env": fields for name, fields in table.items()
               if (root / "services" / name / ".env").is_file()}
    additions, warnings = {}, []
    for path, fields in sources.items():
        for key, raw in read_env(path).items():
            if key in MANAGED or key.startswith("MINIO_") and key not in fields:
                continue
            name = fields.get(key)
            if not name or name not in example:
                warnings.append(f"{path.parent.name}: {key} не используется стеком (остаётся в резервной копии)")
            elif name in current:
                if current[name] != raw:
                    warnings.append(f"{path.parent.name}: {key} — приоритет у основного {name}")
            else:
                additions[name] = raw
    # Исправление старой опечатки с сохранением индивидуального DSN.
    old_name = "INGESTWOKRER_DATABASE_URL"
    if old_name in current and "INGEST_DATABASE_URL" not in current:
        additions["INGEST_DATABASE_URL"] = current[old_name]
    for name, raw in example.items():
        if name not in current and name not in additions:
            additions[name] = raw
    text = target.read_text(encoding="utf-8-sig")
    if old_name in current:
        text = re.sub(r"^\s*" + old_name + r"=.*(?:\n|$)", "", text, flags=re.M)
    for name in OBSOLETE_ROOT & current.keys():
        text = re.sub(r"^\s*" + re.escape(name) + r"=.*(?:\n|$)", "", text, flags=re.M)
        warnings.append(f"Основной {name} больше не используется (остаётся в резервной копии)")
    if additions:
        text = text.rstrip() + "\n\n# Настройки, перенесённые/добавленные scripts/migrate_env.py\n"
        text += "".join(f"{name}={raw}\n" for name, raw in additions.items())
    changed = text != target.read_text(encoding="utf-8-sig")
    for warning in warnings:
        print(warning)
    print(f"ENV: новых параметров {len(additions)}, локальных файлов {len(sources)}" + (" (проверка без изменений)" if not apply else ""))
    if not apply or not (changed or sources):
        return
    backup = root / "secrets" / "env-backups" / datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
    backup.mkdir(parents=True, mode=0o700)
    for source in [target, *sources]:
        destination = backup / source.relative_to(root)
        destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        shutil.copyfile(source, destination)
        destination.chmod(0o600)
    if changed:
        descriptor, temporary = tempfile.mkstemp(prefix=".env-", dir=root)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as output:
                output.write(text)
            os.replace(temporary, target)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    # Удаляем только после успешной записи корневого файла и всех резервных копий.
    for source in sources:
        source.unlink()
    print(f"ENV: сохранено в {target}; резервная копия: {backup}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    try:
        migrate(ROOT, args.apply)
    except (ValueError, OSError) as error:
        parser.exit(1, f"ENV: {error}\n")


if __name__ == "__main__":
    main()
