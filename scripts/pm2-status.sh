#!/bin/bash
# Estado de cada app para la columna Live de webhook-central-ui (hook GET /hooks/pm2-status), como JSON:
#   { "<pm2_name>": "online", ..., "docker:<id>": "online" | "stopped" | "errored" }
# Las de Docker son las que tienen APP_STACK="docker" en projects/<id>.conf. Si Docker no contesta, o la app
# todavía no tiene contenedores, simplemente no aparece (la UI la pinta gris): nunca tumba el estado de las demás.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# id|carpeta|nombre del proyecto de compose (si el .conf lo fija)
CONFS=$(grep -l '^APP_STACK="docker"' "$ROOT"/projects/*.conf 2>/dev/null | while read -r f; do
    ( unset COMPOSE_PROJECT_NAME PROJECT_ROOT; source "$f" >/dev/null 2>&1
      echo "$(basename "$f" .conf)|$PROJECT_ROOT|$COMPOSE_PROJECT_NAME" )
done)
# Una sola consulta para todas: la UI pregunta cada 4 segundos
CONTENEDORES=$(timeout 3 docker ps -a --filter label=com.docker.compose.project --format \
    '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}|{{.Label "com.docker.compose.oneoff"}}|{{.State}}|{{.Status}}' 2>/dev/null)

pm2 jlist | CONFS="$CONFS" CONTENEDORES="$CONTENEDORES" python3 -c '
import json, os, sys
data = json.load(sys.stdin)
out = {p["name"]: p["pm2_env"]["status"] for p in data}

def estado(cont):
    corriendo = [c for c in cont if c[3] == "running"]
    if not corriendo:
        return "errored" if any(c[3] in ("restarting", "dead", "paused") for c in cont) else "stopped"
    # Con la app arriba, uno que terminó bien (p. ej. una migración) no es falla
    resto = [c for c in cont if c[3] != "running" and not c[4].startswith("Exited (0)")]
    return "errored" if resto or any("(unhealthy)" in c[4] for c in corriendo) else "online"

filas = [l.split("|", 4) for l in os.environ["CONTENEDORES"].splitlines() if l.count("|") >= 4]
for l in os.environ["CONFS"].splitlines():
    app, carpeta, proyecto = l.split("|")
    cont = [c for c in filas if c[2] != "True" and (c[0] == proyecto if proyecto else c[1] == carpeta)]
    if cont:
        out["docker:" + app] = estado(cont)
print(json.dumps(out))
'
