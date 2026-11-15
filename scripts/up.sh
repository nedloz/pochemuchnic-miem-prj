#!/usr/bin/env bash
# Запуск из любого каталога: bash main/scripts/up.sh [--cpu]
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

docker info >/dev/null || {
    echo 'Нет доступа к Docker Engine. Запустите скрипт в терминале с доступом к Docker.' >&2
    exit 1
}
command -v openssl >/dev/null
command -v python3 >/dev/null

available=$(df -Pk . | awk 'NR==2 {print $4}')
(( available >= 2097152 )) || { echo "Нужно минимум 2 ГБ свободного места" >&2; exit 1; }

python3 scripts/gen_user_context_keys.py
python3 scripts/gen_redis_acl.py
compose=(docker compose)
if [[ "${1:-}" == --cpu ]]; then
    # Сохраняем файлы из .env, добавляя CPU-оверлей последним.
    files=$(docker compose config --environment | sed -n 's/^COMPOSE_FILE=//p')
    IFS=: read -ra files <<< "${files:-docker-compose.yml}"
    for file in "${files[@]}"; do compose+=(-f "$file"); done
    compose+=(-f docker-compose.cpu.yml)
    shift
fi
[[ $# == 0 ]] || { echo 'Использование: up.sh [--cpu]' >&2; exit 1; }
"${compose[@]}" config --quiet

# Имена ролей берём из итоговой конфигурации, не исполняя .env как shell-код.
config=$("${compose[@]}" config --format json)
if python3 -c 'import json,sys; sys.exit("ssl_cert_file=/pki/tls.crt" not in json.load(sys.stdin)["services"]["postgres"].get("command", []))' <<< "$config"; then
    [[ -f pki/root_ca.crt ]] || bash scripts/pki/init.sh
    "${compose[@]}" up -d --wait --wait-timeout 120 step-ca
    while read -r identity uid gid; do
        volume="pki_certs_$identity"
        # Не создаём пустой том при проверке. Истёкшие сертификаты нельзя обновить
        # через renew: выдаём заново с помощью провизионера существующего CA.
        if ! { docker volume inspect "$volume" >/dev/null 2>&1 &&
            docker run --rm --user 0 --entrypoint cat -v "$volume:/certs:ro" \
                smallstep/step-ca:0.30.2 /certs/tls.crt |
                openssl x509 -noout -checkend 3600 >/dev/null 2>&1; }; then
            bash scripts/pki/enroll.sh "$identity" --uid "$uid" --gid "$gid"
        fi
        # embedding-svc работает под appuser (1000), postgres — под 999.
        docker run --rm --user 0 --entrypoint sh -v "$volume:/certs" \
            smallstep/step-ca:0.30.2 -ec \
            'chown "$1:$2" /certs/tls.key; chmod 600 /certs/tls.key' sh "$uid" "$gid"
    done < <(python3 -c '
import json, sys
c = json.load(sys.stdin)
roles = c["services"]["postgres"]["environment"]
print("postgres 999 999")
for role in ("AUTH", "CHAT", "LIBRARY", "INGEST", "GRAPH", "DBSVC"):
    print(roles[role + "_DB_USER"], 0, 0)
for volume in c.get("volumes", {}).values():
    name = volume.get("name", "")
    if name.startswith("pki_certs_"):
        identity = name.removeprefix("pki_certs_")
        if identity in {"nginx", "auth-svc", "chat-svc", "library-svc", "db-svc", "graph-rag-svc", "embedding-svc", "ingest-worker", "redis", "minio", "ollama", "llm-proxy", "prometheus", "redis-exporter", "monitoring_user"}:
            uid = {"embedding-svc": 1000, "prometheus": 65534, "redis-exporter": 59000, "monitoring_user": 65534}.get(identity, 0)
            print(identity, uid, uid)
' <<< "$config")
fi

"${compose[@]}" up -d --build
# minio-init успешно завершается; Compose v5 может считать это ошибкой --wait.
for attempt in {1..240}; do
    if "${compose[@]}" ps -a --format json | python3 -c 'import json,sys; rows=[json.loads(l) for l in sys.stdin if l.strip()]; sys.exit(not rows or any((r.get("State") != "running" or r.get("Health") in ("starting", "unhealthy")) and not (r.get("State") == "exited" and r.get("ExitCode") == 0) for r in rows))'; then break; fi
    (( attempt < 240 )) || { echo "Сервисы не готовы" >&2; exit 1; }
    sleep 5
done
"${compose[@]}" ps
