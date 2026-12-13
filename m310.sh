#!/usr/bin/env bash
# m310.sh — локальная активация и управление 70mai M310 PRO (DR1400_A01)
# в обход фирменного приложения. Работает по открытому HTTP-API камеры.
#
# Устройство принадлежит пользователю; инструмент служит интероперабельности.
# Подробности протокола: README.md
#
# Команды:
#   m310.sh status            — модель, прошивка, guidemode, запись, SD, счётчики
#   m310.sh activate          — снять guidemode и запустить запись (главная функция)
#   m310.sh list [DIR]        — листинг записей (по умолчанию /mnt/sd/Normal/Front/)
#   m310.sh pull PATH [OUT]   — скачать файл с SD целиком
#   m310.sh settime [TS]      — выставить часы (TS=YYYYMMDDHHMMSS; по умолч. время ПК)
#   m310.sh synctime          — поставить часы = системное время ПК (без аргумента)
#   m310.sh setlang ЯЗЫК      — язык интерфейса (English, Русский, Deutsch, 简体中文 …)
#   m310.sh setsplit СЕК      — длина сегмента записи, сек: 0|60|120|180|300
#   m310.sh setmic on|off     — микрофон в записи (проверено, работает)
#   m310.sh setsound on|off   — служебный звук камеры (не микрофон)
#   m310.sh setmute on|off    — полный мьют динамика (on=тишина)
#   m310.sh reset --yes       — factory reset: сброс настроек, камера → guidemode (!)
#   m310.sh get ENDPOINT      — произвольный GET к /cgi-bin/ (для отладки)
#
# ВАЖНО (см. раздел «Ограничения» в README):
#   • settime: применяется и переживает обесточивание (проверено). Часового пояса
#     нет — задаётся местное время. Если инертно — 'reset --yes' и повтор.
#   • setlang меняет лишь текст UI (его на видео почти нет) и НЕ меняет язык
#     голосовых подсказок — он прошит одним набором .aac.
#
# Переменные окружения:
#   CAM_IP   — адрес камеры (по умолчанию 192.168.0.1)
#   CAM_IF   — исходный IP/интерфейс для привязки запроса (обычно определяется сам)

set -euo pipefail

CAM_IP="${CAM_IP:-192.168.0.1}"
CAM_IF="${CAM_IF:-}"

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
req() { # $1 = path (начиная с /)
  if [ -n "$CAM_IF" ]; then
    curl -s -m 15 --interface "$CAM_IF" "http://${CAM_IP}$1"
  else
    curl -s -m 15 "http://${CAM_IP}$1"
  fi
}
cgi() { req "/cgi-bin/$1"; }

# достаёт значение "ключ":"значение" из плоского JSON камеры
jval() { sed -n 's/.*"'"$1"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p'; }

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
  enc_="$(printf '%s' "$menu" | jval videoencode)"
  resol="$(printf '%s' "$menu" | jval resolution)"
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
  echo "Видео:         ${resol:-?} / ${enc_:-?}"
  echo "Сегмент:       $split"
  echo "Микрофон:      $mic"
  echo "Звук вкл-я:    $snd"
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
    body="$(req "$dir")"
    printf '%s' "$body" | grep -q 'href=' && break
    sleep 1
  done
  printf '%s' "$body" \
    | grep -oE 'href="[^"]+"' | sed -E 's/href="([^"]+)"/\1/' \
    | grep -vE '/\.\.?/$' || echo "(пусто или 503 — повторите; идёт запись)"
}

cmd_pull() {
  detect_iface
  local path="${1:?укажите путь на SD, напр. /mnt/sd/Normal/Front/NO...MP4}"
  local out="${2:-$(basename "$path")}"
  echo "Скачиваю http://${CAM_IP}${path} → $out"
  if [ -n "$CAM_IF" ]; then
    curl -f -m 600 --interface "$CAM_IF" -o "$out" "http://${CAM_IP}${path}"
  else
    curl -f -m 600 -o "$out" "http://${CAM_IP}${path}"
  fi
  echo "✓ $(ls -l "$out" | awk '{print $5}') байт → $out"
}

cmd_settime() {
  detect_iface
  local ts="${1:-$(date +%Y%m%d%H%M%S)}"
  case "$ts" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) die "TS должен быть 14 цифр YYYYMMDDHHMMSS, получено: $ts" ;;
  esac
  echo "Ставлю -time=$ts"
  echo "ответ: $(cgi "setsystime.cgi?-act=set&-time=$ts")"
  echo "проверка: systime=$(cgi 'getsystime.cgi?-act=get' | jval systime)"
  echo "ℹ Применяется и переживает обесточивание (проверено). Часового пояса нет —"
  echo "  задаётся местное время. Если часы НЕ изменились — 'reset --yes' и повтор"
  echo "  (до сброса RTC бывает в сбойном состоянии). См. README."
}

# Язык UI. Значение — родное название языка (см. таблицу в README), UTF-8.
cmd_setlang() {
  detect_iface
  local lang="${1:?язык, напр. English или Русский}"
  local r
  if [ -n "$CAM_IF" ]; then
    r=$(curl -s -m8 --interface "$CAM_IF" -G \
        --data-urlencode "-act=set" --data-urlencode "language=$lang" \
        "http://${CAM_IP}/cgi-bin/setlanguage.cgi")
  else
    r=$(curl -s -m8 -G \
        --data-urlencode "-act=set" --data-urlencode "language=$lang" \
        "http://${CAM_IP}/cgi-bin/setlanguage.cgi")
  fi
  echo "ответ: $r"
  echo "⚠ Меняет только текст UI (применится после перезагрузки) и НЕ меняет язык"
  echo "  голосовых подсказок — он прошит одним набором .aac. См. README."
}

# Длина сегмента записи. Ключ -splittime (с дефисом), секунды из белого списка.
# ПРИМЕНЯЕТСЯ (проверено: splittime=180 → клипы ровно 180.0 с по ffprobe). Эффект
# виден не сразу — со следующего нового сегмента. Если не меняется — см. заметку
# про factory reset в README (до сброса бывает застрявшее состояние).
cmd_setsplit() {
  detect_iface
  local sec="${1:?секунды: 0, 60, 120, 180 или 300}"
  case "$sec" in
    0|60|120|180|300) ;;
    *) die "допустимо только 0|60|120|180|300 секунд (0=единый файл, 1/2/3/5 мин), получено: $sec" ;;
  esac
  echo "Ставлю -splittime=$sec"
  echo "ответ: $(cgi "setsplittime.cgi?-act=set&-splittime=$sec")"
  echo "проверка (флаг): $(cgi 'getsplittime.cgi?-act=get' | jval splittime) с"
  echo "ℹ Применится со следующего нового сегмента. Если не меняется — см. README"
  echo "  (до factory reset бывает застрявшее состояние)."
}

# Микрофон в записи. ВАЖНО: ключ сеттера — -enable (НЕ audioin_mute), и он пишется
# в флаг audioin_mute напрямую: -enable=1 → audioin_mute=1 (микрофон ВЫКЛ),
# -enable=0 → микрофон ВКЛ. Применяется сразу (hi_mpi_aenc_set_mute). Проверено.
cmd_setmic() {
  detect_iface
  local arg="${1:?on или off}" v
  case "$arg" in
    on|1|вкл)   v=0 ;;   # mic on  → enable=0 → audioin_mute=0
    off|0|выкл) v=1 ;;   # mic off → enable=1 → audioin_mute=1
    *) die "ожидается on|off, получено: $arg" ;;
  esac
  echo "Микрофон записи → $([ "$v" = 0 ] && echo вкл || echo выкл)"
  echo "ответ: $(cgi "setaudioin.cgi?-act=set&-enable=$v")"
  local m; m="$(cgi 'getaudioin.cgi?-act=get' | jval audioin_mute)"
  echo "проверка: audioin_mute=$m ($([ "$m" = 0 ] && echo микрофон\ вкл || echo микрофон\ выкл))"
}

# Служебный звук камеры (например, при включении), поле getsoundenable=enable.
# ⚠ Это НЕ микрофон записи (для него — setmic). Флаг меняется; после power-cycle
# наблюдался сброс к 1 — персистентность не гарантирована.
cmd_setsound() {
  detect_iface
  local arg="${1:?on или off}" v
  case "$arg" in
    on|1|вкл)   v=1 ;;
    off|0|выкл) v=0 ;;
    *) die "ожидается on|off, получено: $arg" ;;
  esac
  echo "Служебный звук → $([ "$v" = 1 ] && echo вкл || echo выкл)"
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

# Factory reset. ⚠ НЕОБРАТИМО (проверено вживую): сбрасывает настройки, возвращает
# камеру в guidemode (запись встаёт до следующего activate) и перезагружает её;
# Wi-Fi SSID/ключ и привязка слетают — текущее соединение с AP отвалится.
cmd_reset() {
  detect_iface
  if [ "${1:-}" != "--yes" ]; then
    die "factory reset НЕОБРАТИМ: сброс настроек, камера → guidemode, ребут, Wi-Fi
     SSID/ключ слетают. Повторите с подтверждением:  m310.sh reset --yes"
  fi
  echo "Отправляю factory reset…"
  echo "ответ: $(cgi 'reset.cgi?-act=set')"
  echo "Камера перезагружается. После старта она в guidemode — для записи выполните"
  echo "activate (и переподключитесь к её Wi-Fi, если сменились SSID/ключ)."
}

cmd_get() { detect_iface; cgi "${1:?endpoint, напр. getsdstate.cgi?-act=get}"; echo; }

# --- Диспетчер ----------------------------------------------------------------
case "${1:-status}" in
  status)   cmd_status ;;
  activate) cmd_activate ;;
  list)     shift; cmd_list "$@" ;;
  pull)     shift; cmd_pull "$@" ;;
  settime)  shift; cmd_settime "$@" ;;
  synctime) cmd_settime ;;
  setlang)  shift; cmd_setlang "$@" ;;
  setsplit) shift; cmd_setsplit "$@" ;;
  setmic)   shift; cmd_setmic "$@" ;;
  setsound) shift; cmd_setsound "$@" ;;
  setmute)  shift; cmd_setmute "$@" ;;
  reset)    shift; cmd_reset "$@" ;;
  get)      shift; cmd_get "$@" ;;
  -h|--help|help)
    sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "неизвестная команда '$1'. См. m310.sh --help" ;;
esac
