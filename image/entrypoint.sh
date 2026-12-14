#!/bin/bash
# Entrypoint padrão de um yolk do Pterodactyl: o Wings não executa o comando de
# startup, só o entrega na variável STARTUP com as variáveis do egg ainda no
# formato {{NOME}}. Aqui elas são expandidas e o servidor é executado.
cd /home/container || exit 1

export TZ="${TZ:-UTC}"

INTERNAL_IP=$(ip route get 1 2>/dev/null | awk '{print $(NF-2); exit}')
export INTERNAL_IP

if [ -z "${STARTUP:-}" ]; then
    echo "STARTUP não definido: esta imagem deve ser iniciada pelo Wings." >&2
    exit 1
fi

# {{VAR}} -> ${VAR}, depois expande com o ambiente do servidor.
PARSED=$(echo "${STARTUP}" | sed -e 's/{{/${/g' -e 's/}}/}/g')
PARSED=$(eval echo "\"${PARSED}\"")

printf '\033[1m\033[33mcontainer@pterodactyl~ \033[0m%s\n' "${PARSED}"

# exec: o mvdsv precisa ser o processo que recebe o stdin (comando "quit") e os
# sinais enviados pelo Wings.
# shellcheck disable=SC2086
exec env ${PARSED}
