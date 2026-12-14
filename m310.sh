#!/usr/bin/env bash
# m310.sh — локальная активация и управление 70mai M310 PRO (DR1400_A01)
# в обход фирменного приложения. Работает по открытому HTTP-API камеры.
#
# Устройство принадлежит пользователю; инструмент служит интероперабельности.
# Подробности протокола: README.md
#
# Список команд — `m310.sh --help` (функция usage ниже). Протокол — в README.md.
#
# ВАЖНО (см. раздел «Ограничения» в README):
#   • settime: применяется и переживает обесточивание (проверено). Часового пояса
#     нет — задаётся местное время. Если инертно — 'reset --yes' и повтор.
#
# Переменные окружения:
#   CAM_IP   — адрес камеры (по умолчанию 192.168.0.1)
#   CAM_IF   — исходный IP/интерфейс для привязки запроса (обычно определяется сам)

set -euo pipefail

CAM_IP="${CAM_IP:-192.168.0.1}"
CAM_IF="${CAM_IF:-}"

# Инверсия семантики микрофона (классическая ловушка сопровождения): в прошивке
# ключ -enable=0 означает микрофон ВКЛ, -enable=1 → ВЫКЛ (пишется в audioin_mute).
readonly MIC_ON=0 MIC_OFF=1

die() { echo "ОШИБКА: $*" >&2; exit 1; }

# --- Определение исходного интерфейса ----------------------------------------
# Камера-AP живёт на 192.168.0.1. Если ПК одновременно в LAN и в Wi-Fi камеры и
# обе сети — 192.168.0.0/24, то адрес .1 перехватывает домашний роутер. Поэтому
# запросы к камере привязываем к тому локальному IP, через который .1 — это
# именно камера. Подбираем: берём все свои IP вида 192.168.0.x и проверяем, кто
# из них видит DR1400.
local_ips_in_cam_subnet() {
  local prefix="${CAM_IP%.*}."   # 192.168.0.
  if command -v ip >/dev/null 2>&1; then                 # Linux
    ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1
  else                                                   # macOS / BSD
    ifconfig 2>/dev/null | awk '/inet /{print $2}'
  fi | grep -F "$prefix" | grep -vx "$CAM_IP" || true
}

probe_from() { # $1 = source IP; echo device name on success
  curl -s -m 4 --interface "$1" \
    "http://${CAM_IP}/cgi-bin/getdeviceattr.cgi" 2>/dev/null
}

detect_iface() {
  [ -n "$CAM_IF" ] && return 0
  local ip body
  for ip in $(local_ips_in_cam_subnet); do
    body="$(probe_from "$ip" || true)"
    if printf '%s' "$body" | grep -q '"name"'; then
      CAM_IF="$ip"
      return 0
    fi
  done
  # не нашли явного — пробуем без привязки
  body="$(curl -s -m 4 "http://${CAM_IP}/cgi-bin/getdeviceattr.cgi" 2>/dev/null || true)"
  printf '%s' "$body" | grep -q '"name"' && { CAM_IF=""; return 0; }
  die "камера $CAM_IP не отвечает. Подключитесь к Wi-Fi камеры (SSID 70mai_*) и повторите."
}

# --- HTTP ---------------------------------------------------------------------
# Единая обёртка над curl. Одно место для: привязки к интерфейсу камеры (если он
# найден — см. «Коллизия подсетей»), surf-аута ошибок (-S) и -f, чтобы сетевые сбои
# и HTTP-ошибки ВСПЛЫВАЛИ (а не выглядели успехом с пустым телом). Таймаут — через
# CAM_TIMEOUT (по умолч. 15 с). Доп. опции curl и путь передаются как "$@".
cam_curl() { # $@ = доп. опции curl + URL-путь (начиная с /) последним
  local url="${*: -1}"; set -- "${@:1:$#-1}"
  local args=(-sS -f -m "${CAM_TIMEOUT:-15}")
  [ -n "$CAM_IF" ] && args+=(--interface "$CAM_IF")
  curl "${args[@]}" "$@" "http://${CAM_IP}${url}"
}
req() { cam_curl "$1"; }                 # $1 = path (начиная с /)
cgi() { cam_curl "/cgi-bin/$1"; }        # $1 = <name>.cgi?...

# достаёт значение ключа из плоского JSON камеры: сперва строковое "ключ":"val",
# затем — числовое "ключ":123 без кавычек (устойчивее к другой прошивке).
jval() { # $1 = ключ; JSON на stdin
  local key="$1" in out
  in="$(cat)"
  out="$(printf '%s' "$in" | sed -n 's/.*"'"$key"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  [ -z "$out" ] && out="$(printf '%s' "$in" | sed -n -E 's/.*"'"$key"'"[[:space:]]*:[[:space:]]*([0-9][0-9.]*).*/\1/p')"
  printf '%s' "$out"
}

# --- Команды ------------------------------------------------------------------
cmd_status() {
  detect_iface
  local attr dvr sd cnt st menu enc_ resol
  attr="$(cgi 'getdeviceattr.cgi?-act=get')"
  dvr="$(cgi 'getdvrstate.cgi?-act=get')"
  sd="$(cgi 'getsdstate.cgi?-act=get')"
  cnt="$(cgi 'getfilecount.cgi?-act=get')"
  st="$(cgi 'getsystime.cgi?-act=get' | jval systime)"
  menu="$(cgi 'getAllMenu.cgi?-act=get')"
  local split; split="$(printf '%s' "$menu" | jval splittime)"
  case "$split" in
    0)  split="0 (единый файл)" ;;
    "") split="?" ;;
    *)  split="$split с" ;;
  esac
  local snd; snd="$(printf '%s' "$menu" | jval soundenable)"
  case "$snd" in
    1)  snd="вкл" ;;
    0)  snd="выкл" ;;
    *)  snd="?" ;;
  esac
  # микрофон записи: audioin_mute=0 → вкл, 1 → выкл
  local mic; mic="$(cgi 'getaudioin.cgi?-act=get' | jval audioin_mute)"
  case "$mic" in
    0)  mic="вкл" ;;
    1)  mic="выкл" ;;
    *)  mic="?" ;;
  esac

  echo "Камера:        $CAM_IP  (через ${CAM_IF:-прямое соединение})"
  echo "Модель:        $(printf '%s' "$attr" | jval name)"
  echo "Прошивка:      $(printf '%s' "$attr" | jval softversion) ($(printf '%s' "$attr" | jval softversion_date))"
  local gm; gm="$(printf '%s' "$attr" | jval guidemode)"
  echo "guidemode:     $gm   $([ "$gm" = 0 ] && echo '→ активна (запись разрешена)' || echo '→ ЗАБЛОКИРОВАНА, нужна activate')"
  echo "Запись (rec):  $(printf '%s' "$dvr" | jval rec)"
  echo "Сегмент:       $split"
  echo "Микрофон:      $mic"
  echo "Звук вкл-я:    $snd"
  local crash csens
  crash="$(printf '%s' "$menu" | jval emergency_video_enable)"
  csens="$(printf '%s' "$menu" | jval emergency_video_sens)"
  echo "Датчик удара:  $([ "$crash" = 1 ] && echo вкл || echo выкл) (чувств. ${csens:-?}/5)"
  echo "SD:            $(printf '%s' "$sd" | jval sdstate)  $(printf '%s' "$sd" | jval sdused)/$(printf '%s' "$sd" | jval sdtotal)"
  # systime как YYYYMMDDHHMMSS → читаемый вид
  local f="$st"
  [ "${#st}" = 14 ] && f="${st:0:4}-${st:4:2}-${st:6:2} ${st:8:2}:${st:10:2}:${st:12:2}"
  echo "Время камеры:  $f"
  echo "Счётчики:      $cnt"
}

cmd_activate() {
  detect_iface
  local before after r
  before="$(cgi 'getdeviceattr.cgi?-act=get' | jval guidemode)"
  echo "guidemode до:  ${before:-?}"
  r="$(cgi 'quitguidemode.cgi?-act=set')"
  echo "quitguidemode: $r"
  after="$(cgi 'getdeviceattr.cgi?-act=get' | jval guidemode)"
  local rec; rec="$(cgi 'getdvrstate.cgi?-act=get' | jval rec)"
  echo "guidemode после: ${after:-?}   rec: ${rec:-?}"
  if [ "$after" = 0 ] && [ "$rec" = 1 ]; then
    echo "✓ Камера активирована и пишет. Приложение не требуется."
  else
    echo "⚠ Не подтверждено (guidemode=$after, rec=$rec). Проверьте SD-карту и повторите." >&2
    exit 1
  fi
}

# Листинг через directory-index thttpd (надёжнее CGI getfilelist).
# Во время активной записи папки могут отдавать 503 — делаем несколько попыток.
cmd_list() {
  detect_iface
  local dir="${1:-/mnt/sd/Normal/Front/}"
  [ "${dir%/}" = "$dir" ] && dir="$dir/"
  local body try
  for try in 1 2 3 4 5; do
    body="$(req "$dir" 2>/dev/null || true)"   # 503 при активной записи — ожидаемо
    printf '%s' "$body" | grep -q 'href=' && break
    sleep 1
  done
  printf '%s' "$body" \
    | grep -oE 'href="[^"]+"' | sed -E 's/href="([^"]+)"/\1/' \
    | grep -vE '/\.\.?/$' || echo "(пусто или 503 — повторите; идёт запись)"
}

cmd_pull() {
  local path="${1:?укажите путь на SD, напр. /mnt/sd/Normal/Front/NO...MP4}"
  local out="${2:-$(basename "$path")}"
  if [ -e "$out" ]; then
    die "файл '$out' уже существует — не перезаписываю. Удалите его или задайте
     другое имя вторым аргументом:  m310.sh pull '$path' OUT"
  fi
  detect_iface
  echo "Скачиваю http://${CAM_IP}${path} → $out"
  CAM_TIMEOUT=600 cam_curl -o "$out" "$path"
  echo "✓ $(ls -l "$out" | awk '{print $5}') байт → $out"
}

# Снимок с камеры: делает кадр (photo.cgi пишет JPG на SD), затем скачивает его
# по HTTP и, на macOS, открывает. Удобно настроит угол камеры. ⚠ Камера издаст
# звук затвора (глушится 'setmute on'). Снимок остаётся на SD.
cmd_photo() {
  detect_iface
  local out="${1:-}" resp path
  resp="$(cgi 'photo.cgi?-act=set')"
  path="$(printf '%s' "$resp" | jval default_path)"
  [ -z "$path" ] && die "камера не вернула путь снимка. Ответ: $resp"
  echo "Снято: $path"
  out="${out:-$(basename "$path")}"
  [ -e "$out" ] && die "файл '$out' уже существует — не перезаписываю. Задайте имя: m310.sh photo OUT.JPG"
  echo "Скачиваю http://${CAM_IP}${path} → $out"
  CAM_TIMEOUT=120 cam_curl -o "$out" "$path"
  echo "✓ $(ls -l "$out" | awk '{print $5}') байт → $out"
  command -v open >/dev/null 2>&1 && open "$out" 2>/dev/null || true
}

cmd_settime() {
  local ts="${1:-$(date +%Y%m%d%H%M%S)}"
  case "$ts" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) die "TS должен быть 14 цифр YYYYMMDDHHMMSS, получено: $ts" ;;
  esac
  # отсев невозможных дат (99999999999999 и т.п.); 10# — форсируем десятичную
  local Y=$((10#${ts:0:4})) Mo=$((10#${ts:4:2})) D=$((10#${ts:6:2}))
  local H=$((10#${ts:8:2})) Mi=$((10#${ts:10:2})) S=$((10#${ts:12:2}))
  { [ "$Y" -ge 2000 ] && [ "$Y" -le 2099 ] && [ "$Mo" -ge 1 ] && [ "$Mo" -le 12 ] &&
    [ "$D" -ge 1 ] && [ "$D" -le 31 ] && [ "$H" -le 23 ] && [ "$Mi" -le 59 ] &&
    [ "$S" -le 59 ]; } || die "невозможные дата/время: $ts (ожидается реальный YYYYMMDDHHMMSS, годы 2000–2099)"
  detect_iface
  echo "Ставлю -time=$ts"
  echo "ответ: $(cgi "setsystime.cgi?-act=set&-time=$ts")"
  echo "проверка: systime=$(cgi 'getsystime.cgi?-act=get' | jval systime)"
  echo "ℹ Применяется и переживает обесточивание (проверено). Часового пояса нет —"
  echo "  задаётся местное время. Если часы НЕ изменились — 'reset --yes' и повтор"
  echo "  (до сброса RTC бывает в сбойном состоянии). См. README."
}

# Длина сегмента записи. Ключ -splittime (с дефисом), секунды из белого списка.
# ПРИМЕНЯЕТСЯ (проверено: splittime=180 → клипы ровно 180.0 с по ffprobe). Эффект
# виден не сразу — со следующего нового сегмента. Если не меняется — см. заметку
# про factory reset в README (до сброса бывает застрявшее состояние).
cmd_setsplit() {
  local sec="${1:?секунды: 0, 60, 120, 180 или 300}"
  case "$sec" in
    0|60|120|180|300) ;;
    *) die "допустимо только 0|60|120|180|300 секунд (0=единый файл, 1/2/3/5 мин), получено: $sec" ;;
  esac
  detect_iface
  echo "Ставлю -splittime=$sec"
  echo "ответ: $(cgi "setsplittime.cgi?-act=set&-splittime=$sec")"
  echo "проверка (флаг): $(cgi 'getsplittime.cgi?-act=get' | jval splittime) с"
  echo "ℹ Применится со следующего нового сегмента. Если не меняется — см. README"
  echo "  (до factory reset бывает застрявшее состояние)."
}

# Микрофон. ВАЖНО: ключ сеттера — -enable (НЕ audioin_mute), и он пишется
# в флаг audioin_mute напрямую: -enable=1 → audioin_mute=1 (микрофон ВЫКЛ),
# -enable=0 → микрофон ВКЛ. Применяется сразу (hi_mpi_aenc_set_mute). Проверено.
cmd_setmic() {
  detect_iface
  local arg="${1:?on или off}" v
  case "$arg" in
    on|1|вкл)   v=$MIC_ON ;;
    off|0|выкл) v=$MIC_OFF ;;
    *) die "ожидается on|off, получено: $arg" ;;
  esac
  echo "Микрофон записи → $([ "$v" = "$MIC_ON" ] && echo вкл || echo выкл)"
  echo "ответ: $(cgi "setaudioin.cgi?-act=set&-enable=$v")"
  local m; m="$(cgi 'getaudioin.cgi?-act=get' | jval audioin_mute)"
  echo "проверка: audioin_mute=$m ($([ "$m" = 0 ] && echo микрофон\ вкл || echo микрофон\ выкл))"
}

# Звук включения (мелодия/сигнал при старте), поле getsoundenable=enable.
# Пишет флаг 0x25 — тот же, что setbootmusic; getAllMenu показывает его как
# soundenable И bootmusic одновременно (проверено). ⚠ Это НЕ микрофон (setmic).
cmd_setsound() {
  detect_iface
  local arg="${1:?on или off}" v
  case "$arg" in
    on|1|вкл)   v=1 ;;
    off|0|выкл) v=0 ;;
    *) die "ожидается on|off, получено: $arg" ;;
  esac
  echo "Звук включения → $([ "$v" = 1 ] && echo вкл || echo выкл)"
  echo "ответ: $(cgi "setsoundenable.cgi?-act=set&-enable=$v")"
  echo "проверка: $(cgi 'getsoundenable.cgi?-act=get' | jval enable)"
}

# Полный мьют динамика камеры. ВАЖНО: ключ сеттера — -volum_mute_enable (имя поля,
# НЕ -enable; -enable тут не работает). volum_mute_enable=1 → звук ВЫКЛ. Проверено
# по read-back. on = заглушить, off = вернуть звук.
cmd_setmute() {
  detect_iface
  local arg="${1:?on (заглушить) или off (вернуть звук)}" v
  case "$arg" in
    on|1|вкл)   v=1 ;;   # mute on  → динамик молчит
    off|0|выкл) v=0 ;;
    *) die "ожидается on|off, получено: $arg" ;;
  esac
  echo "Мьют динамика → $([ "$v" = 1 ] && echo 'вкл (тишина)' || echo 'выкл (звук есть)')"
  echo "ответ: $(cgi "setspeakermute.cgi?-act=set&-volum_mute_enable=$v")"
  echo "проверка: volum_mute_enable=$(cgi 'getspeakermute.cgi?-act=get' | jval volum_mute_enable)"
}

# Датчик удара (G-сенсор) — экстренная запись по удару.
# Вкл/выкл: ключ -emergency_video_enable (флаг 0x2c), сохраняется. Проверено по read-back.
cmd_setcrash() {
  detect_iface
  local arg="${1:?on или off}" v
  case "$arg" in
    on|1|вкл)   v=1 ;;
    off|0|выкл) v=0 ;;
    *) die "ожидается on|off, получено: $arg" ;;
  esac
  echo "Датчик удара → $([ "$v" = 1 ] && echo вкл || echo выкл)"
  echo "ответ: $(cgi "setemergencyenable.cgi?-act=set&-emergency_video_enable=$v")"
  echo "проверка: emergency_video_enable=$(cgi 'getemergencyenable.cgi?-act=get' | jval emergency_video_enable)"
}

# Чувствительность датчика удара, 1..5 (1=низкая … 5=высокая, по умолч. 2).
# Проверено: принимаются 1..5, вне диапазона (0, >5) отвергается с сохранением текущего.
# Применяется и сохраняется. Диапазон/направление — по офиц. инструкции (G-sensor 1–5).
# Ключ -emergency_video_sens (флаг 0x17, device_set); тот же флаг пишет setcollision -level.
cmd_setcrashsens() {
  detect_iface
  local n="${1:?чувствительность 1..5}"
  case "$n" in
    1|2|3|4|5) ;;
    *) die "ожидается 1|2|3|4|5, получено: $n" ;;
  esac
  echo "Чувствительность удара → $n"
  echo "ответ: $(cgi "setemergencysens.cgi?-act=set&-emergency_video_sens=$n")"
  echo "проверка: emergency_video_sens=$(cgi 'getAllMenu.cgi?-act=get' | jval emergency_video_sens)"
}

# Factory reset. ⚠ НЕОБРАТИМО (проверено вживую): сбрасывает настройки, возвращает
# камеру в guidemode (запись встаёт до следующего activate) и перезагружает её;
# Wi-Fi SSID/ключ и привязка слетают — текущее соединение с AP отвалится.
cmd_reset() {
  if [ "${1:-}" != "--yes" ]; then
    die "factory reset НЕОБРАТИМ: сброс настроек, камера → guidemode, ребут, Wi-Fi
     SSID/ключ слетают. Повторите с подтверждением:  m310.sh reset --yes"
  fi
  detect_iface
  echo "Отправляю factory reset…"
  echo "ответ: $(cgi 'reset.cgi?-act=set')"
  echo "Камера перезагружается. После старта она в guidemode — для записи выполните"
  echo "activate (и переподключитесь к её Wi-Fi, если сменились SSID/ключ)."
}

# Произвольный GET к /cgi-bin/ — отладочный лаз. Деструктивные эндпоинты здесь
# заблокированы (у get нет предохранителей): для сброса есть 'reset --yes'.
cmd_get() {
  local ep="${1:?endpoint, напр. getsdstate.cgi?-act=get}"
  case "$ep" in
    reset.cgi*|delete.cgi*|deletefile.cgi*|formatsdreminder.cgi*|sdcommand.cgi*|setota.cgi*)
      die "деструктивный эндпоинт '${ep%%\?*}' через get заблокирован (нет подтверждения).
     Для factory reset используйте:  m310.sh reset --yes" ;;
  esac
  detect_iface
  cgi "$ep"; echo
}

usage() {
  cat <<'EOF'
m310.sh — локальная активация и управление 70mai M310 PRO (DR1400_A01) по HTTP-API.

Команды:
  status            — модель, прошивка, guidemode, запись, SD, время
  activate          — снять guidemode и запустить запись (главная функция)
  list [DIR]        — листинг записей (по умолчанию /mnt/sd/Normal/Front/)
  pull PATH [OUT]   — скачать файл с SD (не перезаписывает существующий)
  photo [OUT]       — сделать снимок и скачать его (наводка угла; кадр уходит на SD)
  settime [TS]      — выставить часы (TS=YYYYMMDDHHMMSS; по умолч. время ПК)
  synctime          — поставить часы = системное время ПК (без аргумента)
  setsplit СЕК      — длина сегмента записи, сек: 0|60|120|180|300
  setmic on|off     — микрофон
  setsound on|off   — звук включения (мелодия старта; = bootmusic)
  setmute on|off    — полный мьют динамика (on=тишина)
  setcrash on|off   — датчик удара (экстренная запись по удару)
  setcrashsens N    — чувствительность удара: 1..5 (1=низкая … 5=высокая; по умолч. 2)
  reset --yes       — factory reset: сброс настроек, камера → guidemode (!)
  get ENDPOINT      — произвольный GET к /cgi-bin/ (отладка; деструктивные закрыты)

Переменные окружения: CAM_IP (по умолч. 192.168.0.1), CAM_IF (интерфейс/IP привязки).
Подробности протокола и ограничений — в README.md.
EOF
}

# --- Диспетчер ----------------------------------------------------------------
case "${1:-status}" in
  status)   cmd_status ;;
  activate) cmd_activate ;;
  list)     shift; cmd_list "$@" ;;
  pull)     shift; cmd_pull "$@" ;;
  photo)    shift; cmd_photo "$@" ;;
  settime)  shift; cmd_settime "$@" ;;
  synctime) cmd_settime ;;
  setsplit) shift; cmd_setsplit "$@" ;;
  setmic)   shift; cmd_setmic "$@" ;;
  setsound) shift; cmd_setsound "$@" ;;
  setmute)  shift; cmd_setmute "$@" ;;
  setcrash) shift; cmd_setcrash "$@" ;;
  setcrashsens) shift; cmd_setcrashsens "$@" ;;
  reset)    shift; cmd_reset "$@" ;;
  get)      shift; cmd_get "$@" ;;
  -h|--help|help) usage ;;
  *) die "неизвестная команда '$1'. См. m310.sh --help" ;;
esac
