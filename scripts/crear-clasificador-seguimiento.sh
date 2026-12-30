#!/bin/bash
# Instala por primera vez clasificador-seguimiento de Prod (proyecto RAD, puerto 8109; los otros ambientes, con crear-ambientes-rad.sh) en este servidor. Se corre UNA vez, a mano:
#
#   bash ~/webhook-central/scripts/crear-clasificador-seguimiento.sh
#
# Si algo falla se detiene ahí; corregido eso, se vuelve a correr y sigue donde iba. No toca ninguna otra app: del .env de nexus_back-dev
# solo LEE dónde está la credencial de Google y a qué proyecto se cobra, que aquí son los mismos. La llave de acceso se crea aquí y no se
# imprime. De ahí en adelante los cambios entran con el cohete de la UI.

set -uo pipefail
umask 077

BASE="$HOME"
CONF="$BASE/webhook-central/projects/clasificador-seguimiento.conf"
ORIGEN="$BASE/code/nexus_back-dev/.env"
REPO="https://github.com/Moibe/clasificador-seguimiento.git"
IP="172.10.30.15"

ok()    { echo "  ✅ $*"; }
morir() { echo; echo "❌ $*"; echo "   No se siguió. Corrige eso y vuelve a correr el script."; exit 1; }
paso()  { echo; echo "── $*"; }
# valor VAR archivo (sin comillas, si las trae)
valor() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d "\r\"'"; }
en_pm2() { pm2 describe "$1" >/dev/null 2>&1; }
espera() { local i; for i in $(seq 1 40); do curl -sf -o /dev/null -m 3 "$1" && return 0; sleep 1; done; return 1; }

paso "1/5 · Comprobaciones (no cambian nada)"
for p in git python3 pm2 openssl curl ss; do command -v "$p" >/dev/null || morir "Falta el programa $p."; done
python3 -c 'import ensurepip' 2>/dev/null || morir "Falta python3-venv (sudo apt install python3-venv)."
[ -f "$CONF" ] || morir "No existe $CONF: falta desplegar webhook-central."
source "$CONF"
PUERTO="${PM2_START_CMD##*--port }"
ok "programas y configuración"
credencial="$(valor GOOGLE_APPLICATION_CREDENTIALS "$ORIGEN")"; proyecto="$(valor DOCAI_PROJECT_ID "$ORIGEN")"
[ -n "$credencial" ] && [ -n "$proyecto" ] || morir "$ORIGEN no trae GOOGLE_APPLICATION_CREDENTIALS y DOCAI_PROJECT_ID."
[[ "$credencial" = /* ]] && [ -r "$credencial" ] || morir "No puedo leer la credencial de Google: $credencial"
ok "credencial de Google"
en_pm2 "$PM2_NAME" || ! ss -tln | grep -qE ":$PUERTO[[:space:]]" || morir "El puerto $PUERTO lo usa otro programa."
ok "puerto $PUERTO"

paso "2/5 · Código (rama $PROJECT_BRANCH)"
if [ -d "$PROJECT_ROOT/.git" ]; then ok "ya estaba"; else
    git clone -q -b "$PROJECT_BRANCH" "$REPO" "$PROJECT_ROOT" || morir "No se pudo clonar en $PROJECT_ROOT."
    ok "$PROJECT_ROOT"
fi
cd "$PROJECT_ROOT" || morir "No existe $PROJECT_ROOT."

paso "3/5 · Dependencias (tarda un minuto)"
[ -x venv/bin/pip ] || python3 -m venv venv || morir "No se pudo crear el venv."
venv/bin/pip install -q --disable-pip-version-check -r requirements.txt || morir "Falló pip install."
ok "instaladas"

paso "4/5 · Configuración (.env)"
if [ -f .env ]; then ok "ya estaba; no se toca"; else
    printf '%s\n' "GOOGLE_APPLICATION_CREDENTIALS=$credencial" "GOOGLE_PROJECT_ID=$proyecto" "API_KEY=$(openssl rand -hex 32)" > .env || morir "No se pudo escribir el .env."
    ok "armado, con una llave de acceso nueva"
fi
venv/bin/python -c 'import app' || morir "La app no arranca con ese .env: el motivo es el último renglón de arriba."

paso "5/5 · Arranque"
if en_pm2 "$PM2_NAME"; then pm2 restart "$PM2_NAME" >/dev/null; else eval "$PM2_START_CMD" >/dev/null; fi || morir "pm2 no pudo arrancarla."
espera "http://127.0.0.1:$PUERTO/health" || morir "No contesta: pm2 logs $PM2_NAME"
pm2 save >/dev/null || morir "Está corriendo, pero falló pm2 save: sin eso no vuelve sola si se reinicia el servidor."
ok "contesta en el $PUERTO"
# /health no llama a Google, así que diría «ok» aunque la credencial no sirviera: se manda una hoja en blanco de verdad.
venv/bin/python - "$PUERTO" <<'PY' || morir "Está corriendo, pero no pudo leer una foto: pm2 logs $PM2_NAME"
import io, sys, httpx
from dotenv import dotenv_values
from PIL import Image
foto = io.BytesIO()
Image.new("RGB", (800, 600), "white").save(foto, "JPEG")
r = httpx.post(f"http://127.0.0.1:{sys.argv[1]}/clasifica", headers={"X-API-Key": dotenv_values(".env")["API_KEY"]},
               files={"foto": foto.getvalue()}, timeout=200, trust_env=False)
print(f"  {'✅ Google contesta' if r.status_code == 200 else '❌ respondió ' + str(r.status_code)}: {r.text[:200]}")
sys.exit(r.status_code != 200)
PY

echo; echo "✅ El clasificador está arriba: http://$IP:$PUERTO/docs"
echo "   Su llave de acceso (cabecera X-API-Key): grep API_KEY $PROJECT_ROOT/.env"
