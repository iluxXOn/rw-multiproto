#!/usr/bin/env bash
# =============================================================================
#  rw-relay.sh — российская нода-ретранслятор Remnawave для «белых списков»
#
#  Запускать на ЧИСТОМ российском VPS (root), IP которого доступен с мобильного
#  интернета в режиме белых списков. eGames не нужен: скрипт сам ставит Docker
#  и ноду Remnawave, без своего домена и сертификата.
#
#  Схема:
#    телефон ──VLESS REALITY (SNI разрешённого сайта)──► эта нода :443
#      └─ пропускает только WhatsApp, Telegram, Signal, Threema, пуши и DNS
#         └─ «авторежим» на ноде: хосты из вашего авторежима (подписка
#            служебного пользователя) + проверка живости + переключение
#               └─► зарубежные ноды ──► интернет
#
#  Всё остальное блокируется прямо на этой ноде и за границу не уходит.
#
#  Порядок:
#    1) в панели — служебный пользователь (например relay-ru) с хостом
#       авторежима в подписке; скопируйте его ссылку подписки;
#    2) sudo bash rw-relay.sh --sub 'https://sub.example.com/XXXX' --sni vk.com \
#                             --panel-ip 203.0.113.10
#       скрипт соберёт профиль и подскажет, что создать в панели;
#    3) создайте в панели профиль и ноду, вставьте SECRET_KEY — нода поднимется.
#
#  Обновить выходы (после изменений в авторежиме): sudo bash rw-relay.sh --update
# =============================================================================
set -Eeuo pipefail

SCRIPT_VERSION="1.0.0"

NODE_DIR="${NODE_DIR:-/opt/remnanode}"
STATE_DIR="$NODE_DIR/relay"
STATE_FILE="$STATE_DIR/secrets.env"
PROFILE_FILE="$STATE_DIR/profile.json"
HOSTS_FILE="$STATE_DIR/hosts.txt"
COMPOSE_FILE="$NODE_DIR/docker-compose.yml"
ENV_FILE="$NODE_DIR/.env"
SYSCTL_FILE="${SYSCTL_FILE:-/etc/sysctl.d/99-rw-relay.conf}"
NODE_IMAGE="${NODE_IMAGE:-remnawave/node:latest}"
NODE_CONTAINER="remnanode"
COMPOSE_MARK="# rw-relay: generated file"
UFW_TAG="rw-relay"
# Xray из образа ноды одноразовым контейнером: работает и до подключения к панели.
XRAY_CMD="${XRAY_CMD:-docker run --rm -i --network host --entrypoint /usr/local/bin/xray $NODE_IMAGE}"

# ---------- параметры (пусто = взять сохранённое) ----------
SUB_URL=""
DONOR=""
PANEL_IPS=()
SECRET_KEY=""
NODE_PORT=""
TRANSPORT=""                  # xhttp | vision
ORDER=""                      # приоритет выходов на этой ноде
NAME=""
ALLOW_DOMAINS=()
PUBLIC_IP=""
REGISTRY_MIRROR=""
FINGERPRINT="firefox"
MODE="install"                # install | update | render | rollback
REGEN=0
ASSUME_YES=0
NO_FIREWALL=0
SKIP_SNI_CHECK=0

DEF_NODE_PORT=2222
DEF_TRANSPORT="xhttp"
DEF_ORDER="xhttp hy2"
DEF_NAME="RU"

# ---------- что пропускаем ----------
# Домены мессенджеров (по SNI/HTTP Host; нода определяет их сниффингом)
MSG_DOMAINS=(
  # Telegram
  domain:telegram.org domain:t.me domain:telegram.me domain:telegram.dog domain:telegra.ph
  domain:telesco.pe domain:tdesktop.com domain:telegram-cdn.org domain:cdn-telegram.org domain:tg.dev
  # WhatsApp
  domain:whatsapp.com domain:whatsapp.net domain:wa.me domain:whatsapp.biz
  # Signal
  domain:signal.org domain:signal.art domain:signal.group domain:signal.me domain:signal.link
  domain:signal.tube domain:whispersystems.org domain:signalusers.org
  # Threema
  domain:threema.ch domain:threema.com
)
# Пуш-уведомления: без них сообщения приходят только при открытом приложении
PUSH_DOMAINS=(
  'regexp:^(alt[0-9]+-)?mtalk[0-9]*\.google\.com$'
  full:android.clients.google.com domain:android.googleapis.com domain:fcm.googleapis.com
  domain:fcmtoken.googleapis.com domain:fcmregistrations.googleapis.com
  domain:firebaseinstallations.googleapis.com
  domain:push.apple.com
)
# Адреса, по которым клиенты (Happ, v2rayNG, Hiddify, Streisand…) меряют пинг «через прокси».
# Ответ — пустой 204, трафика почти нет; без этого правила пинг хоста не отображается.
# www.google.com сюда не входит: поиск Google должен идти с телефона напрямую.
# www.gstatic.com — только на ноде (клиенты, что пингуют сразу через выход); шаблон WL шлёт его напрямую.
PING_DOMAINS=(
  full:connectivitycheck.gstatic.com full:clients3.google.com full:cp.cloudflare.com
  full:captive.apple.com full:www.gstatic.com
)
# Прочие сервисы Meta: у них общие IP с WhatsApp, поэтому режем их по домену раньше правила по IP
META_OTHER_DOMAINS=(
  domain:instagram.com domain:cdninstagram.com domain:facebook.com domain:facebook.net domain:fb.com
  domain:fbcdn.net domain:fbsbx.com domain:messenger.com domain:threads.net domain:threads.com
  domain:meta.com domain:oculus.com
)
# Telegram (core.telegram.org/resources/cidr.txt) — MTProto идёт по IP, без SNI
TG_CIDRS=(
  91.108.4.0/22 91.108.8.0/22 91.108.12.0/22 91.108.16.0/22 91.108.20.0/22 91.108.56.0/22
  91.105.192.0/23 149.154.160.0/20 185.76.151.0/24 95.161.64.0/20
  2001:b28:f23c::/48 2001:b28:f23d::/48 2001:b28:f23f::/48 2001:67c:4e8::/48 2a0a:f280::/32
)
# Meta (AS32934) — протокол WhatsApp и звонки идут по IP, без SNI
META_CIDRS=(
  31.13.24.0/21 31.13.64.0/18 45.64.40.0/22 57.144.0.0/14 66.220.144.0/20 69.63.176.0/20
  69.171.224.0/19 74.119.76.0/22 102.132.96.0/20 103.4.96.0/22 129.134.0.0/16 157.240.0.0/16
  163.70.128.0/17 173.252.64.0/18 179.60.192.0/22 185.60.216.0/22 185.89.216.0/22 204.15.20.0/22
  2a03:2880::/32 2620:0:1c00::/40
)
# DNS-резолверы, через которые клиент спрашивает адреса мессенджеров (DoH)
DNS_IPS=(1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4)
# Порты без SNI: XMPP-подобные протоколы (Threema, WhatsApp), APNs, FCM
MSG_PORTS="5222,5223,5228-5230"
# Категории geo-файлов — добавляются, если есть в geosite/geoip ноды
GEO_DOMAIN_CANDIDATES=(geosite:telegram geosite:whatsapp geosite:signal)
GEO_IP_CANDIDATES=(geoip:telegram geoip:facebook)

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
rw-relay.sh v$SCRIPT_VERSION — российская нода-ретранслятор «только мессенджеры»

Использование: sudo bash rw-relay.sh [опции]

  --sub URL              ссылка подписки служебного пользователя (с хостом авторежима)
  --sni DOMAIN           разрешённый сайт для маскировки (SNI из белого списка), напр. vk.com
  --panel-ip IP          IP панели: только ему открыт порт ноды (можно несколько раз)
  --secret-key KEY       SECRET_KEY ноды из панели (иначе скрипт спросит)
  --node-port N          порт ноды для панели (по умолчанию $DEF_NODE_PORT)
  --transport T          xhttp (по умолчанию) | vision — транспорт от телефона до этой ноды
  --order "LIST"         какие выходы и в каком порядке (по умолчанию "$DEF_ORDER";
                         можно: xhttp reality vision grpc hy2)
  --allow-domain DOMAIN  пропускать ещё и этот домен (можно несколько раз)
  --name NAME            префикс тега инбаунда (по умолчанию $DEF_NAME)
  --public-ip IP         внешний IP этого сервера (если определился неверно)
  --registry-mirror URL  зеркало Docker Hub (если образ не скачивается)
  --fp NAME              fingerprint для подсказки по хосту (по умолчанию $FINGERPRINT)
  --skip-sni-check       не проверять сайт маскировки
  --no-firewall          не настраивать ufw
  --update               перечитать подписку и пересобрать профиль (ключи сохраняются)
  --render-only          только собрать профиль, ничего не ставить
  --regen                новые ключи (клиентам придётся обновить подписку)
  --rollback             остановить ноду и убрать правила ufw скрипта
  -y, --yes              не задавать вопросов
  -h, --help             эта справка
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sub)             SUB_URL="${2:?}"; shift 2 ;;
    --sni)             DONOR="${2:?}"; shift 2 ;;
    --panel-ip)        PANEL_IPS+=("${2:?}"); shift 2 ;;
    --secret-key)      SECRET_KEY="${2:?}"; shift 2 ;;
    --node-port)       NODE_PORT="${2:?}"; shift 2 ;;
    --transport)       TRANSPORT="${2:?}"; shift 2 ;;
    --order)           ORDER="${2:?}"; shift 2 ;;
    --allow-domain)    ALLOW_DOMAINS+=("${2:?}"); shift 2 ;;
    --name)            NAME="${2:?}"; shift 2 ;;
    --public-ip)       PUBLIC_IP="${2:?}"; shift 2 ;;
    --registry-mirror) REGISTRY_MIRROR="${2:?}"; shift 2 ;;
    --fp)              FINGERPRINT="${2:?}"; shift 2 ;;
    --skip-sni-check)  SKIP_SNI_CHECK=1; shift ;;
    --no-firewall)     NO_FIREWALL=1; shift ;;
    --update)          MODE="update"; shift ;;
    --render-only)     MODE="render"; shift ;;
    --regen)           REGEN=1; shift ;;
    --rollback)        MODE="rollback"; shift ;;
    -y|--yes)          ASSUME_YES=1; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) die "Неизвестный параметр: $1 (см. --help)" ;;
  esac
done

confirm() {
  (( ASSUME_YES )) && return 0
  local ans
  read -r -p "$1 [y/N]: " ans
  [[ "$ans" =~ ^[YyДд]$ ]]
}

ask() {   # ask VAR "вопрос" — только в интерактивном режиме
  local __v="$1" ans
  (( ASSUME_YES )) && return 1
  [[ -t 0 ]] || return 1
  read -r -p "$2: " ans
  [[ -n "$ans" ]] || return 1
  printf -v "$__v" '%s' "$ans"
}

DOMAIN_RE='^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'
IPV4_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

need_root() { [[ $EUID -eq 0 ]] || die "Запустите от root (sudo)."; }

json_array() { if (($#)); then printf '%s\n' "$@" | jq -R . | jq -sc .; else echo '[]'; fi; }

ensure_tools() {
  local missing=() t
  for t in curl jq openssl ss awk; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  if ((${#missing[@]})); then
    info "Устанавливаю: ${missing[*]}"
    apt-get update -qq && apt-get install -y -qq curl jq openssl iproute2 gawk ca-certificates >/dev/null
  fi
}

# ---------- состояние ----------
load_state() {
  mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE"
  fi
  # Параметры командной строки важнее сохранённых
  SUB_URL="${SUB_URL:-${S_SUB_URL:-}}"
  DONOR="${DONOR:-${S_DONOR:-}}"
  NODE_PORT="${NODE_PORT:-${S_NODE_PORT:-$DEF_NODE_PORT}}"
  TRANSPORT="${TRANSPORT:-${S_TRANSPORT:-$DEF_TRANSPORT}}"
  ORDER="${ORDER:-${S_ORDER:-$DEF_ORDER}}"
  NAME="${NAME:-${S_NAME:-$DEF_NAME}}"
  PUBLIC_IP="${PUBLIC_IP:-${S_PUBLIC_IP:-}}"
  if ((${#PANEL_IPS[@]} == 0)) && [[ -n "${S_PANEL_IPS:-}" ]]; then
    read -r -a PANEL_IPS <<<"$S_PANEL_IPS"
  fi
  if ((${#ALLOW_DOMAINS[@]} == 0)) && [[ -n "${S_ALLOW_DOMAINS:-}" ]]; then
    read -r -a ALLOW_DOMAINS <<<"$S_ALLOW_DOMAINS"
  fi
  if (( REGEN )); then
    [[ -f "$STATE_FILE" ]] && cp -a "$STATE_FILE" "$STATE_FILE.$(date +%Y%m%d-%H%M%S).bak"
    unset RELAY_PRIVKEY RELAY_SID1 RELAY_SID2 RELAY_PATH RELAY_DECRYPTION
    warn "--regen: новые ключи — пользователям нужно будет обновить подписку"
  fi
}

save_state() {
  umask 077
  {
    echo "# rw-relay — ключи и настройки. НЕ публикуйте. $(date -Is)"
    for v in RELAY_PRIVKEY RELAY_SID1 RELAY_SID2 RELAY_PATH RELAY_DECRYPTION; do
      printf '%s=%q\n' "$v" "${!v}"
    done
    printf 'S_SUB_URL=%q\n' "$SUB_URL"
    printf 'S_DONOR=%q\n' "$DONOR"
    printf 'S_NODE_PORT=%q\n' "$NODE_PORT"
    printf 'S_TRANSPORT=%q\n' "$TRANSPORT"
    printf 'S_ORDER=%q\n' "$ORDER"
    printf 'S_NAME=%q\n' "$NAME"
    printf 'S_PUBLIC_IP=%q\n' "$PUBLIC_IP"
    printf 'S_PANEL_IPS=%q\n' "${PANEL_IPS[*]:-}"
    printf 'S_ALLOW_DOMAINS=%q\n' "${ALLOW_DOMAINS[*]:-}"
  } > "$STATE_FILE"
  chmod 600 "$STATE_FILE"
}

validate_params() {
  if [[ -z "$SUB_URL" ]]; then
    ask SUB_URL "Ссылка подписки служебного пользователя (с хостом авторежима)" \
      || die "Нужна ссылка подписки: --sub 'https://sub.example.com/XXXX'"
  fi
  [[ "$SUB_URL" =~ ^(https?|file):// ]] || die "--sub: нужна ссылка вида https://…"
  if [[ -z "$DONOR" ]]; then
    echo "Сайт для маскировки должен быть в белом списке вашего оператора и поддерживать TLS 1.3."
    echo "Кандидаты для проверки: vk.com, ya.ru, dzen.ru, max.ru, rutube.ru"
    ask DONOR "Сайт для маскировки (SNI)" || die "Нужен сайт для маскировки: --sni vk.com"
  fi
  if ((${#PANEL_IPS[@]} == 0)) && [[ "$MODE" == "install" ]]; then
    local pip=""
    if ask pip "Внешний IP сервера панели (порт ноды откроется только ему)"; then PANEL_IPS=("$pip"); fi
  fi
  DONOR="${DONOR#https://}"; DONOR="${DONOR%%/*}"
  [[ "$DONOR" =~ $DOMAIN_RE ]] || die "--sni: неверный домен '$DONOR'"
  [[ "$TRANSPORT" == "xhttp" || "$TRANSPORT" == "vision" ]] || die "--transport: xhttp или vision"
  [[ "$NODE_PORT" =~ ^[0-9]+$ ]] && (( NODE_PORT > 0 && NODE_PORT < 65536 && NODE_PORT != 443 )) \
    || die "--node-port: неверный порт"
  [[ "$NAME" =~ ^[A-Za-z0-9_-]+$ ]] || die "--name: только латиница, цифры, _ и -"
  local t
  for t in $ORDER; do
    [[ "$t" =~ ^(xhttp|reality|vision|grpc|hy2)$ ]] || die "--order: неизвестный тип '$t' (xhttp reality vision grpc hy2)"
  done
  for t in "${ALLOW_DOMAINS[@]}"; do
    [[ "$t" =~ $DOMAIN_RE ]] || die "--allow-domain: неверный домен '$t'"
  done
  for t in "${PANEL_IPS[@]}"; do
    [[ "$t" =~ $IPV4_RE || "$t" == *:* ]] || die "--panel-ip: неверный IP '$t'"
  done
  TAG="${NAME}-RELAY-WL"
}

# ---------- Docker и образ ноды ----------
COMPOSE=""
detect_compose() {
  if docker compose version >/dev/null 2>&1; then COMPOSE="docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then COMPOSE="docker-compose"
  else COMPOSE=""; fi
}

install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    info "Устанавливаю Docker из репозитория дистрибутива…"
    apt-get update -qq
    if ! apt-get install -y -qq docker.io >/dev/null; then
      warn "docker.io из репозитория не установился — пробую официальный установщик"
      curl -fsSL https://get.docker.com | sh || die "Не удалось установить Docker"
    fi
    systemctl enable --now docker >/dev/null 2>&1 || true
  fi
  detect_compose
  if [[ -z "$COMPOSE" ]]; then
    apt-get install -y -qq docker-compose-v2 >/dev/null 2>&1 \
      || apt-get install -y -qq docker-compose-plugin >/dev/null 2>&1 \
      || apt-get install -y -qq docker-compose >/dev/null 2>&1 || true
    detect_compose
  fi
  [[ -n "$COMPOSE" ]] || die "Не найден docker compose. Установите пакет docker-compose-v2 или docker-compose."
  ok "Docker: $(docker --version | head -n1), compose: $COMPOSE"
}

set_registry_mirror() {
  [[ -n "$REGISTRY_MIRROR" ]] || return 0
  [[ "$REGISTRY_MIRROR" =~ ^https?:// ]] || die "--registry-mirror: нужен URL вида https://…"
  local f=/etc/docker/daemon.json cur='{}'
  [[ -s "$f" ]] && cur="$(cat "$f")"
  [[ -f "$f" ]] && cp -a "$f" "$f.rw-relay.bak"
  jq --arg m "$REGISTRY_MIRROR" '."registry-mirrors" = ([$m] + ((."registry-mirrors" // []) - [$m]))' <<<"$cur" > "$f.tmp" \
    || die "Не удалось обновить $f"
  mv "$f.tmp" "$f"
  systemctl restart docker
  ok "Зеркало Docker Hub: $REGISTRY_MIRROR"
}

pull_image() {
  info "Скачиваю образ $NODE_IMAGE…"
  if ! docker pull -q "$NODE_IMAGE" >/dev/null; then
    die "Образ не скачался. Если Docker Hub недоступен с этого сервера, укажите зеркало хостера: --registry-mirror https://…"
  fi
  ok "Образ ноды на месте"
}

# ---------- сеть ----------
detect_public_ip() {
  [[ -n "$PUBLIC_IP" ]] && return 0
  local u ip=""
  for u in https://api.ipify.org https://ifconfig.me/ip https://ipv4.icanhazip.com; do
    ip="$(curl -4 -fsS --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]')" || true
    [[ "$ip" =~ $IPV4_RE ]] && break
    ip=""
  done
  if [[ -z "$ip" ]]; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}')"
    [[ -n "$ip" ]] && warn "Внешний IP не определился через интернет, беру адрес интерфейса: $ip (если сервер за NAT — укажите --public-ip)"
  fi
  [[ "$ip" =~ $IPV4_RE ]] || die "Не удалось определить внешний IP — укажите --public-ip"
  PUBLIC_IP="$ip"
}

# ---------- ключи ----------
gen_x25519_private() {
  local out key
  out="$($XRAY_CMD x25519 </dev/null)" || die "Не удалось выполнить 'xray x25519'"
  key="$(awk -F': *' 'tolower($1) ~ /^private ?key$/ {print $2; exit}' <<<"$out" | tr -d '[:space:]')"
  [[ "$key" =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Неожиданный вывод xray x25519: $out"
  printf '%s' "$key"
}

gen_vless_decryption() {
  local out dec
  out="$($XRAY_CMD vlessenc </dev/null)" || die "Не удалось выполнить 'xray vlessenc'"
  dec="$(awk '
      /Authentication: X25519/ {f=1; next}
      f && /"decryption"/ { sub(/.*"decryption": *"/, ""); sub(/".*/, ""); print; exit }
    ' <<<"$out")"
  [[ "$dec" == mlkem768x25519plus.* ]] || die "Неожиданный вывод xray vlessenc: $out"
  printf '%s' "$dec"
}

rand_path() { printf '/%s' "$(openssl rand -hex 8)"; }

gen_secrets() {
  fill() {
    local var="$1" val; shift
    [[ -n "${!var:-}" ]] && return 0
    val="$("$@")" || exit 1
    [[ -n "$val" ]] || die "Пустое значение для $var"
    printf -v "$var" '%s' "$val"
  }
  fill RELAY_PRIVKEY    gen_x25519_private
  fill RELAY_SID1       openssl rand -hex 8
  fill RELAY_SID2       openssl rand -hex 4
  fill RELAY_PATH       rand_path
  fill RELAY_DECRYPTION gen_vless_decryption
}

# ---------- проверки ----------
check_donor() {
  (( SKIP_SNI_CHECK )) && { warn "Проверка сайта маскировки пропущена"; return 0; }
  info "Проверяю $DONOR (нужен TLS 1.3)…"
  local out
  out="$($XRAY_CMD tls ping "$DONOR" </dev/null 2>&1)" || true
  if awk '/Pinging with SNI/ {f=1} f' <<<"$out" | grep -qE 'TLS Version:[[:space:]]+TLS 1\.3'; then
    ok "$DONOR отвечает по TLS 1.3 — подходит для маскировки"
  else
    printf '%s\n' "$out" | tail -n 15 >&2
    die "$DONOR не подходит (нет TLS 1.3 или недоступен с этого сервера). Выберите другой сайт из белого списка: --sni …"
  fi
}

SUB_JSON=""
EXITS="[]"
# Стабильный HWID этого сервера: панель с лимитом устройств без заголовка x-hwid
# отдаёт пустую подписку-заглушку («приложение не поддерживает HWID»).
relay_hwid() {
  local src
  src="$(cat /etc/machine-id 2>/dev/null || hostname 2>/dev/null || echo rw-relay)"
  printf 'rw-relay:%s' "$src" | sha256sum | cut -c1-32
}

fetch_exits() {
  local url="$SUB_URL" body hdr code rc=0
  if [[ "$url" =~ ^https?:// && ! "$url" =~ /json/?$ ]]; then
    url="${url%/}/json"
  fi
  info "Читаю подписку служебного пользователя…"
  hdr="$(mktemp)"
  code="$(curl -sSL --max-time 25 -D "$hdr" -o "$hdr.body" -w '%{http_code}' \
      -A "rw-relay" -H "x-hwid: $(relay_hwid)" -H "x-device-os: Linux" \
      -H "x-ver-os: $(uname -r 2>/dev/null | cut -c1-32)" -H "x-device-model: rw-relay" \
      "$url" 2>/dev/null)" || rc=$?
  body="$(cat "$hdr.body" 2>/dev/null || true)"
  local h; h="$(tr -d '\r' <"$hdr" | tr 'A-Z' 'a-z')"
  rm -f "$hdr" "$hdr.body"
  if (( rc != 0 )) || [[ "$url" =~ ^https?:// && "$code" != 2* ]]; then
    die "Подписка не скачалась ($url, HTTP ${code:-нет ответа}). Проверьте ссылку и доступность страницы подписки с этого сервера."
  fi
  if grep -q '^x-hwid-max-devices-reached: *true' <<<"$h"; then
    die "Панель не выдала подписку: у пользователя достигнут лимит устройств (HWID). Откройте пользователя relay-ru в панели и поставьте «Лимит устройств» = 0 или удалите лишние устройства, затем запустите скрипт ещё раз."
  fi
  if grep -q '^x-hwid-not-supported: *true' <<<"$h"; then
    die "Панель не приняла HWID-заголовок этого сервера. Поставьте пользователю relay-ru «Лимит устройств» = 0 и запустите скрипт ещё раз."
  fi
  if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$body"; then
    die "Подписка вернула не Xray JSON (начало ответа: $(head -c 160 <<<"$body" | tr '\n' ' '))"
  fi
  SUB_JSON="$body"
  EXITS="$(jq -c '
      [ .[] | .outbounds[]?
        | select((.tag // "") | startswith("auto-"))
        | select(.protocol as $p | ["vless","vmess","trojan","shadowsocks","hysteria"] | index($p)) ]
      | unique_by(.tag)' <<<"$SUB_JSON")"
  local n all re skipped
  all="$EXITS"
  if (( $(jq 'length' <<<"$all") == 0 )); then
    if (( $(jq 'length' <<<"$SUB_JSON") == 0 )); then
      die "Подписка пустая: у пользователя нет ни одного хоста. Проверьте, что он активен и состоит во внутренних сквадах с инбаундами хостов авторежима."
    fi
    warn "Подписка вернула конфиги без выходов auto-…:"
    jq -r '.[] | "    • \(.remarks // "?")  →  \([.outbounds[]?.tag // empty] | join(", "))"' <<<"$SUB_JSON" >&2
    die "Нет хоста авторежима. Пользователю relay-ru нужны те же внутренние сквады, что и у вас (где виден хост авторежима и хосты AUTO_XHTTP / AUTO_HY2). Если у хоста авторежима ограничены сквады («Только для»), добавьте туда сквад relay-ru."
  fi
  # Оставляем только типы из --order (иначе лишние получили бы высший приоритет)
  re="^auto-($(tr ' ' '|' <<<"$ORDER"))(-[0-9]+)?\$"
  EXITS="$(jq -c --arg re "$re" '[ .[] | select(.tag | test($re)) ]' <<<"$all")"
  skipped="$(jq -r --arg re "$re" '[ .[] | select(.tag | test($re) | not) | .tag ] | join(", ")' <<<"$all")"
  n="$(jq 'length' <<<"$EXITS")"
  (( n > 0 )) || die "В авторежиме нет хостов нужных типов ($ORDER). Есть: $(jq -r 'map(.tag) | join(", ")' <<<"$all"). Добавьте хостам теги AUTO_XHTTP / AUTO_HY2 или измените --order."
  ok "Выходы ($n): $(jq -r 'map(.tag) | join(", ")' <<<"$EXITS")"
  [[ -n "$skipped" ]] && info "Не используются на этой ноде (нет в --order): $skipped"
  return 0
}

GEO_DOMAINS=()
GEO_IPS=()
probe_geo() {
  local s cfg
  for s in "${GEO_DOMAIN_CANDIDATES[@]}"; do
    cfg="{\"outbounds\":[{\"tag\":\"b\",\"protocol\":\"blackhole\"}],\"routing\":{\"rules\":[{\"domain\":[\"$s\"],\"outboundTag\":\"b\"}]}}"
    printf '%s' "$cfg" | $XRAY_CMD run -test -c stdin: >/dev/null 2>&1 && GEO_DOMAINS+=("$s")
  done
  for s in "${GEO_IP_CANDIDATES[@]}"; do
    cfg="{\"outbounds\":[{\"tag\":\"b\",\"protocol\":\"blackhole\"}],\"routing\":{\"rules\":[{\"ip\":[\"$s\"],\"outboundTag\":\"b\"}]}}"
    printf '%s' "$cfg" | $XRAY_CMD run -test -c stdin: >/dev/null 2>&1 && GEO_IPS+=("$s")
  done
  if ((${#GEO_DOMAINS[@]} + ${#GEO_IPS[@]})); then
    ok "Списки из geo-файлов ноды: ${GEO_DOMAINS[*]} ${GEO_IPS[*]}"
  else
    warn "В geo-файлах ноды нет категорий мессенджеров — использую только встроенные списки"
  fi
}

# ---------- профиль ----------
build_costs() {
  local i=0 t costs='[]'
  for t in $ORDER; do
    costs="$(jq -c --arg m "^auto-${t}\$" --argjson v "$((10**i))" '. + [{regexp: true, match: $m, value: $v}]' <<<"$costs")"
    i=$((i + 1))
  done
  i=0
  for t in $ORDER; do
    costs="$(jq -c --arg m "^auto-${t}-\\d+\$" --argjson v "$((10**(5 + i)))" '. + [{regexp: true, match: $m, value: $v}]' <<<"$costs")"
    i=$((i + 1))
  done
  COSTS="$costs"
  FALLBACK=""
  for t in $ORDER; do
    if jq -e --arg tag "auto-$t" 'any(.[]; .tag == $tag)' >/dev/null <<<"$EXITS"; then FALLBACK="auto-$t"; break; fi
  done
  [[ -n "$FALLBACK" ]] || FALLBACK="$(jq -r '.[0].tag' <<<"$EXITS")"
}

# Хост страницы подписки из ссылки (https://sub.example.com/xxx → sub.example.com)
sub_host_of() {
  [[ "$1" =~ ^https?://([^/:?#]+) ]] && printf '%s' "${BASH_REMATCH[1],,}"
  return 0
}

render_profile() {
  build_costs
  local allow=() d sub_host
  for d in "${ALLOW_DOMAINS[@]}"; do allow+=("domain:$d"); done
  # Страница подписки: чтобы открывалась и обновлялась при белых списках
  sub_host="$(sub_host_of "$SUB_URL")"
  [[ -n "$sub_host" && ! "$sub_host" =~ ^[0-9.]+$ ]] && allow+=("full:$sub_host")

  jq -n \
    --arg tag "$TAG" --arg donor "$DONOR" --arg transport "$TRANSPORT" \
    --arg pk "$RELAY_PRIVKEY" --arg sid1 "$RELAY_SID1" --arg sid2 "$RELAY_SID2" \
    --arg path "$RELAY_PATH" --arg dec "$RELAY_DECRYPTION" \
    --argjson exits "$EXITS" --argjson costs "$COSTS" --arg fallback "$FALLBACK" \
    --argjson allow "$(json_array "${allow[@]}")" \
    --argjson ping "$(json_array "${PING_DOMAINS[@]}")" \
    --argjson msg "$(json_array "${MSG_DOMAINS[@]}" "${GEO_DOMAINS[@]}" "${PUSH_DOMAINS[@]}")" \
    --argjson metaother "$(json_array "${META_OTHER_DOMAINS[@]}")" \
    --argjson ips "$(json_array "${TG_CIDRS[@]}" "${META_CIDRS[@]}" "${GEO_IPS[@]}")" \
    --argjson dnsips "$(json_array "${DNS_IPS[@]}")" \
    --arg ports "$MSG_PORTS" \
    '{
      log: { loglevel: "none" },
      policy: { levels: { "0": { handshake: 8, connIdle: 1800, uplinkOnly: 2, downlinkOnly: 5 } } },
      inbounds: [
        {
          tag: $tag, port: 443, listen: "0.0.0.0", protocol: "vless",
          settings: {
            clients: [],
            decryption: (if $transport == "xhttp" then $dec else "none" end),
            flow: "xtls-rprx-vision"
          },
          sniffing: { enabled: true, routeOnly: true, destOverride: ["http", "tls", "quic"] },
          streamSettings: ({
            network: (if $transport == "xhttp" then "xhttp" else "raw" end),
            security: "reality",
            realitySettings: {
              show: false, target: ($donor + ":443"), xver: 0,
              serverNames: [$donor], privateKey: $pk, shortIds: [$sid1, $sid2]
            }
          } + (if $transport == "xhttp" then { xhttpSettings: { mode: "auto", path: $path } } else {} end))
        }
      ],
      outbounds: ($exits + [
        { tag: "DIRECT", protocol: "freedom" },
        { tag: "BLOCK", protocol: "blackhole" }
      ]),
      burstObservatory: {
        subjectSelector: ["auto-"],
        pingConfig: {
          destination: "https://www.gstatic.com/generate_204",
          httpMethod: "GET", interval: "2m", sampling: 3, timeout: "10s"
        }
      },
      routing: {
        domainStrategy: "AsIs",
        balancers: [
          {
            tag: "auto", selector: ["auto-"], fallbackTag: $fallback,
            strategy: { type: "leastLoad", settings: { expected: 1, costs: $costs } }
          }
        ],
        rules: (
          [ { ip: ["geoip:private"], outboundTag: "BLOCK" },
            { protocol: ["bittorrent"], outboundTag: "BLOCK" } ]
          + (if ($allow | length) > 0 then [ { ruleTag: "WL_ALLOW", domain: $allow, balancerTag: "auto" } ] else [] end)
          + [ { ruleTag: "WL_PING", domain: $ping, balancerTag: "auto" },
              { ruleTag: "WL_MESSENGERS", domain: $msg, balancerTag: "auto" },
              { ruleTag: "WL_META_OTHER", domain: $metaother, outboundTag: "BLOCK" },
              { ruleTag: "WL_MESSENGER_IPS", ip: $ips, balancerTag: "auto" },
              { ruleTag: "WL_DNS", ip: $dnsips, port: "53,443,853", balancerTag: "auto" },
              { ruleTag: "WL_PORTS", network: "tcp", port: $ports, balancerTag: "auto" },
              { ruleTag: "WL_REST", network: "tcp,udp", outboundTag: "BLOCK" } ]
        )
      }
    }' > "$PROFILE_FILE.tmp" || die "Не удалось собрать профиль (это баг скрипта)"
  mv "$PROFILE_FILE.tmp" "$PROFILE_FILE"
  chmod 600 "$PROFILE_FILE"
  ok "Профиль собран: $PROFILE_FILE (приоритет выходов: $ORDER; запасной: $FALLBACK)"
}

validate_profile() {
  local out
  if out="$($XRAY_CMD run -test -c stdin: < "$PROFILE_FILE" 2>&1)"; then
    ok "xray run -test: профиль принят ядром ноды"
    return 0
  fi
  printf '%s\n' "$out" | tail -n 20 >&2
  die "Xray не принял профиль (вывод выше) — в панель его не вставляйте."
}

# ---------- установка ноды ----------
read_secret_key() {
  [[ -n "$SECRET_KEY" ]] && return 0
  if [[ -f "$ENV_FILE" ]] && grep -q '^SECRET_KEY=..' "$ENV_FILE"; then
    info "SECRET_KEY уже сохранён в $ENV_FILE — использую его"
    return 0
  fi
  if ! ask SECRET_KEY "Вставьте SECRET_KEY ноды из панели"; then
    echo
    warn "SECRET_KEY не задан. Когда создадите ноду в панели, запустите:"
    warn "  sudo bash $0 --secret-key 'КЛЮЧ_ИЗ_ПАНЕЛИ'"
    exit 0
  fi
}

normalize_secret_key() {
  [[ -n "$SECRET_KEY" ]] || return 0
  SECRET_KEY="$(tr -d '[:space:]' <<<"$SECRET_KEY")"
  SECRET_KEY="${SECRET_KEY#SECRET_KEY=}"
  SECRET_KEY="${SECRET_KEY#-SECRET_KEY=}"
  SECRET_KEY="${SECRET_KEY#\"}"; SECRET_KEY="${SECRET_KEY%\"}"
  SECRET_KEY="${SECRET_KEY#\'}"; SECRET_KEY="${SECRET_KEY%\'}"
  [[ "$SECRET_KEY" =~ ^[A-Za-z0-9+/=._-]{20,}$ ]] || die "SECRET_KEY выглядит неверно — скопируйте значение целиком из панели"
}

write_compose() {
  if [[ -f "$COMPOSE_FILE" ]] && ! grep -qF "$COMPOSE_MARK" "$COMPOSE_FILE"; then
    die "Уже есть $COMPOSE_FILE (не от этого скрипта, похоже на установку eGames). Для такой ноды соберите только профиль: --render-only"
  fi
  mkdir -p "$NODE_DIR"
  cat > "$COMPOSE_FILE" <<EOF
$COMPOSE_MARK — нода Remnawave для ретранслятора белых списков
services:
  remnanode:
    image: $NODE_IMAGE
    container_name: $NODE_CONTAINER
    hostname: $NODE_CONTAINER
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    env_file:
      - .env
    logging:
      driver: json-file
      options:
        max-size: "5m"
        max-file: "2"
EOF
  if [[ -n "$SECRET_KEY" ]]; then
    umask 077
    printf 'NODE_PORT=%s\nSECRET_KEY=%s\n' "$NODE_PORT" "$SECRET_KEY" > "$ENV_FILE"
    chmod 600 "$ENV_FILE"
  else
    sed -i "s/^NODE_PORT=.*/NODE_PORT=$NODE_PORT/" "$ENV_FILE"
  fi
  ok "Создан $COMPOSE_FILE"
}

# Порты SSH: текущее подключение + конфиг sshd + слушающие сокеты (в т.ч. ssh.socket)
ssh_ports() {
  {
    [[ -n "${SSH_CONNECTION:-}" ]] && awk '{print $4}' <<<"$SSH_CONNECTION"
    sshd -T 2>/dev/null | awk '$1 == "port" {print $2}'
    ss -Hltnp 2>/dev/null | awk '/"sshd"|"systemd".*ssh/ {n=split($4, a, ":"); print a[n]}'
  } | grep -E '^[0-9]+$' | sort -un | tr '\n' ' ' | sed 's/ $//' | { read -r p || true; echo "${p:-22}"; }
}

check_port_443() {
  local l
  l="$(ss -Hltnp 'sport = :443' 2>/dev/null || true)"
  if [[ -n "$l" ]] && ! grep -qE '"(xray|rw-core)"' <<<"$l"; then
    die "TCP 443 уже занят другим процессом: $l — освободите порт (например, остановите веб-сервер из образа хостера)"
  fi
}

setup_firewall() {
  (( NO_FIREWALL )) && { warn "ufw не настраиваю (--no-firewall). Откройте только TCP 443, SSH и порт $NODE_PORT для IP панели."; return 0; }
  if ! command -v ufw >/dev/null 2>&1; then
    info "Устанавливаю ufw…"
    apt-get install -y -qq ufw >/dev/null || { warn "ufw не установился — настройте фаервол вручную"; return 0; }
  fi
  local p ip
  for p in $(ssh_ports); do ufw allow "$p"/tcp comment "$UFW_TAG SSH" >/dev/null; done
  ufw allow 443/tcp comment "$UFW_TAG" >/dev/null
  if ((${#PANEL_IPS[@]})); then
    for ip in "${PANEL_IPS[@]}"; do
      ufw allow from "$ip" to any port "$NODE_PORT" proto tcp comment "$UFW_TAG panel" >/dev/null
    done
  else
    warn "IP панели не задан (--panel-ip) — порт $NODE_PORT открыт для всех. Лучше ограничить: перезапустите с --panel-ip"
    ufw allow "$NODE_PORT"/tcp comment "$UFW_TAG panel" >/dev/null
  fi
  if ! ufw status 2>/dev/null | grep -q '^Status: active'; then
    echo "Будут открыты только: SSH ($(ssh_ports)), 443/tcp и $NODE_PORT/tcp для панели. Остальное закроется."
    if confirm "Включить ufw?"; then
      ufw --force enable >/dev/null
    else
      warn "ufw не включён — закройте лишние порты сами"
      return 0
    fi
  else
    ufw reload >/dev/null
  fi
  ok "ufw: открыты SSH, 443/tcp, $NODE_PORT/tcp для панели ${PANEL_IPS[*]:-(всем)}"
  warn "Если у хостера есть свой сетевой фаервол (группы безопасности) — откройте в нём те же порты."
}

setup_sysctl() {
  modprobe tcp_bbr 2>/dev/null || true
  {
    echo "# rw-relay"
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
      echo "net.core.default_qdisc = fq"
      echo "net.ipv4.tcp_congestion_control = bbr"
    fi
    echo "# долгие соединения мессенджеров через NAT операторов"
    echo "net.ipv4.tcp_keepalive_time = 300"
    echo "net.ipv4.tcp_keepalive_intvl = 30"
    echo "net.ipv4.tcp_keepalive_probes = 5"
  } > "$SYSCTL_FILE"
  sysctl -q -p "$SYSCTL_FILE" >/dev/null 2>&1 || warn "sysctl применился не полностью"
  ok "sysctl: BBR и keepalive"
}

start_node() {
  info "Запускаю ноду…"
  (cd "$NODE_DIR" && $COMPOSE up -d >/dev/null)
  local i
  for i in $(seq 1 15); do
    [[ "$(docker inspect -f '{{.State.Running}}' "$NODE_CONTAINER" 2>/dev/null || true)" == "true" ]] && break
    sleep 2
  done
  [[ "$(docker inspect -f '{{.State.Running}}' "$NODE_CONTAINER" 2>/dev/null || true)" == "true" ]] \
    || { docker logs --tail 30 "$NODE_CONTAINER" 2>&1 | sed 's/^/  /' >&2; die "Контейнер ноды не запустился (лог выше)"; }
  ok "Контейнер ноды запущен, жду подключения панели…"
  for i in $(seq 1 30); do
    if [[ -n "$(ss -Hltn 'sport = :443' 2>/dev/null)" ]]; then
      ok "Панель подключилась, Xray слушает 443 — нода работает"
      return 0
    fi
    sleep 3
  done
  warn "За 90 секунд Xray не запустился. Проверьте в панели: нода создана с профилем этого скрипта и включённым инбаундом,"
  warn "IP ноды = $PUBLIC_IP, порт $NODE_PORT; SECRET_KEY верный; IP панели = ${PANEL_IPS[*]:-?}. Последние строки лога:"
  docker logs --tail 20 "$NODE_CONTAINER" 2>&1 | sed 's/^/  /' >&2 || true
}

# ---------- подсказки ----------
print_panel_steps() {
  cat <<EOF

================ ШАГИ В ПАНЕЛИ REMNAWAVE ================
1) Конфиг-профили → Создать → «RU-RELAY» → вставьте содержимое файла:
     cat $PROFILE_FILE
2) Ноды → Создать:
     Адрес: $PUBLIC_IP   Порт: $NODE_PORT
     Конфиг-профиль: RU-RELAY, инбаунд $TAG — включить
     Скопируйте SECRET_KEY из окна создания ноды.
=========================================================

EOF
}

print_hosts() {
  local extra=""
  [[ "$TRANSPORT" == "xhttp" ]] && extra="   XHTTP extra params: не нужны (путь и режим берутся из инбаунда)"
  {
    echo "================ ХОСТ ДЛЯ ПАНЕЛИ ================"
    echo "Внутренние сквады → создать «Белые списки» → только инбаунд $TAG;"
    echo "добавьте туда пользователей, которым нужен доступ при белых списках."
    echo
    echo "Хосты → создать:"
    echo "   Название: 📵 Мессенджеры (белые списки)"
    echo "   Инбаунд: $TAG"
    echo "   Адрес: $PUBLIC_IP   Порт: 443   SNI: $DONOR"
    echo "   Fingerprint: $FINGERPRINT   Security layer: Default"
    [[ -n "$extra" ]] && echo "$extra"
    echo "   Шаблон Xray JSON: WL (файл wl-template.xray.json из репозитория)"
    echo "   Тег AUTO_* этому хосту НЕ ставьте — в обычный авторежим он не входит."
    echo
    echo "Torrent Blocker на зарубежных нодах: добавьте $PUBLIC_IP в ignoreLists.ip —"
    echo "все пользователи ретранслятора выходят с этого IP, бан отрезал бы всех."
    echo
    echo "Служебный пользователь: без лимита трафика и срока; если сервер скомпрометирован —"
    echo "сбросьте ему подписку в панели и запустите здесь: sudo bash $0 --update --sub НОВАЯ_ССЫЛКА"
    echo "Изменили авторежим (новые хосты AUTO_*, --regen на зарубежной ноде) — запустите:"
    echo "   sudo bash $0 --update   и замените содержимое профиля RU-RELAY в панели."
    echo "=================================================="
  } | tee "$HOSTS_FILE"
  chmod 600 "$HOSTS_FILE"
}

# ---------- откат ----------
rollback() {
  need_root
  info "Откат rw-relay"
  if [[ -f "$COMPOSE_FILE" ]] && grep -qF "$COMPOSE_MARK" "$COMPOSE_FILE"; then
    detect_compose
    [[ -n "$COMPOSE" ]] && (cd "$NODE_DIR" && $COMPOSE down >/dev/null 2>&1) || docker rm -f "$NODE_CONTAINER" >/dev/null 2>&1 || true
    ok "Нода остановлена (файлы оставлены в $NODE_DIR)"
  fi
  if command -v ufw >/dev/null 2>&1; then
    local n
    # Правила SSH не трогаем, чтобы не потерять доступ к серверу
    while n="$(ufw status numbered 2>/dev/null | grep "$UFW_TAG" | grep -v "$UFW_TAG SSH" | head -n1 | sed -n 's/^\[ *\([0-9]\{1,\}\)\].*/\1/p')" && [[ -n "$n" ]]; do
      ufw --force delete "$n" >/dev/null
    done
    ok "Правила ufw rw-relay удалены (доступ по SSH оставлен)"
  fi
  rm -f "$SYSCTL_FILE"
  ok "Готово. Ключи остались в $STATE_DIR. Удалите ноду и хост в панели."
}

# ---------- main ----------
main() {
  if [[ "$MODE" == "rollback" ]]; then rollback; exit 0; fi
  need_root
  ensure_tools
  load_state
  validate_params

  if [[ "$MODE" == "install" ]]; then
    install_docker
    set_registry_mirror
    pull_image
  else
    command -v docker >/dev/null 2>&1 || die "Docker не установлен — сначала обычный запуск без --update/--render-only"
  fi
  $XRAY_CMD version </dev/null >/dev/null 2>&1 || die "Xray из образа $NODE_IMAGE не запускается"

  detect_public_ip
  gen_secrets
  [[ "$MODE" == "update" ]] || check_donor
  fetch_exits
  probe_geo
  render_profile
  validate_profile
  save_state

  cat <<EOF

Ретранслятор:
  • Вход: VLESS REALITY ($TRANSPORT), $PUBLIC_IP:443, маскировка под $DONOR
  • Пропускаются: WhatsApp, Telegram, Signal, Threema, пуш-уведомления, DNS, проверка пинга, страница подписки${ALLOW_DOMAINS[*]:+, ${ALLOW_DOMAINS[*]}}
  • Выход: авторежим из $(jq 'length' <<<"$EXITS") хостов, приоритет: $ORDER
EOF

  case "$MODE" in
    render)
      print_panel_steps; print_hosts; exit 0 ;;
    update)
      echo
      ok "Профиль обновлён. В панели: Конфиг-профили → RU-RELAY → замените содержимое на:"
      echo "   cat $PROFILE_FILE"
      exit 0 ;;
  esac

  if [[ -z "$SECRET_KEY" ]] && [[ -f "$ENV_FILE" ]] && grep -q '^SECRET_KEY=..' "$ENV_FILE"; then
    info "Нода уже установлена. Если профиль изменился — замените содержимое RU-RELAY в панели: cat $PROFILE_FILE"
  else
    print_panel_steps
  fi
  read_secret_key
  normalize_secret_key
  save_state
  check_port_443
  write_compose
  setup_firewall
  setup_sysctl
  start_node
  echo
  print_hosts
}

main "$@"
