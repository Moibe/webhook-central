#!/bin/bash
# Instala por primera vez Scanner Monitor (el panel del Gestor Coopel, puerto 3436) en este servidor. Se corre UNA vez, a mano:
#
#   bash ~/webhook-central/scripts/crear-scanner-monitor.sh
#
# Si algo falla se detiene ahí; corregido eso, se vuelve a correr y sigue donde iba. No toca el Gestor ni cambia con qué motor lee: al final solo
# se lo pregunta. Aquí se crean el token del switch (~/webhook-central/.motor_token) y la contraseña de la cuenta inicial, y no se imprimen.
# De ahí en adelante los cambios entran con el cohete de la UI.

set -uo pipefail
umask 077

WC="$HOME/webhook-central"
CONF="$WC/projects/scanner-monitor.conf"
REPO="https://github.com/Moibe/scanner-monitor.git"
CENTRAL="http://127.0.0.1:8090"
GESTOR="GestorDataAdminCoopel_dev"
IP="172.10.30.15"
PUERTO=3436
LOG="/tmp/crear-scanner-monitor.log"

ok()    { echo "  ✅ $*"; }
morir() { echo; echo "❌ $*"; echo "   No se siguió. Corrige eso y vuelve a correr el script."; exit 1; }
paso()  { echo; echo "── $*"; }
en_pm2() { pm2 describe "$1" >/dev/null 2>&1; }
espera() { local i; for i in $(seq 1 40); do curl -sf -o /dev/null -m 3 "$1" && return 0; sleep 1; done; return 1; }

paso "1/5 · Comprobaciones (no cambian nada)"
for p in git node npm python3 pm2 openssl curl ss; do command -v "$p" >/dev/null || morir "Falta el programa $p."; done
[ -f "$CONF" ] || morir "No existe $CONF: falta desplegar webhook-central."
source "$CONF"
# Sin token el hook contesta 500 con el motivo; si no existe, 404
case "$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$CENTRAL/hooks/motor-estado?id=$GESTOR")" in
    500) ok "programas, configuración y el hook del switch" ;;
    404) morir "webhook-central todavía no tiene el switch: despliégalo desde su UI." ;;
    *) morir "webhook-central no contesta como se esperaba en $CENTRAL." ;;
esac
en_pm2 "$PM2_NAME" || ! ss -tln | grep -qE ":$PUERTO[[:space:]]" || morir "El puerto $PUERTO lo usa otro programa."
ok "puerto $PUERTO"

paso "2/5 · Código (rama $PROJECT_BRANCH)"
if [ -d "$PROJECT_ROOT/.git" ]; then ok "ya estaba"; else
    git clone -q -b "$PROJECT_BRANCH" "$REPO" "$PROJECT_ROOT" || morir "No se pudo clonar en $PROJECT_ROOT."
    ok "$PROJECT_ROOT"
fi
cd "$PROJECT_ROOT" || morir "No existe $PROJECT_ROOT."

paso "3/5 · Configuración (.env)"
if [ -s "$WC/.motor_token" ]; then ok "token del switch: ya estaba"; else
    openssl rand -hex 32 > "$WC/.motor_token" || morir "No se pudo crear $WC/.motor_token."
    ok "token del switch: nuevo"
fi
if [ -f .env ]; then ok ".env: ya estaba; no se toca"; else
    printf '%s\n' "PORT=$PUERTO" "HOST=0.0.0.0" "ORIGIN=http://$IP:$PUERTO" "DATABASE_URL=./local.db" "CENTRAL_URL=$CENTRAL" \
        "MOTOR_TOKEN=$(cat "$WC/.motor_token")" "GESTOR_DEV=$GESTOR" "ADMIN_USER=admin" "ADMIN_PASSWORD=$(openssl rand -hex 12)" > .env || morir "No se pudo escribir el .env."
    ok ".env: armado, con una contraseña nueva para la cuenta admin"
fi

paso "4/5 · Dependencias y compilación (tarda un minuto)"
{ npm ci --no-audit --no-fund && npm run build && npm run db:migrate && npm run db:seed:admin; } > "$LOG" 2>&1 || morir "Falló al compilar o al crear su base: revisa $LOG"
ok "compilado y con su base"

paso "5/5 · Arranque"
if en_pm2 "$PM2_NAME"; then pm2 restart "$PM2_NAME" >/dev/null; else eval "$PM2_START_CMD" >/dev/null; fi || morir "pm2 no pudo arrancarlo."
espera "http://127.0.0.1:$PUERTO/login" || morir "No contesta: pm2 logs $PM2_NAME"
pm2 save >/dev/null || morir "Está corriendo, pero falló pm2 save: sin eso no vuelve solo si se reinicia el servidor."
ok "contesta en el $PUERTO"
node --env-file=.env -e '
const nombre = { rad: "RAD", ocr: "el OCR" };
fetch(process.env.CENTRAL_URL + "/hooks/motor-estado?id=" + process.env.GESTOR_DEV, { headers: { "X-Motor-Token": process.env.MOTOR_TOKEN } })
	.then((r) => r.json())
	.then((e) => {
		if (!e.ok) throw new Error(e.error);
		console.log("  ✅ el switch ve al Gestor: " + (e.motor ? "lee con " + nombre[e.motor] : "ahora no está corriendo"));
	})
	.catch((e) => { console.log("  ❌ " + e.message); process.exit(1); });
' || morir "Está corriendo, pero el switch no puede ver al Gestor: el motivo es el renglón de arriba."

echo; echo "✅ Scanner Monitor está arriba: http://$IP:$PUERTO"
echo "   Su cuenta inicial: grep ADMIN_ $PROJECT_ROOT/.env"
echo "   Si desde tu equipo no abre, falta que redes permita el puerto $PUERTO."
