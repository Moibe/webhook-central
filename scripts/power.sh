#!/bin/bash

# Detiene o arranca una app desde webhook-central-ui: de pm2, o de Docker (las que en apps.json traen "docker": true).
# Uso: ./power.sh <stop|start> <id-de-apps.json> <token>
# Responde JSON. Valida TODO contra apps.json y .power_token: nunca ejecuta
# un nombre que no venga de apps.json.

ACTION="$1"
APP_ID="$2"
TOKEN="$3"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$SCRIPT_DIR/.."
TOKEN_FILE="$ROOT/.power_token"
LOG_FILE="$ROOT/logs/power.jsonl"

# Apps que NO se pueden apagar desde la UI (quien recibe el botón / el listener)
PROTECTED="webhook-listener webhook-central-ui"

fail() {
    echo "{\"ok\":false,\"error\":\"$1\"}"
    exit 1
}

[ -r "$TOKEN_FILE" ] || fail "Token no configurado en el server"
[ -n "$TOKEN" ] && [ "$TOKEN" = "$(cat "$TOKEN_FILE")" ] || fail "Token inválido"
[ "$ACTION" = "stop" ] || [ "$ACTION" = "start" ] || fail "Acción inválida"

DESTINO=$(python3 - "$ROOT/apps.json" "$APP_ID" <<'PY'
import json, sys
for a in json.load(open(sys.argv[1])):
    if a.get("id") == sys.argv[2]:
        print(a.get("pm2_name") or ("docker:" + a["id"] if a.get("docker") is True else ""))
        break
PY
)

[ -n "$DESTINO" ] || fail "App sin pm2_name o no registrada"
for p in $PROTECTED; do
    [ "$DESTINO" = "$p" ] && fail "App protegida: se maneja solo por terminal"
done

# stop/start y nunca down: los contenedores y sus datos se quedan. Se carga el .conf porque ahí van las variables
# de compose. Encender detiene antes, por si algún contenedor quedó a medias (en pm2 es un restart).
docker_app() {
    local conf="$ROOT/projects/$APP_ID.conf"
    [ -f "$conf" ] || { echo "falta $conf"; return 1; }
    source "$conf"
    [ "$APP_STACK" = "docker" ] || { echo "$conf no es de docker"; return 1; }
    cd "$PROJECT_ROOT" || return 1
    [ -n "$(docker compose ps -aq)" ] || { echo "sin contenedores"; return 1; }
    docker compose stop || return 1
    [ "$ACTION" = "stop" ] || docker compose start
}

case "$DESTINO" in
    docker:*) GESTOR="docker"; OUT=$(docker_app 2>&1) ;;
    *) GESTOR="pm2"
       if [ "$ACTION" = "stop" ]; then OUT=$(pm2 stop "$DESTINO" 2>&1); else OUT=$(pm2 restart "$DESTINO" 2>&1); fi ;;
esac
RC=$?

mkdir -p "$ROOT/logs"
printf '{"ts":"%s","action":"%s","id":"%s","pm2_name":"%s","ok":%s}\n' \
    "$(date -u +%FT%TZ)" "$ACTION" "$APP_ID" "$DESTINO" "$([ $RC -eq 0 ] && echo true || echo false)" >> "$LOG_FILE"

if [ $RC -ne 0 ]; then
    # A un archivo y no a stderr: el webhook junta stderr con la respuesta y rompería el JSON
    printf '%s %s %s\n%s\n\n' "$(date -u +%FT%TZ)" "$ACTION" "$APP_ID" "$OUT" >> "$ROOT/logs/power-error.log"
    fail "$GESTOR falló al ejecutar $ACTION (detalle en logs/power-error.log)"
fi
echo "{\"ok\":true,\"action\":\"$ACTION\",\"pm2_name\":\"$DESTINO\"}"
