#!/bin/bash
# Pone GestorDataAdminCoopel (Laravel en Docker) en Dev, en el puerto 3404, en lugar del OCR Front de Dev. Se corre a mano, en dos pasos:
#
#   ... preparar    comprueba lo que hace falta y sube a la rama servidor-banco de GitHub una copia de lo que está registrado en este
#                   servidor y no en el repo (apps.json, hooks.json, projects/, scripts/). No cambia ningún archivo ni ninguna app.
#   ... instalar    actualiza webhook-central, arma la app y cambia el 3404. Si la app nueva no contesta, regresa el OCR Front.
#
# Si algo falla se detiene ahí; corregido eso, se vuelve a correr y sigue donde iba. No toca Test, Staging, Prod ni los OCR Back.

set -uo pipefail

BASE="${GC_BASE:-$HOME}"
WC="$BASE/webhook-central"
ID="GestorDataAdminCoopel_dev"
REPO="https://github.com/Exodya04/GestorDataAdminCoopel.git"
VIEJO="ocr-front-dev"
PUERTO=3404
OCR=8105
IP="172.10.30.15"
RAMA="servidor-banco"
RUTAS=(apps.json hooks.json projects scripts)
# Líneas que podrían llevar un secreto: el repo es público, así que con una sola no se sube nada
SECRETOS='(password|passwd|contrase|secret|token|api_?key|clave)[a-z_]*["'"'"']?[[:space:]]*[=:][[:space:]]*["'"'"']?[^"'"'"' $]{8,}|ghp_|github_pat_|sk-[a-z]|PRIVATE KEY|://[^/ ]+:[^@ ]+@'

ok()    { echo "  ✅ $*"; }
ojo()   { echo "  ⚠️  $*"; }
morir() { echo; echo "❌ $*"; echo "   No se siguió. Corrige eso y vuelve a correrlo."; exit 1; }
paso()  { echo; echo "── $*"; }
codigo() { curl -s -o /dev/null -m 10 -w '%{http_code}' "$1"; }
espera() { local i; for i in $(seq 1 30); do [ "$(codigo "$1")" = "200" ] && return 0; sleep 1; done; return 1; }
estado_pm2() { pm2 jlist 2>/dev/null | python3 -c 'import json,sys; t=sys.stdin.read(); d=json.loads(t[t.index("["):]); print(next((p["pm2_env"]["status"] for p in d if p["name"]==sys.argv[1]), ""))' "$1"; }

# Árbol de git con lo que hay AHORA en el disco (con o sin commit), sin tocar el índice ni la rama
arbol_del_disco() {
    local idx r; idx="$(mktemp -u)"
    GIT_INDEX_FILE="$idx" git read-tree HEAD && GIT_INDEX_FILE="$idx" git add -A -- "${RUTAS[@]}" && GIT_INDEX_FILE="$idx" git write-tree
    r=$?; rm -f "$idx"; return $r
}

comprobar() {
    paso "Comprobaciones (no cambian nada)"
    local p; for p in git docker pm2 python3 openssl curl; do command -v "$p" >/dev/null || morir "Falta el programa $p."; done
    docker info >/dev/null 2>&1 || morir "Este usuario no puede usar Docker (docker info falla)."
    docker compose version >/dev/null 2>&1 || morir "Falta docker compose."
    ok "Docker $(docker version --format '{{.Server.Version}}') y compose $(docker compose version --short)"
    local libre; libre=$(df -Pm "$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)" 2>/dev/null | awk 'NR==2{print $4}')
    [ -z "$libre" ] && libre=$(df -Pm / | awk 'NR==2{print $4}')
    [ "$libre" -ge 5000 ] || morir "Quedan ${libre} MB de disco para Docker; hacen falta unos 5000."
    ok "disco: $((libre / 1024)) GB libres · memoria disponible: $(awk '/MemAvailable/{printf "%.1f GB", $2/1048576}' /proc/meminfo)"
    git ls-remote --exit-code --heads "$REPO" DEV >/dev/null 2>&1 || morir "No se ve la rama DEV de $REPO."
    ok "rama DEV del repo de Daniel"
    [ "$(codigo "http://127.0.0.1:$OCR/health")" = "200" ] || morir "El OCR Back de Dev no contesta en el $OCR."
    ok "OCR Back de Dev en el $OCR"
    echo "  ℹ️  $VIEJO en pm2: $(estado_pm2 "$VIEJO" | grep . || echo 'no está')"
}

preparar() {
    comprobar
    paso "Registro de este servidor"
    cd "$WC" || morir "No existe $WC."
    git fetch -q origin || morir "Falló git fetch en $WC."
    git status -sb | sed 's/^/  /'
    local base arbol commit
    base="$(git merge-base HEAD origin/main)" && arbol="$(arbol_del_disco)" || morir "No se pudo leer el estado de $WC."
    if [ "$arbol" = "$(git rev-parse 'origin/main^{tree}')" ]; then ok "este servidor tiene lo mismo que GitHub: no hay nada que subir"; return; fi
    echo; echo "  Diferencias con el repo:"; git diff --stat "$base" "$arbol" | sed 's/^/  /'

    local sospechas; sospechas="$(git diff -U0 "$base" "$arbol" | grep -E '^\+' | grep -iE "$SECRETOS" | sed -E 's/([=:][[:space:]]*).*/\1…/' | cut -c1-90)"
    if [ -n "$sospechas" ]; then
        echo; echo "  Estas líneas parecen llevar un secreto (se omite el valor):"; echo "$sospechas" | sed 's/^/    /'
        morir "No se subió nada: el repo es público. Manda esta pantalla para revisarlo."
    fi
    if [ "$arbol" = "$(git rev-parse 'HEAD^{tree}')" ]; then commit="$(git rev-parse HEAD)"
    else commit="$(echo "Banco: lo registrado a mano en el servidor (copia para integrarlo al repo)" | git commit-tree "$arbol" -p HEAD 2>/dev/null)"; fi
    if [ -n "$commit" ] && GIT_TERMINAL_PROMPT=0 git push -q origin "+$commit:refs/heads/$RAMA" 2>/dev/null; then
        echo; echo "✅ Listo: la copia quedó en la rama $RAMA de GitHub. Avisa para seguir con el paso 2."
    else
        echo; echo "⚠️  Desde aquí no se puede subir a GitHub. Copia y manda TODO lo que sigue, hasta FIN:"
        echo "INICIO $(git rev-parse HEAD)"; git diff --binary "$(git rev-parse HEAD)" "$arbol" | gzip -9 | base64 -w 120; echo "FIN"
    fi
}

actualizar_registro() {
    paso "1/5 · webhook-central al día"
    cd "$WC" || morir "No existe $WC."
    git fetch -q origin || morir "Falló git fetch."
    if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ] || ! git diff --quiet HEAD; then
        # Solo se reemplaza lo del disco si ya está completo dentro de main: nada registrado a mano se puede perder
        local arbol; arbol="$(arbol_del_disco)" || morir "No se pudo leer el estado de $WC."
        git diff --quiet HEAD -- . ':!apps.json' ':!hooks.json' ':!projects' ':!scripts' || morir "Hay otros archivos modificados en $WC (git status)."
        git merge-base --is-ancestor HEAD origin/main || morir "Este servidor tiene commits que no están en GitHub."
        if [ "$arbol" != "$(git rev-parse 'HEAD^{tree}')" ]; then
            local c hallado=""
            for c in $(git rev-list origin/main "^HEAD"); do [ "$(git rev-parse "$c^{tree}")" = "$arbol" ] && hallado=1 && break; done
            [ -n "$hallado" ] || morir "En $WC hay cambios que todavía no están en GitHub. Vuelve a correr «preparar»."
        fi
        git reset -q --hard origin/main || morir "No se pudo actualizar $WC."
    fi
    [ -f "projects/$ID.conf" ] || morir "main todavía no trae projects/$ID.conf."
    ok "en $(git log -1 --format=%h)"
}

instalar() {
    comprobar
    actualizar_registro
    # shellcheck disable=SC1090
    source "$WC/projects/$ID.conf"

    paso "2/5 · Código y .env"
    if [ -d "$PROJECT_ROOT/.git" ]; then ok "$PROJECT_ROOT ya estaba"; else
        git clone -q -b "$PROJECT_BRANCH" "$REPO" "$PROJECT_ROOT" || morir "No se pudo clonar en $PROJECT_ROOT."
        ok "$PROJECT_ROOT"
    fi
    local env="$PROJECT_ROOT/.env" clave
    if [ -f "$env" ]; then ok "el .env ya estaba (se conservan APP_KEY y la contraseña de la base)"; else
        clave="$(openssl rand -hex 24)"
        (umask 077; : > "$env.nuevo") && cat > "$env.nuevo" <<ENV || morir "No se pudo escribir el .env."
APP_NAME=GestorDataAdminCoopel
APP_ENV=dev
APP_KEY=base64:$(openssl rand -base64 32)
APP_DEBUG=false
APP_URL=http://$IP:$PUERTO
LOG_CHANNEL=stderr
LOG_LEVEL=info
DB_CONNECTION=mysql
DB_HOST=db
DB_PORT=3306
DB_DATABASE=gestor_data_admin_coopel
DB_USERNAME=gestor
DB_PASSWORD=$clave
MYSQL_DATABASE=gestor_data_admin_coopel
MYSQL_USER=gestor
MYSQL_PASSWORD=$clave
MYSQL_RANDOM_ROOT_PASSWORD=yes
SESSION_DRIVER=database
SESSION_COOKIE=gestor_coopel_dev_session
CACHE_STORE=database
QUEUE_CONNECTION=database
MAIL_MAILER=log
OCR_API_URL=http://host.docker.internal:$OCR
OCR_API_TIMEOUT=120
ENV
        mv "$env.nuevo" "$env" && ok ".env con secretos propios (no se imprimen)"
    fi

    paso "3/5 · Imagen y base (tarda unos minutos la primera vez; el OCR Front sigue atendiendo)"
    cd "$PROJECT_ROOT" || morir "No existe $PROJECT_ROOT."
    local log=/tmp/crear-gestor-coopel.log
    eval "$POST_BUILD" >"$log" 2>&1 </dev/null || { tail -n 15 "$log"; morir "Falló la imagen o la migración: revisa $log"; }
    ok "imagen construida y base migrada"
    docker compose run --rm --no-deps -T app curl -fsS -m 10 -o /dev/null "http://host.docker.internal:$OCR/health" >>"$log" 2>&1 </dev/null \
        || morir "El contenedor no alcanza el OCR Back ($OCR). Casi siempre es el firewall de este servidor, que no deja pasar a Docker."
    ok "el contenedor alcanza el OCR Back"

    paso "4/5 · Cambio del puerto $PUERTO"
    local antes; antes="$(estado_pm2 "$VIEJO")"
    [ "$antes" = "online" ] && { pm2 stop "$VIEJO" >/dev/null || morir "No se pudo detener $VIEJO."; ok "$VIEJO detenido"; }
    regresar() {
        docker compose stop app >/dev/null 2>&1 </dev/null; docker compose rm -f app >/dev/null 2>&1 </dev/null
        [ "$antes" = "online" ] && pm2 start "$VIEJO" >/dev/null && echo "  ↩️  $VIEJO está otra vez en el $PUERTO"
        morir "$1"
    }
    bash "$WC/scripts/deploy.sh" "$ID" >>"$log" 2>&1 </dev/null || { tail -n 15 "$log"; regresar "La app nueva no levantó: revisa $log"; }
    espera "http://127.0.0.1:$PUERTO/up" || regresar "La app nueva no contesta en el $PUERTO: revisa $log"
    local r; for r in / /login; do [ "$(codigo "http://127.0.0.1:$PUERTO$r")" = "200" ] || regresar "La app nueva falla en $r."; done
    # Para escanear hay que iniciar sesión: sin ella, el escáner manda al login
    [ "$(codigo "http://127.0.0.1:$PUERTO/escaner")" = "302" ] || regresar "La app nueva falla en /escaner."
    ok "contesta en el $PUERTO: inicio, login y escáner"

    paso "5/5 · Guardar"
    if [ -n "$(estado_pm2 "$VIEJO")" ]; then
        # Si se queda en pm2, tras un reinicio del servidor pelearía el puerto con la app nueva
        pm2 delete "$VIEJO" >/dev/null && pm2 save >/dev/null && ok "$VIEJO fuera de pm2 (su carpeta sigue en el disco)"
    fi
    pm2 restart webhook-listener >/dev/null && ok "webhook-listener recargado: el botón de desplegar ya funciona"
    echo; echo "✅ Gestor Coopel (Dev) está arriba: http://$IP:$PUERTO"
    echo "   Falta crear el primer usuario (pide nombre, correo y contraseña). Para escanear también se necesita cuenta:"
    echo "   docker exec -it ${COMPOSE_PROJECT_NAME}-app-1 php artisan usuarios:crear --panel"
}

case "${1:-}" in
    preparar) preparar ;;
    instalar) instalar ;;
    *) echo "Uso: $0 preparar | instalar"; exit 1 ;;
esac
exit
