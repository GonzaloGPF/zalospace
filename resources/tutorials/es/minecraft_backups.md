---
title: 'Un panel para tu servidor de Minecraft con Laravel (2): copias y actualizaciones'
description: Cómo hacer copias de un mundo de Minecraft Bedrock sin parar el servidor, y actualizarlo a la última versión sin perder nada, con operaciones en la cola de Laravel que se siguen desde el panel.
---

# Un panel para tu servidor de Minecraft con Laravel (2): copias y actualizaciones

## Introducción {#intro}

En la [primera parte](/tutorials/es/minecraft_panel) montamos el servidor de Minecraft Bedrock con systemd y un panel en Laravel que lee su log y escribe en su consola. Con eso sabemos si está encendido, su versión y quién juega.

En esta parte vamos a hacer las dos tareas que más miedo dan en un servidor de Minecraft:

- **Copias del mundo** cada día, y cuando un administrador lo pida, **sin parar el servidor**.
- **Actualizar el servidor** a la última versión de minecraft.net, conservando los mundos y los ajustes, y **volviendo atrás** si algo falla.

Las dos tardan minutos, así que van en la cola de Laravel, una cada vez, y cada paso queda en un log que el panel muestra mientras ocurre.

```mermaid
flowchart LR
    button[Botón del panel<br/>o el scheduler] --> operation[ServerOperation<br/>pendiente]
    operation --> queue[Cola]
    queue --> job[RunServerOperation]
    job --> backup[BackupService]
    job --> upgrade[UpgradeService]
    backup -. cada paso .-> log[Log de la operación]
    upgrade -. cada paso .-> log
    log -. polling .-> page[Página del servidor]
```

El código completo está en [GitHub](https://github.com/GonzaloGPF/bedrock-panel), con un commit por paso y sus tests.

### El porqué de este tutorial

La forma habitual de hacer copias de un servidor de Minecraft es un script con `tar` en un cron. Funciona hasta que un día restauras una copia y el mundo está roto. El servidor escribe el mundo mientras se juega, y `tar` copia ficheros a medio escribir.

Bedrock tiene la solución, pero está poco documentada: tres comandos de consola que congelan el mundo el tiempo justo para copiarlo bien. Como en la primera parte, el servidor contesta en su log, y el panel tiene que leer esa respuesta.

Las actualizaciones tienen el problema contrario: hay que parar el servidor, pero el tiempo mínimo, y sin perder nada si la versión nueva no arranca.

## Requisitos {#requirements}

- El panel de la [primera parte](/tutorials/es/minecraft_panel), con el servicio de systemd, la consola y la regla de sudoers.
- Un [worker de la cola](https://laravel.com/docs/queues#running-the-queue-worker) y el [scheduler](https://laravel.com/docs/scheduling#running-the-scheduler) en el servidor, los dos como el usuario `minecraft`, igual que el panel. Te explico cómo [justo debajo](#worker).
- `tar` y `unzip` en el servidor.

### El worker y el scheduler {#worker}

Las copias y las actualizaciones tocan los ficheros del servidor y usan la regla de sudoers, así que el worker que las ejecuta tiene que ser `minecraft`. Un servicio de systemd lo mantiene siempre en marcha y lo vuelve a arrancar si se cae:

```ini title="/etc/systemd/system/bedrock-panel-worker.service"
[Unit]
Description=Queue worker of the Minecraft panel
After=network.target

[Service]
User=minecraft
WorkingDirectory=/home/minecraft/panel
ExecStart=/usr/bin/php artisan queue:work --sleep=3 --tries=1 --timeout=900
Restart=always

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now bedrock-panel-worker
```

Después de cada despliegue del panel, `php artisan queue:restart` hace que el worker termine lo que esté haciendo y vuelva a arrancar con el código nuevo.

El scheduler es una línea en el cron de `minecraft` (`sudo crontab -u minecraft -e`):

```text
* * * * * cd /home/minecraft/panel && php artisan schedule:run >> /dev/null 2>&1
```

> Con CloudPanel, el cron se añade en la sección **Cron Jobs** del sitio, y el worker con un servicio como el de arriba (o con Supervisor).

## Paso 1: operaciones en la cola, una cada vez {#operations}

Una copia y una actualización a la vez se pisarían: la actualización mueve la carpeta del servidor mientras la copia la está leyendo. Así que las dos son **operaciones**: un modelo con su tipo, su estado y su log.

```php title="database/migrations/..._create_server_operations_table.php"
Schema::create('server_operations', function (Blueprint $table) {
    $table->ulid('id')->primary();
    $table->string('type');
    $table->string('status')->default('pending');
    $table->string('target')->nullable();
    $table->json('log')->nullable();
    $table->timestamp('started_at')->nullable();
    $table->timestamp('finished_at')->nullable();
    $table->timestamps();
});
```

El tipo (`backup`, `upgrade`) y el estado (`pending`, `running`, `succeeded`, `failed`) son enums. El log es una lista de pasos, y cada paso se guarda en cuanto ocurre, para que el panel lo vea mientras la operación sigue:

```php title="app/Models/ServerOperation.php"
public function addLog(string $message): void
{
    $this->update(['log' => [...$this->log ?? [], ['at' => now()->toIso8601String(), 'message' => $message]]]);
}

#[Scope]
protected function unfinished(Builder $query): void
{
    $query->whereIn('status', [OperationStatuses::PENDING, OperationStatuses::RUNNING]);
}
```

Un servicio las pone en marcha, y no lo hace si hay otra sin terminar:

```php title="app/Services/ServerOperationService.php"
public function start(ServerOperationTypes $type, ?string $target = null): ?ServerOperation
{
    // Two admins that click at the same time get one operation, not two
    return Cache::lock('server-operations', 10)->block(5, function () use ($type, $target) {
        if (ServerOperation::query()->unfinished()->exists()) {
            return null;
        }

        $operation = ServerOperation::query()->create(['type' => $type, 'target' => $target]);
        RunServerOperation::dispatch($operation);

        return $operation;
    });
}
```

El [`Cache::lock()`](https://laravel.com/docs/cache#atomic-locks) cubre el caso de dos clics a la vez: sin él, las dos peticiones podrían comprobar que no hay ninguna operación antes de que cualquiera de ellas la cree.

El job ejecuta la operación y apunta en su log lo que haya fallado:

```php title="app/Jobs/RunServerOperation.php"
class RunServerOperation implements ShouldQueue
{
    use Queueable;

    public int $tries = 1;

    public int $timeout = 900;

    public function __construct(public ServerOperation $operation) {}

    public function handle(BackupService $backups, UpgradeService $upgrades): void
    {
        $operation = $this->operation;
        $operation->update(['status' => OperationStatuses::RUNNING, 'started_at' => now()]);

        try {
            match ($operation->type) {
                ServerOperationTypes::BACKUP => $backups->run($operation),
                ServerOperationTypes::UPGRADE => $upgrades->run($operation),
            };

            $operation->update(['status' => OperationStatuses::SUCCEEDED, 'finished_at' => now()]);
        } catch (Throwable $exception) {
            $operation->addLog('Error: '.$exception->getMessage());
            $operation->update(['status' => OperationStatuses::FAILED, 'finished_at' => now()]);
        }
    }
}
```

- **`$tries = 1`**: una actualización que ha fallado a medias hay que mirarla, no repetirla sola.
- **`$timeout = 900`**: comprimir un mundo grande o descargar el servidor puede tardar varios minutos.

Ojo con un detalle de la cola de Laravel: si un job tarda más que el `retry_after` de su conexión (90 segundos por defecto), la cola lo da por perdido y se lo da a otro worker mientras el primero sigue con él. Tiene que ser mayor que el `timeout`:

```php title="config/queue.php"
'database' => [
    // ...
    // Longer than the timeout of the operations of the server (RunServerOperation), or a backup that takes
    // minutes would be given to another worker while it runs
    'retry_after' => (int) env('DB_QUEUE_RETRY_AFTER', 960),
],
```

## Paso 2: copias sin parar el servidor {#backups}

Los mundos de Bedrock son una base de datos [LevelDB](https://github.com/google/leveldb): muchos ficheros que el servidor escribe continuamente mientras se juega. Copiarlos tal cual da un mundo roto. Bedrock tiene tres comandos para evitarlo:

| Comando | Lo que hace |
| :- | :- |
| `save hold` | Deja de escribir el mundo en el disco. El juego sigue normal |
| `save query` | Contesta, en el log, qué ficheros hay que copiar y cuántos bytes de cada uno |
| `save resume` | Vuelve a escribir el mundo |

La respuesta de `save query` no llega a la primera: el servidor tiene que terminar de guardar. Mientras tanto contesta que todavía no está, y cuando está listo escribe dos líneas así:

```text
[2026-12-09 04:00:01:001 INFO] Data saved. Files are now ready to be copied.
Bedrock level/db/000005.ldb:2183, Bedrock level/level.dat:2345, Bedrock level/db/CURRENT:16, ...
```

Y aquí está el detalle importante: **cada fichero se copia cortado a esa longitud**. LevelDB añade datos al final de sus ficheros. Lo que haya después de esos bytes se escribió después del guardado, y copiarlo mezclaría dos momentos distintos del mundo.

### Preguntar y leer la respuesta en el log

Para leer la respuesta, se anota el tamaño del log antes de preguntar y se lee lo que haya escrito después:

```php title="app/Services/Minecraft/BackupService.php"
private function savedFiles(): array
{
    $log = config()->string('minecraft.log_path');

    for ($attempt = 0; $attempt < self::SAVE_QUERY_ATTEMPTS; $attempt++) {
        clearstatcache(true, $log);
        $offset = File::exists($log) ? File::size($log) : 0;

        $this->server->command('save query');
        Sleep::for(1)->second();

        $answer = (string) @file_get_contents($log, offset: $offset);

        if (preg_match('/Files are now ready to be copied\.[^\n]*\n(?:\[[^]]*]\s*)?([^\n]+)/', $answer, $matches)) {
            return collect(explode(',', $matches[1]))
                ->map(fn (string $entry) => trim($entry))
                ->filter(fn (string $entry) => preg_match('/^.+:\d+$/', $entry) === 1)
                ->mapWithKeys(fn (string $entry) => [Str::beforeLast($entry, ':') => (int) Str::afterLast($entry, ':')])
                ->all();
        }
    }

    throw new RuntimeException('The server did not get the save ready to be copied');
}
```

El resultado es un array con la ruta de cada fichero y su longitud: `['Bedrock level/db/000005.ldb' => 2183, ...]`. Se usa `Str::beforeLast()` porque el nombre del mundo puede tener `:`.

`Sleep::for()` en lugar de `sleep()` es para los tests: con `Sleep::fake()` no esperan de verdad.

### Copiar cortado, y reanudar siempre

```php title="app/Services/Minecraft/BackupService.php"
private function copyWhilePlayed(ServerOperation $operation, string $folder, string $copy): string
{
    $worlds = config()->string('minecraft.server_path').'/worlds';

    $operation->addLog('Holding the saves of the server');
    $this->server->command('save hold');

    try {
        $files = $this->savedFiles();
        $operation->addLog('Copying the '.count($files).' files of the save');

        foreach ($files as $path => $length) {
            if (! str_starts_with($path, "$folder/") || str_contains($path, '..')) {
                throw new RuntimeException("The server asked to copy a file of another world: $path");
            }

            $this->copyCut("$worlds/$path", "$copy/$path", $length);
        }
    } finally {
        $this->server->command('save resume');
        $operation->addLog('Resuming the saves of the server');
    }

    return $copy;
}

private function copyCut(string $from, string $to, int $length): void
{
    File::ensureDirectoryExists(dirname($to));
    $input = fopen($from, 'rb');
    $output = fopen($to, 'wb');

    stream_copy_to_stream($input, $output, $length);
    fclose($input);
    fclose($output);
}
```

- **El `finally`** es lo más importante de todo el servicio. Si algo falla mientras el guardado está parado y no se reanuda, el servidor sigue funcionando pero no guarda nada: todo lo que se juegue a partir de ahí se pierde en el siguiente reinicio.
- **Las rutas se comprueban** aunque vengan del servidor. El log es un fichero, y cualquiera que pueda escribir en él podría colar una ruta como `../../.env`.
- **`stream_copy_to_stream()` con longitud** copia exactamente esos bytes, sin cargar el fichero en memoria.

### Comprimir y guardar las últimas

Con la copia hecha, el resto es `tar`:

```php title="app/Services/Minecraft/BackupService.php"
public function run(ServerOperation $operation): void
{
    $worlds = config()->string('minecraft.server_path').'/worlds';
    $folder = $this->currentWorld();

    if (! $folder || ! File::isDirectory("$worlds/$folder")) {
        throw new RuntimeException('There is no world to back up');
    }

    $backups = config()->string('minecraft.backups_path');
    $name = (Str::slug($folder) ?: 'world').'-'.now()->format('Y-m-d_His').'.tar.gz';
    $copy = storage_path('app/private/backup-'.Str::random(8));
    // Compressed aside, so an unfinished backup is never one of the backups
    $partial = "$backups/.$name.partial";

    File::ensureDirectoryExists($backups);

    try {
        $source = $this->server->status()['online'] ? $this->copyWhilePlayed($operation, $folder, $copy) : $worlds;

        $operation->addLog("Compressing $folder into $name");
        $result = Process::timeout(600)->run(['tar', '-czf', $partial, '-C', $source, $folder]);

        if ($result->failed() || ! File::move($partial, "$backups/$name")) {
            throw new RuntimeException('The world could not be compressed: '.trim($result->errorOutput()));
        }

        $this->deleteOldBackups($operation);
    } finally {
        File::deleteDirectory($copy);
        File::delete($partial);
    }
}
```

- **El mundo que se juega** es el de `level-name` en `server.properties`.
- **Con el servidor parado**, nada escribe el mundo: se comprime directamente, sin `save hold`.
- **Se comprime a un fichero aparte** (`.nombre.partial`) y se renombra al terminar. Una copia a medias nunca aparece en la lista, y renombrar en el mismo disco es instantáneo.
- **`-C $source $folder`**: dentro del `.tar.gz` el mundo está en su carpeta, sin la ruta completa del servidor. Al restaurar, se descomprime en `worlds/` y listo.
- `deleteOldBackups()` borra las que pasan de `minecraft.backups_kept`, 7 por defecto.

### Cada día, y cuando se pida

Un comando pone la copia en la cola, y el scheduler lo lanza cada día:

```php title="app/Console/Commands/BackupWorldCommand.php"
#[Signature('minecraft:backup')]
#[Description('Backs up the world the server plays, in the queue')]
class BackupWorldCommand extends Command
{
    public function handle(ServerOperationService $operations): int
    {
        if (! $operations->start(ServerOperationTypes::BACKUP)) {
            $this->warn('Another operation has not finished: the backup waits for the next time');

            return self::FAILURE;
        }

        $this->info('The backup is in the queue');

        return self::SUCCESS;
    }
}
```

```php title="routes/console.php"
Schedule::command('minecraft:backup')->dailyAt(config()->string('minecraft.backup_time'));
```

Y un botón del panel hace lo mismo:

```php title="app/Http/Controllers/ServerBackupController.php"
public function store(ServerOperationService $operations): RedirectResponse
{
    if ($operations->start(ServerOperationTypes::BACKUP)) {
        $this->flashMessage(tl('backup_started'));
    } else {
        $this->flashMessage(tl('operation_in_progress'), MessageTypes::WARNING);
    }

    return back();
}
```

## Paso 3: actualizar a la última versión {#upgrades}

### La última versión, de minecraft.net

La página de descargas de minecraft.net pide los enlaces a un endpoint que devuelve JSON. Usándolo, no hay que leer la página ni copiar el enlace a mano:

```php title="app/Services/Minecraft/ReleaseService.php"
private function fetchLatest(): ?array
{
    try {
        $links = Http::acceptJson()->timeout(10)->get(config()->string('minecraft.releases_url'))->throw()->json('result.links');
    } catch (Throwable $exception) { // Whatever goes wrong, the latest release is just not known
        Log::warning('The latest Bedrock release could not be read', ['exception' => $exception->getMessage()]);

        return null;
    }

    $url = collect(is_array($links) ? $links : [])->firstWhere('downloadType', 'serverBedrockLinux')['downloadUrl'] ?? null;
    $version = is_string($url) ? $this->versionOf($url) : null;

    return $version ? ['version' => $version, 'url' => (string) $url] : null;
}
```

```php title="config/minecraft.php"
'releases_url' => env('MINECRAFT_RELEASES_URL', 'https://net-secondary.web.minecraft-services.net/api/v1.0/download/links'),
```

Es un endpoint sin documentar y puede cambiar. Por eso cualquier fallo da `null` en lugar de romper la página, y la URL está en la configuración. El resultado se guarda una hora en la caché.

La versión sale del nombre del fichero (`bedrock-server-1.26.66.1.zip`). Para saber si es más nueva que la instalada hay un detalle: según la versión, el servidor dice en su log tres partes (`1.26.52`) o cuatro (`1.26.52.3`). Se comparan solo las partes que tienen las dos:

```php title="app/Services/Minecraft/ReleaseService.php"
public function isNewer(string $version, string $installed): bool
{
    $parts = count(explode('.', $installed));

    return version_compare(implode('.', array_slice(explode('.', $version), 0, $parts)), $installed, '>');
}
```

### Descargar y comprobar, antes de parar nada

La actualización hace todo lo que puede **antes** de parar el servidor:

```php title="app/Services/Minecraft/UpgradeService.php"
private function download(ServerOperation $operation, string $zip): void
{
    $url = (string) $operation->target;

    if (parse_url($url, PHP_URL_HOST) !== 'www.minecraft.net') {
        throw new RuntimeException("The release is not from minecraft.net: $url");
    }

    $operation->addLog('Downloading '.basename($url));
    File::ensureDirectoryExists(dirname($zip));
    Http::withUserAgent(self::USER_AGENT)->timeout(600)->sink($zip)->get($url)->throw();

    $operation->addLog('Checking the download');
    $this->execute(['unzip', '-tq', $zip]);

    if (! str_contains($this->execute(['unzip', '-Z1', $zip]), 'bedrock_server')) {
        throw new RuntimeException('The download has no bedrock_server in it');
    }
}
```

- **Solo de minecraft.net.** La URL viene de un endpoint externo y se guarda en la base de datos. Comprobar el dominio evita instalar un servidor que venga de cualquier otro sitio.
- **El User-Agent de un navegador.** minecraft.net rechaza las descargas que no lo parecen.
- **`sink()`** escribe la descarga directamente en el disco, sin pasar por la memoria de PHP.
- **`unzip -tq`** comprueba que el zip está entero, y **`unzip -Z1`** lista su contenido sin descomprimirlo. Si la descarga está mal, el servidor ni se ha enterado.

### Cambiar la instalación, y volver atrás si falla

```php title="app/Services/Minecraft/UpgradeService.php"
public function run(ServerOperation $operation): void
{
    $serverPath = config()->string('minecraft.server_path');
    $previous = "$serverPath.bak";
    $zip = storage_path('app/private/'.basename((string) $operation->target));
    $stopped = false;
    $swapped = false;

    try {
        $this->download($operation, $zip);

        $operation->addLog('Stopping the server');
        $this->server->stop();
        $stopped = true;

        $operation->addLog('Keeping the current installation in '.basename($previous));
        File::deleteDirectory($previous);
        $this->move($serverPath, $previous);
        $swapped = true;

        $operation->addLog('Unzipping the new version');
        $this->execute(['unzip', '-q', $zip, '-d', $serverPath]);
        $this->keepPlayerFiles($operation, $previous, $serverPath);

        $operation->addLog('Starting the server');
        $since = now()->startOfSecond();
        $this->server->start();
        $this->waitUntilStarted($operation, $since);
    } catch (Throwable $exception) {
        $this->recover($operation, $serverPath, $previous, $stopped, $swapped);

        throw $exception;
    } finally {
        File::delete($zip);
    }
}
```

- **La instalación actual no se borra: se mueve** a `bedrock-server.bak`. Mover una carpeta en el mismo disco es instantáneo, y deja la versión anterior lista para volver a ella.
- **La versión nueva se descomprime limpia**, y se le pasan los ficheros de los jugadores: `server.properties`, `allowlist.json`, `permissions.json` y la carpeta `worlds`. Descomprimir encima de la instalación vieja dejaría ficheros que la versión nueva ya no usa.
- **`$stopped` y `$swapped`** dicen hasta dónde llegó. `recover()` deshace solo lo que se hizo: si falló la descarga, no hay nada que deshacer. Si falló al descomprimir, vuelve a poner la instalación anterior y la arranca.

```php title="app/Services/Minecraft/UpgradeService.php"
private function recover(ServerOperation $operation, string $serverPath, string $previous, bool $stopped, bool $swapped): void
{
    try {
        if ($swapped) {
            $operation->addLog('Putting the previous installation back');
            $this->server->stop();
            File::deleteDirectory($serverPath);
            $this->move($previous, $serverPath);
        }

        if ($stopped) {
            $operation->addLog('Starting the server again');
            $this->server->start();
        }
    } catch (Throwable $exception) {
        $operation->addLog('The server could not be recovered: '.$exception->getMessage());
    }
}
```

### Esperar a que arranque

Que `systemctl start` termine bien no significa que el servidor funcione: solo que el proceso ha arrancado. Puede caerse a los dos segundos, o no terminar de cargar el mundo. Así que la actualización espera a que el log diga `Server started.`:

```php title="app/Services/Minecraft/UpgradeService.php"
private function waitUntilStarted(ServerOperation $operation, Carbon $since): void
{
    $operation->addLog('Waiting for the server to start');

    for ($waited = 0; $waited < config()->integer('minecraft.start_wait'); $waited += self::WAIT_STEP_SECONDS) {
        $status = $this->server->status();

        if ($status['online'] && $status['startedAt'] && Carbon::parse($status['startedAt'])->gte($since)) {
            $operation->addLog("The server has started, with the version {$status['version']}");

            return;
        }

        Sleep::for(self::WAIT_STEP_SECONDS)->seconds();
    }

    throw new RuntimeException('The server did not start');
}
```

La condición `startedAt >= $since` es importante. El panel recuerda el arranque anterior (lo vimos en la [primera parte](/tutorials/es/minecraft_panel#log)), y sin ella daríamos por bueno un arranque de hace tres días. Si no arranca en `start_wait` segundos (2 minutos por defecto), la excepción lleva a `recover()` y se vuelve a la versión anterior.

## Paso 4: la página {#page}

La página del servidor de la primera parte suma tres props diferidas: las copias, la última versión y la última operación con su log.

```php title="app/Http/Controllers/ServerController.php"
public function show(MinecraftServerInterface $server, BackupService $backups, ReleaseService $releases, ServerOperationService $operations): Response
{
    return Inertia::render('Server/ServerPage', [
        'status' => Inertia::defer(fn () => $server->status()),
        'backups' => Inertia::defer(fn () => $backups->backups()),
        'upgrade' => Inertia::defer(fn () => $this->upgrade($server, $releases)),
        'operation' => Inertia::defer(fn () => $operations->latest()),
    ]);
}
```

El polling ya existía: solo hay que pedirle también lo nuevo. Así, el log de la operación aparece paso a paso mientras ocurre:

```vue title="resources/js/Pages/Server/ServerPage.vue"
<script setup lang="ts">
const props = defineProps<Props>()

// Another operation is on the way: the buttons wait
const busy = computed(
  () => props.operation?.status === 'pending' || props.operation?.status === 'running'
)

usePoll(10_000, {
  only: ['status', 'backups', 'operation', 'upgrade'],
  onHttpException: () => false,
})
</script>
<template>
  <div class="grid grid-cols-1 gap-6 pb-6 lg:grid-cols-2">
    <ServerStatusCard :status="status" />
    <ServerMessageCard />
    <ServerBackupsCard :backups="backups" :busy="busy" />
    <ServerUpgradeCard :upgrade="upgrade" :installed="status?.version" :busy="busy" />
    <ServerOperationCard v-if="operation" :operation="operation" />
  </div>
</template>
```

`busy` desactiva los botones mientras hay una operación en marcha. El servidor lo comprueba igualmente, pero así nadie pulsa un botón que no va a hacer nada.

La actualización pide confirmación antes, con el `useConfirm` de la plantilla, porque desconecta a los jugadores:

```vue title="resources/js/Components/Server/ServerUpgradeCard.vue"
<script setup lang="ts">
async function upgradeServer() {
  const confirmed = await showConfirm(
    Translator.tl('upgrade_confirm', { version: props.upgrade?.latest ?? '' }),
    { okText: Translator.tl('upgrade') }
  )

  if (!confirmed) return

  router.post(route('server-upgrades.store'), {}, { preserveScroll: true })
}
</script>
```

## Paso 5: los tests {#tests}

La copia en caliente se prueba con el servidor falso de la primera parte. Su `console` responde a `save query` escribiendo en el log, como haría Bedrock: la primera vez todavía no está listo, y la segunda da los ficheros. `Process::fake()` simula `tar` y guarda lo que habría comprimido:

```php title="tests/Feature/Server/BackupTest.php"
it('backs up the world the server plays, holding its saves and cutting each file to the length the server says', function () {
    // The console answers save query in the log, as Bedrock does: the first time the save is not ready yet
    $queries = 0;
    $this->server->console = function (string $command) use (&$queries) {
        if ($command === 'save query') {
            File::append(config('minecraft.log_path'), ++$queries === 1
                ? "[2026-12-09 04:00:00:001 INFO] A previous save has not been completed.\n"
                : "[2026-12-09 04:00:01:001 INFO] Data saved. Files are now ready to be copied.\nBedrock level/db/000005.ldb:5, Bedrock level/level.dat:9\n");
        }
    };

    $operation = runBackup();

    expect($operation->status)->toBe(OperationStatuses::SUCCEEDED)
        ->and($this->server->commands)->toBe(['save hold', 'save query', 'save query', 'save resume'])
        ->and($this->compressed)->toBe(['db/000005.ldb' => 'saved', 'level.dat' => 'our world']);
});
```

El fichero `000005.ldb` contiene `saved, and written after`, y el servidor dice que se copien 5 bytes: en la copia solo está `saved`.

La actualización se prueba igual, con `Http::fake()` para la descarga y `Process::fake()` para `unzip`. Lo más valioso es el caso que falla:

```php title="tests/Feature/Server/UpgradeTest.php"
it('puts the previous installation back and starts it when the new one cannot be installed', function () {
    fakeUnzip(unpacks: false);

    $operation = runUpgrade();

    expect($operation->status)->toBe(OperationStatuses::FAILED)
        ->and($this->server->commands)->toBe(['stop', 'stop', 'start'])
        ->and(File::get("{$this->path}/bedrock_server"))->toBe('the old version')
        ->and(collect($operation->log)->pluck('message')->all())->toContain('Putting the previous installation back', 'Error: unzip failed: the disk is full');
});
```

Y también que una descarga que no es un servidor, o que no viene de minecraft.net, no llega a parar el servidor (`commands` vacío).

## Limitaciones {#limitations}

- **`server.properties` se copia tal cual.** Una versión nueva puede traer ajustes nuevos (Bedrock 1.26 añadió `transport=nethernet`), y copiando el fichero viejo se pierden. [RedstonePanel](https://github.com/GonzaloGPF/redstone-panel) los mezcla: el fichero de la versión nueva, con los valores del anterior.
- **No avisa a los jugadores** antes de parar el servidor. Con la consola es un `say` y una espera de unos segundos.
- **Solo el mundo que se juega.** Si tienes varios mundos, haría falta elegir cuál copiar, y para los que no se juegan no hace falta `save hold`.
- **No restaura copias desde el panel.** Restaurar es parar el servidor, mover el mundo actual a un lado, descomprimir la copia en `worlds/` y arrancar. Con lo que hemos visto, es una operación más.

## Código {#code}

Todo el código está en [GonzaloGPF/bedrock-panel](https://github.com/GonzaloGPF/bedrock-panel). Los ficheros de esta parte:

| Fichero | Apartado |
| :- | :- |
| `app/Models/ServerOperation.php`, su migración, `app/Services/ServerOperationService.php` y `app/Jobs/RunServerOperation.php` | [Paso 1](#operations) |
| `app/Services/Minecraft/BackupService.php`, `app/Console/Commands/BackupWorldCommand.php` y `routes/console.php` | [Paso 2](#backups) |
| `app/Services/Minecraft/ReleaseService.php` y `app/Services/Minecraft/UpgradeService.php` | [Paso 3](#upgrades) |
| `app/Http/Controllers/ServerController.php`, `ServerBackupController.php`, `ServerUpgradeController.php` y `resources/js/Components/Server/*` | [Paso 4](#page) |
| `tests/Feature/Server/BackupTest.php`, `UpgradeTest.php` y `tests/Browser/ServerPageTest.php` | [Paso 5](#tests) |

¡Y ya está!

Ahora el mundo se copia solo cada noche, sin echar a nadie del juego, y actualizar el servidor es pulsar un botón y ver cómo avanza. Si la versión nueva no arranca, el panel vuelve a la anterior antes de que nadie se dé cuenta.

Si quieres ver hasta dónde puede llegar esto (varios mundos, addons, jugadores vinculados a usuarios, estadísticas de juego...), echa un vistazo a [RedstonePanel](https://github.com/GonzaloGPF/redstone-panel), el panel completo del que salen estos tutoriales.
