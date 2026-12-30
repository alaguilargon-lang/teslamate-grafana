#!/bin/bash
# Watchdog Grafana/PDC: detecta el agente PDC «zombi» (túnel SSH abierto
# pero Grafana Cloud no puede consultar Postgres) y lo reinicia matando
# solo ese proceso; el supervisor de start-pdc.sh lo relanza en 15 s.
# TeslaMate no se toca. Sin token, se desactiva sin romper nada.
set -uo pipefail

TOKEN="${GRAFANA_WATCHDOG_TOKEN:-}"
URL="${WATCHDOG_GRAFANA_URL:-https://largecilantro1236.grafana.net/api/ds/query}"
DATASOURCE_UID="${WATCHDOG_DATASOURCE_UID:-ag4t3bl01lbswb}"
INTERVALO="${WATCHDOG_INTERVALO_SEG:-300}"          # cada 5 min
TIMEOUT="${WATCHDOG_TIMEOUT_SEG:-20}"
UMBRAL="${WATCHDOG_UMBRAL_FALLOS:-2}"               # fallos seguidos para actuar
ENFRIAMIENTO="${WATCHDOG_ENFRIAMIENTO_SEG:-180}"    # gracia tras reiniciar el agente
MAX_REINICIOS_HORA="${WATCHDOG_MAX_REINICIOS_HORA:-3}"
PID_FILE="${WATCHDOG_PID_FILE:-/tmp/pdc-agent.pid}"

log() { printf '%s\n' "Watchdog Grafana: $*" >&2; }

if [[ -z "$TOKEN" ]]; then
  log "sin GRAFANA_WATCHDOG_TOKEN; watchdog desactivado. TeslaMate y PDC siguen como hasta ahora."
  exit 0
fi
if ! command -v curl >/dev/null 2>&1; then
  log "curl no está en la imagen; watchdog desactivado."
  exit 0
fi

trap 'exit 0' TERM INT

CUERPO="$(mktemp)"
trap 'rm -f "$CUERPO"' EXIT

# Consulta mínima de solo lectura. El token va por la entrada estándar de
# curl (-K -), nunca como argumento visible en ps ni en los logs.
consultar_grafana() {
  local http
  http="$(
    printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" |
    curl -sS -K - \
      --max-time "$TIMEOUT" \
      -H 'Content-Type: application/json' \
      -o "$CUERPO" -w '%{http_code}' \
      -X POST "$URL" \
      --data "{\"queries\":[{\"refId\":\"A\",\"datasource\":{\"type\":\"postgres\",\"uid\":\"$DATASOURCE_UID\"},\"rawSql\":\"SELECT 1 AS ok\",\"format\":\"table\"}],\"from\":\"now-1m\",\"to\":\"now\"}" \
      2>/dev/null
  )" || http="000"
  printf '%s' "${http:-000}"
}

respuesta_ok() {
  local http="$1"
  [[ "$http" == "200" ]] || return 1
  # Grafana puede devolver 200 con error dentro del frame; el fallo zombi
  # observado trae «failed to connect to server».
  if grep -qiE '"error"|failed to connect' "$CUERPO" 2>/dev/null; then
    return 1
  fi
  return 0
}

matar_agente() {
  local pid cmdline
  pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
    log "no hay PID válido del agente en $PID_FILE; no se mata nada."
    return 1
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    log "el agente (PID $pid) ya no existe; el supervisor lo relanzará."
    return 0
  fi
  # Seguridad: solo matar si el proceso es de verdad el agente PDC.
  cmdline="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
  case "$cmdline" in
    *pdc*) ;;
    *)
      log "el PID $pid no parece el agente PDC («$cmdline»); no se mata nada."
      return 1
      ;;
  esac
  kill -TERM "$pid" 2>/dev/null || true
  log "agente PDC (PID $pid) detenido; el supervisor lo relanza en 15 s."
  return 0
}

fallos=0
declare -a reinicios=()
log "activo: consulta cada ${INTERVALO} s, actúa tras $UMBRAL fallos seguidos, máximo $MAX_REINICIOS_HORA reinicios/hora."

while true; do
  http="$(consultar_grafana)"
  if respuesta_ok "$http"; then
    if (( fallos > 0 )); then
      log "consulta correcta (HTTP $http); Grafana vuelve a responder."
    fi
    fallos=0
    sleep "$INTERVALO" &
    wait $! || true
    continue
  fi

  fallos=$((fallos + 1))
  log "consulta fallida (HTTP $http), intento $fallos/$UMBRAL."

  if (( fallos < UMBRAL )); then
    sleep "$INTERVALO" &
    wait $! || true
    continue
  fi

  # Umbral alcanzado: aplicar tope de reinicios por hora (con backoff).
  ahora="$(date +%s)"
  recientes=()
  for t in "${reinicios[@]:-}"; do
    [[ -n "$t" ]] && (( ahora - t < 3600 )) && recientes+=("$t")
  done
  reinicios=()
  for t in "${recientes[@]:-}"; do
    [[ -n "$t" ]] && reinicios+=("$t")
  done

  if (( ${#recientes[@]} >= MAX_REINICIOS_HORA )); then
    espera=$((INTERVALO * 3))
    log "tope de $MAX_REINICIOS_HORA reinicios/hora alcanzado; no se reinicia más. Espera de ${espera} s antes de reintentar."
    fallos=0
    sleep "$espera" &
    wait $! || true
    continue
  fi

  if matar_agente; then
    reinicios+=("$ahora")
    log "reinicio ${#reinicios[@]}/$MAX_REINICIOS_HORA en la última hora. Enfriamiento de ${ENFRIAMIENTO} s para que el agente reconecte."
  fi
  fallos=0
  sleep "$ENFRIAMIENTO" &
  wait $! || true
done
