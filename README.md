# Запуск проекта

Нужны Git, Bash, Python 3.9+, OpenSSL, Docker с Linux-контейнерами и Compose v2+
с поддержкой `!reset` (для CPU-оверлея). В Linux установите Docker Engine и плагин
Compose; в macOS — Docker Desktop. В Windows используйте WSL2: установите
Git/Python/OpenSSL внутри дистрибутива, включите Docker Desktop → Resources →
WSL Integration и клонируйте проект в Linux-каталог, например `~/dev`, а не `/mnt/c`.
Команды ниже выполняются в Bash, не в PowerShell/cmd. Git Bash не является
проверенной средой запуска; для Windows основной вариант — WSL2.
Запустите Docker Engine/Desktop до запуска проекта. На macOS Docker CLI должен
быть в PATH; скрипт также ищет его в стандартном каталоге Docker Desktop/Homebrew.

## 1. Клонирование и настройка

```bash
git clone --recurse-submodules https://github.com/nedloz/pochemuchnic-miem-prj.git
cd pochemuchnic-miem-prj
# Если репозиторий уже клонирован без подмодулей:
git submodule update --init --recursive
cp .env.example .env
```

README находится в корне Git-репозитория. Если ваш checkout вложен в каталог
`main/`, сначала перейдите в `main/`; все команды ниже выполняются из него.
Настройте `.env`: замените пароли БД, `DBSVC_ADMIN_TOKEN`, при использовании
мониторинга — пароли Grafana и monitoring_user. Для ответов через внешний LLM
укажите `ROUTER_KEY`; адрес и модель роутера описаны в
[infra/llm-proxy/README.md](infra/llm-proxy/README.md).
MinIO-ключи вместо слабых значений и Redis-пароли скрипт создаст сам.
Для стека используется только этот `.env`. Локальные `services/*/.env` и их
примеры больше не нужны. Настройки сервисов находятся в секциях `AUTH_*`,
`CHAT_*`, `GRAPH_*`, `EMBEDDING_*`, `INGEST_*`, `LIBRARY_*`, `DBSVC_*` основного
`.env.example`. Compose переименовывает их в переменные приложения и передаёт
каждому контейнеру только нужные параметры. Общие БД/MinIO-настройки остаются общими.
`AUTH_SECRET_KEY` — секрет подписи JWT; для нового развёртывания задайте случайное
значение (например, `openssl rand -hex 32`).

При обновлении существующего checkout выполните:

```bash
python3 scripts/migrate_env.py          # отчёт, без значений секретов
python3 scripts/migrate_env.py --apply  # перенос и резервная копия
```

`up.sh` также запускает миграцию автоматически. Основной `.env` имеет приоритет;
настройки сервисов переносятся, отсутствующие значения дополняются из примера.
Исходные файлы сохраняются в `secrets/env-backups/<дата>/` с правами `600`, затем
сервисные `.env` удаляются. Повторный запуск ничего не меняет. Многострочные
значения требуют ручного переноса: скрипт остановится до изменений.
Параметры старого LLM-провайдера и другие неиспользуемые ключи остаются в резервной
копии, а не в окружении контейнеров. Итоги сверки —
[docs/environment.md](docs/environment.md).
Для изменения пароля роли в существующей БД одной правки `.env` недостаточно:
порядок применения описан в [infra/db/README.md](infra/db/README.md).

Для полного стека с сертификатами и мониторингом добавьте в `.env`:

```dotenv
COMPOSE_FILE=docker-compose.yml:docker-compose.pki.yml:docker-compose.mtls.yml:docker-compose.observability.yml:docker-compose.observability.mtls.yml:docker-compose.observability.dbcert.yml
COMPOSE_PROFILES=pki,observability
PROMETHEUS_CONFIG=prometheus.mtls.yml
```

Для входа сервисов в БД именно по сертификатам добавьте также
`AUTH_DB_AUTH=cert`, `CHAT_DB_AUTH=cert`, `LIBRARY_DB_AUTH=cert`,
`INGEST_DB_AUTH=cert`, `GRAPH_DB_AUTH=cert`, `DBSVC_DB_AUTH=cert` — каждую
переменную отдельной строкой. На существующей БД изменения ролей применяются
через `infra/db/init/roles/sync.sql`, см. [infra/db/README.md](infra/db/README.md).

Для запуска без мониторинга оставьте только первые три Compose-файла и профиль
`pki`. Для простого запуска без TLS достаточно исходного `.env.example`;
сертификаты в этом режиме не выпускаются. `.env` не нужно выполнять через `source`.

## 2. Запуск и автоматический выпуск сертификатов

```bash
bash scripts/up.sh --cpu
# С NVIDIA GPU и настроенным NVIDIA Container Toolkit:
# bash scripts/up.sh
```

Запускайте от своего пользователя. В Linux скрипт сначала проверяет обычный
доступ к Docker, затем для локального Unix-сокета пробует `sudo` и при необходимости
просит пароль. Только Docker-команды получают повышенные права; `.env`, секреты
и файлы CA создаются от вашего пользователя. Docker context и настройки подключения
сохраняются. При запуске через `sudo bash ...` скрипт возвращается к исходному
пользователю. Скрипт продлевает sudo-сессию перед Docker-командами и при её истечении
может повторно запросить пароль; для запуска без терминала заранее настройте
доступ к Docker.
Для удалённых SSH/TCP-подключений sudo автоматически не используется: настройте
доступ текущего пользователя. Bind mounts PKI предполагают локальный Docker Engine
или Docker Desktop с доступом к каталогу проекта; удалённый Engine этим сценарием
не поддерживается.

При подключённом PKI-оверлее скрипт создаст CA, запустит `step-ca`, выпустит
сертификаты PostgreSQL, ролей БД и сервисов и включит профиль `pki` для их
автоматического продления. Отсутствующие, недействительные и истекающие в течение
часа сертификаты перевыпускаются. Существующий CA и тома данных не удаляются.
Закрытые ключи сервисов находятся в Docker volumes с нужными UID и правами `600`;
читать их через sudo на хосте для запуска не требуется.

После создания CA сохраните `pki/root/` в защищённом офлайн-хранилище и удалите
этот каталог с рабочей машины. Оставьте `pki/root_ca.crt` и Docker volume CA:
они нужны для дальнейшего запуска и выдачи сертификатов. Не используйте `init.sh
--force` для обычного перезапуска — он заменяет центр сертификации.

CPU-флаг отключает GPU только у embedding-svc. Профиль `llm` с локальной Ollama
требует GPU; на CPU используйте внешний роутер. Первая загрузка моделей требует
сети и может быть долгой. Скрипт ждёт готовности после сборки около 20 минут;
успех проверки не подтверждает доступность внешнего LLM с вашим API-ключом.
Минимальная проверка диска — 2 ГиБ в каталоге проекта; образам, моделям и диску
Docker Desktop понадобится дополнительное место.

Интерфейс: http://localhost (порт `NGINX_PORT` из `.env`).

## 3. Ручная выдача и диагностика

Команды ниже используют тот же выбор Docker/context/sudo:

```bash
# После автоматического запуска CA уже готов; повторно init не нужен.
bash scripts/pki/enroll.sh chat-svc
bash scripts/pki/enroll.sh postgres --uid 999 --gid 999
# Создать CA отдельно, только если его ещё нет:
# bash scripts/pki/init.sh
# bash scripts/docker.sh compose --profile pki up -d --wait step-ca

bash scripts/docker.sh compose ps -a
bash scripts/docker.sh compose logs --tail=100
# Остановить с сохранением данных:
bash scripts/docker.sh compose stop
```

Повторный запуск: `bash scripts/up.sh --cpu` (или без флага для GPU).
Для диагностики CPU-конфигурации добавляйте те же `-f`, что указаны в
`COMPOSE_FILE`, и последним `-f docker-compose.cpu.yml`.
Подробнее о SAN, сертификатах ролей и ротации — в
[infra/pki/README.md](infra/pki/README.md).

Если файлы остались от прежнего запуска целиком под root, сначала исправьте
владельца **только файлов проекта** (Linux/WSL, из корня репозитория):

```bash
sudo chown -R "$(id -u):$(id -g)" pki secrets
sudo chown "$(id -u):$(id -g)" .env
```

Указывайте только существующие пути. Владельцев внутри Docker volumes этой
командой менять не нужно. Ошибка отсутствия Docker означает проблему CLI/PATH;
ошибка недоступности Engine — остановленный Docker, неверный context, сокет или
подключение. При таймауте запуска скрипт выводит состояния контейнеров и последние
логи; команды логов могут содержать данные приложения, учитывайте это при передаче.
