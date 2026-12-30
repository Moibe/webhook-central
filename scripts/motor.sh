#!/bin/bash
# Con qué lee los documentos una app que sabe usar dos motores: RAD o el OCR (hoy, el Gestor Coopel). Es lo que hay detrás del switch de
# Scanner Monitor, que lo llama por los hooks «motor-estado» y «motor».
#
#   MOTOR_TOKEN=… scripts/motor.sh <id> estado     con cuál lee, si los dos están listos y los últimos cambios. No cambia nada.
#   MOTOR_TOKEN=… scripts/motor.sh <id> rad|ocr    cambia de motor. MOTOR_QUIEN (opcional) queda en la bitácora.
#
# <id> es el de projects/<id>.conf, que debe traer GC_MOTOR. No se toca ni el repo ni el .env de la app: aquí se anota el motor elegido y se
# vuelve a crear su contenedor, con la misma imagen y sin tocar la base; el escáner no contesta mientras tanto. Antes comprueba que el motor
# nuevo conteste y, si algo sale mal, regresa al que estaba. Responde JSON. Bitácora en logs/motor.jsonl y detalle en logs/motor.log.

set -uo pipefail

ID="${1:-}"
PEDIDO="${2:-}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$ROOT/projects/$ID.conf"
BITACORA="$ROOT/logs/motor.jsonl"
DETALLE="$ROOT/logs/motor.log"
LOCK="/tmp/deploy-$ID.lock" # el mismo de deploy.sh: un despliegue y un cambio de motor nunca van a la vez
ESPERA="${MOTOR_ESPERA:-90}" # segundos para que la app vuelva a contestar

falla() {
    python3 -c 'import json, sys; print(json.dumps({"ok": False, "error": sys.argv[1]}, ensure_ascii=False))' "$1"
    exit 1
}
nombre() { if [ "$1" = rad ]; then echo "RAD"; else echo "el OCR"; fi; }

[ -r "$ROOT/.motor_token" ] || falla "El switch no está configurado en el servidor: falta .motor_token."
[ -n "${MOTOR_TOKEN:-}" ] && [ "$MOTOR_TOKEN" = "$(cat "$ROOT/.motor_token")" ] || falla "El token del switch no coincide con el del servidor."
[[ "$ID" =~ ^[A-Za-z0-9_-]+$ ]] && [ -f "$CONF" ] || falla "Esa app no está registrada en webhook-central."
source "$CONF"
[ -n "${GC_MOTOR:-}" ] || falla "Esa app no tiene dos motores."
[[ "$PEDIDO" =~ ^(estado|rad|ocr)$ ]] || falla "El motor es rad u ocr."
mkdir -p "$ROOT/logs"
cd "$PROJECT_ROOT" 2>/dev/null || falla "No existe la carpeta de la app en el servidor."

# ── Cómo está ──

# Deja en CONT el contenedor de la app (vacío si no está corriendo) y en MOTOR con qué lee
mirar() {
    local entorno
    MOTOR=""
    CONT="$(docker compose ps -q --status running app 2>>"$DETALLE")" || return 1
    [ -n "$CONT" ] || return 0
    entorno="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$CONT" 2>>"$DETALLE")" || return 1
    # Igual que lo decide el Gestor (RadReader::enabled): RAD solo si tiene su dirección y su llave
    if grep -q '^RAD_API_URL=.' <<<"$entorno" && grep -q '^RAD_API_KEY=.' <<<"$entorno"; then MOTOR=rad; else MOTOR=ocr; fi
}

# dato VAR: lo que dice el .env de la app, que es de donde sale su próximo contenedor
dato() { sed -n "s/^$1=//p" .env 2>/dev/null | tail -n 1 | sed 's/[[:space:]]#.*//' | tr -d "\"'[:space:]"; }
# Se pregunta desde dentro del contenedor, que es el camino de las lecturas
contesta() { docker exec "$CONT" curl -fsS -m 5 -o /dev/null "${1%/}/health" >/dev/null 2>&1; }

# problema rad|ocr: por qué no se puede leer con ese motor; vacío si está listo
problema() {
    if [ "$1" = ocr ]; then
        contesta "$(dato OCR_API_URL)" || echo "el OCR no contesta"
    elif [ -z "$(dato RAD_API_URL)" ] || [ -z "$(dato RAD_API_KEY)" ]; then
        echo "falta la dirección o la llave de RAD en el .env del Gestor"
    else
        contesta "$(dato RAD_API_URL)" || echo "RAD no contesta"
    fi
}

ocupada() { kill -0 "$(cat "$LOCK" 2>/dev/null)" 2>/dev/null; }

estado() {
    local ocupado=0 tmp
    ocupada && ocupado=1
    if ! mirar; then
        # A medio cambio el contenedor puede desaparecer entre una pregunta y la otra
        [ "$ocupado" = 1 ] || falla "Docker no contesta en el servidor (detalle en logs/motor.log)."
        CONT="" MOTOR=""
    fi
    tmp="$(mktemp -d)"
    if [ -n "$CONT" ]; then
        problema rad > "$tmp/rad" &
        problema ocr > "$tmp/ocr" &
        wait
    fi
    ID="$ID" MOTOR="$MOTOR" OCUPADO="$ocupado" python3 - "$BITACORA" "$tmp/rad" "$tmp/ocr" <<'PY'
import json, os, sys

def leer(ruta):
    try:
        return open(ruta, encoding="utf-8").read()
    except FileNotFoundError:
        return ""

cambios = []
for linea in leer(sys.argv[1]).splitlines():
    try:
        c = json.loads(linea)
    except ValueError:
        continue
    if c.pop("id", None) == os.environ["ID"]:
        cambios.append(c)
print(json.dumps({
    "ok": True,
    "motor": os.environ["MOTOR"] or None,  # null: la app no está corriendo
    "ocupado": os.environ["OCUPADO"] == "1",
    "problemas": {"rad": leer(sys.argv[2]).strip() or None, "ocr": leer(sys.argv[3]).strip() or None},
    "cambios": cambios[:-11:-1],  # los 10 más recientes, del más nuevo al más viejo
}, ensure_ascii=False))
PY
    rm -rf "$tmp"
}

# ── Cambiar ──

anotar() { printf '%s\n' "$1" > "$GC_MOTOR.nuevo" && mv "$GC_MOTOR.nuevo" "$GC_MOTOR"; }

# Vuelve a crear la app con el motor anotado: misma imagen, sin tocar la base, y con hasta 60 s para que termine lo que ya se está leyendo.
# El .conf se vuelve a cargar porque de él sale si va o no el compose del OCR.
levantar() { ( source "$CONF"; docker compose up -d --no-deps --no-build --timeout 60 app ) >>"$DETALLE" 2>&1 </dev/null; }

# Con qué dice el propio Gestor que lee, en su página pública: con RAD lee varios documentos a la vez y con el OCR, de uno en uno.
# «?» si contesta pero la página ya no lo dice; vacío si no contesta.
dice() {
    curl -fsS -m 5 "http://127.0.0.1:$GC_PUERTO/escaner" 2>/dev/null | python3 -c '
import html, json, re, sys
pagina = sys.stdin.read()
en_script = re.search(r"<script[^>]*data-page=[^>]*>(.*?)</script>", pagina, re.S)
en_atributo = re.search(r"data-page=\"([^\"]*)\"", pagina)
try:
    datos = en_script.group(1) if en_script else html.unescape(en_atributo.group(1))
    print("rad" if json.loads(datos)["props"]["parallel"] > 1 else "ocr")
except Exception:
    print("?" if pagina.strip() else "")
'
}

# leyendo_con rad|ocr: espera a que la app vuelva y comprueba que lea con ese motor
leyendo_con() {
    local limite=$((SECONDS + ESPERA)) d
    while [ "$SECONDS" -lt "$limite" ]; do
        d="$(dice)"
        case "$d" in
            "$1") return 0 ;;
            "?") mirar && [ "$MOTOR" = "$1" ]; return ;;
            "") sleep 1 ;;
            *) echo "la página dice que lee con $d y se pidió $1" >>"$DETALLE"; return 1 ;;
        esac
    done
    echo "no contestó en $ESPERA s" >>"$DETALLE"
    return 1
}

# Si hay una versión construida y sin desplegar, volver a crear el contenedor la estrenaría sin sus migraciones. Se comparan las capas y no el
# id, que puede cambiar aunque el código sea el mismo.
capas() { docker image inspect -f '{{json .RootFS.Layers}}' "$(docker inspect -f "$1" "$CONT" 2>>"$DETALLE")" 2>>"$DETALLE"; }
misma_version() {
    local corre hay
    corre="$(capas '{{.Image}}')"
    hay="$(capas '{{.Config.Image}}')"
    [ -z "$corre" ] || [ -z "$hay" ] || [ "$corre" = "$hay" ]
}

# registrar true|false segundos [error]
registrar() {
    ID="$ID" DE="$de" A="$PEDIDO" QUIEN="${MOTOR_QUIEN:-}" python3 -c '
import datetime, json, os, sys, urllib.parse
e = os.environ
print(json.dumps({
    "id": e["ID"], "fecha": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "de": e["DE"], "a": e["A"],
    "quien": urllib.parse.unquote(e["QUIEN"])[:60], "ok": sys.argv[1] == "true", "segundos": int(sys.argv[2]), "error": sys.argv[3] or None,
}, ensure_ascii=False))' "$1" "$2" "${3:-}" >> "$BITACORA"
}

cambiar() {
    local de motivo inicio=$SECONDS
    if ! ( set -o noclobber; echo "$$" > "$LOCK" ) 2>/dev/null; then
        ocupada && falla "El Gestor se está desplegando o cambiando de motor. Intenta en un momento."
        echo "$$" > "$LOCK" # quedó de un proceso que ya no existe
    fi
    trap 'rm -f "$LOCK"' EXIT

    mirar || falla "No se cambió nada: Docker no contesta en el servidor (detalle en logs/motor.log)."
    [ -n "$CONT" ] || falla "No se cambió nada: el Gestor no está corriendo. Enciéndelo primero desde webhook-central."
    de="$MOTOR"
    if [ "$de" != "$PEDIDO" ]; then
        motivo="$(problema "$PEDIDO")"
        [ -z "$motivo" ] || falla "No se cambió nada: $motivo."
        misma_version || falla "No se cambió nada: hay una versión del Gestor construida y sin desplegar. Despliégala primero."

        printf '\n== %s · de %s a %s\n' "$(date -u +%FT%TZ)" "$de" "$PEDIDO" >>"$DETALLE"
        anotar "$PEDIDO" 2>>"$DETALLE" || falla "No se cambió nada: no se pudo anotar el motor elegido (detalle en logs/motor.log)."
        if ! levantar || ! leyendo_con "$PEDIDO"; then
            docker compose logs --tail 40 --no-color app >>"$DETALLE" 2>&1 </dev/null
            anotar "$de" 2>>"$DETALLE"
            if levantar && leyendo_con "$de"; then
                motivo="El Gestor no arrancó con $(nombre "$PEDIDO"); sigue leyendo con $(nombre "$de")."
            else
                motivo="El Gestor no contesta: falló con $(nombre "$PEDIDO") y tampoco volvió con $(nombre "$de")."
            fi
            registrar false $((SECONDS - inicio)) "$motivo"
            falla "$motivo El detalle está en el servidor, en webhook-central/logs/motor.log."
        fi
        registrar true $((SECONDS - inicio))
    else
        anotar "$PEDIDO" 2>>"$DETALLE" # ya leía con ese: solo se asegura de que el próximo despliegue lo respete
    fi
    printf '{"ok":true,"motor":"%s","antes":"%s","segundos":%d}\n' "$PEDIDO" "$de" $((SECONDS - inicio))
}

if [ "$PEDIDO" = estado ]; then estado; else cambiar; fi
