#!/usr/bin/env bash
# Sobe o Pterodactyl v2 local (Panel + Wings) pronto para criar servidores com
# o egg nQuakesv. Pode ser rodado de novo a qualquer momento: só cria o que
# ainda não existe e reimporta o egg (egg/egg-nquakesv.json).
set -euo pipefail

cd "$(dirname "$0")/.."

IMAGE="quake-egg/nquakesv:latest"
WINGS_ROOT="/var/lib/docker/volumes/quake-egg_wings_data/_data"

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

command -v docker >/dev/null || { echo "Docker não encontrado." >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "O Docker não está rodando." >&2; exit 1; }

# ---------------------------------------------------------------- .env
if [ ! -f .env ]; then
    log "Gerando .env"
    sed -e "s|^DB_PASSWORD=.*|DB_PASSWORD=$(openssl rand -hex 16)|" \
        -e "s|^ADMIN_PASSWORD=.*|ADMIN_PASSWORD=$(openssl rand -hex 8)|" \
        .env.example > .env
fi
set -a; . ./.env; set +a

: "${ADMIN_EMAIL:=admin@example.com}"
: "${ADMIN_USERNAME:=admin}"
: "${ADMIN_PASSWORD:?defina ADMIN_PASSWORD no .env}"
: "${GAME_PORTS:=27500-27510}"
: "${GAME_SUBNET:=10.250.27.0/24}"
: "${GAME_GATEWAY:=10.250.27.1}"
: "${NODE_MEMORY_MB:=4096}"
: "${NODE_DISK_MB:=20480}"

# Como o navegador e o Panel chegam ao Wings. O Wings em si sempre escuta em
# HTTP na WINGS_PORT; no modo público do túnel (scripts/tunnel.sh) o node é
# anunciado pelo hostname da Cloudflare, em https na 443.
WINGS_PORT=8443
if [ "${TUNNEL_PUBLIC:-0}" = "1" ]; then
    NODE_FQDN="${TUNNEL_WINGS_HOSTNAME:?TUNNEL_WINGS_HOSTNAME vazio no .env}"
    NODE_SCHEME=https; NODE_PROXY=1; NODE_PORT=443
else
    NODE_FQDN=localhost; NODE_SCHEME=http; NODE_PROXY=0; NODE_PORT="${WINGS_PORT}"
fi

panel() { docker compose exec -T -u nginx panel "$@"; }
bootstrap() { panel php /bootstrap.php "$@"; }

# ---------------------------------------------------------------- imagem
log "Construindo a imagem do servidor (${IMAGE})"
docker build -q -t "${IMAGE}" image

# ---------------------------------------------------------------- panel
log "Subindo banco e cache"
docker compose up -d --wait database cache

log "Rodando as migrations do Panel"
docker compose run --rm -T panel php artisan migrate --seed --force --no-interaction | tail -n 3

log "Subindo o Panel"
docker compose up -d panel
printf 'aguardando o Panel responder'
for _ in $(seq 1 60); do
    if panel php artisan p:info >/dev/null 2>&1 && curl -sS -o /dev/null http://localhost/auth/login 2>/dev/null; then break; fi
    printf '.'; sleep 2
done
echo

# ---------------------------------------------------------------- admin
if [ -z "$(bootstrap user-id "${ADMIN_USERNAME}")" ]; then
    log "Criando o usuário admin (${ADMIN_USERNAME})"
    panel php artisan p:user:make --no-interaction \
        --email="${ADMIN_EMAIL}" --username="${ADMIN_USERNAME}" \
        --name-first=Admin --name-last=Local --password="${ADMIN_PASSWORD}" --admin=1 >/dev/null
fi

# ---------------------------------------------------------------- node
LOCATION_ID="$(bootstrap location-id local)"
if [ -z "${LOCATION_ID}" ]; then
    log "Criando a location 'local'"
    panel php artisan p:location:make --no-interaction --short=local --long="Docker local" >/dev/null
    LOCATION_ID="$(bootstrap location-id local)"
fi

NODE_ID="$(bootstrap node-id local)"
if [ -z "${NODE_ID}" ]; then
    log "Criando o node 'local'"
    panel php artisan p:node:make --no-interaction \
        --name=local --description="Wings em Docker (local)" --locationId="${LOCATION_ID}" \
        --fqdn="${NODE_FQDN}" --public=1 --scheme="${NODE_SCHEME}" --proxy="${NODE_PROXY}" --maintenance=0 \
        --maxMemory="${NODE_MEMORY_MB}" --overallocateMemory=-1 \
        --maxDisk="${NODE_DISK_MB}" --overallocateDisk=-1 \
        --uploadSize=100 --daemonListeningPort="${NODE_PORT}" --daemonSFTPPort=2022 \
        --daemonBase="${WINGS_ROOT}/volumes" >/dev/null
    NODE_ID="$(bootstrap node-id local)"
fi

bootstrap node-sync "${NODE_ID}" "${NODE_FQDN}" "${NODE_SCHEME}" "${NODE_PROXY}" "${NODE_PORT}"

log "Alocações (0.0.0.0:${GAME_PORTS})"
bootstrap allocations "${NODE_ID}" 0.0.0.0 "${GAME_PORTS}" localhost

# ---------------------------------------------------------------- egg
log "Importando o egg"
bootstrap egg /egg/egg-nquakesv.json

# ---------------------------------------------------------------- wings
log "Gerando a configuração do Wings"
bootstrap wings-config "${NODE_ID}" "${WINGS_ROOT}" "${GAME_SUBNET}" "${GAME_GATEWAY}" "${WINGS_PORT}" \
    | docker compose exec -T panel sh -c 'umask 077; cat > /wings-config/config.yml'

log "Subindo o Wings"
docker compose up -d --force-recreate wings
printf 'aguardando o Wings'
for _ in $(seq 1 30); do
    # 401 = API no ar (a rota exige o token do node).
    WINGS_HTTP="$(curl -s -o /dev/null -w '%{http_code}' "http://localhost:${WINGS_PORT}/api/system" || true)"
    [ "${WINGS_HTTP}" = "401" ] && break
    printf '.'; sleep 2
done
echo
if [ "${WINGS_HTTP}" != "401" ]; then
    echo "O Wings não respondeu. Veja: docker compose logs wings" >&2
    exit 1
fi

# ---------------------------------------------------------------- servidor
log "Servidor de exemplo"
bootstrap server "${NODE_ID}" "${ADMIN_USERNAME}" "${SERVER_NAME:-Quake Local}"

cat <<EOF

Pronto.

  Panel:    ${APP_URL:-http://localhost}
  Usuário:  ${ADMIN_USERNAME}
  Senha:    ${ADMIN_PASSWORD}   (está no .env)

O servidor de exemplo leva cerca de um minuto para instalar (baixa ~235 MB)
e inicia sozinho. Acompanhe pelo console no Panel.
No jogo (ezQuake etc.): connect localhost:27500

Para outros servidores: Admin → Servers → Create, egg "nQuakesv (QuakeWorld)".
EOF
