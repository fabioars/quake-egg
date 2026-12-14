<?php

// Tarefas de bootstrap do ambiente local que o Panel não expõe via artisan.
// Roda dentro do container do Panel (montado em /bootstrap.php), chamado pelo
// scripts/setup.sh. Todas as tarefas são idempotentes.

declare(strict_types=1);

use Illuminate\Contracts\Console\Kernel;
use Pterodactyl\Actions\Allocations\CreateAllocations;
use Pterodactyl\Actions\Eggs\Sharing\ImportEgg;
use Pterodactyl\Actions\Servers\CreateServer;
use Pterodactyl\Data\EggImportData;
use Pterodactyl\Models\Egg;
use Pterodactyl\Models\EggVariable;
use Pterodactyl\Models\Location;
use Pterodactyl\Models\Node;
use Pterodactyl\Models\Server;
use Pterodactyl\Models\User;
use Symfony\Component\Yaml\Yaml;

require '/app/vendor/autoload.php';
$app = require '/app/bootstrap/app.php';
$app->make(Kernel::class)->bootstrap();

$task = $argv[1] ?? '';
$args = array_slice($argv, 2);

switch ($task) {
    // Imprime o id (ou nada) para o setup.sh decidir o que ainda falta criar.
    case 'user-id':
        echo User::query()->where('username', $args[0])->value('id');
        break;

    case 'location-id':
        echo Location::query()->where('short', $args[0])->value('id');
        break;

    case 'node-id':
        echo Node::query()->where('name', $args[0])->value('id');
        break;

    // node-sync <node id> <fqdn> <http|https> <atrás de proxy 0|1> <porta pública do daemon>
    // Como o navegador e o Panel chegam ao Wings: localhost direto, ou o
    // hostname do túnel (https na 443, terminado pela Cloudflare).
    case 'node-sync':
        $node = Node::query()->findOrFail((int) $args[0]);
        $node->forceFill([
            'fqdn' => $args[1],
            'scheme' => $args[2],
            'behind_proxy' => $args[3] === '1',
            'daemonListen' => (int) $args[4],
        ])->save();
        echo "Node {$node->name}: {$node->scheme}://{$node->fqdn}:{$node->daemonListen}\n";
        break;

    // allocations <node id> <ip> <portas> <alias>
    case 'allocations':
        $node = Node::query()->findOrFail((int) $args[0]);
        app(CreateAllocations::class)->create($node, [
            'allocation_ip' => $args[1],
            'allocation_ports' => [$args[2]],
            'allocation_alias' => $args[3] ?? null,
        ]);
        echo $node->allocations()->count()." alocações no node {$node->name}\n";
        break;

    // egg <arquivo json>: importa, ou atualiza o egg de mesmo nome e autor.
    case 'egg':
        $parsed = EggImportData::fromJson(file_get_contents($args[0]));
        $egg = Egg::query()->where('name', $parsed->name)->where('author', $parsed->author)->first();

        if ($egg === null) {
            $egg = app(ImportEgg::class)->importParsed($parsed);
            echo "Egg importado: {$egg->name} (id {$egg->id})\n";
            break;
        }

        DB::transaction(function () use ($egg, $parsed): void {
            $egg->forceFill($parsed->attributes())->save();

            $keep = [];
            foreach ($parsed->variables as $variable) {
                $attributes = $variable->attributesForEgg($egg->id);
                $keep[] = $attributes['env_variable'];
                $existing = EggVariable::query()
                    ->where('egg_id', $egg->id)
                    ->where('env_variable', $attributes['env_variable'])
                    ->first();
                ($existing ?? new EggVariable)->forceFill($attributes)->save();
            }
            EggVariable::query()->where('egg_id', $egg->id)->whereNotIn('env_variable', $keep)->delete();
        });
        echo "Egg atualizado: {$egg->name} (id {$egg->id})\n";
        break;

    // server <node id> <usuário dono> <nome>: cria um servidor com o egg, na
    // primeira alocação livre, se o node ainda não tiver nenhum.
    case 'server':
        $node = Node::query()->findOrFail((int) $args[0]);
        if (Server::query()->where('node_id', $node->id)->exists()) {
            echo "O node já tem servidor; nada a criar.\n";
            break;
        }

        $egg = Egg::query()->where('name', 'nQuakesv (QuakeWorld)')->firstOrFail();
        $allocation = $node->allocations()->whereNull('server_id')->orderBy('port')->firstOrFail();
        $server = app(CreateServer::class)->create([
            'name' => $args[2],
            'description' => 'Servidor QuakeWorld (MVDSV + KTX)',
            'owner_id' => User::query()->where('username', $args[1])->valueOrFail('id'),
            'egg_id' => $egg->id,
            'image' => array_values($egg->docker_images)[0],
            'startup' => $egg->startup,
            'environment' => [
                ...$egg->variables()->pluck('default_value', 'env_variable')->all(),
                'SERVER_HOSTNAME' => $args[2],
            ],
            'memory' => 256,
            'swap' => 0,
            'disk' => 2048,
            'io' => 500,
            'cpu' => 0,
            'database_limit' => 0,
            'allocation_limit' => 0,
            'backup_limit' => 0,
            'allocation_id' => $allocation->id,
            'start_on_completion' => true,
        ]);
        echo "Servidor criado: {$server->name} em {$allocation->ip}:{$allocation->port} (uuid {$server->uuid})\n";
        break;

    // wings-config <node id> <diretório raiz do wings> <subnet> <gateway> <porta local>
    case 'wings-config':
        $node = Node::query()->findOrFail((int) $args[0]);
        [$root, $subnet, $gateway, $port] = [$args[1], $args[2], $args[3], (int) $args[4]];

        $config = $node->getConfiguration();
        // O Wings sempre escuta em HTTP na porta local, mesmo quando o node é
        // público (aí quem termina o TLS na 443 é a Cloudflare).
        $config['api']['port'] = $port;
        $config['api']['ssl'] = ['enabled' => false];
        // Wings e Panel dividem o network namespace: a conversa entre eles não
        // precisa sair pela internet. O navegador, porém, abre o console a
        // partir da URL pública do Panel, que precisa ser uma origem aceita.
        $config['remote'] = 'http://localhost';
        $config['allowed_origins'] = array_values(array_unique(['http://localhost', $node->getConfiguration()['remote']]));
        // Tudo que o Wings monta nos containers dos servidores precisa estar em
        // um caminho que o daemon do Docker enxergue: fica dentro do volume.
        $config['system'] = array_merge($config['system'], [
            'root_directory' => $root,
            'log_directory' => "$root/logs",
            'data' => "$root/volumes",
            'archive_directory' => "$root/archives",
            'backup_directory' => "$root/backups",
            'tmp_directory' => "$root/tmp",
            'username' => 'pterodactyl',
            'user' => ['uid' => 988, 'gid' => 988],
            'passwd' => ['enabled' => false, 'directory' => "$root/etc"],
            'machine_id' => ['enabled' => true, 'directory' => "$root/machine-id"],
        ]);
        $config['docker'] = [
            'network' => [
                'interface' => $gateway,
                'name' => 'pterodactyl_nw',
                'network_mode' => 'pterodactyl_nw',
                'interfaces' => [
                    'v4' => ['subnet' => $subnet, 'gateway' => $gateway],
                ],
            ],
        ];
        // O Panel reescreveria o arquivo sem os caminhos acima ao editar o node.
        $config['ignore_panel_config_updates'] = true;

        echo Yaml::dump($config, 6, 2, Yaml::DUMP_EMPTY_ARRAY_AS_SEQUENCE);
        break;

    default:
        fwrite(STDERR, "tarefa desconhecida: {$task}\n");
        exit(1);
}
