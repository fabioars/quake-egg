# quake-egg

Egg do [Pterodactyl v2](https://docs.pterodactyl.io/v2) para rodar um servidor
QuakeWorld (MVDSV + KTX) a partir do pacote
[nquakesv](https://github.com/marcusgadbem/nquakesv), com um ambiente local
completo em Docker (Panel + Wings) e um Cloudflare Tunnel opcional.

```
egg/egg-nquakesv.json   o egg (formato PTDL_v2), importável em qualquer Panel
image/                  imagem Docker de runtime do servidor (yolk)
compose.yaml            Panel v2 + MariaDB + Redis + Wings (+ cloudflared)
scripts/setup.sh        sobe tudo e deixa um servidor de Quake rodando
scripts/tunnel.sh       Cloudflare Tunnel (público por padrão, ou rede privada)
scripts/bootstrap.php   tarefas do setup que rodam dentro do Panel
```

## Subir o ambiente local

Requisitos: Docker (Desktop no macOS/Windows ou Engine no Linux).

```sh
./scripts/setup.sh
```

O script gera o `.env` (senhas aleatórias), constrói a imagem, roda as
migrations, cria o admin, a location, o node, as alocações `27500-27510`,
importa o egg, configura o Wings e cria um servidor de exemplo. Pode ser rodado
de novo a qualquer momento: só cria o que falta e reimporta o egg.

| O quê  | Onde |
| ------ | ---- |
| Panel  | http://localhost (usuário `admin`, senha em `ADMIN_PASSWORD` no `.env`) |
| Jogo   | `connect localhost:27500` (ou o IP da máquina na LAN) |
| Wings  | `localhost:8443` (API/websocket), `localhost:2022` (SFTP) |

Parar: `docker compose stop`. Apagar tudo, inclusive os dados:
`docker compose --profile tunnel down -v` (os containers dos servidores de jogo
são do Wings: apague os servidores pelo Panel antes, ou remova-os com
`docker rm -f`).

### Decisões do setup

- **`localhost` para tudo.** O Wings divide o network namespace com o Panel,
  então o navegador, o Panel e o Wings enxergam os mesmos `localhost:80` e
  `localhost:8443`, sem `/etc/hosts` nem domínio. O Wings usa a 8443 porque a
  8080 já é usada dentro do container do Panel.
- **Dados do Wings num volume montado no próprio caminho real**
  (`/var/lib/docker/volumes/quake-egg_wings_data/_data`). O Wings pede ao Docker
  para montar as pastas dos servidores, então o caminho precisa ser idêntico no
  container do Wings e no host do Docker; assim funciona igual em Linux e no
  Docker Desktop.
- **Rede dos servidores em `10.250.27.0/24`** (em vez da `172.18.0.0/16`
  padrão), para ser roteável pelo túnel sem colidir com a rede de quem conecta.

## O egg

- **Imagem:** `~quake-egg/nquakesv:latest`. O `~` diz ao Wings que a imagem é
  local e não deve ser baixada. Para usar em outro node, publique a imagem
  (`docker build -t ghcr.io/<você>/nquakesv image && docker push ...`) e troque
  o valor no egg.
- **Instalação:** clona o repositório nquakesv para a pasta do servidor, remove
  os scripts `start_*.sh`/`run/` (que assumem `/home/ubuntu/nquakesv`) e os
  valores fixos do servidor original (IP público, hostname, senhas de rcon).
- **Startup:** `./mvdsv -port {{SERVER_PORT}} -game ktx +exec port1.cfg +exec pterodactyl.cfg`.
  O servidor é considerado no ar ao imprimir `Opening server TCP port`; o
  comando de parada é `quit`.
- **Variáveis:** nome do servidor, modo padrão (`1on1`…`ffa`, `ctf`), mapa
  padrão, senha de rcon, senha do QTV, contato do admin e master servers. Elas
  são escritas em `ktx/pterodactyl.cfg` a cada start pelo parser de arquivos do
  Wings; o resto da configuração (`ktx/*.cfg`) é editável pelo gerenciador de
  arquivos.
- A porta alocada serve o jogo em **UDP** e o stream do QTV em **TCP**.

Limitações conhecidas:

- Os binários do nquakesv são x86-64 (MVDSV 0.31-dev, de 2013). Em nodes arm64
  (Apple Silicon) o container roda emulado; para um servidor de Quake isso é
  imperceptível.
- **Team Fortress não está no egg.** O mod `fortress` do repositório não inicia
  com este binário (`SV_Error: PR_ExecuteProgram: NULL function`) e não traz
  mapas de TF, então o instalador o remove.
- O `qwfwd` (proxy) vem junto nos arquivos, mas o egg não o inicia.
- Por padrão o servidor **não** se anuncia em master servers públicos (o
  original anunciava). Preencha a variável "Master servers" para listar.
- O repositório inclui `id1/pak1.pak`, que são os dados do Quake registrado.
  Use apenas se você tem licença do jogo.
- O Wings não confere o código de saída do script de instalação: se algo
  falhar, o servidor aparece como instalado. O log fica em
  `logs/install/<uuid>.log` dentro do volume `quake-egg_wings_data`.

Depois de editar `egg/egg-nquakesv.json`, rode `./scripts/setup.sh` de novo
para atualizar o egg no Panel. Servidores existentes mantêm o comando de
startup e a imagem; para aplicar um script de instalação novo, reinstale o
servidor.

## Cloudflare Tunnel

```sh
./scripts/tunnel.sh up            # modo público (padrão)
./scripts/tunnel.sh up private    # só a rede privada (jogo via WARP)
./scripts/tunnel.sh up both       # os dois no mesmo túnel
./scripts/tunnel.sh down          # para o túnel e volta tudo para localhost
./scripts/tunnel.sh destroy       # down + apaga rota privada e túnel da conta
```

Pré-requisito, uma vez: `cloudflared tunnel login` (escolha o domínio onde os
hostnames serão criados). O script cria o túnel `quake-egg`, gera
`.cloudflared/` (config + credenciais, fora do git) e sobe o container
`cloudflared`.

| Modo | O que expõe | Quem acessa |
| ---- | ----------- | ----------- |
| `public` | Panel e Wings em `https://` (console, arquivos, start/stop) | qualquer pessoa com o link e um login do Panel |
| `private` | a sub-rede dos servidores, incluindo o jogo em UDP | quem estiver com o WARP logado na sua organização Zero Trust |

**O jogo não passa pelo modo público.** QuakeWorld é UDP, e hostnames públicos
de um Cloudflare Tunnel só carregam HTTP e TCP. Para alguém jogar de fora, use
`private` ou `both`. Na mesma rede local não precisa de túnel:
`connect <ip-da-máquina>:27500`.

### Modo público (padrão)

Defina no `.env` dois hostnames de um domínio da sua conta Cloudflare (ou deixe
vazio e o script pergunta):

```
TUNNEL_PANEL_HOSTNAME=quake.seudominio.com
TUNNEL_WINGS_HOSTNAME=quake-wings.seudominio.com
```

`./scripts/tunnel.sh up` então:

1. cria os dois CNAMEs apontando para o túnel (sem sobrescrever registros que
   já existam);
2. roteia `TUNNEL_PANEL_HOSTNAME` → Panel e `TUNNEL_WINGS_HOSTNAME` → Wings;
3. muda o `APP_URL` para `https://<panel>` e o node para
   `https://<wings>:443` atrás de proxy, e reinicia Panel e Wings.

Enquanto o modo público estiver ativo, use a URL pública também na sua máquina
(o Panel passa a gerar links e cookies para o domínio). O Wings continua
falando com o Panel por `localhost`, sem sair pela internet.

Para dar acesso ao seu amigo, crie um usuário para ele em Admin → Users e
adicione-o como subuser do servidor (ou como dono). A tela de login fica
aberta na internet: use senhas fortes, ou coloque uma política do Cloudflare
Access na frente do hostname do Panel.

### Modo privado (jogo em UDP)

O túnel anuncia a sub-rede dos servidores (`10.250.27.0/24`) e seu amigo a
alcança com o cliente **WARP** logado na sua organização Zero Trust (plano
gratuito, até 50 usuários).

```
amigo (WARP) ──► Cloudflare ──► cloudflared (container) ──► 10.250.27.1:27500/udp ──► servidor
```

1. `./scripts/tunnel.sh up private` (ou `both`).
2. No painel Zero Trust (<https://one.dash.cloudflare.com>):
   - **Settings → WARP Client → Device enrollment permissions:** uma regra
     liberando o e-mail do seu amigo.
   - **Settings → Network → Firewall → Proxy:** ligado, com **UDP** marcado.
   - **Settings → WARP Client → Device settings → perfil → Split Tunnels:** no
     modo *Exclude* (padrão), remova a entrada `10.0.0.0/8`. Se você usa outras
     redes `10.x` localmente, adicione de volta as faixas que não incluem
     `10.250.27.0/24`.
3. Seu amigo instala o [WARP](https://one.one.one.one), entra em
   *Preferences → Account → Login with Cloudflare Zero Trust* com o nome da sua
   organização, conecta e, no jogo: `connect 10.250.27.1:27500`.

### Jogo público, sem WARP (playit.gg)

O Cloudflare Tunnel não expõe UDP publicamente (isso é o Spectrum, de plano
Enterprise). Para o jogo ter um endereço público que qualquer pessoa conecta
direto, o compose traz um agente do [playit.gg](https://playit.gg), um serviço
gratuito de túnel para servidores de jogo com suporte a UDP:

1. Crie uma conta e um agente Docker em
   <https://playit.gg/account/agents/new-docker>; copie a *secret key* para
   `PLAYIT_SECRET_KEY` no `.env`.
2. `docker compose --profile playit up -d playit`
3. No painel do playit, crie um túnel **UDP** (tipo "Custom UDP", 1 porta) para
   esse agente, com endereço local `10.250.27.1` e porta local `27500`.
4. O playit mostra o endereço público (algo como `nome.gl.at.ply.gg:12345`).
   No jogo: `connect nome.gl.at.ply.gg:12345`.

A porta pública é escolhida pelo playit e não é a 27500. Todos os jogadores
chegam ao servidor com o IP do agente, então ban por IP não distingue um do
outro. A alternativa sem terceiros é abrir a porta UDP 27500 no roteador, o que
só funciona se a sua conexão tiver IP público (sem CGNAT).

### O que foi testado

Localmente, sem tocar na Cloudflare: a reconfiguração do modo público (node
`https://<wings>:443`, CORS do Wings aceitando a URL pública, Panel respondendo
atrás de proxy) e o caminho do modo privado (um container na rede
`pterodactyl_nw` recebe a resposta UDP do servidor em `10.250.27.1:27500`). O
trecho pela Cloudflare (DNS, túnel, WARP) depende da sua conta e não foi
testado.
