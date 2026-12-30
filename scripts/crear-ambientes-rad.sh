#!/bin/bash
# Arma por primera vez los ambientes que le faltaban al proyecto RAD en este servidor. Se corre UNA vez, a mano:
#
#   bash ~/webhook-central/scripts/crear-ambientes-rad.sh revisar    solo comprueba lo que hace falta; no cambia nada
#   bash ~/webhook-central/scripts/crear-ambientes-rad.sh            los arma (tarda unos minutos)
#
#   Documentos IA (la API de RAD)   test 8113 · staging 8114
#   RAD View (su panel)             test 4903 · staging 4904, cada uno contra el RAD de su mismo ambiente
#   Clasificador Seguimiento        dev 8110 · test 8111 · staging 8112; el que ya estaba (8109) pasa a la rama main y queda como Prod
#
# Si algo falla se detiene ahí; corregido eso, se vuelve a correr y sigue donde iba. No toca RAD ni RAD View de Dev y Prod: de Dev solo LEE la
# credencial de Google y la cuenta inicial del panel. Cada ambiente nace con sus propias llaves, que se crean aquí y no se imprimen, y con sus
# bases vacías. De ahí en adelante los cambios entran con el cohete de la UI.

set -uo pipefail
umask 077

BASE="$HOME"
CODE="$BASE/code"
WC="$BASE/webhook-central"
IP="172.10.30.15"
RAD_DEV="$CODE/document_ai-dev"
VIEW_DEV="$CODE/rad_view-dev"
CLAS="$CODE/clasificador-seguimiento"
LOG="/tmp/crear-ambientes-rad.log"
NUEVAS="document_ai-test document_ai-staging rad_view-test rad_view-staging clasificador-seguimiento-dev clasificador-seguimiento-test clasificador-seguimiento-staging"

ok()    { echo "  ✅ $*"; }
morir() { echo; echo "❌ $*"; echo "   No se siguió. Corrige eso y vuelve a correr el script."; exit 1; }
paso()  { echo; echo "── $*"; }
en_pm2() { pm2 describe "$1" >/dev/null 2>&1; }
espera() { local i; for i in $(seq 1 40); do curl -sf -o /dev/null -m 3 "$1" && return 0; sleep 1; done; return 1; }
# valor VAR archivo (sin comillas, si las trae)
valor() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d "\r\"'"; }
puerto() {
    case "$1" in
        document_ai-test) echo 8113 ;; document_ai-staging) echo 8114 ;;
        rad_view-test) echo 4903 ;; rad_view-staging) echo 4904 ;;
        clasificador-seguimiento-dev) echo 8110 ;; clasificador-seguimiento-test) echo 8111 ;; clasificador-seguimiento-staging) echo 8112 ;;
    esac
}
# cargar APP: lee su .conf (PROJECT_ROOT, PROJECT_BRANCH, PM2_NAME, PM2_START_CMD) y su puerto
cargar() { source "$WC/projects/$1.conf" || morir "No se pudo leer projects/$1.conf."; PUERTO="$(puerto "$1")"; }
# clonar APP CARPETA_HERMANA: toma de la hermana la dirección del repositorio
clonar() {
    if [ -d "$PROJECT_ROOT/.git" ]; then ok "código: ya estaba"; else
        git clone -q -b "$PROJECT_BRANCH" "$(git -C "$1" remote get-url origin)" "$PROJECT_ROOT" || morir "No se pudo clonar en $PROJECT_ROOT."
        ok "código: rama $PROJECT_BRANCH en $PROJECT_ROOT"
    fi
    cd "$PROJECT_ROOT" || morir "No existe $PROJECT_ROOT."
}
dependencias_python() {
    [ -x venv/bin/pip ] || python3 -m venv venv || morir "No se pudo crear el venv."
    venv/bin/pip install -q --disable-pip-version-check -r requirements.txt || morir "Falló pip install."
    ok "dependencias"
}
# arrancar RUTA: lo levanta (o reinicia) en pm2 y espera a que esa ruta conteste bien
arrancar() {
    if en_pm2 "$PM2_NAME"; then pm2 restart "$PM2_NAME" >/dev/null; else eval "$PM2_START_CMD" >/dev/null; fi || morir "pm2 no pudo arrancar $PM2_NAME."
    espera "http://127.0.0.1:$PUERTO$1" || morir "No contesta: pm2 logs $PM2_NAME"
    pm2 save >/dev/null || morir "$PM2_NAME está corriendo, pero falló pm2 save: sin eso no vuelve sola si se reinicia el servidor."
    ok "contesta en el $PUERTO"
}

paso "Comprobaciones (no cambian nada)"
for p in git node npm python3 pm2 openssl curl ss; do command -v "$p" >/dev/null || morir "Falta el programa $p."; done
python3 -c 'import ensurepip' 2>/dev/null || morir "Falta python3-venv (sudo apt install python3-venv)."
for d in "$RAD_DEV" "$VIEW_DEV" "$CLAS"; do [ -d "$d/.git" ] && [ -f "$d/.env" ] || morir "No encuentro $d con su .env."; done
[ -x "$RAD_DEV/venv/bin/python" ] || morir "No existe el venv de $RAD_DEV."
ok "programas y carpetas de Dev"
for a in $NUEVAS; do
    [ -f "$WC/projects/$a.conf" ] || morir "No existe projects/$a.conf: falta desplegar webhook-central."
    cargar "$a"
    en_pm2 "$PM2_NAME" || ! ss -tln | grep -qE ":$PUERTO[[:space:]]" || morir "El puerto $PUERTO ($a) lo usa otro programa."
done
ok "configuración y puertos"
for d in "$RAD_DEV" "$VIEW_DEV" "$CLAS"; do for r in test staging; do
    git -C "$d" ls-remote --exit-code --heads origin "$r" >/dev/null 2>&1 || morir "No encuentro la rama $r en el repositorio de $d."
done; done
ok "ramas test y staging en los tres repositorios"
# La ruta puede ser relativa a la carpeta de Dev, así que se resuelve desde ahí.
CREDENCIAL="$(cd "$RAD_DEV" && venv/bin/python -c 'import os; from dotenv import dotenv_values; print(os.path.abspath(dotenv_values(".env").get("GOOGLE_APPLICATION_CREDENTIALS") or "documentai_sa.json"))')"
[ -r "$CREDENCIAL" ] || morir "No se puede leer la credencial de Google de RAD Dev: $CREDENCIAL"
CLAS_CRED="$(valor GOOGLE_APPLICATION_CREDENTIALS "$CLAS/.env")"; CLAS_PROY="$(valor GOOGLE_PROJECT_ID "$CLAS/.env")"
[ -r "$CLAS_CRED" ] && [ -n "$CLAS_PROY" ] || morir "$CLAS/.env no trae la credencial y el proyecto de Google."
ok "credenciales de Google"
libre="$(free -m | awk '/^Mem:/ {print $7}')"
[ "${libre:-0}" -ge 2500 ] || morir "Quedan $libre MB de memoria libres y hacen falta unos 2500 para siete aplicaciones más."
ok "memoria: $libre MB libres"

if [ "${1:-}" = "revisar" ]; then echo; echo "✅ Todo listo. Córrelo otra vez sin «revisar»."; exit 0; fi

for e in test staging; do
    paso "Documentos IA · $e"
    cargar "document_ai-$e"; clonar "$RAD_DEV"; dependencias_python
    if [ -f .env ]; then ok ".env: ya estaba; no se toca"; else
        cp "$CREDENCIAL" documentai_sa.json && chmod 600 documentai_sa.json &&
        printf '%s\n' "GOOGLE_APPLICATION_CREDENTIALS=$PROJECT_ROOT/documentai_sa.json" "RAD_ADMIN_TOKEN=$(openssl rand -hex 32)" > .env || morir "No se pudo escribir el .env."
        ok ".env: con su propio token de administración"
    fi
    # /health no toca a Google: se pide un permiso de verdad (no cuesta ni procesa nada).
    venv/bin/python -c 'from dotenv import load_dotenv; load_dotenv(); from google.auth import default; from google.auth.transport.requests import Request; c, _ = default(scopes=["https://www.googleapis.com/auth/cloud-platform"]); c.refresh(Request())' || morir "Google no aceptó la credencial."
    ok "Google acepta la credencial"
    arrancar /health
done

for e in test staging; do
    paso "RAD View · $e (compilar tarda un minuto)"
    cargar "rad_view-$e"; clonar "$VIEW_DEV"
    if [ -f .env ]; then ok ".env: ya estaba; no se toca"; else
        token="$(valor RAD_ADMIN_TOKEN "$CODE/document_ai-$e/.env")"; [ -n "$token" ] || morir "El .env de document_ai-$e no trae RAD_ADMIN_TOKEN."
        {
            printf '%s\n' "AMBIENTE=$e" "DATABASE_URL=./local.db" "PORT=$PUERTO" "HOST=0.0.0.0" "ORIGIN=http://$IP:$PUERTO" \
                "RAD_URL=http://127.0.0.1:$(puerto "document_ai-$e")" "RAD_ADMIN_TOKEN=$token"
            # La cuenta inicial es la misma de Dev; si allá no hay contraseña se inventa una, para que no quede admin/admin.
            grep -E '^ADMIN_USER=.' "$VIEW_DEV/.env" || echo "ADMIN_USER=admin"
            if [ -n "$(valor ADMIN_PASSWORD "$VIEW_DEV/.env")" ]; then grep -E '^ADMIN_PASSWORD=' "$VIEW_DEV/.env" | tail -n 1; else echo "ADMIN_PASSWORD=$(openssl rand -hex 12)"; fi
        } | tr -d '\r' > .env.nuevo && mv .env.nuevo .env || morir "No se pudo escribir el .env."
        ok ".env: apunta al RAD de $e"
    fi
    { npm ci --no-audit --no-fund && npm run build && npm run db:migrate && npm run db:seed:admin; } > "$LOG" 2>&1 || morir "Falló al compilar o al crear su base: revisa $LOG"
    ok "compilado y con su base"
    arrancar /login
    node --env-file=.env -e 'fetch(process.env.RAD_URL + "/admin/keys", { headers: { Authorization: "Bearer " + process.env.RAD_ADMIN_TOKEN } }).then((r) => process.exit(r.ok ? 0 : 1), () => process.exit(1))' || morir "RAD View $e no puede entrar al RAD de $e: revisa RAD_URL y RAD_ADMIN_TOKEN en los dos .env."
    ok "entra al RAD de $e"
done

for e in dev test staging; do
    paso "Clasificador Seguimiento · $e"
    cargar "clasificador-seguimiento-$e"; clonar "$CLAS"; dependencias_python
    if [ -f .env ]; then ok ".env: ya estaba; no se toca"; else
        printf '%s\n' "GOOGLE_APPLICATION_CREDENTIALS=$CLAS_CRED" "GOOGLE_PROJECT_ID=$CLAS_PROY" "API_KEY=$(openssl rand -hex 32)" > .env || morir "No se pudo escribir el .env."
        ok ".env: con su propia llave de acceso"
    fi
    venv/bin/python -c 'import app' || morir "La app no arranca con ese .env: el motivo es el último renglón de arriba."
    arrancar /health
done

paso "Clasificador Seguimiento · el que ya estaba pasa a Prod (rama main)"
bash "$WC/scripts/deploy.sh" clasificador-seguimiento > "$LOG" 2>&1 || morir "No se pudo pasar a main: revisa $LOG"
[ "$(git -C "$CLAS" rev-parse --abbrev-ref HEAD)" = "main" ] || morir "$CLAS no quedó en la rama main: revisa $LOG"
espera "http://127.0.0.1:8109/health" || morir "No contesta: pm2 logs clasificador-seguimiento"
ok "rama main, contesta en el 8109 y conserva su llave de acceso"

echo; echo "✅ Los tres de RAD ya están en Dev, Test, Staging y Prod."
echo "   RAD View entra con la cuenta inicial de su .env:   grep ADMIN_ ~/code/rad_view-test/.env"
echo "   La llave de cada Clasificador está en su .env:     grep API_KEY ~/code/clasificador-seguimiento-test/.env"
