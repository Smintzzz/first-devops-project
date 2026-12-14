#!/usr/bin/env bash
# ============================================================
# scripts/setup.sh — подготовка учебной машины под DevOps
# ОС: Ubuntu 22.04/24.04, Debian 12, WSL2 (Ubuntu)
# Свойство: ИДЕМПОТЕНТНОСТЬ — повторный запуск безопасен,
#           уже сделанное не переделывается.
# Запуск:   ./scripts/setup.sh [--mirrors] [--remove-old]
#   --mirrors     добавить зеркала Docker Hub (актуально для РФ)
#   --remove-old  удалить конфликтующие пакеты (docker.io и др.)
# Переменные: GIT_NAME="Sergey" GIT_EMAIL="me@mail.ru" ./scripts/setup.sh
# ============================================================

set -euo pipefail
# -e: выйти при ошибке любой команды
# -u: ошибка при обращении к необъявленной переменной
# -o pipefail: конвейер падает, если упала любая его часть

trap 'printf "\n[x] Ошибка на строке %s. Скрипт остановлен.\n" "$LINENO" >&2' ERR

# ---------- Вспомогательные функции ----------
log()  { printf '\n=== %s ===\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

# ---------- Разбор аргументов ----------
MIRRORS=0
REMOVE_OLD=0
RESTART_DOCKER=0

for arg in "$@"; do
  case "$arg" in
    --mirrors)    MIRRORS=1 ;;
    --remove-old) REMOVE_OLD=1 ;;
    -h|--help)    sed -n '2,12p' "$0"; exit 0 ;;
    *)            die "Неизвестный аргумент: $arg (см. --help)" ;;
  esac
done

# ---------- Шаг 0. Проверки окружения ----------
log "0/7 Проверки окружения"

# Права: если мы уже root — sudo не нужен, иначе проверяем его наличие
if [[ $EUID -eq 0 ]]; then
  SUDO=""
else
  command -v sudo >/dev/null 2>&1 || die "Нет sudo. Запусти от root или установи sudo."
  SUDO="sudo"
  sudo -v || die "Не удалось получить права sudo (неверный пароль?)"
fi

# Дистрибутив: скрипт только для Debian-семейства
[[ -r /etc/os-release ]] || die "Нет /etc/os-release — это точно Linux?"
. /etc/os-release                      # подгружает переменные ID, VERSION_CODENAME и др.
case "${ID:-}" in
  ubuntu|debian) ;;
  *) die "Скрипт для Ubuntu/Debian, у тебя ID=${ID:-unknown}. Для Rocky/RHEL нужен dnf-вариант." ;;
esac
command -v apt-get >/dev/null 2>&1 || die "Нет apt-get — не Debian/Ubuntu?"

# WSL определяется по строке microsoft в /proc/version
if grep -qi microsoft /proc/version 2>/dev/null; then IS_WSL=1; else IS_WSL=0; fi
# systemd активен, если существует этот каталог
if [[ -d /run/systemd/system ]]; then HAVE_SYSTEMD=1; else HAVE_SYSTEMD=0; fi

printf 'Дистрибутив: %s %s | WSL: %s | systemd: %s\n' \
  "$ID" "${VERSION_CODENAME:-?}" "$IS_WSL" "$HAVE_SYSTEMD"

# ---------- Шаг 1. Базовые пакеты ----------
log "1/7 Базовые пакеты"
# apt-get, а не apt: у apt нестабильный CLI-интерфейс, в скриптах принято apt-get
$SUDO apt-get update
$SUDO apt-get install -y git curl ca-certificates gnupg

# ---------- Шаг 2. Настройка Git ----------
log "2/7 Настройка Git"
# Имя/почту не перезаписываем, если уже заданы — это и есть идемпотентность
if [[ -z "$(git config --global user.name || true)" ]]; then
  if [[ -n "${GIT_NAME:-}" ]]; then
    git config --global user.name "$GIT_NAME"
  else
    warn "user.name пуст. Задай: git config --global user.name \"Sergey\""
  fi
fi
if [[ -z "$(git config --global user.email || true)" ]]; then
  if [[ -n "${GIT_EMAIL:-}" ]]; then
    git config --global user.email "$GIT_EMAIL"
  else
    warn "user.email пуст. Задай: git config --global user.email \"you@example.com\""
  fi
fi
# Эти параметры безопасны для повторной записи
git config --global init.defaultBranch main
git config --global core.autocrlf input
git config --global core.editor nano
git config --global --list

# ---------- Шаг 3. Конфликтующие пакеты ----------
log "3/7 Проверка старых пакетов Docker"
CONFLICTS=()
for p in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
  if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "ok installed"; then
    CONFLICTS+=("$p")
  fi
done
if (( ${#CONFLICTS[@]} > 0 )); then
  if (( REMOVE_OLD )); then
    warn "Удаляю конфликтующие пакеты: ${CONFLICTS[*]}"
    $SUDO apt-get remove -y "${CONFLICTS[@]}"
  else
    die "Найдены: ${CONFLICTS[*]}. Они конфликтуют с docker-ce.
    Перезапусти с --remove-old, если согласен их удалить.
    Данные в /var/lib/docker при remove НЕ удаляются."
  fi
else
  echo "Конфликтующих пакетов нет."
fi

# ---------- Шаг 4. Docker Engine ----------
log "4/7 Docker Engine"
if command -v docker >/dev/null 2>&1; then
  echo "Docker уже установлен: $(docker --version) — пропускаю установку."
else
  # 4.1 GPG-ключ репозитория
  $SUDO install -m 0755 -d /etc/apt/keyrings
  if [[ ! -s /etc/apt/keyrings/docker.asc ]]; then
    # -f fail on HTTP error, -s silent, -S show error, -L follow redirects
    # -o (а не "> файл"): редирект выполняется от ТВОЕГО юзера, а не от root
    $SUDO curl -fsSL "https://download.docker.com/linux/$ID/gpg" \
      -o /etc/apt/keyrings/docker.asc
    $SUDO chmod a+r /etc/apt/keyrings/docker.asc
  else
    echo "Ключ репозитория уже на месте — не качаю заново."
  fi

  # 4.2 Файл репозитория: пишем во временный, кладём только если отличается
  TMP_SRC="$(mktemp)"
  cat > "$TMP_SRC" <<EOF
Types: deb
URIs: https://download.docker.com/linux/$ID
Suites: ${UBUNTU_CODENAME:-$VERSION_CODENAME}
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  if ! $SUDO cmp -s "$TMP_SRC" /etc/apt/sources.list.d/docker.sources; then
    $SUDO install -m 0644 "$TMP_SRC" /etc/apt/sources.list.d/docker.sources
    echo "Репозиторий Docker подключён."
  else
    echo "Репозиторий уже подключён идентично — не трогаю."
  fi
  rm -f "$TMP_SRC"

  # 4.3 Установка
  $SUDO apt-get update
  $SUDO apt-get install -y \
    docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin
  RESTART_DOCKER=1
fi

# ---------- Шаг 5. Группа docker ----------
log "5/7 Группа docker"
TARGET_USER="${SUDO_USER:-$USER}"   # если запускали через sudo — берём исходного юзера
if id -nG "$TARGET_USER" | grep -qw docker; then
  echo "Пользователь $TARGET_USER уже в группе docker."
else
  $SUDO usermod -aG docker "$TARGET_USER"   # -a ОБЯЗАТЕЛЬНО: без него -G затрёт все группы
  warn "Группа docker ≈ root-права на хосте. На учебных ВМ ок, на боевых — осознанное решение."
  warn "Чтобы группа применилась: перелогинься или выполни 'newgrp docker'."
fi

# ---------- Шаг 6. Зеркала и запуск демона ----------
log "6/7 Запуск Docker"
if (( MIRRORS )); then
  if [[ -s /etc/docker/daemon.json ]]; then
    warn "/etc/docker/daemon.json уже есть — НЕ перезаписываю. Допиши registry-mirrors вручную."
  else
    $SUDO install -m 0755 -d /etc/docker
    $SUDO tee /etc/docker/daemon.json >/dev/null <<'EOF'
{
  "registry-mirrors": ["https://mirror.gcr.io", "https://dockerhub.timeweb.cloud"]
}
EOF
    echo "Зеркала Docker Hub прописаны (список со временем меняется)."
    RESTART_DOCKER=1
  fi
fi

if (( HAVE_SYSTEMD )); then
  $SUDO systemctl enable --now docker     # enable: автозапуск, --now: запустить сразу
  if (( RESTART_DOCKER )); then $SUDO systemctl restart docker; fi
  systemctl is-active docker
else
  warn "systemd не активен (типично для WSL без systemd)."
  $SUDO service docker start || warn "Не удалось стартовать демон через service."
  cat <<'HINT'
Чтобы включить systemd в WSL навсегда:
  sudo nano /etc/wsl.conf      → добавить:
      [boot]
      systemd=true
  затем в PowerShell:  wsl --shutdown
HINT
fi

# ---------- Шаг 7. Проверки ----------
log "7/7 Проверки"
git --version
$SUDO docker --version
$SUDO docker compose version

if docker info >/dev/null 2>&1; then
  docker run --rm hello-world || warn "hello-world не скачался: проверь сеть/зеркала (--mirrors)."
else
  warn "Демон недоступен текущему пользователю. Выполни 'newgrp docker' и повтори проверку."
fi

log "ГОТОВО"
cat <<EOF
Git:    $(git --version)
Docker: $($SUDO docker --version 2>/dev/null || echo 'не установлен')

Дальше:
  1) newgrp docker            # или перелогиниться
  2) docker run hello-world   # ожидаем "Hello from Docker!"
  3) git add scripts/setup.sh && git commit -m "feat: add idempotent setup script"
EOF
