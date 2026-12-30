#!/bin/bash
# Pasa a Prod la versión de Documentos IA (la API de RAD) y de RAD View que está en Staging, con la llave de acceso OPCIONAL: quien hoy llama
# sin llave sigue entrando, y RAD View muestra quién es. Se corre UNA vez, a mano:
#
#   bash ~/webhook-central/scripts/rad-a-prod.sh revisar    solo comprueba lo que hace falta; no cambia nada
#   bash ~/webhook-central/scripts/rad-a-prod.sh            lo hace (tarda un par de minutos)
#
# El orden importa: la versión nueva exige llave salvo que el .env diga RAD_LLAVE_OBLIGATORIA=0, así que esa línea se pone ANTES de desplegar.
# Si después de desplegar Documentos IA no contesta igual que antes a quien llama sin llave, regresa sola a la versión anterior.
# Para hacerla obligatoria, ya con las llaves repartidas: RAD_LLAVE_OBLIGATORIA=1 en ~/code/document_ai/.env y pm2 restart document-ai-api.

set -uo pipefail
umask 077

CODE="$HOME/code"
WC="$HOME/webhook-central"
RAD="$CODE/document_ai";  RAD_URL="http://127.0.0.1:8099"
VIEW="$CODE/rad_view";    VIEW_URL="http://127.0.0.1:4902"
# Lo que se ensayó. Si Staging cambió desde entonces, hay que ensayarlo otra vez.
RAD_ENSAYADO="5c0d2f9c1d081adfe3efe97e119d7c9cb9389c8f"
VIEW_ENSAYADO="bd950ca7a9bdcf0357916dc59cf450362f7c92a3"
LOG="/tmp/rad-a-prod.log"

ok()    { echo "  ✅ $*"; }
morir() { echo; echo "❌ $*"; exit 1; }
paso()  { echo; echo "── $*"; }
espera() { local i; for i in $(seq 1 40); do curl -sf -o /dev/null -m 3 "$1" && return 0; sleep 1; done; return 1; }
# valor VAR archivo (sin comillas, si las trae)
valor() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d "\r\"'"; }
# poner archivo VAR valor: deja UNA sola línea con esa variable
poner() {
    local tmp; tmp="$(mktemp "$1.XXXX")" || return 1
    grep -vE "^$2=" "$1" > "$tmp" || true
    [ -s "$tmp" ] && [ -n "$(tail -c 1 "$tmp")" ] && echo >> "$tmp"
    printf '%s=%s\n' "$2" "$3" >> "$tmp" && mv "$tmp" "$1"
}
remota() { git -C "$1" ls-remote origin "refs/heads/$2" | cut -f1; }
# sin_llave: qué contesta Documentos IA a quien manda una hoja en blanco sin llave (es una lectura de verdad)
sin_llave() {
    "$RAD/venv/bin/python" -c 'import sys; from PIL import Image; Image.new("RGB", (900, 600), "white").save(sys.argv[1], "JPEG")' /tmp/rad-hoja.jpg &&
    curl -s -m 120 -A prueba-de-instalacion -F "image=@/tmp/rad-hoja.jpg;type=image/jpeg" "$RAD_URL/procesa_ine/" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["codigo"], d["estado"])' 2>/dev/null
}
# volver CARPETA COMMIT PM2: deja el código (y el proceso) como estaban
volver() { git -C "$1" reset -q --hard "$2" && pm2 restart "$3" >/dev/null; }

paso "Comprobaciones (no cambian nada en Prod)"
for p in git node npm python3 pm2 openssl curl; do command -v "$p" >/dev/null || morir "Falta el programa $p."; done
[ -f "$WC/.github_token" ] || morir "Falta $WC/.github_token, que usa el botón de promover."
for d in "$RAD" "$VIEW"; do
    [ -d "$d/.git" ] && [ -f "$d/.env" ] || morir "No encuentro $d con su .env."
    [ "$(git -C "$d" rev-parse --abbrev-ref HEAD)" = "main" ] || morir "$d no está en la rama main."
    [ -z "$(git -C "$d" status --porcelain -uno)" ] || morir "$d tiene archivos modificados a mano: git -C $d status"
done
[ -x "$RAD/venv/bin/python" ] || morir "No existe el venv de $RAD."
ok "programas y carpetas de Prod"
[ "$(remota "$RAD" staging)" = "$RAD_ENSAYADO" ] || morir "Staging de Documentos IA ya no es la versión que se ensayó."
[ "$(remota "$VIEW" staging)" = "$VIEW_ENSAYADO" ] || morir "Staging de RAD View ya no es la versión que se ensayó."
ok "Staging es la versión que se ensayó"
espera "$RAD_URL/health" || morir "Documentos IA no contesta en el 8099: pm2 logs document-ai-api"
ANTES="$(sin_llave)"; [ -n "$ANTES" ] || morir "Documentos IA no pudo leer una hoja de prueba, desde antes de cambiar nada: pm2 logs document-ai-api"
[ "${ANTES%% *}" -lt 400 ] || morir "Documentos IA ya contesta con error a quien no manda llave, desde antes de cambiar nada: $ANTES"
ok "Documentos IA contesta sin llave: $ANTES"

if [ "${1:-}" = "revisar" ]; then echo; echo "✅ Todo listo. Córrelo otra vez sin «revisar»."; exit 0; fi

paso "1/3 · Configuración (.env)"
[ -n "$(valor RAD_LLAVE_OBLIGATORIA "$RAD/.env")" ] || poner "$RAD/.env" RAD_LLAVE_OBLIGATORIA 0 || morir "No se pudo escribir $RAD/.env."
[ "$(valor RAD_LLAVE_OBLIGATORIA "$RAD/.env")" = "0" ] || morir "$RAD/.env trae RAD_LLAVE_OBLIGATORIA distinto de 0: así se rechazaría a quien no manda llave."
TOKEN="$(valor RAD_ADMIN_TOKEN "$RAD/.env")"
if [ -z "$TOKEN" ]; then TOKEN="$(openssl rand -hex 32)"; poner "$RAD/.env" RAD_ADMIN_TOKEN "$TOKEN" || morir "No se pudo escribir $RAD/.env."; fi
poner "$VIEW/.env" RAD_ADMIN_TOKEN "$TOKEN" && poner "$VIEW/.env" RAD_URL "$RAD_URL" || morir "No se pudo escribir $VIEW/.env."
ok "llave opcional, y RAD View apunta al RAD de Prod"

# promover_y_desplegar APP CARPETA ENSAYADO: Staging -> main en GitHub, y luego lo mismo que el cohete
promover_y_desplegar() {
    git -C "$2" fetch -q origin main || morir "No se pudo consultar GitHub."
    if ! git -C "$2" merge-base --is-ancestor "$3" origin/main; then
        r="$(bash "$WC/scripts/promote.sh" "$1")"
        [[ "$r" == *'"ok":true'* ]] || morir "No se pudo pasar $1 a main; Prod sigue como estaba. GitHub dijo: $r"
    fi
    ok "pasó a main"
    bash "$WC/scripts/deploy.sh" "$1" > "$LOG" 2>&1
}

paso "2/3 · Documentos IA"
PREVIO="$(git -C "$RAD" rev-parse HEAD)"
if ! promover_y_desplegar document_ai "$RAD" "$RAD_ENSAYADO"; then
    volver "$RAD" "$PREVIO" document-ai-api; morir "Falló el despliegue y se regresó a la versión anterior: revisa $LOG"
fi
# Si main ya estaba desplegada, deploy.sh no reinicia, y el .env solo se lee al arrancar.
[ "$(git -C "$RAD" rev-parse HEAD)" != "$PREVIO" ] || pm2 restart document-ai-api >/dev/null || morir "No se pudo reiniciar document-ai-api."
espera "$RAD_URL/health"; DESPUES="$(sin_llave)"
if [ "$DESPUES" != "$ANTES" ]; then
    volver "$RAD" "$PREVIO" document-ai-api; espera "$RAD_URL/health"
    morir "Sin llave contestó «${DESPUES:-nada}» en vez de «$ANTES», así que se regresó a la versión anterior (ahora contesta: $(sin_llave))."
fi
ok "versión nueva; sin llave contesta igual que antes: $DESPUES"

paso "3/3 · RAD View (compilar tarda un minuto)"
PREVIO="$(git -C "$VIEW" rev-parse HEAD)"
# Si falla, solo se regresa el código, para poder reintentar: el panel anterior sigue corriendo.
promover_y_desplegar rad_view "$VIEW" "$VIEW_ENSAYADO" || { git -C "$VIEW" reset -q --hard "$PREVIO"; morir "Falló el despliegue de RAD View: revisa $LOG. Documentos IA sí quedó en la versión nueva."; }
# Si ya no había nada que desplegar, deploy.sh no reinicia, y el .env solo se lee al arrancar.
pm2 restart rad-view >/dev/null
espera "$VIEW_URL/login" || morir "RAD View no contesta: pm2 logs rad-view"
(cd "$VIEW" && node --env-file=.env -e 'fetch(process.env.RAD_URL + "/admin/keys", { headers: { Authorization: "Bearer " + process.env.RAD_ADMIN_TOKEN } }).then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))') || morir "RAD View no puede entrar al RAD de Prod: revisa RAD_URL y RAD_ADMIN_TOKEN en los dos .env."
ok "versión nueva; entra al RAD de Prod"

echo; echo "✅ Documentos IA y RAD View ya están en Prod con la versión nueva, y la llave es opcional."
echo "   Quién llama sin llave: http://172.10.30.15:4902/uso"
