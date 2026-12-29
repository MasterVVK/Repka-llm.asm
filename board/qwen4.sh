#!/bin/bash
# qwen4.sh start|stop|status: Qwen4 на Repka Pi 5 для обычной работы. После start в браузере открывается страница
# разговора, а программы могут обращаться к модели по API, похожему на OpenAI (scripts/serve.py).
# Запускать от root в каталоге, где лежат движок, chat.py, chat.html, serve.py и qwen4.conf (переменные те же, что в
# window.conf у xsfwin.sh, вместе с TALK). Модель работает как служба systemd с именем qwen4. Сама после перезагрузки
# она не включается. Ни файлы модели, ни настройки платы сценарий не меняет; диск Optane, если он не подключён,
# подключает только для чтения.
# С NPU=1 в qwen4.conf (и --npu в run_talk) длинные вопросы читают CPU и NPU вместе. Задание NPU обрывать нельзя, поэтому
# stop ждёт, пока движок закончит сам, и никогда его не убивает.
# RIVALS в qwen4.conf: службы, с которыми модель вместе не помещается или которым нужен тот же NPU. Пока хоть одна из них
# работает, start отказывается. Если такую службу запустят позже, systemd сначала остановит модель и дождётся её конца.
# LINK_GEN=2 в qwen4.conf: линия PCIe у Optane должна быть на 5 GT/s, иначе start отказывается. На 8 GT/s приёмник платы
# ошибается, когда ядра 6 и 7 разом меняют нагрузку. На 5 GT/s линию ставит служба optane-gen2 или настройка загрузки
# (board/README.ru.md); рядом должен лежать optane.py. Сам сценарий скорость линии не меняет.
export LC_ALL=C.UTF-8
cd "$(dirname "$0")" || exit 2
UNIT=qwen4 SYS=/sys PROC=/proc SYSTEMD=() FLOOR=1536 T_START=70
MNT0=/mnt/repka-optane DEV0=/dev/nvme0n1p1 TALK_HOST=0.0.0.0 A76=4-7 A55=0-3 THREADS=4 ENGINE=./asm-llm-xs MMC= CLOCK=
NPU= NPU_MIB=261        # память, которую берёт драйвер NPU: в MEM она не входит
TALKS=                  # сколько разговоров модель помнит сразу; пусто: один
RIVALS=
LINK_GEN= GEN2_STATE=/run/optane-gen2.state     # что сказала служба optane-gen2 после загрузки
. ./qwen4.conf || exit 2
[ -n "$QWEN4_TEST" ] && . "$QWEN4_TEST"         # проверка на другой машине: свои пути

no() { echo "Не запущено: $*" >&2; exit 1; }
unit() { systemctl "${SYSTEMD[@]}" "$@"; }
runs() { unit is-active -q $UNIT; }
ends() { [ "$(unit show -p ActiveState --value $UNIT)" = deactivating ]; }    # остановлена, но движок ещё дочитывает начатое
health() { local h=$TALK_HOST; [ "$h" = 0.0.0.0 ] && h=127.0.0.1; curl -s -m 3 "http://$h:$TALK/health"; }
avail() { awk '/^MemAvailable/ { print int($2 / 1024) }' $PROC/meminfo; }
soc() { sort -n $SYS/class/thermal/thermal_zone*/temp 2>/dev/null | awk 'END { print int($1 / 1000) }'; }
disk() { [ -e "$SYS/class/block/${DEV0##*/}" ]; }        # видит ли плата диск Optane
clock() { awk '/^clock:/ { print $2 }' "$SYS/kernel/debug/$MMC/ios" 2>/dev/null; }
address() { local h=$TALK_HOST; [ "$h" = 0.0.0.0 ] && h=$(hostname -I 2>/dev/null | awk '{ print $1 }'); echo "http://$h:$TALK/"; }

start() {
  runs && { echo "Модель уже работает: $(address)"; return; }
  [ "$(id -u)" = 0 ] || [ -n "$QWEN4_TEST" ] || no "нужен root"
  ! ends || no "модель ещё выключается: движок дочитывает начатое. Попробуйте через минуту"
  disk || no "диск Optane пропал, плата его не видит. Обычно помогает перезагрузка"
  if [ -n "$LINK_GEN" ]; then   # (optane.py сначала спрашивает диск и только потом порт)
    local l gt=5; [ "$LINK_GEN" = 2 ] || gt=8
    [ "$(cut -d' ' -f1 "$GEN2_STATE" 2>/dev/null)" != down ] ||
      no "линия Optane не поднялась после перевода на 5 GT/s. Диск трогать нельзя: выключите и включите питание платы"
    l=$(OPTANE_GEN=$LINK_GEN SYS=$SYS python3 -I optane.py line 2>&1) ||
      no "линия Optane не на $gt GT/s. Сейчас: $l. Служба optane-gen2: $(cat "$GEN2_STATE" 2>/dev/null || echo "после загрузки не работала")"
  fi
  if ! mountpoint -q "$MNT0"; then mount -o ro,noatime "$DEV0" "$MNT0" || no "диск Optane ($DEV0) не подключается"; fi
  set -- $SIZES
  while [ $# -ge 2 ]; do
    [ "$(stat -L -c %s "$2" 2>/dev/null)" = "$1" ] || no "файл $2 отсутствует или другого размера"
    shift 2
  done
  [ -z "$MMC" ] || [ "$(clock)" = "$CLOCK" ] ||
    no "частота основного диска $(clock) Гц, нужна $CLOCK: на другой чтение срывается"
  [ "$(soc)" -le $T_START ] || no "плата горячая, $(soc) °C; подождите, пока остынет до $T_START"
  local free need=$((MEM + FLOOR)) cores=$A76 end=(-p TimeoutStopSec=15 -p OOMScoreAdjust=800) r apart=(); free=$(avail)
  for r in $RIVALS; do          # (запуск остановил бы и ту, что сейчас перезапускается)
    [[ $(unit show -p ActiveState --value "$r") =~ ^(inactive|failed)$ ]] || no "работает $r: вместе с моделью нельзя, сначала остановите её"
    apart+=(-p Conflicts="$r" -p Before="$r")
  done
  if [ -n "$NPU" ]; then        # (ядра A55 готовят для NPU веса)
    need=$((need + NPU_MIB)) cores=$A55,$A76      # (кончится память: ядро убьёт того, кто её занял, а не работу NPU)
    end=(-p KillSignal=SIGINT -p KillMode=mixed -p SendSIGKILL=no -p TimeoutStopSec=900 -p OOMScoreAdjust=-700)
  fi
  if [ "$free" -lt $need ]; then
    echo "Больше всего памяти занимают:" >&2
    ps -eo rss,comm --sort=-rss | awk 'NR > 1 && NR < 7 { printf "  %6d МиБ  %s\n", $1 / 1024, $2 }' >&2
    no "свободно $free МиБ памяти, нужно $need. Остановите другие программы"
  fi
  systemd-run "${SYSTEMD[@]}" --quiet --collect --unit=$UNIT --description="Qwen4-35B-A3B, llm.asm" --working-directory="$PWD" \
    -p MemoryMax="${MEM}M" -p MemorySwapMax=0 "${end[@]}" "${apart[@]}" \
    python3 -I chat.py --engine "$ENGINE" --model "$DENSE" --name Qwen4-35B-A3B --ple "$PLE" --ctx "$CTX" --cpus "$cores" \
    --host "$TALK_HOST" --port "$TALK" ${TALKS:+--talks "$TALKS"} -- --xs "$XS0" --xs2 "$XS1" -t $THREADS --xs-mem "$XSMEM" --xs-keep "$KEEP" \
    --load-rate "$LOAD_RATE" --xs-cpus "$A55" "${run_talk[@]}" || no "systemd не принял службу"
  local t0=$SECONDS most=$((LOAD_BYTES / 1000000 / LOAD_RATE * 2 + 60))
  echo "Модель загружается, обычно это $((LOAD_BYTES / 1000000 / LOAD_RATE * 5 / 4 + 13)) с."
  until health > /dev/null; do
    runs || { unit status --no-pager -n 15 $UNIT 2>/dev/null; journalctl "${SYSTEMD[@]}" -u $UNIT -n 15 --no-pager -o cat; no "движок остановился"; }
    [ $((SECONDS - t0)) -lt $most ] || { unit stop $UNIT; no "за $most с модель не ответила"; }
    sleep 1
  done
  echo "Готово за $((SECONDS - t0)) с. Страница разговора: $(address)"
}

status() {
  if runs; then
    local m; m=$(unit show -p MemoryCurrent --value $UNIT)
    echo "Модель работает: $(address)"
    health | python3 -I -c 'import json, sys
h = json.load(sys.stdin); print("Ответов с запуска: %d. Сейчас %s." % (h["served"], "отвечает" if h["busy"] else "свободна"))' 2>/dev/null || echo "Ещё загружается."
    [[ $m =~ ^[0-9]+$ ]] && echo "Занято памяти: $((m / 1048576)) МиБ из $MEM."
  elif ends; then
    echo "Модель выключается: движок дочитывает начатое."
  else
    echo "Модель выключена."
  fi
  disk || echo "Диск Optane пропал, плата его не видит. Без него модель не работает, обычно помогает перезагрузка."
  [ -z "$LINK_GEN" ] || echo "Линия Optane после загрузки: $(cat "$GEN2_STATE" 2>/dev/null || echo "служба optane-gen2 не работала")."
  echo "Плата: $(soc) °C, свободно $(avail) МиБ памяти${MMC:+, частота основного диска $(($(clock) / 1000000)) МГц}."
}

stop() {
  runs || ends || { echo "Модель и так выключена."; return; }
  local engine; engine=$(pgrep -P "$(unit show -p MainPID --value $UNIT)")
  unit stop $UNIT
  if [ -n "$engine" ] && kill -0 $engine 2>/dev/null; then
    echo "Движок (процесс $engine) ещё работает. Если он занят NPU, убивать его нельзя: подождите и проверьте ещё раз." >&2; exit 1
  fi
  echo "Модель выключена, свободно $(avail) МиБ памяти."
}

case $1 in
  start) start;;
  stop) stop;;
  status) status;;
  *) sed -n '2,7p' "$0" | sed 's/^# //'; exit 2;;
esac
