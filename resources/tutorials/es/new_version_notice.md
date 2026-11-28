---
title: 'Avisar de una versión nueva en una SPA con Laravel y Vite'
description: Cómo saber, desde una SPA abierta, que un despliegue ha cambiado el frontend y avisar al usuario, con una cabecera en cada respuesta, con WebSockets si los tienes y recargando sin bucles cuando falta un chunk.
---

# Avisar de una versión nueva en una SPA con Laravel y Vite

## Introducción {#intro}

Una SPA se carga una vez y se queda abierta en la pestaña durante horas, o días. Mientras tanto, despliegas una versión nueva, y esa pestaña sigue ejecutando el JavaScript de antes.

Eso tiene dos consecuencias:

- **El usuario no ve lo nuevo.** Ni las funciones nuevas ni las correcciones, hasta que recargue por su cuenta.
- **Algunas pantallas dejan de cargar.** Vite parte la aplicación en *chunks* que se descargan al entrar en cada pantalla. Sus nombres llevan un hash, y cada build los cambia. La pestaña antigua pide chunks que ya no existen en el servidor, y la navegación falla con un *"Failed to fetch dynamically imported module"*.

En [Talent Battles](https://talentbattles.com) lo resuelvo en tres capas:

```mermaid
flowchart LR
    deploy[Despliegue] --> server[El servidor tiene<br/>un build nuevo]
    server --> header[Cada respuesta de la API<br/>dice qué build tiene]
    server -. con WebSockets .-> push[Se emite el<br/>despliegue]
    header --> compare{¿Es el build<br/>de la página?}
    push --> compare
    compare -- no --> notice[Aviso:<br/>versión nueva]
    chunk[Falta un chunk] --> reload[Recarga una vez]
```

1. El servidor dice qué build del frontend tiene, en la página y en cada respuesta de la API. Si no es el de la página, aparece un aviso para actualizar.
2. Si hay WebSockets, el despliegue se emite al terminar, y el aviso llega al momento.
3. Si aun así falta un chunk, la página recarga, pero una sola vez.

![Aviso de versión nueva](https://zalospace.com/images/tutorials/new_version_notice.png)

### El porqué de este tutorial

La primera versión de este aviso solo usaba WebSockets: al desplegar, el servidor emitía un evento con [Laravel Reverb](https://reverb.laravel.com/) y las pestañas abiertas enseñaban el aviso. Funcionaba en local, pero en producción no hay Reverb, así que el aviso no llegaba nunca.

La cabecera no necesita nada especial en el servidor: va en las respuestas que la SPA ya está pidiendo. Los WebSockets quedan como una mejora cuando están disponibles, no como el único camino.

## Requisitos {#requirements}

- [Laravel](https://laravel.com/) con [Vite](https://laravel.com/docs/vite) (`laravel-vite-plugin`). Uso Laravel 13 con PHP 8.4.
- Una SPA que hable con la API por [axios](https://axios-http.com/). En Talent Battles es Vue 3.
- Opcional: [Laravel Reverb](https://reverb.laravel.com/) y [Laravel Echo](https://github.com/laravel/echo), para el aviso al instante.

## La versión del frontend {#version}

Hace falta un identificador que cambie con cada build del frontend, y Laravel ya lo tiene: `Vite::manifestHash()` devuelve el hash MD5 del `manifest.json` de Vite.

El manifest lista todos los ficheros del build, y el nombre de cada uno lleva un hash de su contenido. Si cambia cualquier fichero del frontend, cambia su nombre, y con él el manifest. Así:

- **Un despliegue que cambia el frontend** cambia la versión.
- **Un despliegue solo de backend** la deja igual, y nadie recibe un aviso para recargar sin motivo.
- **Sin build, o con Vite en modo desarrollo** (`yarn dev`), devuelve `null`, y no hay nada que comparar.

## La cabecera {#header}

Un middleware la añade a cada respuesta de la API:

```php title="app/Http/Middleware/AddFrontendVersionHeader.php"
<?php

namespace App\Http\Middleware;

use Closure;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\Vite;
use Symfony\Component\HttpFoundation\Response;

class AddFrontendVersionHeader
{
    public const HEADER = 'X-App-Version';

    /**
     * Tells the frontend which build the server has. The hash of the Vite manifest changes with every build of the
     * frontend, so a page loaded before a deployment sees a different one. There is none without a build or while
     * Vite is running hot.
     */
    public function handle(Request $request, Closure $next): Response
    {
        $response = $next($request);
        $version = Vite::manifestHash();

        if ($version) {
            $response->headers->set(self::HEADER, $version);
        }

        return $response;
    }
}
```

Uso `$response->headers->set()` y no `withHeaders()`, porque algunas respuestas (las descargas de ficheros, por ejemplo) son de Symfony y no tienen ese método.

Se registra al final del grupo `api`:

```php title="bootstrap/app.php"
$middleware->group('api', [
    EnsureFrontendRequestsAreStateful::class,
    Language::class,
    ThrottleRequests::class.':api',
    SubstituteBindings::class,
    AddFrontendVersionHeader::class,
]);
```

> [!NOTE]
> `manifestHash()` lee y calcula el hash del manifest en cada petición. En Talent Battles ocupa unos 135 KB, y calcular su MD5 cuesta mucho menos de un milisegundo, así que no merece la pena guardarlo en caché.

## La versión de la página {#page}

La página tiene que saber con qué build se cargó. La vista de la SPA la escribe junto a los demás datos iniciales:

```php title="resources/views/app.blade.php"
<script>
    window.flash_message = {!! json_encode(session('message')) !!};
    window.invitation = JSON.parse('{!! json_encode($invitation ?? null) !!}');
    window.profile_claim = {!! json_encode($profileClaim ?? null, JSON_HEX_TAG) !!};
    window.app_version = {!! json_encode(\Illuminate\Support\Facades\Vite::manifestHash()) !!};
</script>
```

`json_encode()` escribe `null` si no hay versión, o el hash entre comillas.

## Comparar en el frontend {#frontend}

Toda la lógica cabe en un módulo:

```js title="resources/js/objects/AppVersion.js"
import EventBus from '@/events/EventBus';
import EventTypes from '@/events/EventTypes';

/**
 * The build of the frontend this page was loaded with, written by the server in the page.
 * There is none without a build or while Vite is running hot.
 */
const loadedVersion = window.app_version || null;

let notified = false;

const AppVersion = {
    /**
     * The server says which build it has in every API response and in the broadcast of a deployment.
     * A different one means a deployment has changed the frontend since this page was loaded.
     *
     * @param {string|null|undefined} serverVersion
     */
    check(serverVersion) {
        if (loadedVersion && serverVersion && serverVersion !== loadedVersion) {
            AppVersion.notify();
        }
    },

    /**
     * The user is told once, whichever of them notices it first.
     */
    notify() {
        if (notified) return;

        notified = true;

        EventBus.emit(EventTypes.backend.NewDeploy);
    },
};

export default AppVersion;
```

- `loadedVersion` se lee una vez, al cargar el módulo: es la versión con la que arrancó la página, y no cambia aunque el servidor tenga otra.
- Si falta cualquiera de las dos versiones, no hay aviso. Mejor no avisar que avisar sin motivo.
- `notified` evita que cada petición posterior vuelva a avisar.

El interceptor de axios lo llama con cada respuesta, también con las de error:

```js title="resources/js/objects/AxiosInterceptor.js"
getResponseInterceptor() {
    return response => {
        const status = response.status;
        const { message } = response.data;

        AppVersion.check(response.headers?.['x-app-version']);
```

```js title="resources/js/objects/AxiosInterceptor.js"
getErrorInterceptor() {
    return error => {
        if (! error.response) throw 'no_response';

        const { status, data, config } = error.response;

        AppVersion.check(error.response.headers?.['x-app-version']);
```

axios guarda las cabeceras de la respuesta en minúsculas, por eso `x-app-version`.

El aviso en sí es un snackbar que no se cierra solo, con un botón que recarga la página:

```js title="resources/js/components/core/AppRoot.vue"
EventBus.on(EventTypes.backend.NewDeploy, onNewDeploy);

function onNewDeploy() {
  useSnackbar().showSnackbar(Translator.t('help.update_to_new_version'), {
    timeout: -1,
    title: Translator.t('help.new_version_of_app')
  }, {
    icon: 'mdi-refresh',
    color: 'blue',
    title: Translator.actionTitle('update'),
    onClick: () => window.location.reload(),
  });
}
```

> [!TIP]
> No recargues la página por tu cuenta en mitad de lo que el usuario esté haciendo: podría estar escribiendo un comentario o pagando. Un aviso que no se cierra solo deja que decida él cuándo.

Con los [despliegues atómicos](/tutorials/es/atomic_deploys), el aviso aparece en cuanto el enlace `current` apunta a la release nueva: la siguiente petición de cualquier pestaña abierta ya llega al código nuevo.

## Al instante, con WebSockets {#websockets}

La cabecera tiene un límite: una pestaña que no hace ninguna petición no se entera hasta que hace la siguiente. Si tienes WebSockets, el despliegue se puede emitir al terminar.

El evento lleva la versión desplegada, en un canal público:

```php title="app/Events/NewDeploy.php"
class NewDeploy implements ShouldBroadcast
{
    use Dispatchable, InteractsWithSockets, SerializesModels;

    /**
     * The build of the frontend that has been deployed. Open pages only offer to update when it is not theirs.
     */
    public function __construct(public ?string $version) {}

    /**
     * Get the channels the event should broadcast on.
     *
     * @return array<int, Channel>
     */
    public function broadcastOn(): array
    {
        return [
            new Channel('deployments'),
        ];
    }
}
```

Laravel envía las propiedades públicas del evento, así que el frontend recibe `version`. Lo lanza un comando:

```php title="app/Console/Commands/NotifyNewDeploy.php"
public function handle(): void
{
    NewDeploy::dispatch(Vite::manifestHash());
}
```

Y el script de despliegue lo ejecuta cuando la release nueva ya está activa y ha pasado la comprobación de salud:

```bash title="deploy/release.sh"
try_artisan notify:new_deploy
```

En el frontend, Echo escucha el canal y pasa la versión por el mismo `AppVersion.check()`. Así el aviso sale una sola vez, llegue primero por WebSocket o por la cabecera, y un despliegue solo de backend no avisa a nadie:

```js title="resources/js/objects/Echo.js"
webSockets
    .channel('deployments')
    .listen('NewDeploy', (event) => AppVersion.check(event.version));
```

Sin Reverb, el evento se emite igualmente, pero el driver de broadcasting `null` no lo envía a ningún sitio. No hace falta quitar nada: el aviso llega por la cabecera.

## Cuando falta un chunk {#chunks}

Entre el despliegue y el aviso, o si el usuario no pulsa el botón, la pestaña antigua puede pedir un chunk que ya no existe. Vite lanza entonces el evento `vite:preloadError`, y lo más sencillo es recargar: la página nueva trae el build nuevo.

Pero si el chunk tampoco existe en el build nuevo (un build roto, un fichero que no se subió), recargar no lo arregla, y la página se recargaría sin parar. Por eso recarga como mucho una vez cada diez segundos:

```js title="resources/js/app.js"
const PRELOAD_RELOAD_KEY = 'vite_preload_reload_at';
const PRELOAD_RELOAD_INTERVAL = 10000;

/**
 * After a deployment, a page loaded before it asks for chunks of the old build, which are gone, and reloading loads the
 * new one. Only once every few seconds: a chunk missing from the new build too would reload the page forever. Without
 * session storage a loop cannot be told apart, so the error is left to the router.
 */
window.addEventListener('vite:preloadError', (event) => {
    try {
        const lastReload = Number(sessionStorage.getItem(PRELOAD_RELOAD_KEY)) || 0;

        if (Date.now() - lastReload < PRELOAD_RELOAD_INTERVAL) return;

        sessionStorage.setItem(PRELOAD_RELOAD_KEY, String(Date.now()));
    } catch {
        return;
    }

    event.preventDefault();
    window.location.reload();
});
```

- La hora de la última recarga se guarda en `sessionStorage`, que sobrevive a la recarga pero es de cada pestaña.
- `event.preventDefault()` evita que Vite lance el error, porque la recarga ya lo resuelve. Cuando no se recarga, el error sigue su curso y el router lo trata como cualquier otro.
- `sessionStorage` puede fallar en algunos modos privados. Sin él no hay forma de detectar un bucle, así que no se recarga.

## Tests {#tests}

Los tests comprueban las tres salidas de la versión: la cabecera, la página y el evento del despliegue.

Necesitan un manifest con un contenido conocido, y no quiero tocar el de `public/build`. Así que cada test apunta `public_path()` a una carpeta temporal con `usePublicPath()`:

```php title="tests/Feature/Api/FrontendVersionTest.php"
<?php

namespace Tests\Feature\Api;

use App\Events\NewDeploy;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\Event;
use Illuminate\Support\Facades\File;
use Illuminate\Support\Str;
use PHPUnit\Framework\Attributes\Test;
use Tests\TestCase;

/**
 * The page, every API response and the broadcast of a deployment say which build of the frontend the server has, so
 * an open page can tell a deployment has changed it.
 */
class FrontendVersionTest extends TestCase
{
    use RefreshDatabase;

    private const MANIFEST = '{"resources/js/app.js":{"file":"assets/app-1a2b3c.js","isEntry":true}}';

    private string $publicPath;

    protected function setUp(): void
    {
        parent::setUp();

        $this->publicPath = storage_path('framework/testing/public-'.Str::random(8));
        File::ensureDirectoryExists("$this->publicPath/build");
        $this->app->usePublicPath($this->publicPath);
    }

    protected function tearDown(): void
    {
        File::deleteDirectory($this->publicPath);

        parent::tearDown();
    }

    #[Test]
    public function api_responses_say_which_build_the_server_has()
    {
        File::put("$this->publicPath/build/manifest.json", self::MANIFEST);

        $this->getJson(route('company.index'))
            ->assertOk()
            ->assertHeader('X-App-Version', md5(self::MANIFEST));
    }

    #[Test]
    public function api_responses_have_no_version_without_a_build()
    {
        $this->getJson(route('company.index'))
            ->assertOk()
            ->assertHeaderMissing('X-App-Version');
    }

    #[Test]
    public function the_page_keeps_the_build_it_was_loaded_with()
    {
        File::put("$this->publicPath/build/manifest.json", self::MANIFEST);

        $this->get('/')
            ->assertOk()
            ->assertSee('window.app_version = "'.md5(self::MANIFEST).'";', false);
    }

    #[Test]
    public function a_deployment_is_broadcast_with_the_build_it_has_deployed()
    {
        Event::fake([NewDeploy::class]);
        File::put("$this->publicPath/build/manifest.json", self::MANIFEST);

        Artisan::call('notify:new_deploy');

        Event::assertDispatched(NewDeploy::class, fn (NewDeploy $event) => $event->version === md5(self::MANIFEST));
    }
}
```

- El valor esperado se calcula con `md5()` sobre el texto del test, no con `Vite::manifestHash()`. Si el test usara el mismo método que el código, pasaría aunque el método estuviera mal.
- El `TestCase` del proyecto llama a `withoutVite()`, que cambia Vite por una versión falsa para no necesitar un build en los tests. Esa versión falsa no redefine `manifestHash()`, así que lee el manifest de verdad, el de la carpeta temporal.

El frontend lo probé a mano, simulando un despliegue: con la web abierta, añadí un salto de línea al `manifest.json` local. Cambia su hash sin romperlo. Al navegar a otra sección, apareció el aviso una vez. Al seguir navegando, no se repitió. Y al pulsar "Actualizar", la página cargó con la versión nueva y sin aviso.

## Mejoras posibles {#improvements}

- **Recargar al cambiar de pantalla.** En lugar de esperar al botón, la SPA podría recargar sola en la siguiente navegación, cuando el usuario ya está saliendo de lo que hacía. Con Vue Router, un `beforeEach` que, si hay versión nueva, cambie `window.location` a la ruta de destino.
- **Avisar también por cambios del backend.** Si un despliegue cambia la API de forma incompatible sin tocar el frontend, el hash del manifest no cambia. Usar el id de la release como versión avisaría en cada despliegue, también en los que no hace falta.
- **Pestañas sin actividad.** Una pestaña que no hace peticiones no se entera hasta la siguiente. Sin WebSockets, una petición ligera cada pocos minutos mientras la pestaña está visible (`document.visibilityState`) lo cubriría.

## Código {#code}

Todos los ficheros están en los apartados anteriores:

| Fichero | Apartado |
| :- | :- |
| `app/Http/Middleware/AddFrontendVersionHeader.php` | [La cabecera](#header) |
| `resources/views/app.blade.php` | [La versión de la página](#page) |
| `resources/js/objects/AppVersion.js` | [Comparar en el frontend](#frontend) |
| `app/Events/NewDeploy.php` | [Con WebSockets](#websockets) |
| `resources/js/app.js` | [Cuando falta un chunk](#chunks) |
| `tests/Feature/Api/FrontendVersionTest.php` | [Tests](#tests) |

¡Y ya está!

Ahora cada pestaña abierta se entera de un despliegue con la siguiente petición, o al momento si hay WebSockets, y el usuario decide cuándo actualizar. Y si mientras tanto falta un chunk, la página se recupera sola, sin entrar en bucle.
