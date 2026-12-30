#!/bin/bash
# Pruebas del watchdog contra un Grafana simulado. Sin red externa:
# servidor mock en 127.0.0.1 y un «agente» falso (sleep) al que matar.
set -uo pipefail

RAIZ="$(cd "$(dirname "$0")/.." && pwd)"
WATCHDOG="$RAIZ/watchdog-grafana.sh"
TMP="$(mktemp -d)"
MODO="$TMP/modo"
PUERTO=18099
fallos_prueba=0

limpiar() {
  kill "${MOCK_PID:-}" "${AGENTE_PID:-}" "${WD_PID:-}" 2>/dev/null || true
  rm -rf "$TMP"
}
trap limpiar EXIT

ok()   { printf 'OK   %s\n' "$1"; }
mal()  { printf 'FALLO %s\n' "$1"; fallos_prueba=$((fallos_prueba + 1)); }

# --- Grafana simulado: el modo se lee de un archivo en cada petición ---
cat > "$TMP/mock.py" <<'PY'
import http.server, sys, time
modo_file, puerto = sys.argv[1], int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length', 0)))
        modo = open(modo_file).read().strip()
        if modo == 'timeout':
            time.sleep(5)
        if modo == 'error':
            cuerpo = b'{"error":"db query error: failed to connect to server"}'
            self.send_response(500)
        else:
            cuerpo = b'{"results":{"A":{"status":200,"frames":[]}}}'
            self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(cuerpo)))
        self.end_headers()
        try:
            self.wfile.write(cuerpo)
        except BrokenPipeError:
            pass
http.server.ThreadingHTTPServer(('127.0.0.1', puerto), H).serve_forever()
PY
echo ok > "$MODO"
python3 "$TMP/mock.py" "$MODO" "$PUERTO" &
MOCK_PID=$!
sleep 1

# --- Agente falso: su línea de comandos contiene «pdc» como el real ---
cat > "$TMP/pdc-falso.sh" <<'SH'
#!/bin/bash
exec -a /usr/local/bin/pdc sleep 600
SH
chmod +x "$TMP/pdc-falso.sh"

lanzar_agente() {
  bash "$TMP/pdc-falso.sh" &
  AGENTE_PID=$!
  printf '%s\n' "$AGENTE_PID" > "$TMP/pdc-agent.pid"
}

lanzar_watchdog() {
  GRAFANA_WATCHDOG_TOKEN="${1-token-de-prueba}" \
  WATCHDOG_GRAFANA_URL="http://127.0.0.1:$PUERTO/api/ds/query" \
  WATCHDOG_INTERVALO_SEG=1 \
  WATCHDOG_TIMEOUT_SEG=1 \
  WATCHDOG_UMBRAL_FALLOS=2 \
  WATCHDOG_ENFRIAMIENTO_SEG=2 \
  WATCHDOG_MAX_REINICIOS_HORA="${2:-3}" \
  WATCHDOG_PID_FILE="$TMP/pdc-agent.pid" \
    bash "$WATCHDOG" > "$TMP/watchdog.log" 2>&1 &
  WD_PID=$!
}

parar_watchdog() {
  kill "$WD_PID" 2>/dev/null || true
  wait "$WD_PID" 2>/dev/null || true
}

vivo() {
  # Un hijo muerto sin wait queda zombi y kill -0 aún responde; mirar el estado.
  local estado
  estado="$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null || true)"
  [[ -n "$estado" && "$estado" != "Z" ]]
}

# 1) Grafana OK: no mata al agente.
echo ok > "$MODO"; lanzar_agente; lanzar_watchdog
sleep 4
if vivo "$AGENTE_PID"; then ok "Grafana OK: el agente sigue vivo"; else mal "Grafana OK: mató al agente"; fi
parar_watchdog

# 2) Error 500 «failed to connect»: mata solo tras 2 fallos seguidos.
echo error > "$MODO"; lanzar_watchdog
sleep 0.5
if vivo "$AGENTE_PID"; then ok "Error 500: tras el 1er fallo aún no mata"; else mal "Error 500: mató al primer fallo"; fi
sleep 3
if vivo "$AGENTE_PID"; then mal "Error 500: no mató tras 2 fallos"; else ok "Error 500: mató al agente tras 2 fallos"; fi
grep -q 'HTTP 500' "$TMP/watchdog.log" && ok "Error 500: el log registra HTTP 500" || mal "Error 500: log sin HTTP"
grep -q 'token-de-prueba' "$TMP/watchdog.log" && mal "El token aparece en el log" || ok "El token no aparece en el log"
parar_watchdog

# 3) Timeout: también cuenta como fallo y mata tras 2.
echo timeout > "$MODO"; lanzar_agente; lanzar_watchdog
sleep 6
if vivo "$AGENTE_PID"; then mal "Timeout: no mató tras 2 fallos"; else ok "Timeout: mató al agente tras 2 fallos"; fi
grep -q 'HTTP 000' "$TMP/watchdog.log" && ok "Timeout: el log registra HTTP 000" || mal "Timeout: log sin HTTP 000"
parar_watchdog

# 4) Sin token: se desactiva solo y no toca al agente.
echo error > "$MODO"; lanzar_agente
GRAFANA_WATCHDOG_TOKEN='' WATCHDOG_PID_FILE="$TMP/pdc-agent.pid" \
  timeout 5 bash "$WATCHDOG" > "$TMP/sin-token.log" 2>&1
codigo=$?
if [[ $codigo -eq 0 ]] && vivo "$AGENTE_PID"; then
  ok "Sin token: sale con código 0 y el agente sigue vivo"
else
  mal "Sin token: código $codigo o agente muerto"
fi
grep -q 'desactivado' "$TMP/sin-token.log" && ok "Sin token: el log lo explica" || mal "Sin token: log sin explicación"

# 5) Tope por hora: con máximo 1, el segundo ciclo de fallos no mata
#    al agente relanzado (backoff), aunque Grafana siga fallando.
echo error > "$MODO"; lanzar_watchdog token-de-prueba 1
sleep 4   # 2 fallos -> mata (reinicio 1/1) + enfriamiento
if vivo "$AGENTE_PID"; then mal "Tope: no mató en el primer ciclo"; else ok "Tope: mató en el primer ciclo (1/1)"; fi
lanzar_agente   # simula el relanzamiento del supervisor
sleep 8         # más fallos: debe chocar con el tope y no matar
if vivo "$AGENTE_PID"; then ok "Tope: no vuelve a matar dentro de la hora"; else mal "Tope: mató por encima del máximo"; fi
grep -q 'tope de 1 reinicios/hora' "$TMP/watchdog.log" && ok "Tope: el log registra el tope" || mal "Tope: log sin aviso de tope"
parar_watchdog
kill "$AGENTE_PID" 2>/dev/null || true

echo
if (( fallos_prueba == 0 )); then
  echo "Todas las pruebas del watchdog han pasado."
else
  echo "$fallos_prueba prueba(s) fallaron."
  exit 1
fi
