---
title: 'Un panel para tu servidor de Minecraft con Laravel (1): el servidor y su estado'
description: Cómo montar un servidor de Minecraft Bedrock con systemd y un panel en Laravel que sabe si está encendido, qué versión tiene y quién está jugando, aunque el servidor no tenga ninguna API.
---

# Un panel para tu servidor de Minecraft con Laravel (1): el servidor y su estado

## Introducción {#intro}

Tener un servidor de Minecraft para jugar con amigos es fácil: se descarga, se descomprime y se arranca. Lo difícil viene después. ¿Está encendido? ¿Quién está jugando? ¿Cuándo fue la última copia del mundo? ¿Hay una versión nueva? Para todo eso acabas entrando por SSH.

En este tutorial, en dos partes, vamos a hacer un panel web con Laravel que responde a esas preguntas y hace el trabajo por ti:

1. **El servidor y su estado** (esta parte): montar el servidor con systemd, y un panel que sabe si está encendido, su versión y quién juega, y que puede escribir a los jugadores.
2. **[Copias y actualizaciones](/tutorials/es/minecraft_backups)**: copias del mundo sin parar el servidor y actualizaciones a la última versión, en cola y con su log.

```mermaid
flowchart LR
    panel[Panel en Laravel] -- lee --> log[bedrock.log]
    panel -- escribe --> fifo[Consola<br/>/run/bedrock.stdin]
    panel -- systemctl --> systemd
    systemd -- arranca --> server[Servidor Bedrock]
    server -- escribe --> log
    fifo --> server
```

El código completo está en [GitHub](https://github.com/GonzaloGPF/bedrock-panel), con un commit por paso y sus tests.

### El porqué de este tutorial

El servidor de Minecraft Bedrock **no tiene API**. Ni REST, ni RCON como el de Java. Lo único que hace es escribir lo que pasa en su salida estándar y leer comandos de su entrada estándar, como si alguien estuviera escribiendo en la terminal.

Eso parece un problema, pero con dos piezas de Linux que casi nadie usa se convierte en una interfaz muy cómoda:

- **La salida, a un fichero.** systemd puede mandar la salida del servidor a un log, y el panel lee ese log para saber lo que pasa.
- **La entrada, a una tubería con nombre (FIFO).** systemd puede darle al servidor un FIFO como entrada estándar. Lo que el panel escribe en él le llega al servidor como si lo hubieras tecleado.

El patrón sirve para cualquier programa que solo hable por la terminal, no solo para Minecraft.

## Requisitos {#requirements}

- Un servidor Linux con systemd y acceso de administrador (`sudo`). Los comandos son los de Ubuntu y Debian, la plataforma con la que Mojang publica el servidor; en otras distribuciones cambia el gestor de paquetes.
- PHP 8.4, un servidor web (Nginx) y una base de datos en esa misma máquina, para el panel. El panel y el servidor de Minecraft van juntos y con el mismo usuario, como vas a ver en el [Paso 1](#machine).
- Para desarrollar: Docker. El panel usa [Laravel Sail](https://laravel.com/docs/sail) y funciona sin ningún servidor de Minecraft, como vas a ver en el [Paso 3](#interface).
- La plantilla [laravel-inertia-ssr-primevue](https://github.com/GonzaloGPF/laravel-inertia-ssr-primevue): Laravel 13, Inertia v3 con SSR, Vue 3 y PrimeVue, con usuarios, roles y tests ya montados. Sirve cualquier proyecto de Laravel con Inertia, pero los componentes del panel son los de la plantilla.

## Paso 1: preparar la máquina {#machine}

### Un usuario para el servidor {#user}

El servidor de Minecraft no debe ejecutarse como `root`. Si alguien encuentra un fallo en él, tendría la máquina entera. Así que tiene su propio usuario, `minecraft`, y todo lo suyo vive en su carpeta:

```bash
sudo adduser --disabled-password --gecos "" minecraft
```

- **`--disabled-password`**: el usuario no tiene contraseña, así que nadie puede entrar con él por SSH ni con `su`. Para trabajar como `minecraft`, desde tu usuario: `sudo -iu minecraft`.
- **`--gecos ""`**: evita que `adduser` pregunte el nombre completo, el teléfono...

El panel también va a ejecutarse como `minecraft`. Es lo que le permite leer el log, escribir en la consola y tocar los mundos sin permisos especiales, como verás en [El panel en el servidor](#vps).

> Si usas un panel de hosting como [CloudPanel](https://www.cloudpanel.io), crea primero el sitio del panel con el usuario `minecraft`: CloudPanel crea el usuario y su pool de PHP. Sáltate entonces este apartado y el de [El panel en el servidor](#vps).

### Los paquetes {#packages}

El servidor necesita `unzip` para descomprimirlo, `curl` para descargarlo y la librería de curl, que usa para conectarse a los servicios de Xbox:

```bash
sudo apt update
sudo apt install -y unzip curl libcurl4
```

### Las carpetas, y el log con su dueño {#folders}

Como `minecraft`, crea las carpetas del servidor, de las copias y del log:

```bash
sudo -iu minecraft
mkdir -p ~/bedrock-server ~/backups ~/logs
touch ~/logs/bedrock.log
```

```
/home/minecraft/
├── bedrock-server/      El servidor
├── backups/             Las copias del mundo (parte 2)
└── logs/bedrock.log     Lo que dice el servidor
```

Crear el log a mano no es un capricho. Es systemd quien lo abre, no el servidor, y si no existe puede crearlo **con dueño `root`**. El servidor seguiría escribiendo en él (systemd le pasa el fichero ya abierto), pero el panel, que es `minecraft`, podría no tener permiso para leerlo. Creándolo antes, su dueño es `minecraft` y no hay dudas.

### Descargar el servidor {#download}

La [página de descargas de Bedrock](https://www.minecraft.net/download/server/bedrock) tiene el enlace de la versión para Ubuntu. Cópialo y, todavía como `minecraft`:

```bash
cd ~/bedrock-server
curl -A "Mozilla/5.0" -o bedrock-server.zip "https://www.minecraft.net/bedrockdedicatedserver/bin-linux/bedrock-server-1.26.52.3.zip"
unzip -q bedrock-server.zip
rm bedrock-server.zip
exit
```

El `-A "Mozilla/5.0"` es necesario: minecraft.net rechaza las descargas que no parecen de un navegador. Al descomprimir, la carpeta tiene el ejecutable `bedrock_server`, sus librerías, `server.properties` (los ajustes del juego) y `allowlist.json` (quién puede entrar). Más adelante el panel hará esta descarga solo, en las [actualizaciones](/tutorials/es/minecraft_backups#upgrades).

### Abrir el puerto {#port}

Bedrock usa el puerto **19132 por UDP**, no por TCP como casi todo. Con el firewall de Ubuntu, `ufw`:

```bash
sudo ufw allow OpenSSH
sudo ufw allow 19132/udp
sudo ufw enable
```

Permite SSH **antes** de activar `ufw`, o te quedarás fuera de tu propia máquina. Si tu servidor tiene IPv6, abre también el `19133/udp` (es el `server-portv6` de `server.properties`).

Muchos proveedores de VPS tienen además su propio firewall en su panel web. Si el juego no encuentra el servidor, es lo primero que hay que mirar: también ahí tiene que estar abierto el 19132 por UDP.

## Paso 2: el servidor, como un servicio de systemd {#systemd}

El servicio arranca el servidor, manda su salida al log y le da un FIFO como entrada:

```ini title="/etc/systemd/system/bedrock.service"
[Unit]
Description=Minecraft Bedrock server
After=network.target
Requires=bedrock.socket
After=bedrock.socket

[Service]
Type=simple
User=minecraft
WorkingDirectory=/home/minecraft/bedrock-server
ExecStart=/home/minecraft/bedrock-server/bedrock_server
Environment=LD_LIBRARY_PATH=.
Sockets=bedrock.socket
StandardInput=socket
StandardOutput=append:/home/minecraft/logs/bedrock.log
StandardError=inherit
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

- **`StandardOutput=append:`**: todo lo que el servidor escribe acaba en `bedrock.log`, también después de reiniciar. El journal de systemd también lo guardaría, pero el usuario `minecraft` no puede leerlo y solo guarda unos días.
- **`StandardInput=socket`** con **`Sockets=bedrock.socket`**: la entrada estándar del servidor es el FIFO que crea `bedrock.socket`.

```ini title="/etc/systemd/system/bedrock.socket"
[Unit]
PartOf=bedrock.service

[Socket]
ListenFIFO=/run/bedrock.stdin
SocketUser=minecraft
SocketGroup=minecraft
SocketMode=0600
RemoveOnStop=true
```

`ListenFIFO` crea la tubería `/run/bedrock.stdin`, que solo puede usar `minecraft`. Escribir `say Hola` en ella es como teclearlo en la consola del servidor.

Por último, el panel tiene que poder parar y arrancar el servicio (lo usaremos para actualizar), pero nada más. Con `sudo -n` y una regla que solo permite esos dos comandos:

```text title="/etc/sudoers.d/minecraft"
minecraft ALL=(root) NOPASSWD: /usr/bin/systemctl start bedrock, /usr/bin/systemctl stop bedrock
```

Edítalo con `visudo -f /etc/sudoers.d/minecraft`, que comprueba la sintaxis antes de guardar. Un error en un fichero de sudoers puede dejarte sin `sudo`.

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now bedrock
```

Si todo ha ido bien, `tail -f /home/minecraft/logs/bedrock.log` muestra el arranque del servidor:

```text
[2026-12-01 14:47:12:694 INFO] Starting Server
[2026-12-01 14:47:12:694 INFO] Version: 1.26.52.3
[2026-12-01 14:47:12:705 INFO] Level Name: Bedrock level
[2026-12-01 14:47:25:341 INFO] Server started.
```

### Comprobar los permisos {#check}

Antes de seguir, comprueba como `minecraft` que tiene justo lo que el panel va a necesitar:

```bash
sudo -iu minecraft
ls -l ~/logs/bedrock.log                 # Su dueño es minecraft
echo 'say Hola' > /run/bedrock.stdin     # El mensaje aparece en el chat del juego
sudo -n systemctl stop bedrock           # Para el servidor, sin pedir contraseña
sudo -n systemctl start bedrock
sudo -n systemctl restart bedrock        # Este falla: la regla solo permite start y stop
exit
```

Si `echo` dice `Permission denied`, revisa `SocketUser` en `bedrock.socket`. Si `sudo -n` dice `a password is required`, revisa la regla de sudoers: la ruta de `systemctl` tiene que ser exactamente la de `which systemctl`.

## Paso 3: el servidor, detrás de una interfaz {#interface}

El panel habla con el servidor a través de una interfaz. Así podemos tener dos: la real, que lee el log y escribe en el FIFO, y una falsa, que da datos creíbles sin ningún servidor. La falsa sirve para desarrollar en tu máquina, para los tests y para una demo.

```php title="app/Interfaces/MinecraftServerInterface.php"
/**
 * @phpstan-type ServerStatus array{online: bool, version: ?string, players: list<string>, startedAt: ?string}
 */
interface MinecraftServerInterface
{
    /**
     * How the server is right now. A server that cannot be asked is offline: it never throws.
     *
     * @return ServerStatus
     */
    public function status(): array;

    /**
     * Writes a command in the console of the server (as "say Hello" or "save hold"). Its answer, if any, is in the
     * log of the server. It throws when the server has no console.
     */
    public function command(string $command): void;

    public function stop(): void;

    public function start(): void;
}
```

`command()` no devuelve nada a propósito: el servidor responde en su log, no en la consola. Lo vamos a aprovechar en la segunda parte.

El servidor falso guarda lo que se le pide, para que los tests puedan comprobarlo, y puede responder a los comandos con un closure:

```php title="app/Services/Minecraft/FakeServerService.php"
class FakeServerService implements MinecraftServerInterface
{
    /** @var list<string> */
    public array $commands = [];

    /** @var (Closure(string): void)|null */
    public ?Closure $console = null;

    public function __construct(
        public bool $online = true,
        public string $version = '1.26.52.3',
        /** @var list<string> */
        public array $players = ['Steve', 'Alex'],
        public ?string $startedAt = null,
    ) {
        $this->startedAt ??= now()->subHours(3)->toIso8601String();
    }

    public function status(): array
    {
        return [
            'online' => $this->online,
            'version' => $this->version,
            'players' => $this->online ? $this->players : [],
            'startedAt' => $this->online ? $this->startedAt : null,
        ];
    }

    public function command(string $command): void
    {
        $this->commands[] = $command;

        if ($this->console) {
            ($this->console)($command);
        }
    }

    // stop() and start() write 'stop' and 'start' in $commands, and change $online
}
```

Una variable de entorno elige cuál se usa:

```php title="config/minecraft.php"
'driver' => env('MINECRAFT_DRIVER', 'fake'),

'server_path' => env('MINECRAFT_SERVER_PATH', '/home/minecraft/bedrock-server'),
'service' => env('MINECRAFT_SERVICE', 'bedrock'),
'systemctl' => env('MINECRAFT_SYSTEMCTL', '/usr/bin/systemctl'),
'log_path' => env('MINECRAFT_LOG_PATH', '/home/minecraft/logs/bedrock.log'),
'log_timezone' => env('MINECRAFT_LOG_TIMEZONE', 'Europe/Madrid'),
'console_path' => env('MINECRAFT_CONSOLE_PATH', '/run/bedrock.stdin'),
```

```php title="app/Providers/AppServiceProvider.php"
public function register(): void
{
    // The server the panel manages: the real one, or the fake one to develop without it
    $this->app->singleton(MinecraftServerInterface::class, fn () => match (config('minecraft.driver')) {
        'bedrock' => resolve(BedrockServerService::class),
        default => new FakeServerService,
    });
}
```

Con `fake` por defecto, quien clone el proyecto lo ve funcionar sin montar nada. En producción, `MINECRAFT_DRIVER=bedrock`.

## Paso 4: leer el log, solo lo nuevo {#log}

El log es la única forma de saber lo que pasa en el servidor. De él sacamos tres cosas:

| Línea del log | Lo que sabemos |
| :- | :- |
| `Starting Server` | Está arrancando: todavía no está encendido, y no hay nadie jugando |
| `Version: 1.26.52.3` | Su versión |
| `Server started.` | Ya está encendido, y desde cuándo |
| `Player connected: Steve, xuid: ...` | Steve está jugando |
| `Player disconnected: Steve, xuid: ...` | Steve ya no |

Leer el log entero cada vez no es una opción: crece sin parar, y el servidor escribe una línea cada pocos minutos aunque no pase nada. Además, lo que nos interesa (el arranque) puede estar muy atrás después de unos días.

La solución es **leer solo lo nuevo y recordar lo que sabemos**:

- **Dónde nos quedamos**: el byte del fichero hasta el que hemos leído, guardado en la caché.
- **Lo que sabemos**: el estado (arranque, versión, jugadores), también en la caché. Así no depende de que el arranque siga en el log.

```php title="app/Services/Minecraft/ServerLogService.php"
public function read(): array
{
    $state = $this->state();

    foreach ($this->newLines() as $line) {
        $state = $this->apply($state, $line);
    }

    Cache::forever(self::STATE_KEY, $state);

    return $state;
}
```

Cada línea cambia el estado según lo que dice:

```php title="app/Services/Minecraft/ServerLogService.php"
private function apply(array $state, string $line): array
{
    if (preg_match(self::STARTING, $line)) {
        // A new start: it has not started yet, and nobody is playing
        return ['startedAt' => null, 'version' => $state['version'], 'players' => []];
    }

    if (preg_match(self::STARTED, $line)) {
        $state['startedAt'] = $this->timeOf($line)->toIso8601String();
    } elseif (preg_match(self::VERSION, $line, $matches)) {
        $state['version'] = $matches[1];
    } elseif (preg_match(self::CONNECTED, $line, $matches)) {
        $state['players'] = array_values(array_unique([...$state['players'], $matches[1]]));
    } elseif (preg_match(self::DISCONNECTED, $line, $matches)) {
        $state['players'] = array_values(array_diff($state['players'], [$matches[1]]));
    }

    return $state;
}
```

Y aquí está lo interesante, las líneas nuevas:

```php title="app/Services/Minecraft/ServerLogService.php"
private function newLines(): array
{
    $path = config()->string('minecraft.log_path');

    if (! is_file($path) || ! is_readable($path)) {
        return [];
    }

    clearstatcache(true, $path);
    $inode = (int) fileinode($path);
    $size = (int) filesize($path);

    $position = Cache::get(self::POSITION_KEY);
    $offset = $position && $position['inode'] === $inode && $position['offset'] <= $size ? $position['offset'] : 0;

    $content = (string) file_get_contents($path, offset: $offset);
    $complete = strrpos($content, "\n");

    if ($complete === false) {
        return [];
    }

    Cache::forever(self::POSITION_KEY, ['inode' => $inode, 'offset' => $offset + $complete + 1]);

    return preg_split('/\r?\n/', substr($content, 0, $complete)) ?: [];
}
```

Tres detalles que evitan errores difíciles de ver:

- **El inode.** Si alguien rota el log (lo mueve y empieza uno nuevo con el mismo nombre), el fichero nuevo tiene otro inode. Guardando el inode junto a la posición, sabemos que es otro fichero y lo leemos desde el principio. Si el fichero es más corto que la posición, alguien lo ha vaciado: también desde el principio.
- **Solo líneas completas.** El servidor puede estar escribiendo una línea justo cuando la leemos. Cortando en el último salto de línea, la línea a medias se queda para la siguiente lectura, en lugar de leer `Player connected: Al` y luego `ex, xuid: 2`.
- **`clearstatcache()`.** PHP guarda en caché el tamaño de los ficheros. Sin esto, en un proceso que lee varias veces (un worker de la cola) veríamos un tamaño viejo.

Las horas del log son las de la máquina, sin zona horaria. `timeOf()` las lee en `minecraft.log_timezone` y las pasa a la del panel.

## Paso 5: el servidor real {#bedrock}

Con el log resuelto, el servidor real es corto. Está encendido si systemd dice que el servicio corre **y** el log dice que ha arrancado:

```php title="app/Services/Minecraft/BedrockServerService.php"
public function status(): array
{
    $state = $this->log->read();
    $online = $state['startedAt'] !== null && $this->serviceIsActive();

    return [
        'online' => $online,
        'version' => $state['version'],
        'players' => $online ? $state['players'] : [],
        'startedAt' => $online ? $state['startedAt'] : null,
    ];
}

private function serviceIsActive(): bool
{
    return Process::timeout(5)->run([config()->string('minecraft.systemctl'), 'is-active', '--quiet', config()->string('minecraft.service')])->successful();
}
```

Hacen falta las dos cosas. Mientras arranca, el servicio está activo pero el servidor todavía no acepta jugadores. Y si el servidor se cae, el log no lo dice: su última línea sigue siendo la de un servidor encendido.

Escribir en la consola es escribir una línea en el FIFO:

```php title="app/Services/Minecraft/BedrockServerService.php"
public function command(string $command): void
{
    $console = config()->string('minecraft.console_path');
    $line = trim((string) preg_replace('/[\x00-\x1F\x7F]+/u', ' ', $command));

    if ($line === '') {
        return;
    }

    if (! file_exists($console) || filetype($console) !== 'fifo') {
        throw new RuntimeException("The console of the server is not there: $console");
    }

    $fifo = @fopen($console, 'r+');

    if ($fifo === false || fwrite($fifo, "$line\n") === false) {
        throw new RuntimeException("The console of the server cannot be written: $console");
    }

    fclose($fifo);
}
```

- **Una sola línea.** Se quitan los saltos de línea y los caracteres de control. Si no, un mensaje como `"Hola\nstop"` pararía el servidor: serían dos comandos.
- **`r+`, no `w`.** Abrir un FIFO solo para escribir se bloquea hasta que alguien lo abre para leer. Si el servidor está parado, la petición se quedaría colgada. Abriéndolo para leer y escribir, no se bloquea nunca.

Parar y arrancar es `sudo -n systemctl stop|start bedrock`, con [Process](https://laravel.com/docs/processes) y sin shell (un array, no un string):

```php title="app/Services/Minecraft/BedrockServerService.php"
private function systemctl(string $action): void
{
    $result = Process::timeout(120)->run(['sudo', '-n', config()->string('minecraft.systemctl'), $action, config()->string('minecraft.service')]);

    if ($result->failed()) {
        throw new RuntimeException("The server could not $action: ".trim($result->errorOutput()));
    }
}
```

La `-n` hace que `sudo` falle en lugar de pedir una contraseña que nadie va a escribir.

## Paso 6: la página del servidor {#page}

La página es solo para los administradores. El estado es una [prop diferida](https://inertiajs.com/deferred-props): la página se muestra al momento, con esqueletos, y el estado llega en cuanto se ha leído el log.

```php title="routes/web.php"
Route::prefix('admin')
    ->middleware('role:admin')
    ->group(function () {
        Route::get('server', [ServerController::class, 'show'])->name('server.show');
        Route::post('server/messages', [ServerMessageController::class, 'store'])->name('server-messages.store');
        // ...
    });
```

```php title="app/Http/Controllers/ServerController.php"
public function show(MinecraftServerInterface $server): Response
{
    return Inertia::render('Server/ServerPage', [
        'status' => Inertia::defer(fn () => $server->status()),
    ]);
}
```

En la página, [`usePoll`](https://inertiajs.com/polling) pide el estado de nuevo cada 10 segundos. Solo el estado, no la página entera:

```vue title="resources/js/Pages/Server/ServerPage.vue"
<script setup lang="ts">
import { Head, usePoll } from '@inertiajs/vue3'
import ServerMessageCard from '@/Components/Server/ServerMessageCard.vue'
import ServerStatusCard from '@/Components/Server/ServerStatusCard.vue'
import { Translator } from '@/objects/Translator'
import type { ServerStatus } from '@/types/server'

type Props = {
  /** Deferred: skeletons take its place while it is undefined */
  status?: ServerStatus
}

defineProps<Props>()

// A poll that fails (the panel is being deployed) leaves the page as it is: the next one will tell
usePoll(10_000, { only: ['status'], onHttpException: () => false })
</script>
<template>
  <div class="grid grid-cols-1 gap-6 pb-6 lg:grid-cols-2">
    <Head :title="Translator.tl('server')" />
    <ServerStatusCard :status="status" />
    <ServerMessageCard />
  </div>
</template>
```

`onHttpException: () => false` evita que un fallo puntual (un despliegue del panel que devuelve un 503 durante unos segundos) muestre una página de error en mitad del panel. La siguiente petición lo arreglará.

La tarjeta del estado muestra esqueletos mientras `status` es `undefined`:

```vue title="resources/js/Components/Server/ServerStatusCard.vue"
<template>
  <AppCard :title="Translator.tl('status')" icon="dns">
    <div v-if="status" class="flex flex-col gap-4">
      <div class="flex flex-wrap items-center gap-3">
        <Tag
          :severity="status.online ? 'success' : 'danger'"
          :value="Translator.tl(status.online ? 'online' : 'offline')"
        />
        <span
          v-if="status.startedAt"
          class="text-sm text-muted-color"
          v-text="Translator.tl('started_ago', { time: Formatter.date(status.startedAt, true) })"
        />
      </div>
      <dl class="grid grid-cols-[auto_1fr] gap-x-4 gap-y-2 text-sm">
        <dt class="text-muted-color" v-text="Translator.tl('version')" />
        <dd v-text="status.version ?? '-'" />
        <dt class="text-muted-color" v-text="Translator.tl('players')" />
        <dd class="flex flex-wrap gap-2">
          <Tag v-for="player in status.players" :key="player" severity="secondary" :value="player" />
        </dd>
      </dl>
    </div>
    <div v-else class="flex flex-col gap-3">
      <Skeleton width="6rem" height="1.75rem" />
      <Skeleton width="60%" height="1.25rem" />
    </div>
  </AppCard>
</template>
```

### Escribir a los jugadores {#messages}

Con la consola, mandar un mensaje al chat del juego es una línea. El controlador avisa si el servidor no tiene consola, en lugar de dar un error 500:

```php title="app/Http/Controllers/ServerMessageController.php"
public function store(ServerMessageRequest $request, MinecraftServerInterface $server): RedirectResponse
{
    try {
        $server->command('say '.$request->string('message')->trim());
        $this->flashMessage(tl('message_sent'));
    } catch (RuntimeException) {
        $this->flashMessage(tl('server_without_console'), MessageTypes::DANGER);
    }

    return back();
}
```

El formulario es un `useForm` de Inertia con un `iText` de la plantilla, que se vacía al enviarse.

## Paso 7: los tests {#tests}

Cada pieza tiene sus tests con [Pest](https://pestphp.com), y ninguno necesita un servidor de Minecraft.

El log se prueba escribiendo líneas en un fichero temporal, como haría el servidor:

```php title="tests/Feature/Server/ServerLogTest.php"
it('reads only the lines written since the last time, and waits for a line that is still being written', function () {
    writeLog($this->path, '[2026-12-01 21:05:10:000 INFO] Player connected: Steve, xuid: 1');
    $this->log->read();

    File::append($this->path, '[2026-12-01 21:06:10:000 INFO] Player connected: Al');

    expect($this->log->read()['players'])->toBe(['Steve']);

    File::append($this->path, "ex, xuid: 2\n");

    expect($this->log->read()['players'])->toBe(['Steve', 'Alex']);
});
```

`systemctl` se simula con `Process::fake()`, y la consola con un FIFO de verdad, creado con `posix_mkfifo()`:

```php title="tests/Feature/Server/BedrockServerServiceTest.php"
it('is online while the service runs and its log says it has started', function (bool $active, string $log, bool $online) {
    Process::fake(["'/usr/bin/systemctl' 'is-active'*" => Process::result(exitCode: $active ? 0 : 3)]);
    File::put("{$this->base}/bedrock.log", $log);

    expect($this->server->status()['online'])->toBe($online);
})->with([
    'started' => [true, "[2026-12-01 14:47:25:341 INFO] Server started.\n", true],
    'starting' => [true, "[2026-12-01 14:47:12:694 INFO] Starting Server\n", false],
    'stopped' => [false, "[2026-12-01 14:47:25:341 INFO] Server started.\n", false],
]);

it('writes a command in the console in a single line', function () {
    posix_mkfifo("{$this->base}/bedrock.stdin", 0600);
    $console = fopen("{$this->base}/bedrock.stdin", 'r+');
    stream_set_blocking($console, false);

    $this->server->command("say Hello\nstop");

    expect(fgets($console))->toBe("say Hello stop\n");
});
```

Y la página, con el servidor falso, comprueba el estado, el mensaje que llega a la consola y que nadie más que un administrador puede usarla.

## El panel en tu máquina {#local}

```bash
git clone https://github.com/GonzaloGPF/bedrock-panel.git
cd bedrock-panel
cp .env.example .env
```

Sigue el [README](https://github.com/GonzaloGPF/bedrock-panel#getting-started) para instalar las dependencias y arrancar Sail. Con `MINECRAFT_DRIVER=fake`, entra con `admin@mail.com` / `Secret123**` y abre **Servidor** en el menú: el servidor falso está encendido, con Steve y Alex jugando.

## El panel en el servidor {#vps}

En el servidor, el panel tiene que ejecutarse como `minecraft`. Su código va en la carpeta de ese usuario (por ejemplo, `/home/minecraft/panel`), y PHP-FPM lo ejecuta con un pool propio:

```ini title="/etc/php/8.4/fpm/pool.d/minecraft.conf"
[minecraft]
user = minecraft
group = minecraft

listen = /run/php/php8.4-fpm-minecraft.sock
listen.owner = www-data
listen.group = www-data

pm = ondemand
pm.max_children = 5
```

- **`user` y `group`**: el código PHP del panel se ejecuta como `minecraft`. Puede leer el log, escribir en la consola y usar la regla de sudoers, y nada más de la máquina.
- **`listen.owner`**: el socket del pool es de `www-data`, el usuario de Nginx, para que Nginx pueda pasarle las peticiones.

En la configuración del sitio de Nginx, `fastcgi_pass unix:/run/php/php8.4-fpm-minecraft.sock;`. Después, `sudo systemctl reload php8.4-fpm nginx`.

Por último, en el `.env` del panel:

```dotenv title=".env"
MINECRAFT_DRIVER=bedrock
MINECRAFT_SERVER_PATH=/home/minecraft/bedrock-server
MINECRAFT_LOG_PATH=/home/minecraft/logs/bedrock.log
```

Abre **Servidor** en el menú: el estado es el de tu servidor de verdad.

## Limitaciones {#limitations}

- **El panel y el servidor van en la misma máquina.** El panel lee el log y escribe en el FIFO directamente. Para tenerlos separados, habría que llevar el log y la consola por la red (por ejemplo, con un pequeño agente en la máquina del servidor).
- **Los jugadores, por su nombre.** Si alguien cambia su gamertag mientras juega, el panel lo verá como dos personas hasta el siguiente arranque. El log también da el `xuid`, que no cambia: es lo que usarías para guardar jugadores en la base de datos.
- **Dos lecturas a la vez.** Si dos peticiones leen el log al mismo tiempo, las dos pueden aplicar las mismas líneas. Con lo que guardamos (un conjunto de jugadores, una hora y una versión) el resultado es el mismo. Si guardaras algo que se suma, como sesiones de juego, necesitarías un `Cache::lock()`.

## Código {#code}

Todo el código está en [GonzaloGPF/bedrock-panel](https://github.com/GonzaloGPF/bedrock-panel). Los ficheros de esta parte:

| Fichero | Apartado |
| :- | :- |
| El usuario, las carpetas y el puerto | [Paso 1](#machine) |
| `bedrock.service`, `bedrock.socket` y la regla de sudoers | [Paso 2](#systemd) |
| `app/Interfaces/MinecraftServerInterface.php`, `app/Services/Minecraft/FakeServerService.php`, `config/minecraft.php` | [Paso 3](#interface) |
| `app/Services/Minecraft/ServerLogService.php` | [Paso 4](#log) |
| `app/Services/Minecraft/BedrockServerService.php` | [Paso 5](#bedrock) |
| `app/Http/Controllers/ServerController.php`, `ServerMessageController.php`, `resources/js/Pages/Server/ServerPage.vue` y `resources/js/Components/Server/*` | [Paso 6](#page) |
| `tests/Feature/Server/*` y `tests/Browser/ServerPageTest.php` | [Paso 7](#tests) |

¡Y ya está!

Ya tienes un panel que sabe si tu servidor está encendido, qué versión tiene y quién está jugando, y que puede escribir a los jugadores. Todo sin que el servidor tenga una API.

En la [segunda parte](/tutorials/es/minecraft_backups) usamos la misma consola y el mismo log para algo más delicado: copiar el mundo sin pararlo, y actualizar el servidor sin perder nada.
