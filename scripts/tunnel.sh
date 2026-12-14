#!/usr/bin/env bash
# Cloudflare Tunnel para o ambiente local.
#
#   ./scripts/tunnel.sh up [public|private|both]   (padrão: public)
#   ./scripts/tunnel.sh down      para o cloudflared e volta o Panel para localhost
#   ./scripts/tunnel.sh destroy   down + apaga a rota privada e o túnel da conta
#
# public   Panel e Wings em hostnames públicos (https) de um domínio da sua
#          conta: TUNNEL_PANEL_HOSTNAME e TUNNEL_WINGS_HOSTNAME no .env.
#          Hostnames públicos só carregam HTTP/TCP: dá acesso ao painel
#          (console, arquivos, start/stop), NÃO ao jogo, que é UDP.
# private  Rede privada do Zero Trust: o túnel anuncia a sub-rede dos servidores
#          (GAME_SUBNET) e quem estiver com o WARP logado na sua organização
#          alcança o jogo em UDP. Veja o README.
# both     Os dois no mesmo túnel.
set -euo pipefail

cd "$(dirname "$0")/.."

[ -f .env ] || { echo "Rode ./scripts/setup.sh primeiro." >&2; exit 1; }
set -a; . ./.env; set +a

NAME="${TUNNEL_NAME:-quake-egg}"
SUBNET="${GAME_SUBNET:-10.250.27.0/24}"
GATEWAY="${GAME_GATEWAY:-10.250.27.1}"
DIR=".cloudflared"
CREDS="${DIR}/credentials.json"

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

set_env() { # set_env CHAVE valor
    grep -v "^$1=" .env > .env.tmp || true
    printf '%s=%s\n' "$1" "$2" >> .env.tmp
    mv .env.tmp .env
}

need_login() {
    command -v cloudflared >/dev/null || { echo "Instale o cloudflared (brew install cloudflared)." >&2; exit 1; }
    [ -f "${HOME}/.cloudflared/cert.pem" ] || { echo "Rode antes: cloudflared tunnel login" >&2; exit 1; }
}

# Hostname do .env ou, se vazio, perguntado uma vez e gravado lá.
hostname_for() { # hostname_for CHAVE "descrição"
    local value="${!1:-}"
    if [ -z "${value}" ]; then
        [ -t 0 ] || { echo "Defina $1 no .env (ex.: quake.seudominio.com)." >&2; exit 1; }
        read -r -p "$2: " value
        [ -n "${value}" ] || { echo "Hostname vazio." >&2; exit 1; }
        set_env "$1" "${value}"
    fi
    printf '%s' "${value}"
}

stop_tunnel() {
    docker compose --profile tunnel rm -sf cloudflared
    if [ "${TUNNEL_PUBLIC:-0}" = "1" ]; then
        log "Voltando o Panel e o node para localhost"
        set_env TUNNEL_PUBLIC 0
        set_env TRUSTED_PROXIES ""
        set_env APP_URL http://localhost
        ./scripts/setup.sh
    fi
}

case "${1:-up}" in
    up)
        MODE="${2:-public}"
        case "${MODE}" in public|private|both) ;; *) echo "modo inválido: ${MODE} (public|private|both)" >&2; exit 1 ;; esac
        need_login
        docker network inspect pterodactyl_nw >/dev/null 2>&1 \
            || { echo "A rede pterodactyl_nw ainda não existe: rode ./scripts/setup.sh." >&2; exit 1; }

        PUBLIC=0; PRIVATE=0
        [ "${MODE}" != "private" ] && PUBLIC=1
        [ "${MODE}" != "public" ] && PRIVATE=1

        if [ "${PUBLIC}" = "1" ]; then
            PANEL_HOST="$(hostname_for TUNNEL_PANEL_HOSTNAME 'Hostname público do Panel (ex.: quake.seudominio.com)')"
            WINGS_HOST="$(hostname_for TUNNEL_WINGS_HOSTNAME 'Hostname público do Wings (ex.: quake-wings.seudominio.com)')"
            [ "${PANEL_HOST}" != "${WINGS_HOST}" ] || { echo "Panel e Wings precisam de hostnames diferentes." >&2; exit 1; }
        fi

        # ------------------------------------------------ túnel + credenciais
        if ! cloudflared tunnel info "${NAME}" >/dev/null 2>&1; then
            log "Criando o túnel ${NAME}"
            cloudflared tunnel create "${NAME}"
        fi
        mkdir -p "${DIR}"
        if [ ! -s "${CREDS}" ]; then
            cloudflared tunnel token --cred-file "${CREDS}" "${NAME}"
            chmod 600 "${CREDS}"
        fi
        TUNNEL_ID="$(sed -n 's/.*"TunnelID" *: *"\([^"]*\)".*/\1/p' "${CREDS}")"
        [ -n "${TUNNEL_ID}" ] || { echo "Não consegui ler o TunnelID de ${CREDS}." >&2; exit 1; }

        # ------------------------------------------------ rotas
        if [ "${PUBLIC}" = "1" ]; then
            for host in "${PANEL_HOST}" "${WINGS_HOST}"; do
                log "DNS ${host} -> túnel ${NAME}"
                # Sem --overwrite-dns: não sobrescreve um registro que já exista
                # apontando para outro lugar.
                if ! OUT="$(cloudflared tunnel route dns "${NAME}" "${host}" 2>&1)"; then
                    echo "${OUT}" | grep -qi 'already' || { echo "${OUT}" >&2; exit 1; }
                    echo "${OUT}" | grep -qi "${TUNNEL_ID}" \
                        || echo "Aviso: já existe um registro DNS para ${host}; confira se ele aponta para ${TUNNEL_ID}.cfargotunnel.com." >&2
                fi
            done
        fi
        if [ "${PRIVATE}" = "1" ]; then
            log "Rota privada ${SUBNET} -> túnel ${NAME}"
            if ! OUT="$(cloudflared tunnel route ip add "${SUBNET}" "${NAME}" 2>&1)"; then
                echo "${OUT}" | grep -qi 'already' || { echo "${OUT}" >&2; exit 1; }
            fi
        fi

        # ------------------------------------------------ config do cloudflared
        {
            echo "# Gerado por scripts/tunnel.sh (modo ${MODE})."
            echo "tunnel: ${TUNNEL_ID}"
            echo "credentials-file: /etc/cloudflared/credentials.json"
            echo "protocol: quic   # UDP da rede privada só passa com QUIC"
            if [ "${PRIVATE}" = "1" ]; then
                echo "warp-routing:"
                echo "  enabled: true"
            fi
            echo "ingress:"
            if [ "${PUBLIC}" = "1" ]; then
                # Wings divide o network namespace com o Panel: é o mesmo host.
                echo "  - hostname: ${PANEL_HOST}"
                echo "    service: http://panel:80"
                echo "  - hostname: ${WINGS_HOST}"
                echo "    service: http://panel:8443"
            fi
            echo "  - service: http_status:404"
        } > "${DIR}/config.yml"

        # ------------------------------------------------ Panel / node
        if [ "${PUBLIC}" = "1" ]; then
            set_env TUNNEL_PUBLIC 1
            set_env TRUSTED_PROXIES '*'
            set_env APP_URL "https://${PANEL_HOST}"
        else
            set_env TUNNEL_PUBLIC 0
            set_env TRUSTED_PROXIES ""
            set_env APP_URL http://localhost
        fi
        log "Aplicando a configuração no Panel e no Wings"
        ./scripts/setup.sh >/dev/null

        log "Subindo o cloudflared"
        docker compose --profile tunnel up -d --force-recreate cloudflared

        echo
        if [ "${PUBLIC}" = "1" ]; then
            cat <<EOF
Panel público: https://${PANEL_HOST}   (usuário ${ADMIN_USERNAME:-admin}, senha no .env)
Enquanto o túnel público estiver ativo, use essa URL também na sua máquina.
Qualquer pessoa com o link chega à tela de login: mantenha uma senha forte.

O jogo (UDP) não passa por hostname público. Para jogar de fora:
./scripts/tunnel.sh up both   (rede privada + WARP, veja o README)
EOF
        fi
        if [ "${PRIVATE}" = "1" ]; then
            cat <<EOF
Rede privada: com o WARP logado na sua organização Zero Trust (ajustes no
README), o jogo fica em:  connect ${GATEWAY}:27500
EOF
        fi
        ;;

    down)
        stop_tunnel
        ;;

    destroy)
        need_login
        stop_tunnel
        cloudflared tunnel route ip delete "${SUBNET}" >/dev/null 2>&1 || true
        cloudflared tunnel delete "${NAME}"
        rm -rf "${DIR}"
        echo "Os registros DNS (CNAME) dos hostnames públicos não são apagados pelo cloudflared: remova-os no painel da Cloudflare."
        ;;

    *)
        echo "uso: $0 up [public|private|both] | down | destroy" >&2
        exit 1
        ;;
esac
