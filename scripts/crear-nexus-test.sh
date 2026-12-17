#!/bin/bash
# Arma por primera vez el ambiente Test de Nexus (back 8086, front 3403) en este servidor. Se corre UNA vez, a mano:
#
#   bash ~/webhook-central/scripts/crear-nexus-test.sh revisar    solo comprueba lo que hace falta; no cambia nada
#   bash ~/webhook-central/scripts/crear-nexus-test.sh            lo arma
#
# Si algo falla se detiene ahí; corregido eso, se vuelve a correr y sigue donde iba. No toca dev, staging ni prod: de dev solo LEE los
# .env, para copiar lo que es igual (SQL Server, Google, correo). Los secretos de Test se crean aquí y nunca se imprimen.
# La aplicación entra a la base de Test con SU usuario (usrNexusTest), que va en ~/.nexus-sql-test.env (SQLSERVER_USER y
# SQLSERVER_PASSWORD, chmod 600). usrNexusDDL y usrNexusLectura son los mismos de los otros ambientes. La base debe llegar SIN datos: una
# copia de dev apunta a los extractores de dev, y borrar o activar algo en Test los tocaría.

set -uo pipefail
umask 077

BASE="${NEXUS_BASE:-$HOME}"
CODE="$BASE/code"
WC="$BASE/webhook-central"
NAS="${NEXUS_NAS:-/mnt/nexus}"
IP="172.10.30.15"
BACK_DEV="$CODE/nexus_back-dev";          BACK="$CODE/nexus_back-test"
FRONT_DEV="$CODE/nexus_poc_svelte-dev";   FRONT="$CODE/nexus_poc_svelte-test"
MONITOR="$CODE/nexus_monitor"
BD="IA_Nexus_Test"

ok()    { echo "  ✅ $*"; }
morir() { echo; echo "❌ $*"; echo "   No se siguió. Corrige eso y vuelve a correr el script."; exit 1; }
paso()  { echo; echo "── $*"; }

# valor VAR archivo
valor() { grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '\r'; }
# poner archivo VAR valor: deja UNA sola línea con esa variable
poner() {
    local tmp; tmp="$(mktemp "$1.XXXX")" || return 1
    grep -vE "^$2=" "$1" > "$tmp" || true
    [ -s "$tmp" ] && [ -n "$(tail -c 1 "$tmp")" ] && echo >> "$tmp"
    printf '%s=%s\n' "$2" "$3" >> "$tmp" && mv "$tmp" "$1"
}
en_pm2() { pm2 jlist 2>/dev/null | python3 -c 'import json,sys; t=sys.stdin.read(); d=json.loads(t[t.index("["):]); sys.exit(0 if any(p["name"]==sys.argv[1] for p in d) else 1)' "$1"; }
libre()  { ! ss -tln | grep -qE ":$1[[:space:]]"; }
espera() { local i; for i in $(seq 1 40); do curl -s -o /dev/null -m 3 "$1" && return 0; sleep 1; done; return 1; }

paso "1/7 · Comprobaciones (no cambian nada)"
for p in git node npm pm2 python3 openssl curl ss; do command -v "$p" >/dev/null || morir "Falta el programa $p."; done
for f in "$BACK_DEV/.env" "$FRONT_DEV/.env" "$MONITOR/.env" "$WC/projects/nexus_back_test.conf" "$WC/projects/nexus_poc_svelte_test.conf" "$BASE/.nexus-sql-test.env" "$BASE/.nexus-sql-ddl.env" "$BASE/.nexus-lectura.env"; do
    [ -f "$f" ] || morir "No existe $f."
done
[ -x "$BACK_DEV/venv/bin/python" ] || morir "No existe el venv de $BACK_DEV."
ok "archivos y programas"
[ -f "$NAS/documentos-dev/.nexus-almacen" ] || morir "No veo $NAS/documentos-dev: ¿está montado el NAS? (sudo mount $NAS)"
ok "NAS montado"
en_pm2 nexus-back-api-test || libre 8086 || morir "El puerto 8086 lo usa otro programa."
en_pm2 nexus-front-test    || libre 3403 || morir "El puerto 3403 lo usa otro programa."
ok "puertos 8086 y 3403"
for d in "$BACK_DEV" "$FRONT_DEV"; do
    git -C "$d" ls-remote --exit-code --heads origin test >/dev/null 2>&1 || morir "No encuentro la rama test en el repositorio de $d."
done
ok "rama test en los dos repositorios"
(cd "$BACK_DEV" && YA_ARMADO="$BACK/.env" venv/bin/python - "$BD" "$BACK_DEV/.env" "$BASE/.nexus-sql-test.env" "$BASE/.nexus-sql-ddl.env" "$BASE/.nexus-lectura.env" <<'PY'
import os, sys, pyodbc
from dotenv import dotenv_values
bd, dev, *archivos = sys.argv[1:]
app = dotenv_values(dev); mal = 0
for a in archivos:
    v = dotenv_values(a); g = lambda k, d="": v.get(k) or app.get(k) or d
    usuario = v.get("SQLSERVER_USER") or "?"
    try:
        c = pyodbc.connect(f"DRIVER={{{app.get('SQLSERVER_DRIVER') or 'ODBC Driver 18 for SQL Server'}}};SERVER={g('SQLSERVER_HOST')},{g('SQLSERVER_PORT', '1433')};DATABASE={bd};"
                           f"UID={usuario};PWD={{{(v.get('SQLSERVER_PASSWORD') or '').replace('}', '}}')}}};Encrypt=yes;TrustServerCertificate=yes", timeout=15, readonly=True).cursor()
        falta = [] if usuario == "usrNexusLectura" else [s for s in ("documents", "security", "reference", "nexus", "consulta") if c.execute("SELECT SCHEMA_ID(?)", s).fetchone()[0] is None]
        print(f"  {'❌' if falta else '✅'} {usuario} entra a {bd}" + (f", pero no ve los esquemas {', '.join(falta)}" if falta else "")); mal += bool(falta)
        if a == archivos[0] and not falta:
            # Con Test ya armado (su .env existe) tener datos es lo normal; solo se exige vacía la primera vez.
            con_datos = [t for t in ("users", "tenants", "documents", "documentTypes") if c.execute("SELECT OBJECT_ID(?)", f"nexus.{t}").fetchone()[0] and c.execute(f"SELECT COUNT(*) FROM nexus.{t}").fetchone()[0]]
            if con_datos and not os.path.exists(os.environ["YA_ARMADO"]): mal += 1; print(f"  ❌ {bd} trae datos de otro ambiente ({', '.join(con_datos)}): el DBA la tiene que vaciar")
    except pyodbc.Error as e:
        mal += 1; print(f"  ❌ {usuario} no entra a {bd}" + (": el DBA todavía no le da acceso" if any(n in str(e) for n in ("18456", "4060", "916")) else f": error {e.args[0]}"))
sys.exit(1 if mal else 0)
PY
) || morir "La base $BD todavía no está lista. Eso lo hace el DBA."

if [ "${1:-}" = "revisar" ]; then echo; echo "✅ Todo listo para armar Test. Córrelo otra vez sin «revisar»."; exit 0; fi

paso "2/7 · Código (rama test)"
for par in "$BACK_DEV|$BACK" "$FRONT_DEV|$FRONT"; do
    de="${par%%|*}"; a="${par##*|}"
    if [ -d "$a/.git" ]; then ok "$a ya estaba"; else
        git clone -q -b test "$(git -C "$de" remote get-url origin)" "$a" || morir "No se pudo clonar en $a."
        ok "$a"
    fi
done

paso "3/7 · Configuración (.env)"
if [ -f "$BACK/.env" ] && [ "$(valor ENVIRONMENT "$BACK/.env")" = "test" ]; then ok "el del back ya estaba"; else
    cp "$BACK_DEV/.env" "$BACK/.env.nuevo" || morir "No se pudo escribir en $BACK."
    n="$BACK/.env.nuevo"
    { poner "$n" PORT 8086 && poner "$n" SQLSERVER_DB "$BD" &&
      poner "$n" SQLSERVER_USER "$(valor SQLSERVER_USER "$BASE/.nexus-sql-test.env")" && poner "$n" SQLSERVER_PASSWORD "$(valor SQLSERVER_PASSWORD "$BASE/.nexus-sql-test.env")" && poner "$n" ALMACEN_RUTA "$NAS/documentos-test" &&
      poner "$n" FRONT_URL "http://$IP:3403" && poner "$n" NEXUS_API_URL "http://127.0.0.1:8086" &&
      poner "$n" NEXUS_HOSTS_PUBLICOS test-biblioratum-api.buzzword.com.mx &&
      poner "$n" NEXUS_API_KEY "$(openssl rand -hex 32)" && poner "$n" AUTH_JWT_SECRET "$(openssl rand -hex 32)" &&
      poner "$n" WEBHOOKS_CLAVE_CIFRADO "$(openssl rand -base64 32 | tr '+/' '-_')" &&
      poner "$n" ENVIRONMENT test && mv "$n" "$BACK/.env"; } || morir "No se pudo armar el .env del back."
    ok "back: secretos propios, base $BD"
fi
if [ -f "$FRONT/.env" ] && [ "$(valor PORT "$FRONT/.env")" = "3403" ]; then ok "el del front ya estaba"; else
    cp "$FRONT_DEV/.env" "$FRONT/.env.nuevo" || morir "No se pudo escribir en $FRONT."
    n="$FRONT/.env.nuevo"
    { poner "$n" HOST 0.0.0.0 && poner "$n" ORIGIN "http://$IP:3403" && poner "$n" BODY_SIZE_LIMIT 25M &&
      poner "$n" NEXUS_API_URL "http://127.0.0.1:8086" && poner "$n" API_BASE_URL "http://127.0.0.1:8086" &&
      poner "$n" NEXUS_API_KEY "$(valor NEXUS_API_KEY "$BACK/.env")" && poner "$n" AUTH_JWT_SECRET "$(valor AUTH_JWT_SECRET "$BACK/.env")" &&
      poner "$n" PORT 3403 && mv "$n" "$FRONT/.env"; } || morir "No se pudo armar el .env del front."
    ok "front: apunta al back de Test (8086)"
fi
mkdir -p "$NAS/documentos-test" && touch "$NAS/documentos-test/.nexus-almacen" || morir "No se pudo crear $NAS/documentos-test."
ok "carpeta propia en el NAS"

paso "4/7 · Monitor (antes que el back, para que nunca tome por huérfano un extractor de Test)"
poner "$MONITOR/.env" NEXUS_TEST_URL "http://127.0.0.1:8086" && poner "$MONITOR/.env" NEXUS_TEST_KEY "$(valor NEXUS_API_KEY "$BACK/.env")" || morir "No se pudo escribir el .env de Monitor."
bash "$WC/scripts/deploy.sh" nexus_monitor > /tmp/crear-nexus-test-monitor.log 2>&1 || morir "No se desplegó Monitor: revisa /tmp/crear-nexus-test-monitor.log"
pm2 restart nexus-monitor >/dev/null || morir "No se pudo reiniciar nexus-monitor."
ok "Monitor conoce Test"

paso "5/7 · Back"
cd "$BACK" || morir "No existe $BACK."
[ -x venv/bin/python ] || "$(readlink -f "$BACK_DEV/venv/bin/python")" -m venv venv || morir "No se pudo crear el venv."
venv/bin/python -m pip install -q -r requirements.txt || morir "Falló pip install."
ok "dependencias"
venv/bin/python -m migraciones aplicar --base "$BD" --confirmar --esperar-env .env || morir "Fallaron las migraciones de $BD."
ok "migraciones"
if en_pm2 nexus-back-api-test; then pm2 restart nexus-back-api-test >/dev/null; else (source "$WC/projects/nexus_back_test.conf"; eval "$PM2_START_CMD") >/dev/null; fi || morir "pm2 no pudo arrancar el back."
espera http://127.0.0.1:8086/health || morir "El back no contesta: pm2 logs nexus-back-api-test"
ok "contesta en el 8086"

paso "6/7 · Front (tarda un par de minutos)"
cd "$FRONT" || morir "No existe $FRONT."
npm ci --no-audit --no-fund >/tmp/crear-nexus-test-front.log 2>&1 && npm run build >>/tmp/crear-nexus-test-front.log 2>&1 || morir "Falló el build: revisa /tmp/crear-nexus-test-front.log"
if en_pm2 nexus-front-test; then pm2 restart nexus-front-test >/dev/null; else (source "$WC/projects/nexus_poc_svelte_test.conf"; eval "$PM2_START_CMD") >/dev/null; fi || morir "pm2 no pudo arrancar el front."
espera http://127.0.0.1:3403/acceso/iniciar-sesion || morir "El front no contesta: pm2 logs nexus-front-test"
ok "contesta en el 3403"

paso "7/7 · Guardar y comprobar"
pm2 save >/dev/null && ok "pm2 save"
salud="$(curl -s -m 10 http://127.0.0.1:8086/health)"; bd="$(curl -s -m 20 http://127.0.0.1:8086/health/db)"
echo "  /health     $salud"; echo "  /health/db  $bd"
echo "$salud" | grep -qE '"environment": *"test"' || morir "El back no se declara «test»."
echo "$bd" | grep -q "\"$BD\"" || morir "El back NO está usando $BD."
echo; echo "✅ Test está arriba: http://$IP:3403"
echo "   Falta crear el primer superadmin: Monitor › Test › Superadmins (http://$IP:3435/test/superadmins)."
