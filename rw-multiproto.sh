#!/usr/bin/env bash
# =============================================================================
#  rw-multiproto.sh — мультипротокольная нода Remnawave поверх установки eGames
#
#  Запускать на НОДЕ (root), которая уже поставлена скриптом eGames
#  (remnawave-reverse-proxy → «Установить ноду», вариант Nginx) и подключена
#  к панели. Скрипт:
#    * находит self-steal домен и сертификат eGames (/opt/remnanode/nginx.conf);
#    * генерирует ключи прямо бинарником Xray из контейнера remnanode;
#    * монтирует сертификаты и сайт-заглушку в remnanode (override-файл,
#      docker-compose.yml от eGames не трогается);
#    * дописывает управляемый блок в nginx.conf (порт 80 + опционально CDN);
#    * открывает порты в ufw, включает BBR и буферы UDP для QUIC;
#    * собирает профиль Xray для панели и проверяет его `xray run -test`;
#    * печатает настройки хостов для панели.
#
#  Хосты (до 5 на ноду):
#    1. VLESS + REALITY + Vision        TCP 443   (основной, домашний интернет)
#    2. VLESS + XHTTP + REALITY + Enc   TCP 8443  (мобильный, мало TLS-рукопожатий)
#    3. VLESS + gRPC + REALITY          TCP 2083  (запасной TCP, понимают почти все клиенты)
#    4. Hysteria2 (+ salamander опц.)   UDP 443   (быстрый, если UDP не режут)
#    5. VLESS + XHTTP через CDN + Enc   TCP 443   (опц., если IP ноды заблокирован)
#
#  Повторный запуск идемпотентен: ключи хранятся в /opt/remnanode/multiproto,
#  новые генерируются только с --regen.
# =============================================================================
set -Eeuo pipefail

SCRIPT_VERSION="1.1.0"

NODE_DIR="${NODE_DIR:-/opt/remnanode}"
STATE_DIR="$NODE_DIR/multiproto"
SECRETS_FILE="$STATE_DIR/secrets.env"
PROFILE_FILE="$STATE_DIR/profile.json"
HOSTS_FILE="$STATE_DIR/hosts.txt"
NGINX_CONF="$NODE_DIR/nginx.conf"
OVERRIDE_FILE="$NODE_DIR/docker-compose.override.yml"
SYSCTL_FILE="/etc/sysctl.d/99-rw-multiproto.conf"
RENEW_HOOK="/etc/letsencrypt/renewal-hooks/deploy/90-rw-multiproto-restart-node.sh"
NODE_CONTAINER="${NODE_CONTAINER:-remnanode}"
NODE_SERVICE="${NODE_SERVICE:-remnanode}"          # имя сервиса в docker-compose.yml
NGINX_CONTAINER="${NGINX_CONTAINER:-remnawave-nginx}"
# Команда Xray; для отладки можно подменить: XRAY_CMD="/path/to/xray"
XRAY_CMD="${XRAY_CMD:-docker exec -i $NODE_CONTAINER xray}"

MARK_BEGIN="# >>> rw-multiproto managed block (do not edit by hand)"
MARK_END="# <<< rw-multiproto managed block"
OVERRIDE_MARK="# rw-multiproto: generated file"

# ---------- параметры по умолчанию ----------
XHTTP_PORT=8443
ENABLE_GRPC=1
GRPC_PORT=2083
GRPC_SET=0                    # gRPC задан флагом — не спрашивать
CDN_DOMAIN=""
CDN_MODE="packet-up"          # packet-up (совместим с любым CDN) | stream-up (нужен gRPC в CDN)
ENABLE_HY2=1
HY2_OBFS="none"               # none | salamander
BLOCK_RU=1
ALLOW_DOMAINS=()              # исключения из блока РФ (страница подписки, проверка IP и т.п.)
BLOCK_TORRENT=1               # трекеры, DHT-бутстрап и стандартные порты торрент-клиентов
TORRENT_PORTS="6881-6889,6969,51413"
HAS_TRACKER_GEOSITE=1         # уточняется проверкой geosite.dat ноды
ENABLE_PORT80=1
FINGERPRINT="firefox"         # только для подсказки по хостам
NODE_NAME=""
REGEN=0
RENDER_ONLY=0
ASSUME_YES=0
FORCE_OVERRIDE=0
DO_ROLLBACK=0

# ---------- вывод ----------
if [[ -t 1 ]]; then
  C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[36m'; C_0=$'\e[0m'
else
  C_R=""; C_G=""; C_Y=""; C_B=""; C_0=""
fi
info() { printf '%s[*]%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }
trap 'die "Ошибка в строке $LINENO: $BASH_COMMAND"' ERR

usage() {
  cat <<EOF
rw-multiproto.sh v$SCRIPT_VERSION — мультипротокольная нода Remnawave (поверх eGames)

Использование: sudo bash rw-multiproto.sh [опции]

  --xhttp-port N         TCP-порт для VLESS+XHTTP+REALITY (по умолчанию $XHTTP_PORT)
  --grpc-port N          TCP-порт для VLESS+gRPC+REALITY (по умолчанию $GRPC_PORT)
  --no-grpc              не создавать хост gRPC
                         (без этих флагов и без -y скрипт спросит, включать ли gRPC)
  --cdn-domain DOMAIN    включить хост XHTTP через CDN (домен, проксируемый CDN на эту ноду)
  --cdn-mode MODE        packet-up (по умолчанию) | stream-up
  --no-hy2               не создавать Hysteria2
  --hy2-obfs MODE        none (по умолчанию, выглядит как HTTP/3) | salamander
  --no-block-ru          не блокировать на ноде российские IP/домены
  --allow-domain DOMAIN  пускать DOMAIN (и поддомены) через ноду несмотря на блок РФ;
                         можно указать несколько раз (например, страница подписки)
  --no-torrent-block     не добавлять правила против трекеров/DHT/портов торрентов
                         (базовое правило по протоколу bittorrent остаётся)
  --no-port80            не поднимать редирект 80 -> 443 в nginx
  --fp NAME              fingerprint для подсказки по хостам (по умолчанию $FINGERPRINT)
  --name NAME            префикс тегов инбаундов (по умолчанию — первая метка домена)
  --regen                сгенерировать новые ключи/пути (старые подписки перестанут работать)
  --render-only          только собрать профиль и подсказки, ничего не менять в системе
  --force-override       перезаписать чужой docker-compose.override.yml (с бэкапом)
  --rollback             откатить изменения скрипта
  -y, --yes              не задавать вопросов
  -h, --help             эта справка
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --xhttp-port)     XHTTP_PORT="${2:?}"; shift 2 ;;
    --grpc-port)      GRPC_PORT="${2:?}"; GRPC_SET=1; shift 2 ;;
    --no-grpc)        ENABLE_GRPC=0; GRPC_SET=1; shift ;;
    --cdn-domain)     CDN_DOMAIN="${2:?}"; shift 2 ;;
    --cdn-mode)       CDN_MODE="${2:?}"; shift 2 ;;
    --no-hy2)         ENABLE_HY2=0; shift ;;
    --hy2-obfs)       HY2_OBFS="${2:?}"; shift 2 ;;
    --no-block-ru)    BLOCK_RU=0; shift ;;
    --allow-domain)   ALLOW_DOMAINS+=("${2:?}"); shift 2 ;;
    --no-torrent-block) BLOCK_TORRENT=0; shift ;;
    --no-port80)      ENABLE_PORT80=0; shift ;;
    --fp)             FINGERPRINT="${2:?}"; shift 2 ;;
    --name)           NODE_NAME="${2:?}"; shift 2 ;;
    --regen)          REGEN=1; shift ;;
    --render-only)    RENDER_ONLY=1; shift ;;
    --force-override) FORCE_OVERRIDE=1; shift ;;
    --rollback)       DO_ROLLBACK=1; shift ;;
    -y|--yes)         ASSUME_YES=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    *) die "Неизвестный параметр: $1 (см. --help)" ;;
  esac
done

# ---------- проверки параметров ----------
[[ "$XHTTP_PORT" =~ ^[0-9]+$ ]] && (( XHTTP_PORT > 0 && XHTTP_PORT < 65536 )) || die "--xhttp-port: неверный порт"
(( XHTTP_PORT != 443 && XHTTP_PORT != 80 && XHTTP_PORT != 2222 )) || die "--xhttp-port не может быть 80/443/2222"
if (( ENABLE_GRPC )); then
  if ! [[ "$GRPC_PORT" =~ ^[0-9]+$ ]] || (( GRPC_PORT < 1 || GRPC_PORT > 65535 )); then
    die "--grpc-port: неверный порт"
  fi
  (( GRPC_PORT != 443 && GRPC_PORT != 80 && GRPC_PORT != 2222 )) || die "--grpc-port не может быть 80/443/2222"
  (( GRPC_PORT != XHTTP_PORT )) || die "--grpc-port совпадает с --xhttp-port"
fi
[[ "$CDN_MODE" == "packet-up" || "$CDN_MODE" == "stream-up" ]] || die "--cdn-mode: packet-up или stream-up"
[[ "$HY2_OBFS" == "none" || "$HY2_OBFS" == "salamander" ]] || die "--hy2-obfs: none или salamander"
for d in "${ALLOW_DOMAINS[@]}"; do
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] \
    || die "--allow-domain: неверный домен '$d'"
done
if [[ -n "$CDN_DOMAIN" ]]; then
  [[ "$CDN_DOMAIN" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] \
    || die "--cdn-domain: неверный домен"
fi

# Включать ли gRPC: спрашиваем, если не задано флагами и нет -y (по умолчанию — да)
ask_grpc() {
  (( ASSUME_YES || GRPC_SET )) && return 0
  local ans=""
  read -r -p "Включить хост gRPC + REALITY (TCP $GRPC_PORT, запасной для клиентов без XHTTP)? [Y/n]: " ans || true
  case "$ans" in
    n|N|no|No|NO|н|Н|нет|Нет|НЕТ) ENABLE_GRPC=0; info "Хост gRPC настроен не будет" ;;
    *) ENABLE_GRPC=1 ;;
  esac
}

confirm() {
  (( ASSUME_YES )) && return 0
  local ans
  read -r -p "$1 [y/N]: " ans
  [[ "$ans" =~ ^[YyДд]$ ]]
}

# ---------- утилиты ----------
need_root() { [[ $EUID -eq 0 ]] || die "Запустите от root (sudo)."; }

ensure_tools() {
  local missing=()
  for t in jq openssl awk sed ss; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  if ((${#missing[@]})); then
    info "Устанавливаю: ${missing[*]}"
    apt-get update -qq && apt-get install -y -qq jq openssl gawk sed iproute2 >/dev/null
  fi
  command -v docker >/dev/null 2>&1 || die "docker не найден — это точно нода eGames?"
}

container_running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || true)" == "true" ]]
}

container_state() {
  docker inspect -f '{{.State.Status}} (рестартов: {{.RestartCount}})' "$1" 2>/dev/null || echo "не найден"
}

# Найти контейнеры ноды и nginx, если имена отличаются от стандартных eGames
detect_containers() {
  local c
  if ! docker inspect "$NODE_CONTAINER" >/dev/null 2>&1; then
    c="$(docker ps -a --format '{{.Names}} {{.Image}}' | awk '$2 ~ /^remnawave\/node(:|$)/ {print $1; exit}')"
    if [[ -n "$c" ]]; then
      warn "Контейнер '$NODE_CONTAINER' не найден, использую контейнер ноды '$c'"
      NODE_CONTAINER="$c"
      [[ "$XRAY_CMD" == "docker exec -i remnanode xray" ]] && XRAY_CMD="docker exec -i $NODE_CONTAINER xray"
    fi
  fi
  if ! docker inspect "$NGINX_CONTAINER" >/dev/null 2>&1; then
    c="$(docker ps -a --format '{{.Names}} {{.Image}}' | awk '$2 ~ /^nginx(:|$)/ {print $1; exit}')"
    [[ -n "$c" ]] && { warn "Контейнер '$NGINX_CONTAINER' не найден, использую '$c'"; NGINX_CONTAINER="$c"; }
  fi
  # Имя сервиса ноды в compose (для override-файла)
  c="$(awk '
      /^services:/ {s=1; next}
      s && /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ {svc=$1; sub(/:$/, "", svc)}
      s && /image:[[:space:]]*remnawave\/node/ {print svc; exit}
    ' "$NODE_DIR/docker-compose.yml" 2>/dev/null || true)"
  [[ -n "$c" ]] && NODE_SERVICE="$c"
  return 0
}

explain_node_down() {
  echo
  warn "Состояние контейнера '$NODE_CONTAINER': $(container_state "$NODE_CONTAINER")"
  echo "Все контейнеры:"
  docker ps -a --format '  {{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null || true
  echo
  echo "Последние строки лога ноды:"
  docker logs --tail 25 "$NODE_CONTAINER" 2>&1 | sed 's/^/  /' || true
  echo
  echo "Попробуйте: cd $NODE_DIR && docker compose up -d && docker compose ps"
  echo "Если контейнер называется иначе: NODE_CONTAINER=<имя> bash $0"
}

# Конфиг nginx без нашего управляемого блока
nginx_conf_without_block() {
  awk -v b="$MARK_BEGIN" -v e="$MARK_END" '
    $0 == b {skip=1; next}
    $0 == e {skip=0; next}
    !skip {print}
  ' "$NGINX_CONF"
}

# Записать файл, сохранив inode (nginx.conf примонтирован в контейнер файлом)
write_in_place() { cat "$2" > "$1"; }

backup_once() {
  local f="$1" dst
  [[ -f "$f" ]] || return 0
  mkdir -p "$STATE_DIR/backup"
  dst="$STATE_DIR/backup/$(basename "$f").orig"
  [[ -f "$dst" ]] || cp -a "$f" "$dst"
  cp -a "$f" "$STATE_DIR/backup/$(basename "$f").$(date +%Y%m%d-%H%M%S)"
}

rand_hex() { openssl rand -hex "$1"; }
rand_pass() { openssl rand -base64 33 | tr -d '/+=\n' | cut -c1-32; }
rand_port() { echo $(( 20000 + $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 25000 )); }
rand_path() { printf '/%s' "$(openssl rand -hex 8)"; }

# ---------- обнаружение установки eGames ----------
detect_egames() {
  [[ -f "$NODE_DIR/docker-compose.yml" ]] || die "Нет $NODE_DIR/docker-compose.yml — сначала поставьте ноду скриптом eGames."
  [[ -f "$NGINX_CONF" ]] || die "Нет $NGINX_CONF — поддерживается только вариант eGames с Nginx."
  grep -q 'unix:/dev/shm/nginx.sock' "$NGINX_CONF" || die "В $NGINX_CONF нет unix:/dev/shm/nginx.sock — это не self-steal нода eGames."

  local clean
  clean="$(nginx_conf_without_block)"

  SELFSTEAL_DOMAIN="${SELFSTEAL_DOMAIN:-$(awk '
      $1 == "server_name" { for (i = 2; i <= NF; i++) { v = $i; gsub(/;/, "", v); if (v != "_" && v != "") { print v; exit } } }
    ' <<<"$clean")}"
  [[ -n "$SELFSTEAL_DOMAIN" ]] || die "Не удалось найти self-steal домен в $NGINX_CONF (задайте SELFSTEAL_DOMAIN=...)."

  CERT_LINEAGE="${CERT_LINEAGE:-$(sed -n 's#.*ssl_certificate[[:space:]]\{1,\}"\{0,1\}/etc/nginx/ssl/\([^/"]*\)/fullchain\.pem.*#\1#p' <<<"$clean" | head -n1)}"
  if [[ -z "$CERT_LINEAGE" ]]; then
    local base="${SELFSTEAL_DOMAIN#*.}" d
    for d in "$SELFSTEAL_DOMAIN" "$base"; do
      [[ -f "/etc/letsencrypt/live/$d/fullchain.pem" ]] && { CERT_LINEAGE="$d"; break; }
    done
  fi
  [[ -n "$CERT_LINEAGE" ]] || die "Не удалось определить сертификат (задайте CERT_LINEAGE=имя каталога в /etc/letsencrypt/live)."

  CERT_FULLCHAIN="/etc/letsencrypt/live/$CERT_LINEAGE/fullchain.pem"
  CERT_KEY="/etc/letsencrypt/live/$CERT_LINEAGE/privkey.pem"
  if (( ! RENDER_ONLY )); then
    [[ -f "$CERT_FULLCHAIN" && -f "$CERT_KEY" ]] || die "Нет файлов сертификата в /etc/letsencrypt/live/$CERT_LINEAGE"
  fi

  if [[ -z "$NODE_NAME" ]]; then
    NODE_NAME="$(cut -d. -f1 <<<"$SELFSTEAL_DOMAIN" | tr -c 'A-Za-z0-9\n' '-' )"
  fi
  NODE_NAME="$(tr -c 'A-Za-z0-9_\n-' '-' <<<"$NODE_NAME")"

  TAG_VISION="${NODE_NAME}-VLESS-REALITY-VISION"
  TAG_XR="${NODE_NAME}-VLESS-XHTTP-REALITY"
  TAG_GRPC="${NODE_NAME}-VLESS-GRPC-REALITY"
  TAG_HY2="${NODE_NAME}-HYSTERIA2"
  TAG_CDN="${NODE_NAME}-VLESS-XHTTP-CDN"

  ok "Self-steal домен: $SELFSTEAL_DOMAIN, сертификат: $CERT_LINEAGE"
}

# Покрывает ли сертификат домен (точное совпадение или *.parent)
cert_covers() {
  local domain="$1" sans
  sans="$(openssl x509 -in "$CERT_FULLCHAIN" -noout -ext subjectAltName 2>/dev/null | tr ',' '\n' | sed -n 's/.*DNS:\([^[:space:]]*\).*/\1/p')"
  grep -qxF "$domain" <<<"$sans" && return 0
  grep -qxF "*.${domain#*.}" <<<"$sans"
}

check_cert() {
  [[ -f "$CERT_FULLCHAIN" ]] || return 0
  local nb na life left
  nb="$(openssl x509 -in "$CERT_FULLCHAIN" -noout -startdate | cut -d= -f2)"
  na="$(openssl x509 -in "$CERT_FULLCHAIN" -noout -enddate | cut -d= -f2)"
  life=$(( ( $(date -d "$na" +%s) - $(date -d "$nb" +%s) ) / 86400 ))
  left=$(( ( $(date -d "$na" +%s) - $(date +%s) ) / 86400 ))
  info "Сертификат: срок жизни ${life} дн., осталось ${left} дн."
  (( life >= 20 )) || warn "Сертификат короткоживущий (${life} дн.). По сообщениям, ТСПУ считает такие сертификаты признаком прокси — используйте обычный профиль Let's Encrypt."
  (( left >= 7 )) || warn "Сертификат скоро истекает — проверьте продление certbot."
  cert_covers "$SELFSTEAL_DOMAIN" || warn "Сертификат не покрывает $SELFSTEAL_DOMAIN — Hysteria2 будет с ошибкой проверки."
}

# ---------- генерация секретов ----------
gen_x25519_private() {
  local out key
  out="$($XRAY_CMD x25519 </dev/null)" || die "Не удалось выполнить '$XRAY_CMD x25519'"
  key="$(awk -F': *' 'tolower($1) ~ /^private ?key$/ {print $2; exit}' <<<"$out" | tr -d '[:space:]')"
  [[ "$key" =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Неожиданный вывод xray x25519: $out"
  printf '%s' "$key"
}

# VLESS Encryption: берём вариант с аутентификацией X25519 (короткие ссылки;
# сам обмен ключами ML-KEM-768 постквантовый в любом случае)
gen_vless_decryption() {
  local out dec
  out="$($XRAY_CMD vlessenc </dev/null)" || die "Не удалось выполнить '$XRAY_CMD vlessenc' (нужен Xray >= 25.8)"
  dec="$(awk '
      /Authentication: X25519/ {f=1; next}
      f && /"decryption"/ { sub(/.*"decryption": *"/, ""); sub(/".*/, ""); print; exit }
    ' <<<"$out")"
  [[ "$dec" == mlkem768x25519plus.* ]] || die "Неожиданный вывод xray vlessenc: $out"
  printf '%s' "$dec"
}

load_or_gen_secrets() {
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  if [[ -f "$SECRETS_FILE" && $REGEN -eq 0 ]]; then
    # shellcheck disable=SC1090
    source "$SECRETS_FILE"
    info "Использую сохранённые ключи из $SECRETS_FILE"
  elif [[ -f "$SECRETS_FILE" ]]; then
    cp -a "$SECRETS_FILE" "$SECRETS_FILE.$(date +%Y%m%d-%H%M%S).bak"
    warn "--regen: генерирую новые ключи (старые клиентские ссылки перестанут работать)"
  fi

  if [[ $REGEN -eq 1 || ! -f "$SECRETS_FILE" ]] && ! $XRAY_CMD version </dev/null >/dev/null 2>&1; then
    die "Xray недоступен ('$XRAY_CMD version'). Нужен запущенный контейнер $NODE_CONTAINER."
  fi

  if (( REGEN )); then
    unset VISION_PRIVKEY VISION_SID1 VISION_SID2 XR_PRIVKEY XR_SID1 XR_DECRYPTION XR_PATH \
          GRPC_PRIVKEY GRPC_SID1 GRPC_SERVICE CDN_DECRYPTION CDN_PATH CDN_LOCAL_PORT HY2_OBFS_PASSWORD
  fi

  # Заполнить переменную, если пусто; ошибка генератора останавливает скрипт
  fill() {
    local var="$1" val; shift
    [[ -n "${!var:-}" ]] && return 0
    val="$("$@")" || exit 1
    [[ -n "$val" ]] || die "Пустое значение для $var"
    printf -v "$var" '%s' "$val"
  }
  fill VISION_PRIVKEY    gen_x25519_private
  fill VISION_SID1       rand_hex 8
  fill VISION_SID2       rand_hex 4
  fill XR_PRIVKEY        gen_x25519_private
  fill XR_SID1           rand_hex 8
  fill XR_DECRYPTION     gen_vless_decryption
  fill XR_PATH           rand_path
  fill GRPC_PRIVKEY      gen_x25519_private
  fill GRPC_SID1         rand_hex 8
  fill GRPC_SERVICE      rand_hex 8
  fill CDN_DECRYPTION    gen_vless_decryption
  fill CDN_PATH          rand_path
  fill CDN_LOCAL_PORT    rand_port
  fill HY2_OBFS_PASSWORD rand_pass

  umask 077
  {
    echo "# rw-multiproto secrets — НЕ публикуйте. Сгенерировано $(date -Is)"
    for v in VISION_PRIVKEY VISION_SID1 VISION_SID2 XR_PRIVKEY XR_SID1 XR_DECRYPTION XR_PATH \
             GRPC_PRIVKEY GRPC_SID1 GRPC_SERVICE CDN_DECRYPTION CDN_PATH CDN_LOCAL_PORT HY2_OBFS_PASSWORD; do
      printf '%s=%q\n' "$v" "${!v}"
    done
  } > "$SECRETS_FILE"
  chmod 600 "$SECRETS_FILE"
}

# ---------- профиль Xray ----------
render_profile() {
  local sniff='{"enabled": true, "routeOnly": true, "destOverride": ["http", "tls", "quic"]}'
  local inbounds=()

  inbounds+=("$(cat <<EOF
{
  "tag": "$TAG_VISION",
  "port": 443,
  "listen": "0.0.0.0",
  "protocol": "vless",
  "settings": { "clients": [], "decryption": "none", "flow": "xtls-rprx-vision" },
  "sniffing": $sniff,
  "streamSettings": {
    "network": "raw",
    "security": "reality",
    "realitySettings": {
      "show": false,
      "target": "/dev/shm/nginx.sock",
      "xver": 1,
      "serverNames": ["$SELFSTEAL_DOMAIN"],
      "privateKey": "$VISION_PRIVKEY",
      "shortIds": ["$VISION_SID1", "$VISION_SID2"]
    }
  }
}
EOF
)")

  inbounds+=("$(cat <<EOF
{
  "tag": "$TAG_XR",
  "port": $XHTTP_PORT,
  "listen": "0.0.0.0",
  "protocol": "vless",
  "settings": { "clients": [], "decryption": "$XR_DECRYPTION", "flow": "xtls-rprx-vision" },
  "sniffing": $sniff,
  "streamSettings": {
    "network": "xhttp",
    "security": "reality",
    "xhttpSettings": { "mode": "auto", "path": "$XR_PATH" },
    "realitySettings": {
      "show": false,
      "target": "/dev/shm/nginx.sock",
      "xver": 1,
      "serverNames": ["$SELFSTEAL_DOMAIN"],
      "privateKey": "$XR_PRIVKEY",
      "shortIds": ["$XR_SID1"]
    }
  }
}
EOF
)")

  # gRPC без flow и без VLESS Encryption: такой хост понимают и клиенты на sing-box/Mihomo.
  # Remnawave выдаёт пользователям пустой flow, если в settings инбаунда нет поля flow.
  if (( ENABLE_GRPC )); then
    inbounds+=("$(cat <<EOF
{
  "tag": "$TAG_GRPC",
  "port": $GRPC_PORT,
  "listen": "0.0.0.0",
  "protocol": "vless",
  "settings": { "clients": [], "decryption": "none" },
  "sniffing": $sniff,
  "streamSettings": {
    "network": "grpc",
    "security": "reality",
    "grpcSettings": { "serviceName": "$GRPC_SERVICE" },
    "realitySettings": {
      "show": false,
      "target": "/dev/shm/nginx.sock",
      "xver": 1,
      "serverNames": ["$SELFSTEAL_DOMAIN"],
      "privateKey": "$GRPC_PRIVKEY",
      "shortIds": ["$GRPC_SID1"]
    }
  }
}
EOF
)")
  fi

  if (( ENABLE_HY2 )); then
    local udp_mask=""
    if [[ "$HY2_OBFS" == "salamander" ]]; then
      udp_mask=", \"udp\": [ { \"type\": \"salamander\", \"settings\": { \"password\": \"$HY2_OBFS_PASSWORD\" } } ]"
    fi
    inbounds+=("$(cat <<EOF
{
  "tag": "$TAG_HY2",
  "port": 443,
  "listen": "0.0.0.0",
  "protocol": "hysteria",
  "settings": { "version": 2, "clients": [] },
  "sniffing": $sniff,
  "streamSettings": {
    "network": "hysteria",
    "security": "tls",
    "hysteriaSettings": {
      "version": 2,
      "masquerade": { "type": "file", "dir": "/var/www/html" }
    },
    "finalmask": { "quicParams": { "congestion": "bbr" }$udp_mask },
    "tlsSettings": {
      "alpn": ["h3"],
      "certificates": [
        { "certificateFile": "$CERT_FULLCHAIN", "keyFile": "$CERT_KEY" }
      ]
    }
  }
}
EOF
)")
  fi

  if [[ -n "$CDN_DOMAIN" ]]; then
    inbounds+=("$(cat <<EOF
{
  "tag": "$TAG_CDN",
  "port": $CDN_LOCAL_PORT,
  "listen": "127.0.0.1",
  "protocol": "vless",
  "settings": { "clients": [], "decryption": "$CDN_DECRYPTION", "flow": "xtls-rprx-vision" },
  "sniffing": $sniff,
  "streamSettings": {
    "network": "xhttp",
    "security": "none",
    "xhttpSettings": { "mode": "$CDN_MODE", "path": "$CDN_PATH" }
  }
}
EOF
)")
  fi

  local rules="" d allow=""
  # Исключения идут первыми: правило по домену срабатывает раньше блоков по geoip
  for d in "${ALLOW_DOMAINS[@]}"; do
    allow+="${allow:+, }\"domain:$d\""
  done
  [[ -n "$allow" ]] && rules="{ \"domain\": [$allow], \"outboundTag\": \"DIRECT\" },
      "
  rules+='{ "ip": ["geoip:private"], "outboundTag": "BLOCK" },
      { "domain": ["geosite:private"], "outboundTag": "BLOCK" },
      { "ruleTag": "MP_TORRENT_PROTO", "protocol": ["bittorrent"], "outboundTag": "BLOCK" }'
  if (( BLOCK_TORRENT )); then
    local trackers='"domain:router.bittorrent.com", "domain:router.utorrent.com", "domain:dht.transmissionbt.com", "domain:dht.libtorrent.org", "domain:dht.aelitis.com", "domain:router.bitcomet.com"'
    (( HAS_TRACKER_GEOSITE )) && trackers="\"geosite:category-public-tracker\", $trackers"
    rules+=",
      { \"ruleTag\": \"MP_TORRENT_TRACKERS\", \"domain\": [$trackers], \"outboundTag\": \"BLOCK\" },
      { \"ruleTag\": \"MP_TORRENT_PORTS\", \"port\": \"$TORRENT_PORTS\", \"outboundTag\": \"BLOCK\" }"
  fi
  if (( BLOCK_RU )); then
    rules+=',
      { "ip": ["geoip:ru"], "outboundTag": "BLOCK" },
      { "domain": ["domain:ru", "domain:su", "domain:xn--p1ai"], "outboundTag": "BLOCK" }'
  fi

  local joined
  joined="$(printf '%s,\n' "${inbounds[@]}")"
  joined="${joined%,}"   # $(...) уже срезал перевод строки — убираем последнюю запятую

  mkdir -p "$STATE_DIR"
  cat > "$PROFILE_FILE.tmp" <<EOF
{
  "log": { "loglevel": "none" },
  "policy": {
    "levels": {
      "0": { "handshake": 8, "connIdle": 1800, "uplinkOnly": 2, "downlinkOnly": 5 }
    }
  },
  "dns": {
    "servers": ["https+local://1.1.1.1/dns-query", "https+local://8.8.8.8/dns-query"],
    "queryStrategy": "UseIPv4"
  },
  "inbounds": [
$joined
  ],
  "outbounds": [
    { "tag": "DIRECT", "protocol": "freedom", "settings": { "domainStrategy": "UseIPv4" } },
    { "tag": "BLOCK", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      $rules
    ]
  }
}
EOF
  jq . "$PROFILE_FILE.tmp" > "$PROFILE_FILE" || die "Собранный профиль — невалидный JSON (это баг скрипта)."
  rm -f "$PROFILE_FILE.tmp"
  chmod 600 "$PROFILE_FILE"
  ok "Профиль собран: $PROFILE_FILE"
}

# Есть ли в geosite.dat ноды категория публичных трекеров (иначе xray не запустится)
probe_tracker_geosite() {
  (( BLOCK_TORRENT )) || return 0
  local cfg='{"outbounds":[{"tag":"b","protocol":"blackhole"}],"routing":{"rules":[{"domain":["geosite:category-public-tracker"],"outboundTag":"b"}]}}'
  if ! $XRAY_CMD version </dev/null >/dev/null 2>&1; then
    return 0   # проверить нечем — оставляем, финальный xray -test всё равно покажет
  fi
  if printf '%s' "$cfg" | $XRAY_CMD run -test -c stdin: >/dev/null 2>&1; then
    HAS_TRACKER_GEOSITE=1
  else
    HAS_TRACKER_GEOSITE=0
    warn "В geosite.dat ноды нет category-public-tracker — блокирую трекеры только по явному списку DHT-серверов"
  fi
}

validate_profile() {
  container_running "$NODE_CONTAINER" || { warn "Контейнер $NODE_CONTAINER не запущен — пропускаю xray -test"; return 0; }
  local out
  if out="$($XRAY_CMD run -test -c stdin: < "$PROFILE_FILE" 2>&1)"; then
    ok "xray run -test: профиль принят ядром ноды"
    return 0
  fi
  printf '%s\n' "$out" | tail -n 20 >&2
  warn "Xray на ноде не принял профиль (вывод выше) — в панель его пока не применяйте."
  return 1
}

# ---------- системные изменения ----------
write_override() {
  if [[ -f "$OVERRIDE_FILE" ]] && ! grep -qF "$OVERRIDE_MARK" "$OVERRIDE_FILE"; then
    if (( FORCE_OVERRIDE )); then
      backup_once "$OVERRIDE_FILE"
      warn "Чужой $OVERRIDE_FILE сохранён в $STATE_DIR/backup и будет перезаписан"
    else
      die "Уже есть $OVERRIDE_FILE (не от этого скрипта). Посмотрите его и перенесите нужное, либо запустите с --force-override."
    fi
  fi
  cat > "$OVERRIDE_FILE" <<EOF
$OVERRIDE_MARK — монтирует сертификаты и сайт-заглушку в ноду.
# Удалить: rm $OVERRIDE_FILE && cd $NODE_DIR && docker compose up -d
services:
  $NODE_SERVICE:
    volumes:
      - /etc/letsencrypt:/etc/letsencrypt:ro
      - /var/www/html:/var/www/html:ro
EOF
  ok "Создан $OVERRIDE_FILE"
}

port80_free_for_us() {
  # Свободен, или уже занят нашим nginx (повторный запуск)
  local l
  l="$(ss -Hltnp 'sport = :80' 2>/dev/null || true)"
  [[ -z "$l" ]] && return 0
  grep -q 'nginx' <<<"$l" && grep -qF "$MARK_BEGIN" "$NGINX_CONF"
}

write_nginx_block() {
  local block="" tmp
  if (( ENABLE_PORT80 )); then
    if port80_free_for_us; then
      block+="
# Обычный сайт отвечает и на :80 — редиректом на HTTPS
server {
    listen 80;
    server_name _;
    location /.well-known/acme-challenge/ { root /var/www/html; }
    location / { return 301 https://\$host\$request_uri; }
}
"
    else
      warn "Порт 80 занят другим процессом — пропускаю редирект 80 -> 443"
      ENABLE_PORT80=0
    fi
  fi

  if [[ -n "$CDN_DOMAIN" ]]; then
    local loc
    if [[ "$CDN_MODE" == "stream-up" ]]; then
      loc="        grpc_pass grpc://127.0.0.1:$CDN_LOCAL_PORT;
        grpc_set_header Host \$host;
        grpc_read_timeout 1h;
        grpc_send_timeout 1h;
        client_max_body_size 0;"
    else
      loc="        proxy_pass http://127.0.0.1:$CDN_LOCAL_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection \"\";
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
        client_max_body_size 0;"
    fi
    block+="
# XHTTP через CDN: CDN приходит на :443 с SNI=$CDN_DOMAIN, REALITY отдаёт его сюда
server {
    server_name $CDN_DOMAIN;
    listen unix:/dev/shm/nginx.sock ssl proxy_protocol;
    http2 on;

    ssl_certificate \"/etc/nginx/ssl/$CERT_LINEAGE/fullchain.pem\";
    ssl_certificate_key \"/etc/nginx/ssl/$CERT_LINEAGE/privkey.pem\";

    root /var/www/html;
    index index.html;

    location $CDN_PATH {
        access_log off;
$loc
    }
}
"
  fi

  backup_once "$NGINX_CONF"
  tmp="$(mktemp)"
  nginx_conf_without_block > "$tmp"
  if [[ -n "$block" ]]; then
    printf '\n%s\n%s\n%s\n' "$MARK_BEGIN" "$block" "$MARK_END" >> "$tmp"
  fi
  local prev; prev="$(mktemp)"; cp -a "$NGINX_CONF" "$prev"
  write_in_place "$NGINX_CONF" "$tmp"; rm -f "$tmp"

  if container_running "$NGINX_CONTAINER"; then
    if docker exec "$NGINX_CONTAINER" nginx -t >/dev/null 2>&1; then
      docker exec "$NGINX_CONTAINER" nginx -s reload >/dev/null
      ok "nginx.conf обновлён и перезагружен"
    else
      docker exec "$NGINX_CONTAINER" nginx -t || true
      write_in_place "$NGINX_CONF" "$prev"; rm -f "$prev"
      die "nginx -t не прошёл — nginx.conf восстановлен"
    fi
  else
    warn "Контейнер $NGINX_CONTAINER не запущен — nginx.conf записан, проверка будет при старте"
  fi
  rm -f "$prev"
}

setup_firewall() {
  if ! command -v ufw >/dev/null 2>&1 || ! grep -q '^Status: active' <<<"$(ufw status 2>/dev/null)"; then
    warn "ufw не активен. Откройте у хостера: TCP 443, TCP $XHTTP_PORT$( (( ENABLE_GRPC )) && echo ", TCP $GRPC_PORT")$( (( ENABLE_HY2 )) && echo ', UDP 443')$( (( ENABLE_PORT80 )) && echo ', TCP 80'). Порт 2222 — только для IP панели."
    return 0
  fi
  ufw allow 443/tcp comment 'HTTPS' >/dev/null
  ufw allow "$XHTTP_PORT"/tcp comment 'rw-multiproto XHTTP' >/dev/null
  (( ENABLE_GRPC ))   && ufw allow "$GRPC_PORT"/tcp comment 'rw-multiproto gRPC' >/dev/null
  (( ENABLE_HY2 ))    && ufw allow 443/udp comment 'rw-multiproto HTTP/3' >/dev/null
  (( ENABLE_PORT80 )) && ufw allow 80/tcp comment 'rw-multiproto HTTP' >/dev/null
  ufw reload >/dev/null
  ok "ufw: открыты 443/tcp, $XHTTP_PORT/tcp$( (( ENABLE_GRPC )) && echo ", $GRPC_PORT/tcp")$( (( ENABLE_HY2 )) && echo ', 443/udp')$( (( ENABLE_PORT80 )) && echo ', 80/tcp')"
}

setup_sysctl() {
  modprobe tcp_bbr 2>/dev/null || true
  {
    echo "# rw-multiproto"
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
      echo "net.core.default_qdisc = fq"
      echo "net.ipv4.tcp_congestion_control = bbr"
    fi
    echo "# буферы UDP для QUIC/Hysteria2 (рекомендация quic-go)"
    echo "net.core.rmem_max = 16777216"
    echo "net.core.wmem_max = 16777216"
  } > "$SYSCTL_FILE"
  sysctl -q -p "$SYSCTL_FILE" >/dev/null || warn "sysctl применился не полностью (например, в LXC/OpenVZ)"
  ok "sysctl: BBR и буферы UDP"
}

setup_renew_hook() {
  (( ENABLE_HY2 )) || { rm -f "$RENEW_HOOK"; return 0; }
  mkdir -p "$(dirname "$RENEW_HOOK")"
  cat > "$RENEW_HOOK" <<EOF
#!/bin/sh
# rw-multiproto: Hysteria2 в Xray читает сертификат при старте — перезапускаем ноду после продления.
docker restart $NODE_CONTAINER >/dev/null 2>&1 || true
EOF
  chmod 755 "$RENEW_HOOK"
  ok "Хук продления сертификата: $RENEW_HOOK"
}

apply_compose() {
  info "Пересоздаю $NODE_CONTAINER с новыми томами (кратковременный разрыв соединений)…"
  (cd "$NODE_DIR" && docker compose up -d >/dev/null)
  local i
  for i in $(seq 1 30); do
    container_running "$NODE_CONTAINER" && { ok "$NODE_CONTAINER запущен"; return 0; }
    sleep 2
  done
  explain_node_down
  die "$NODE_CONTAINER не запустился после пересоздания. Откат: bash $0 --rollback"
}

check_ports() {
  local p l ports=("$XHTTP_PORT")
  (( ENABLE_GRPC )) && ports+=("$GRPC_PORT")
  for p in "${ports[@]}"; do
    l="$(ss -Hltnp "sport = :$p" 2>/dev/null || true)"
    if [[ -n "$l" ]] && ! grep -qE '"(xray|rw-core)"' <<<"$l"; then
      die "TCP $p занят другим процессом: $l"
    fi
  done
  if [[ -n "$CDN_DOMAIN" ]]; then
    l="$(ss -Hltnp "sport = :$CDN_LOCAL_PORT" 2>/dev/null || true)"
    if [[ -n "$l" ]] && ! grep -qE '"(xray|rw-core)"' <<<"$l"; then
      die "Локальный порт $CDN_LOCAL_PORT занят: $l (удалите CDN_LOCAL_PORT из $SECRETS_FILE и запустите снова)"
    fi
  fi
}

# ---------- подсказки по хостам ----------
print_hosts() {
  local xmux='{"xmux":{"maxConcurrency":"16-32","maxConnections":0,"cMaxReuseTimes":0,"hMaxRequestTimes":"600-900","hMaxReusableSecs":"1800-3000","hKeepAlivePeriod":0}}'
  {
    echo "================ ХОСТЫ ДЛЯ ПАНЕЛИ REMNAWAVE ================"
    echo "Профиль: $PROFILE_FILE  →  Конфиг-профили → создать → вставить → применить к ноде"
    echo
    echo "1) [$TAG_VISION]  — основной, домашний интернет"
    echo "   Адрес: $SELFSTEAL_DOMAIN   Порт: 443   SNI: $SELFSTEAL_DOMAIN"
    echo "   Fingerprint: $FINGERPRINT   Security layer: Default   Тег для авторежима: AUTO_VISION"
    echo
    echo "2) [$TAG_XR]  — мобильный интернет / при фризах Vision"
    echo "   Адрес: $SELFSTEAL_DOMAIN   Порт: $XHTTP_PORT   SNI: $SELFSTEAL_DOMAIN"
    echo "   Fingerprint: $FINGERPRINT   Security layer: Default   Тег для авторежима: AUTO_XHTTP"
    echo "   XHTTP extra params: $xmux"
    if (( ENABLE_GRPC )); then
      echo
      echo "3) [$TAG_GRPC]  — запасной TCP; работает и в клиентах на sing-box/Mihomo"
      echo "   Адрес: $SELFSTEAL_DOMAIN   Порт: $GRPC_PORT   SNI: $SELFSTEAL_DOMAIN"
      echo "   Fingerprint: $FINGERPRINT   Security layer: Default   Тег для авторежима: AUTO_GRPC"
      echo "   Поле Path оставьте пустым: serviceName панель возьмёт из инбаунда."
      echo "   Xray пометил gRPC устаревшим: перед обновлением ноды см. README, раздел «Ограничения»."
    fi
    if (( ENABLE_HY2 )); then
      echo
      echo "4) [$TAG_HY2]  — быстрый UDP, если провайдер его не режет"
      echo "   Адрес: $SELFSTEAL_DOMAIN   Порт: 443   SNI: $SELFSTEAL_DOMAIN   ALPN: h3   Тег для авторежима: AUTO_HY2"
      [[ "$HY2_OBFS" == "salamander" ]] && echo "   Salamander передаётся клиентам автоматически (finalmask инбаунда)."
    fi
    if [[ -n "$CDN_DOMAIN" ]]; then
      echo
      echo "5) [$TAG_CDN]  — запасной, через CDN (переживает блокировку IP ноды)"
      echo "   Адрес: $CDN_DOMAIN   Порт: 443   SNI: $CDN_DOMAIN   Host: $CDN_DOMAIN"
      echo "   Security layer: TLS   ALPN: h2   Fingerprint: $FINGERPRINT"
      echo "   XHTTP extra params: $xmux"
      echo "   В CDN: origin = IP этой ноды, порт 443, HTTPS к origin."
      if cert_covers "$CDN_DOMAIN" 2>/dev/null; then
        echo "   Сертификат покрывает $CDN_DOMAIN — в CDN можно включить строгую проверку (Full strict)."
      else
        echo "   Сертификат НЕ покрывает $CDN_DOMAIN — в CDN режим SSL «Full» (не strict) или выпустите wildcard."
      fi
      [[ "$CDN_MODE" == "stream-up" ]] && echo "   stream-up: в CDN должна быть включена поддержка gRPC/HTTP2 к origin."
    fi
    if (( BLOCK_TORRENT )); then
      echo
      echo "Torrent Blocker (бан IP пользователя на ноде): Ноды → Плагины → torrentBlocker:"
      echo '   "torrentBlocker": { "enabled": true, "blockDuration": 900, "ignoreLists": { "ip": [], "userId": [] },'
      echo '                       "includeRuleTags": ["MP_TORRENT_TRACKERS", "MP_TORRENT_PORTS"] }'
    fi
    echo
    echo "Ключи и пути: $SECRETS_FILE (повторный запуск их сохранит; --regen — сгенерирует заново)."
    echo "============================================================"
  } | tee "$HOSTS_FILE"
  chmod 600 "$HOSTS_FILE"
}

# ---------- откат ----------
rollback() {
  need_root
  info "Откат изменений rw-multiproto"
  if [[ -f "$NGINX_CONF" ]] && grep -qF "$MARK_BEGIN" "$NGINX_CONF"; then
    local tmp; tmp="$(mktemp)"
    nginx_conf_without_block > "$tmp"
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$tmp"
    write_in_place "$NGINX_CONF" "$tmp"; rm -f "$tmp"
    container_running "$NGINX_CONTAINER" && docker exec "$NGINX_CONTAINER" nginx -t >/dev/null 2>&1 \
      && docker exec "$NGINX_CONTAINER" nginx -s reload >/dev/null
    ok "Управляемый блок удалён из nginx.conf"
  fi
  if [[ -f "$OVERRIDE_FILE" ]] && grep -qF "$OVERRIDE_MARK" "$OVERRIDE_FILE"; then
    rm -f "$OVERRIDE_FILE"
    [[ -f "$STATE_DIR/backup/$(basename "$OVERRIDE_FILE").orig" ]] && cp -a "$STATE_DIR/backup/$(basename "$OVERRIDE_FILE").orig" "$OVERRIDE_FILE"
    ok "override-файл удалён"
  fi
  rm -f "$RENEW_HOOK" "$SYSCTL_FILE"
  if command -v ufw >/dev/null 2>&1; then
    local n
    while n="$(ufw status numbered 2>/dev/null | grep 'rw-multiproto' | head -n1 | sed -n 's/^\[ *\([0-9]\{1,\}\)\].*/\1/p')" && [[ -n "$n" ]]; do
      ufw --force delete "$n" >/dev/null
    done
    ok "Правила ufw rw-multiproto удалены"
  fi
  (cd "$NODE_DIR" && docker compose up -d >/dev/null) || true
  ok "Готово. Ключи остались в $STATE_DIR (удалите вручную при необходимости)."
  warn "Не забудьте вернуть в панели прежний конфиг-профиль для этой ноды."
}

# ---------- main ----------
main() {
  (( DO_ROLLBACK )) && { rollback; exit 0; }
  (( RENDER_ONLY )) || need_root
  ensure_tools
  detect_egames
  detect_containers
  if (( ! RENDER_ONLY )); then
    container_running "$NODE_CONTAINER" || { explain_node_down; die "Контейнер ноды '$NODE_CONTAINER' не запущен — скрипт ничего не менял."; }
    container_running "$NGINX_CONTAINER" || warn "Контейнер $NGINX_CONTAINER не запущен"
  fi
  check_cert
  ask_grpc

  cat <<EOF

Будет настроено на ноде $SELFSTEAL_DOMAIN:
  • VLESS REALITY Vision        TCP 443
  • VLESS XHTTP REALITY + Enc   TCP $XHTTP_PORT
$( (( ENABLE_GRPC )) && echo "  • VLESS gRPC REALITY          TCP $GRPC_PORT" )
$( (( ENABLE_HY2 )) && echo "  • Hysteria2 (obfs: $HY2_OBFS)     UDP 443" )
$( [[ -n "$CDN_DOMAIN" ]] && echo "  • VLESS XHTTP CDN + Enc       через $CDN_DOMAIN ($CDN_MODE)" )
  • Блок РФ-направлений на ноде: $( (( BLOCK_RU )) && echo да || echo нет )
  • Режим: $( (( RENDER_ONLY )) && echo 'только профиль (система не меняется)' || echo 'полная настройка' )

EOF
  confirm "Продолжить?" || die "Отменено."

  load_or_gen_secrets
  probe_tracker_geosite
  render_profile

  if (( RENDER_ONLY )); then
    validate_profile || warn "В режиме --render-only сертификаты ещё могут быть не смонтированы в ноду — это нормально."
    print_hosts
    exit 0
  fi

  check_ports
  write_override
  write_nginx_block
  setup_firewall
  setup_sysctl
  setup_renew_hook
  apply_compose
  validate_profile || die "Система настроена, но профиль не прошёл проверку. Исправьте и запустите скрипт снова."
  print_hosts

  echo
  ok "Готово. Дальше: вставьте $PROFILE_FILE в панель как новый конфиг-профиль,"
  ok "назначьте его этой ноде, включите инбаунды и создайте хосты по подсказкам выше."
}

main "$@"
