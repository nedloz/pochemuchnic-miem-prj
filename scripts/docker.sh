#!/usr/bin/env bash
# Диагностика/ручные операции с тем же context и sudo, что у up.sh.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/docker.sh"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
docker_setup
docker "$@"
