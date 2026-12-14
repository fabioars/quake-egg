# Imagem de runtime (yolk) do egg nQuakesv para o Pterodactyl.
#
# Os binários do nquakesv (mvdsv, qwprogs.so, qwfwd) são x86-64, então a imagem
# é sempre linux/amd64. Em hosts arm64 (Apple Silicon) ela roda emulada.
FROM --platform=linux/amd64 debian:bookworm-slim

LABEL org.opencontainers.image.title="nquakesv yolk" \
      org.opencontainers.image.description="Runtime do egg nQuakesv (MVDSV + KTX) para Pterodactyl"

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl iproute2 tzdata tini \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -m -d /home/container -s /bin/bash container

# O Wings roda o container com o UID do usuário pterodactyl do node, não com
# este usuário; ele existe só para a imagem funcionar fora do Pterodactyl.
USER container
ENV USER=container HOME=/home/container
WORKDIR /home/container

COPY --chmod=755 entrypoint.sh /entrypoint.sh

ENTRYPOINT ["/usr/bin/tini", "-g", "--"]
CMD ["/bin/bash", "/entrypoint.sh"]
