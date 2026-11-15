#!/usr/bin/env bash
# Общий транспорт Docker. Файлы проекта всегда обрабатывает исходный пользователь.
if [[ ${EUID:-$(id -u)} == 0 && -n ${SUDO_USER:-} && ${SUDO_USER} != root ]]; then
    exec sudo -u "$SUDO_USER" -H bash "$0" "$@"
fi

# Git Bash/MSYS меняет /certs и другие пути внутри контейнеров на Windows-пути.
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' ;;
esac

docker_setup() {
    [[ ${PROJECT_DOCKER_READY:-} == 1 ]] && return 0
    local candidate endpoint variable
    PROJECT_DOCKER_BIN=$(type -P docker || true)
    if [[ -z $PROJECT_DOCKER_BIN ]]; then
        for candidate in /usr/local/bin/docker /opt/homebrew/bin/docker /Applications/Docker.app/Contents/Resources/bin/docker; do
            if [[ -x $candidate ]]; then PROJECT_DOCKER_BIN=$candidate; break; fi
        done
    fi
    [[ -n $PROJECT_DOCKER_BIN ]] || {
        echo 'Docker CLI не найден. Установите Docker Engine + Compose v2 (Linux) или Docker Desktop (macOS/Windows); проверьте PATH. В Windows рекомендуется WSL2 с Docker integration.' >&2
        return 1
    }
    PROJECT_DOCKER_PREFIX=()
    if ! "$PROJECT_DOCKER_BIN" info >/dev/null 2>&1; then
        endpoint=${DOCKER_HOST:-$("$PROJECT_DOCKER_BIN" context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)}
        # sudo имеет смысл только для локального Unix-сокета на Linux.
        if [[ $(uname -s) == Linux && $endpoint == unix://* && -S ${endpoint#unix://} ]] && command -v sudo >/dev/null; then
            echo 'Docker недоступен пользователю; проверяю доступ через sudo (может потребоваться пароль).' >&2
            sudo -v || {
                echo 'Не удалось получить sudo-доступ к Docker. Выполните sudo -v в обычном терминале или настройте доступ пользователя к Docker; файлы проекта должны оставаться доступны этому пользователю.' >&2
                return 1
            }
            PROJECT_DOCKER_PREFIX=(sudo -n env)
            for variable in DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH DOCKER_API_VERSION $(compgen -A variable COMPOSE_); do
                if declare -p "$variable" >/dev/null 2>&1; then PROJECT_DOCKER_PREFIX+=("$variable=${!variable}"); fi
            done
            PROJECT_DOCKER_PREFIX+=("$PROJECT_DOCKER_BIN" --config "${DOCKER_CONFIG:-$HOME/.docker}")
            # Сохраняем текущий context из пользовательского config, а не root.
            if ! "${PROJECT_DOCKER_PREFIX[@]}" info >/dev/null 2>&1; then
                echo 'Docker недоступен и через sudo. Проверьте Docker Engine, context и права на сокет.' >&2
                return 1
            fi
        else
            "$PROJECT_DOCKER_BIN" info >/dev/null || true
            echo 'Docker Engine недоступен. Запустите Docker Engine/Desktop, проверьте docker context ls и DOCKER_HOST. Для WSL включите integration; для SSH/TCP проверьте подключение и ключи.' >&2
            return 1
        fi
    else
        PROJECT_DOCKER_PREFIX=("$PROJECT_DOCKER_BIN")
    fi
    PROJECT_DOCKER_READY=1
}

docker() {
    docker_setup || return 1
    if [[ ${PROJECT_DOCKER_PREFIX[0]} == sudo ]] && ! sudo -n -v 2>/dev/null; then
        echo 'Срок sudo-доступа истёк; подтвердите доступ к Docker повторно.' >&2
        sudo -v || return 1
    fi
    "${PROJECT_DOCKER_PREFIX[@]}" "$@"
}
