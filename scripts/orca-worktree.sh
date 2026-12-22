#!/usr/bin/env bash
# Ciclo de vida de worktrees paralelos en Orca para Trama · Cartera web, con un
# puerto único de Vite por worktree.
#
# Parametrizado al inicio: para reutilizarlo en otro proyecto basta cambiar
# PROJECT_NAME, el rango y los VITE_APP_* (o exportarlos como variables ORCA_*).
#
# - setup NO instala dependencias: solo calcula un puerto determinista por
#   ORCA_WORKSPACE_NAME (o basename del worktree) y escribe .orca-worktree.env.
#   Es idempotente: si el archivo ya es válido para este nombre, lo conserva.
# - dev instala dependencias solo si faltan (node_modules o public/js).
# - La reserva de puertos se serializa con flock en el directorio común de git
#   (compartido por todos los worktrees); el arranque de dev, con lock propio.
# - archive solo detiene procesos que este script inició: el registro guarda
#   pid, starttime, pgid, sid y un token de entorno, y todo se verifica antes de
#   matar; nunca hace pkill por nombre o ruta.
set -euo pipefail

# ---- Parámetros del proyecto (únicos valores a cambiar al reutilizarlo) ----
PROJECT_NAME="${ORCA_PROJECT_NAME:-Trama · Cartera web}"
PORT_MIN="${ORCA_PORT_MIN:-5300}"   # Vite (sin chocar con UDG+ 5200-5299)
PORT_MAX="${ORCA_PORT_MAX:-5399}"
APP_NAME="${ORCA_VITE_APP_NAME:-Cartera Trama}"   # VITE_APP_NAME
APP_THEME="${ORCA_VITE_APP_THEME:-trama}"         # VITE_APP_THEME
# --------------------------------------------------------------------------

ROOT="$(CDPATH="" cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$ROOT/.orca-worktree.env"
PID_DEV="$ROOT/.orca-worktree-dev.pid"
INSTALL_LOCK="$ROOT/.orca-worktree-install.lock"
# Lock compartido por todos los worktrees del repo (directorio común de git).
GIT_COMMON="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || echo "$ROOT")"
PORT_LOCK="$GIT_COMMON/orca-worktree-ports.lock"

# Puerto determinista dentro de [min,max] a partir de una semilla. Si está
# ocupado (bind) o reservado por otro worktree del mismo repo, prueba el siguiente.
pick_port() {
  python3 - "$1" "$2" "$3" "$ROOT" <<'PY'
import hashlib, os, re, socket, subprocess, sys
seed, pmin, pmax, root = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
span = pmax - pmin + 1
claimed = set()
# Un fallo de git no se silencia: sin la lista de worktrees no hay forma de
# saber qué puertos están reservados.
try:
    out = subprocess.run(["git", "-C", root, "worktree", "list", "--porcelain"],
                         capture_output=True, text=True, check=True).stdout
except (OSError, subprocess.CalledProcessError) as err:
    sys.exit("No se pudo listar los worktrees (git worktree list): %s" % err)
# Reservas reconocidas: el formato actual (VITE_PORT) y el anterior de main u
# otras variantes (ORCA_FRONTEND_PORT, ORCA_PORT). Se ignoran el resto de líneas.
port_keys = ("VITE_PORT", "ORCA_FRONTEND_PORT", "ORCA_PORT")
line_re = re.compile(r'(%s)="?([0-9]+)"?' % "|".join(port_keys))
for line in out.splitlines():
    if not line.startswith("worktree "):
        continue
    path = line[9:]
    if os.path.realpath(path) == os.path.realpath(root):
        continue
    # Cada archivo se aísla: uno ilegible no invalida las demás reservas.
    try:
        with open(os.path.join(path, ".orca-worktree.env"), encoding="utf-8") as fh:
            lines = fh.read().splitlines()[:50]
    except (OSError, UnicodeDecodeError):
        continue
    for ln in lines:
        m = line_re.fullmatch(ln.strip())
        if m and pmin <= int(m.group(2)) <= pmax:
            claimed.add(int(m.group(2)))
start = int(hashlib.sha256(seed.encode()).hexdigest()[:8], 16) % span
for i in range(span):
    port = pmin + (start + i) % span
    if port in claimed:
        continue
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("127.0.0.1", port))
        except OSError:
            continue
    print(port)
    sys.exit(0)
sys.exit("Sin puerto libre en %d-%d" % (pmin, pmax))
PY
}

in_range() { # valor min max
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

# Nombre del workspace (saneado) para este worktree.
workspace_name() {
  local n="${ORCA_WORKSPACE_NAME:-$(basename "$ROOT")}"
  printf '%s' "$n" | tr -c 'A-Za-z0-9._-' '_'
}

# Lee .orca-worktree.env como DATOS (sin source) y valida nombre y rango.
# Deja ENV_WS / ENV_PORT. Uso: env_is_valid <nombre-esperado>
ENV_WS="" ENV_PORT=""
env_is_valid() {
  local name="$1" line n=0 s_ws=0 s_port=0
  ENV_WS="" ENV_PORT=""
  [ -f "$ENV_FILE" ] && [ ! -L "$ENV_FILE" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n+1)); [ "$n" -le 10 ] || return 1
    if [[ "$line" =~ ^(ORCA_WORKSPACE_NAME|VITE_PORT)=\"([A-Za-z0-9._-]*)\"$ ]]; then
      case "${BASH_REMATCH[1]}" in
        ORCA_WORKSPACE_NAME) s_ws=$((s_ws+1)); ENV_WS="${BASH_REMATCH[2]}" ;;
        VITE_PORT) s_port=$((s_port+1)); ENV_PORT="${BASH_REMATCH[2]}" ;;
      esac
    else
      return 1
    fi
  done < "$ENV_FILE"
  # Exactamente una aparición por clave.
  [ "$s_ws" -eq 1 ] && [ "$s_port" -eq 1 ] || return 1
  [ -n "$ENV_WS" ] && [ "$ENV_WS" = "$name" ] && in_range "$ENV_PORT" "$PORT_MIN" "$PORT_MAX"
}

# Valida el archivo (o lo regenera con setup) y expone el puerto en VITE_PORT.
load_env() {
  local name; name="$(workspace_name)"
  env_is_valid "$name" || { bash "$0" setup >/dev/null; env_is_valid "$name" \
    || { echo "No se pudo obtener un .orca-worktree.env válido." >&2; exit 1; }; }
  ORCA_WORKSPACE_NAME="$ENV_WS"; VITE_PORT="$ENV_PORT"
}

proc_start() { # starttime (campo 22 de /proc/PID/stat); vacío si no existe
  local s
  s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 0
  s="${s##*) }"
  local -a f; read -ra f <<< "$s"
  echo "${f[19]}"
}

group_alive() { # pgid: ¿queda algún proceso vivo (no zombi) en el grupo?
  ps -eo pgid=,stat= 2>/dev/null | awk -v g="$1" '$1==g && $2 !~ /^Z/ {f=1} END{exit !f}'
}

pid_info() { # pid → "pgid sid"
  ps -o pgid=,sid= -p "$1" 2>/dev/null | awk '{print $1, $2}'
}

is_token() { [[ "${1:-}" =~ ^[0-9a-f]{32}$ ]]; }

has_token() { # pid token: el entorno inicial del proceso contiene el token literal
  is_token "$2" || return 1
  grep -zFxq -- "ORCA_WORKTREE_TOKEN=$2" "/proc/$1/environ" 2>/dev/null
}

group_pids() { # pgid: pids vivos (no zombis) del grupo
  ps -eo pid=,pgid=,stat= 2>/dev/null | awk -v g="$1" '$2==g && $3 !~ /^Z/ {print $1}'
}

# Todos los procesos vivos del grupo llevan el token (propiedad verificable).
group_all_token() { # pgid token
  local p any=0
  for p in $(group_pids "$1"); do any=1; has_token "$p" "$2" || return 1; done
  [ "$any" -eq 1 ]
}

# TERM, luego KILL, sobre el grupo. 0 si no queda ningún proceso vivo.
kill_group() { # pgid
  kill -TERM -- "-$1" 2>/dev/null || true
  for _ in $(seq 1 20); do group_alive "$1" || return 0; sleep 0.25; done
  kill -KILL -- "-$1" 2>/dev/null || true
  for _ in $(seq 1 10); do group_alive "$1" || return 0; sleep 0.2; done
  ! group_alive "$1"
}

# Registro: "pid starttime pgid sid token". El proceso lo lanza este script con
# setsid (lidera su grupo y sesión) y un token en su entorno.
registered_alive() { # pidfile → 0 si el registro describe un proceso vivo nuestro
  local pid start pgid sid tok extra
  [ -f "$1" ] && read -r pid start pgid sid tok extra < "$1" 2>/dev/null || return 1
  [[ "${pid:-}" =~ ^[0-9]+$ ]] && [ -n "${start:-}" ] && [ "$(proc_start "$pid")" = "$start" ]
}

# Ejecuta un comando en su propio grupo/sesión; la comprobación, el arranque y
# el registro están serializados por un lock por servicio.
run_registered() { # pidfile cmd...
  local pidfile="$1"; shift
  local lock="${pidfile%.pid}.lock" lockfd
  service_lock "$lock" || exit 1
  lockfd="$LOCK_FD"
  # Tras instalar dependencias el worktree pudo archivarse: no se lanza Vite
  # sin una reserva vigente (archive toma este mismo lock).
  env_is_valid "$(workspace_name)" || {
    echo "La reserva .orca-worktree.env ya no es válida (¿archivado?); no se inicia Vite." >&2; exit 1; }
  if registered_alive "$pidfile"; then
    read -r opid _ < "$pidfile"
    echo "Ya hay un proceso registrado en $(basename "$pidfile") (pid $opid). Ejecuta 'archive' primero." >&2
    exit 1
  fi
  local tok; tok="$(head -c16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  is_token "$tok" || { echo "Token inválido generado; abortado." >&2; exit 1; }
  ORCA_WORKTREE_TOKEN="$tok" setsid "$@" {lockfd}>&- &
  local pid=$!
  # Espera a que setsid haya creado la sesión (el pid pasa a liderar grupo y sesión).
  for _ in $(seq 1 50); do [ "$(pid_info "$pid")" = "$pid $pid" ] && break; sleep 0.1; done
  if [ "$(pid_info "$pid")" != "$pid $pid" ]; then
    kill -TERM "$pid" 2>/dev/null || true
    echo "No se pudo crear grupo/sesión propios para el proceso; abortado." >&2
    exit 1
  fi
  local st; st="$(proc_start "$pid")"
  local rec="$pid $st $pid $pid $tok"
  echo "$rec" > "$pidfile"
  flock -u "$lockfd"; exec {lockfd}>&-
  trap 'kill -TERM -- "-$pid" 2>/dev/null || true' INT TERM
  trap '
    # Sin lock (tiempo agotado) se limpia igual: el grupo es nuestro (token propio).
    service_lock "$lock" || true
    if [ "$(cat "$pidfile" 2>/dev/null)" = "$rec" ]; then
      if kill_group "$pid"; then rm -f "$pidfile"
      else echo "AVISO: quedan procesos vivos en el grupo $pid; registro conservado." >&2; fi
    fi
    exec {LOCK_FD}>&-' EXIT
  local rc=0
  wait "$pid" || rc=$?
  # Si la señal interrumpió wait, espera a que el proceso termine de verdad.
  while kill -0 "$pid" 2>/dev/null; do wait "$pid" 2>/dev/null || sleep 0.2; done
  exit "$rc"
}

# Todos los procesos vivos del grupo comparten la sesión registrada.
group_all_sid() { # pgid sid
  local p
  while read -r p; do
    [ "$(pid_info "$p" | awk '{print $2}')" = "$2" ] || return 1
  done < <(group_pids "$1")
}

service_lock() { # archivo-lock → deja el fd en LOCK_FD; falla si no se obtiene
  exec {LOCK_FD}>"$1" || { echo "No se pudo abrir el lock $1." >&2; return 1; }
  flock -w 60 "$LOCK_FD" || { echo "No se pudo obtener el lock $1 (tiempo agotado)." >&2
    exec {LOCK_FD}>&-; return 1; }
}

# Detiene solo el proceso (y su grupo) registrado, tras comprobar propiedad.
# El llamador YA tiene el lock del servicio. Códigos: 0 detenido o registro
# obsoleto/inconsistente (nada vivo que sea nuestro); 1 no se pudo o se rechazó.
stop_registered_locked() { # pidfile etiqueta
  local pidfile="$1" label="$2" pid start pgid sid tok extra cur
  [ -f "$pidfile" ] || return 0
  if ! read -r pid start pgid sid tok extra < "$pidfile" 2>/dev/null \
     || ! [[ "${pid:-}" =~ ^[0-9]+$ && "${pgid:-}" =~ ^[0-9]+$ && "${sid:-}" =~ ^[0-9]+$ ]] \
     || [ -z "${start:-}" ] || [ -z "${tok:-}" ] || [ -n "${extra:-}" ]; then
    echo "Registro de $label inconsistente: no se mata nada."
    rm -f "$pidfile"; return 0
  fi
  cur="$(proc_start "$pid")"
  if [ -z "$cur" ]; then
    # El líder ya no existe: si quedan descendientes en el grupo, solo se actúa
    # cuando TODOS comparten la sesión registrada y llevan el token.
    if [ "$pgid" = "$pid" ] && group_alive "$pgid"; then
      if group_all_sid "$pgid" "$sid" && group_all_token "$pgid" "$tok" && kill_group "$pgid"; then
        echo "Detenidos descendientes huérfanos de $label (grupo $pgid)."
        rm -f "$pidfile"; return 0
      fi
      echo "ERROR: quedan procesos vivos en el grupo de $label (pgid $pgid) no verificables o inmortales; registro conservado." >&2
      return 1
    fi
    echo "Registro de $label obsoleto (el proceso ya no existe): no se mata nada."
    rm -f "$pidfile"; return 0
  fi
  if [ "$cur" != "$start" ]; then
    echo "ERROR: el pid $pid de $label está vivo con otro starttime (reutilizado): no se mata nada; registro conservado. Revísalo y borra $(basename "$pidfile") a mano si es obsoleto." >&2
    return 1
  fi
  # Propiedad: el pid debe liderar su grupo y su sesión (creados por setsid) y
  # llevar el token de este lanzamiento.
  if [ "$pgid" != "$pid" ] || [ "$sid" != "$pid" ] \
     || [ "$(pid_info "$pid")" != "$pid $pid" ] || ! has_token "$pid" "$tok"; then
    echo "ERROR: el pid $pid de $label está vivo pero su pgid/sid/token no coinciden con el registro: no se mata nada; registro conservado." >&2
    return 1
  fi
  if ! kill_group "$pgid"; then
    echo "ERROR: quedan procesos vivos en el grupo de $label (pgid $pgid); registro conservado." >&2
    return 1
  fi
  echo "Detenido $label (grupo $pgid, sin procesos vivos)."
  rm -f "$pidfile"
}

# Dependencias bajo demanda (nunca en setup), serializadas por worktree.
require_deps() {
  local lockfd; exec {lockfd}>"$INSTALL_LOCK"; flock "$lockfd"
  if [ ! -d "$ROOT/node_modules" ]; then
    pnpm --dir "$ROOT" install --frozen-lockfile --prefer-offline
  fi
  if [ -z "$(ls -A "$ROOT/public/js" 2>/dev/null || true)" ]; then
    pnpm --dir "$ROOT" run prepare
  fi
  exec {lockfd}>&-
}

cmd="${1:-setup}"
case "$cmd" in
  setup)
    cd "$ROOT"
    name="$(workspace_name)"
    tmp=""
    trap '[ -z "$tmp" ] || rm -f "$tmp"' EXIT
    # Validación, selección y escritura bajo un lock común a todos los worktrees.
    exec 9>"$PORT_LOCK"
    flock 9
    if env_is_valid "$name"; then
      echo "$PROJECT_NAME ya preparado ($name) — Vite :$ENV_PORT"
      exit 0
    fi
    port="$(pick_port "$name" "$PORT_MIN" "$PORT_MAX")"
    tmp="$(mktemp "$ROOT/.orca-worktree.env.XXXXXX")"
    printf 'ORCA_WORKSPACE_NAME="%s"\nVITE_PORT="%s"\n' "$name" "$port" > "$tmp"
    mv "$tmp" "$ENV_FILE"; tmp=""
    echo "$PROJECT_NAME preparado ($name) — Vite :$port"
    ;;

  info)
    cd "$ROOT"
    load_env
    cat <<INFO
============================================================
$PROJECT_NAME — worktree: $ORCA_WORKSPACE_NAME
  Vite reservado: http://127.0.0.1:$VITE_PORT  (rango $PORT_MIN-$PORT_MAX)
  VITE_APP_NAME="$APP_NAME"  VITE_APP_THEME="$APP_THEME"

Comandos (dev instala dependencias solo si faltan):
  bash scripts/orca-worktree.sh dev       # servidor de desarrollo Vite
  bash scripts/orca-worktree.sh archive   # detiene solo lo que inició este script
============================================================
INFO
    ;;

  dev)
    cd "$ROOT"
    load_env
    require_deps
    echo "Iniciando Vite ($PROJECT_NAME) en http://127.0.0.1:$VITE_PORT ..."
    export VITE_APP_NAME="$APP_NAME" VITE_APP_THEME="$APP_THEME"
    run_registered "$PID_DEV" pnpm --dir "$ROOT" exec vite --host 127.0.0.1 --port "$VITE_PORT" --strictPort --cors
    ;;

  archive)
    rc=0
    # Un solo lock del servicio cubre detener y borrar la reserva: dev no puede
    # arrancar entre ambos pasos.
    service_lock "${PID_DEV%.pid}.lock" || exit 1
    stop_registered_locked "$PID_DEV" "Vite" || rc=1
    if [ "$rc" -eq 0 ]; then
      exec 9>"$PORT_LOCK"; flock 9
      rm -f "$ENV_FILE" "$ROOT"/.orca-worktree.env.*
      exec 9>&-
    fi
    exec {LOCK_FD}>&-
    # Los .lock se conservan (estables mientras viva el worktree; ignorados por git).
    if [ "$rc" -eq 0 ]; then
      echo "Worktree limpiado ($PROJECT_NAME): solo procesos registrados y archivos temporales."
    else
      echo "Limpieza incompleta: se conserva .orca-worktree.env; hay procesos propios que no se pudieron detener o verificar." >&2
    fi
    exit "$rc"
    ;;

  *)
    echo "Uso: $0 {setup|info|dev|archive}" >&2
    exit 1
    ;;
esac
