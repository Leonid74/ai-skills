#!/usr/bin/env bash
# Тест звонка терминала в notify-sound.sh: в какой терминал уходит BEL и
# сколько раз. Настоящий tmux не нужен и не вызывается: в PATH хука — только
# bash, cat и заглушки tmux и sleep. Звуковых плееров там тоже нет, поэтому хук
# всегда доходит до функции bell.
# Терминалы панелей — две пары pty: хук пишет только в символьное устройство
# ([ -c … ]), обычный файл на их месте не подошёл бы. Хук запускается без
# управляющего терминала, так что /dev/tty у него нет и в окно, где идёт тест,
# он не звонит.
# Запуск из корня репозитория:
#   bash plugins/dev-toolkit/hooks/tests/test-notify-sound.sh
set -uo pipefail

# NOTIFY_SOUND_HOOK — путь к копии хука (для мутационной проверки теста).
_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_hook="${NOTIFY_SOUND_HOOK:-${_dir}/../notify-sound.sh}"
_pass=0
_fail=0

if [[ ! -r "${_hook}" ]]; then
  printf 'хук не найден: %s\n' "${_hook}" >&2
  exit 1
fi
if ! command -v python3 >/dev/null; then
  printf 'нужен python3: он создаёт псевдотерминалы для теста\n' >&2
  exit 1
fi

_root="$(mktemp -d)"
trap 'rm -rf "${_root}"' EXIT

_log="${_root}/tmux.log"
_naps="${_root}/sleep.log"

# make_bin <имя каталога> <tmux: panes|dead|none>: каталог команд для PATH хука.
# panes — сервер отвечает, dead — tmux есть, а сервера нет, none — tmux нет.
make_bin() {
  local _bin="${_root}/$1" _t _path
  mkdir -p "${_bin}"
  for _t in bash cat; do
    _path="$(command -v "${_t}")"
    ln -s "${_path}" "${_bin}/${_t}"
  done
  # Заглушка sleep пишет паузу в журнал и не ждёт.
  printf '%s\n' '#!/usr/bin/env bash' "printf '%s\n' \"\$*\" >>'${_naps}'" >"${_bin}/sleep"
  chmod +x "${_bin}/sleep"
  case "$2" in
    # Ответы — как у tmux 3.7b: на несуществующую панель (%999) — пустая
    # строка с кодом 0. У %7 путь есть, а терминала по нему нет.
    panes)
      cat >"${_bin}/tmux" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>'${_log}'
_pane=''
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == -t ]]; then _pane="\$2"; shift; fi
  shift
done
case "\${_pane}" in
  '') printf '%s\n' "\${NS_CURRENT}" ;;
  %4) printf '%s\n' "\${NS_OWN}" ;;
  %7) printf '%s\n' '${_root}/нет-терминала' ;;
  %*) printf '\n' ;;
  *) printf "can't find pane: %s\n" "\${_pane}" >&2; exit 1 ;;
esac
EOF
      chmod +x "${_bin}/tmux"
      ;;
    dead)
      printf '%s\n' '#!/usr/bin/env bash' "printf '%s\n' \"\$*\" >>'${_log}'" \
        "printf 'no server running\n' >&2" 'exit 1' >"${_bin}/tmux"
      chmod +x "${_bin}/tmux"
      ;;
    *) ;;
  esac
}
make_bin panes panes
make_bin dead dead
make_bin notmux none

# Запускает хук с двумя pty и печатает, сколько BEL пришло в терминал своей
# панели, в терминал текущей, в stderr, и код хука.
cat >"${_root}/run.py" <<'EOF'
import os
import subprocess
import sys

# Новый сеанс без управляющего терминала — как у хука Claude Code.
os.setsid()
bin_dir, hook, event, pane = sys.argv[1:]
own_master, own = os.openpty()
current_master, current = os.openpty()
env = {"PATH": bin_dir, "NS_OWN": os.ttyname(own), "NS_CURRENT": os.ttyname(current)}
if pane != "-":
    env["TMUX_PANE"] = pane
done = subprocess.run(
    ["bash", hook, event],
    input=b'{"hook_event_name":"test"}',
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    env=env,
    timeout=20,
)


def bells(master, slave):
    """Число BEL в терминале; любой другой байт — повод показать всё.

    Байты доходят до master с задержкой, поэтому читаем до своей метки конца,
    а не «сколько уже пришло».
    """
    os.write(slave, b"END")
    data = b""
    while not data.endswith(b"END"):
        data += os.read(master, 4096)
    data = data[:-3]
    return len(data) if not data.strip(b"\a") else repr(data)


print(
    f"own={bells(own_master, own)} current={bells(current_master, current)}"
    f" stderr={done.stderr.count(7)} rc={done.returncode}"
)
EOF

_got=""
_calls=""
_pauses=""
# run <каталог команд> <событие> <TMUX_PANE | ->: «-» — переменная не задана.
# Итог — в _got, вызовы tmux — в _calls, паузы — в _pauses.
run() {
  : >"${_log}"
  : >"${_naps}"
  _got="$(python3 -I "${_root}/run.py" "${_root}/$1" "${_hook}" "$2" "$3" 2>&1)"
  _calls="$(cat "${_log}")"
  _pauses="$(cat "${_naps}")"
}

# check <описание> <получено> <ожидалось>
check() {
  if [[ "$2" == "$3" ]]; then
    _pass=$((_pass + 1))
  else
    _fail=$((_fail + 1))
    printf 'FAIL: %s\n  получено:  %s\n  ожидалось: %s\n' "$1" "$2" "$3"
  fi
}

# Своя панель: звонок — в её терминал, а не в терминал текущей. Число гудков —
# по событию, между двумя — пауза 0,5 с.
run panes stop %4
check 'своя панель, stop: два гудка в свой терминал' "${_got}" 'own=2 current=0 stderr=0 rc=0'
check 'stop: одна пауза 0,5 с' "${_pauses}" '0.5'
run panes notification %4
check 'своя панель, notification: один гудок в свой терминал' "${_got}" 'own=1 current=0 stderr=0 rc=0'
check 'notification: паузы нет' "${_pauses}" ''

# Номера своей панели нет или он не вида «%<цифры>» — текущая панель, и
# непроверенное значение в аргументы tmux не попадает.
for _pane in - '' abc % 4 %4x 'x%4' '%4 %5'; do
  run panes stop "${_pane}"
  check "TMUX_PANE «${_pane}»: текущая панель" "${_got}" 'own=0 current=2 stderr=0 rc=0'
  check "TMUX_PANE «${_pane}»: tmux вызван без -t" "${_calls}" 'display-message -p #{pane_tty}'
done

# Своей панели уже нет: tmux отвечает пустой строкой с кодом 0 или путём без
# терминала. Звонок не пропадает — уходит в текущую панель.
run panes stop %999
check 'своей панели нет: текущая панель' "${_got}" 'own=0 current=2 stderr=0 rc=0'
run panes notification %999
check 'своей панели нет, notification: один гудок' "${_got}" 'own=0 current=1 stderr=0 rc=0'
run panes stop %7
check 'терминала своей панели нет: текущая панель' "${_got}" 'own=0 current=2 stderr=0 rc=0'

# tmux не помог: дальше /dev/tty (здесь его нет) и stderr, код всегда 0.
for _bin in dead notmux; do
  for _pane in - %4; do
    run "${_bin}" stop "${_pane}"
    check "${_bin}, TMUX_PANE «${_pane}», stop: stderr" "${_got}" 'own=0 current=0 stderr=2 rc=0'
    run "${_bin}" notification "${_pane}"
    check "${_bin}, TMUX_PANE «${_pane}», notification: stderr" "${_got}" 'own=0 current=0 stderr=1 rc=0'
  done
done

printf 'pass=%s fail=%s\n' "${_pass}" "${_fail}"
[[ "${_fail}" -eq 0 ]]
