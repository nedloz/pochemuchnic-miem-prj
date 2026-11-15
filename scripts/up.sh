#!/usr/bin/env bash
# Запуск из любого каталога: bash main/scripts/up.sh [--cpu]
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/docker.sh"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
cpu=0
case "${1:-}" in
    --cpu) cpu=1; shift ;;
    --help|-h) echo 'Использование: bash scripts/up.sh [--cpu]'; exit 0 ;;
esac
[[ $# == 0 ]] || { echo 'Использование: up.sh [--cpu]' >&2; exit 1; }
for tool in openssl python3; do
    command -v "$tool" >/dev/null || { echo "Не найден $tool; установите его и проверьте PATH" >&2; exit 1; }
done
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || { echo 'Нужен Python 3.9+' >&2; exit 1; }
docker_setup
docker compose version >/dev/null || { echo 'Нужен плагин Docker Compose v2+' >&2; exit 1; }
[[ -f .env ]] || { echo 'Нет .env: скопируйте .env.example в .env и настройте его (см. README.md).' >&2; exit 1; }
[[ -w .env ]] || { echo '.env недоступен для записи текущему пользователю. Исправьте владельца файла; не запускайте весь скрипт через sudo.' >&2; exit 1; }
# Проверяем наличие исходников подмодулей; сервисные .env не нужны.
for service in embedding-svc auth-svc library-svc chat-svc graph-rag-svc ingest-worker db-svc; do
    directory="services/$service"
    [[ -f "$directory/Dockerfile" ]] || { echo "Не загружен $directory: выполните git submodule update --init --recursive" >&2; exit 1; }
done

available=$(df -Pk . | awk 'NR==2 {print $4}')
(( available >= 2097152 )) || { echo "Нужно минимум 2 ГБ свободного места" >&2; exit 1; }

python3 scripts/migrate_env.py --apply
python3 scripts/gen_user_context_keys.py
python3 scripts/gen_redis_acl.py
python3 scripts/gen_minio_credentials.py
compose=(docker compose)
if (( cpu )); then
    files=$(docker compose config --environment | sed -n 's/^COMPOSE_FILE=//p')
    separator=$(docker compose config --environment | sed -n 's/^COMPOSE_PATH_SEPARATOR=//p')
    IFS="${separator:-:}" read -ra files <<< "${files:-docker-compose.yml}"
    for file in "${files[@]}"; do compose+=(-f "$file"); done
    compose+=(-f docker-compose.cpu.yml)
fi
"${compose[@]}" config --quiet

# Имена ролей берём из итоговой конфигурации, не исполняя .env как shell-код.
config=$("${compose[@]}" config --format json)
if python3 -c 'import json,sys; sys.exit("ssl_cert_file=/pki/tls.crt" not in json.load(sys.stdin)["services"]["postgres"].get("command", []))' <<< "$config"; then
    compose+=(--profile pki)
    config=$("${compose[@]}" config --format json)
    # Compose может менять имя проекта/тома; init.sh должен заполнить именно этот том.
    export PKI_CA_VOLUME
    PKI_CA_VOLUME=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["volumes"]["step_ca_data"]["name"])' <<< "$config")
    if [[ -d pki && ( ! -r pki || ! -x pki || ! -w pki ) ]]; then
        echo 'Каталог pki недоступен текущему пользователю. Исправьте владельца pki (см. README.md), затем повторите запуск.' >&2
        exit 1
    fi
    if [[ -f pki/root_ca.crt && ! -r pki/root_ca.crt ]]; then
        echo 'Нет прав чтения pki/root_ca.crt. Исправьте владельца/права файла (см. README.md).' >&2
        exit 1
    fi
    [[ -f pki/root_ca.crt ]] || bash scripts/pki/init.sh
    "${compose[@]}" up -d --wait --wait-timeout 120 step-ca
    identities=$(python3 -c '
import json, sys
c = json.load(sys.stdin)
seen = set()
for key, volume in c.get("volumes", {}).items():
    name = volume.get("name", "")
    if name.startswith("pki_certs_"):
        identity = name.removeprefix("pki_certs_")
        if identity in seen:
            continue
        seen.add(identity)
        uid = {"postgres": 999, "embedding-svc": 1000, "prometheus": 65534, "redis-exporter": 59000}.get(identity, 0)
        if key == "mtls_monitoring-db":
            uid = 65534
        print(identity, uid, uid)
' <<< "$config")
    while read -r identity uid gid; do
        [[ -n $identity ]] || continue
        volume="pki_certs_$identity"
        # Не создаём пустой том при проверке. Истёкшие сертификаты нельзя обновить
        # через renew: выдаём заново с помощью провизионера существующего CA.
        if ! { docker volume inspect "$volume" >/dev/null 2>&1 &&
            docker run --rm --user 0 --entrypoint sh -v "$volume:/certs:ro" \
                -v "$PWD/pki/root_ca.crt:/root_ca.crt:ro" smallstep/step-ca:0.30.2 -ec \
                'test -s /certs/tls.key; cmp /certs/root_ca.crt /root_ca.crt; step certificate verify /certs/tls.crt --roots /root_ca.crt >/dev/null; cat /certs/tls.crt' |
                openssl x509 -noout -checkend 3600 >/dev/null 2>&1; }; then
            bash scripts/pki/enroll.sh "$identity" --uid "$uid" --gid "$gid"
        fi
        # embedding-svc работает под appuser (1000), postgres — под 999.
        docker run --rm --user 0 --entrypoint sh -v "$volume:/certs" \
            smallstep/step-ca:0.30.2 -ec \
            'chown "$1:$2" /certs/tls.key; chmod 600 /certs/tls.key' sh "$uid" "$gid"
    done <<< "$identities"
fi

"${compose[@]}" up -d --build
# minio-init успешно завершается; Compose v5 может считать это ошибкой --wait.
expected=$("${compose[@]}" config --services)
for attempt in {1..240}; do
    if "${compose[@]}" ps -a --format json | python3 scripts/startup_state.py "$expected"; then break; fi
    (( attempt < 240 )) || {
        echo "Сервисы не готовы за 20 минут. Состояние и последние логи:" >&2
        "${compose[@]}" ps -a >&2 || true
        "${compose[@]}" logs --tail=50 >&2 || true
        exit 1
    }
    sleep 5
done
"${compose[@]}" ps
