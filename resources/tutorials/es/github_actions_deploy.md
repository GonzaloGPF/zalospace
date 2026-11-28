---
title: 'Despliegue automático con GitHub Actions sin darle una shell a GitHub'
description: Cómo desplegar Laravel en cada push a main con GitHub Actions, usando una llave SSH que el servidor solo deja usar para desplegar, sin renunciar a Envoy para los despliegues a mano.
---

# Despliegue automático con GitHub Actions sin darle una shell a GitHub

## Introducción {#intro}

Esta web se desplegaba con [Laravel Envoy](https://laravel.com/docs/envoy): un `Envoy.blade.php` con las tareas del despliegue y un `vendor/bin/envoy run deploy` desde mi máquina cada vez que subía algo.
Funcionaba bien, pero tenía dos pegas: me tenía que acordar de lanzarlo después de cada push, y nada me impedía desplegar con los tests en rojo.

Lo que quería es que cada push a `main` llegue solo a producción, y solo si pasan los tests:

```mermaid
flowchart LR
    push[Push a main] --> tests[Tests]
    tests -- pasan --> actions[GitHub Actions<br/>entra por SSH]
    envoy[Envoy<br/>desde mi máquina] --> server
    actions --> server[El servidor ejecuta<br/>el deploy.sh de main]
    server --> live[Web actualizada]
```

Lo que se consigue:

- **Un despliegue en cada push a `main`**, solo cuando los tests pasan.
- **Una llave SSH que solo sirve para desplegar.** Si alguien la consigue, lo único que puede hacer con ella es volver a desplegar lo que ya está en `main`.
- **Envoy sigue funcionando** para desplegar a mano, con exactamente los mismos pasos.

### El porqué de este tutorial

Para desplegar desde GitHub Actions, GitHub tiene que poder entrar en tu servidor. Lo habitual es guardar una llave SSH en los *secrets* del repositorio y lanzar desde el workflow los comandos que hagan falta.
Pero esa llave es una shell en tu servidor. Y en un VPS con varias webs, una llave filtrada da acceso a todo lo que pueda tocar ese usuario.

En [Despliegues atómicos](/tutorials/es/atomic_deploys), la llave de GitHub sube un paquete y ejecuta scripts en el servidor, así que necesita algo parecido a una shell.
Esta web es más sencilla: el servidor ya tiene el código en git, y a GitHub le basta con decir "despliega". Para eso, SSH tiene una opción poco conocida: atar una llave a un único comando.

## ¿Qué riesgo hay de verdad? {#risk}

Antes de montar nada, conviene separar dos cosas:

- **Quien puede hacer push a `main` ya ejecuta código en producción.** Con Envoy, en el siguiente despliegue: `composer install`, `yarn build` y `php artisan` ejecutan el código que haya en el repositorio. Automatizar el despliegue no cambia eso. La puerta de verdad es tu cuenta de GitHub, así que activa la verificación en dos pasos.
- **Lo nuevo es la llave.** Puede acabar donde no debe: en un log, en una action de terceros comprometida, en un descuido al configurarla. La pregunta es qué puede hacer quien la tenga. Con una llave normal, lo mismo que el usuario del servidor. Con una llave atada a un comando, volver a desplegar `main`, que es inofensivo.

## Requisitos {#requirements}

- Una aplicación [Laravel](https://laravel.com/) en [GitHub](https://github.com/) que se despliega con git: la carpeta de la web en el servidor es un clon del repositorio.
- Que el servidor pueda hacer `git fetch` del repositorio. Si es privado, con una *deploy key* de solo lectura.
- Acceso por SSH con el usuario de la web, con bash como shell.
- Un workflow de [GitHub Actions](https://github.com/features/actions) con los tests, como el del tutorial de [Laravel y AWS](/tutorials/es/laravel_aws).
- Opcional: [Envoy](https://laravel.com/docs/envoy) para seguir desplegando a mano, y el [CLI de GitHub](https://cli.github.com/) (`gh`) para configurar el repositorio desde la terminal.

## Paso 1: los pasos del despliegue, a un script {#script}

Envoy ejecuta cada tarea mandando su script por SSH a la entrada estándar de bash:

```bash
ssh mi-usuario@mi-web.com 'bash -se' << \EOF-LARAVEL-ENVOY
# The task script
EOF-LARAVEL-ENVOY
```

Una llave atada a un comando no puede hacer eso: el servidor ignora lo que se le pide y ejecuta su comando. Es justo lo que buscamos, pero significa que GitHub no puede lanzar Envoy tal cual.

La solución es sacar los pasos del despliegue de `Envoy.blade.php` a un script del repositorio, `deploy.sh`, que se ejecuta en el servidor. Envoy y GitHub solo lo ponen en marcha.

El script empieza preparándose para fallar bien:

```bash title="deploy.sh"
set -Eeuo pipefail

stage='preflight'

step() {
    stage="$1"
    echo "==> $stage"
}

on_error() {
    if [[ "$stage" == 'preflight' ]]; then
        echo "Deploy stopped at [$stage]. The site was not touched." >&2
    else
        echo "Deploy stopped at [$stage]. The site is still in maintenance mode: fix the cause and deploy again." >&2
    fi
}

trap on_error ERR
```

- **`set -Eeuo pipefail`**: el script se para en el primer comando que falla (`-e`), también dentro de una tubería (`pipefail`), y si usa una variable sin definir (`-u`). La `-E` hace que el `trap` de `ERR` funcione también dentro de las funciones.
- **`step` y `on_error`**: cada fase guarda su nombre en `stage`. Si algo falla, el mensaje dice dónde y si la web llegó a ponerse en mantenimiento. Es el mismo aviso que daba el `@error` de Envoy.

Después, un cerrojo:

```bash title="deploy.sh"
# A manual deploy and an automatic one can overlap: the second waits its turn.
exec 9> "$HOME/.zalospace-deploy.lock"
if ! flock -w 600 9; then
    echo 'Another deploy is still running after 10 minutes. The site was not touched.' >&2
    exit 1
fi
```

Con GitHub desplegando en cada push, es fácil lanzar también Envoy por costumbre. Con `flock`, el segundo despliegue espera a que termine el primero, en lugar de ejecutar los dos `composer install` y `yarn build` a la vez.

Y por último, los pasos, que son los mismos que tenían las tareas de Envoy:

```bash title="deploy.sh"
step 'site-down'
php artisan down --render='errors::503' --retry=60

step 'git'
git reset --hard origin/main

step 'backend'
composer install --no-dev --no-interaction --no-plugins --no-progress --prefer-dist --optimize-autoloader
php artisan optimize:clear
# php artisan migrate --force
# CloudPanel answers LaRecipe's asset routes with a 404, so its assets must be
# published again on every deploy: a stale copy makes LaRecipe fall back to them.
php artisan vendor:publish --tag=larecipe-assets --force
php artisan optimize
php artisan queue:restart

step 'frontend'
yarn --frozen-lockfile --no-progress
yarn build

step 'site-up'
php artisan up
```

- **`preflight`**, que va antes y no está aquí, comprueba las versiones de PHP y Node y las extensiones de PHP. Si falla, la web sigue como estaba. Lo tienes en el [código completo](#code).
- **`git reset --hard origin/main`** en lugar de `git pull`: deja el código exactamente como está en `main`, aunque alguien haya tocado un fichero en el servidor, y nunca se queda a medias en un merge.
- **No hay `git fetch`.** Lo hace quien lanza el script, como vas a ver ahora.

## Paso 2: ejecutar el script del commit que se despliega {#entrypoint}

Envoy y GitHub ponen en marcha el script con estas tres líneas:

```bash
cd /home/mi-usuario/htdocs/mi-web.com
git fetch -q origin main
bash <(git show origin/main:deploy.sh)
```

`git show origin/main:deploy.sh` saca el script del commit que se acaba de descargar, sin tocar la carpeta de la web.

¿Por qué no un simple `bash deploy.sh`? Porque en ese momento la carpeta todavía tiene el commit anterior: el `git reset` viene después, dentro del script.
Si un commit cambia los pasos del despliegue, por ejemplo para activar las migraciones, con `bash deploy.sh` ese commit se desplegaría con los pasos viejos. Así, cada commit se despliega con su propio `deploy.sh`.

> [!NOTE]
> `bash <(...)` no es lo mismo que `git show ... | bash`. Con la tubería, el script le llega a bash por la entrada estándar, y si algún comando del despliegue leyera de ella, se comería el resto del script.
> Con `<(...)`, bash lee el script de un descriptor aparte y la entrada estándar queda libre.

Envoy se queda en una sola tarea que hace eso mismo:

```blade title="Envoy.blade.php"
@setup
  $dotenv = Dotenv\Dotenv::createImmutable(__DIR__);
  $dotenv->load();

  $dir = env('DEPLOY_DIR');
  $host = env('DEPLOY_HOST');
  $user = env('DEPLOY_USER');
  $server = "$user@$host"
@endsetup

@servers(['main' => $server])

@task('deploy')
  echo 'Deploying to {{ $server }} at {{ $dir }}'
  cd {{ $dir }}

  # The steps live in deploy.sh: the GitHub Actions deploy key runs this same line.
  git fetch -q origin main
  bash <(git show origin/main:deploy.sh)
@endtask
```

Los datos del servidor salen del `.env` de tu máquina, y se sigue lanzando con `vendor/bin/envoy run deploy`.

> [!WARNING]
> No llames igual a una *story* de Envoy y a una de sus tareas. Mi primer intento fue una `@story('deploy')` con una tarea `deploy` dentro.
> Al buscar las tareas de la story `deploy`, Envoy encuentra `deploy`, que vuelve a ser la story, y así sin fin. No da ningún error: se queda colgado. Al final quité la story y dejé solo la tarea.

## Paso 3: una llave que solo sabe desplegar {#key}

Crea una llave solo para GitHub, sin contraseña:

```bash
ssh-keygen -t ed25519 -N '' -C 'github-actions@mi-web.com' -f github-deploy
```

Añade la pública, `github-deploy.pub`, al `~/.ssh/authorized_keys` del usuario de la web en el servidor, con dos opciones delante. Va todo en una sola línea:

```text title="~/.ssh/authorized_keys"
command="cd /home/mi-usuario/htdocs/mi-web.com && git fetch -q origin main && bash <(git show origin/main:deploy.sh)",restrict ssh-ed25519 AAAAC3Nz... github-actions@mi-web.com
```

- **`command="..."`**: cada vez que alguien entra con esta llave, el servidor ejecuta este comando e ignora el que se haya pedido. `ssh mi-usuario@mi-web.com whoami` no ejecuta `whoami`: despliega. Es el mismo comando que usa Envoy.
- **`restrict`**: desactiva todo lo demás que se puede hacer con una conexión SSH: abrir una terminal, reenviar puertos, reenviar el agente SSH o X11. Sin `restrict`, la llave no podría ejecutar otros comandos, pero sí abrir un túnel (`ssh -N -L 3306:127.0.0.1:3306 ...`) hasta servicios que solo escuchan dentro del servidor, como MySQL.
- **El comando lo ejecuta la shell del usuario**, por eso tiene que ser bash: `<(...)` no existe en `sh`.

Tu llave personal, en el mismo fichero, sigue funcionando como siempre. Es la que usa Envoy.

> [!TIP]
> `authorized_keys` también acepta `from="..."` para limitar desde qué IPs se puede usar una llave. Con GitHub Actions no sirve de mucho: sus máquinas usan rangos de IPs enormes y que cambian.

Comprueba que la restricción funciona:

```bash
ssh -i github-deploy mi-usuario@mi-web.com whoami
ssh -i github-deploy -t mi-usuario@mi-web.com
```

La primera no tiene que devolver tu usuario. Si `deploy.sh` todavía no está en `main`, verás `fatal: path 'deploy.sh' does not exist in 'origin/main'`: el servidor ignoró el `whoami` e intentó desplegar.
La segunda tiene que responder `PTY allocation request failed`: no hay terminal.

> [!WARNING]
> Si `deploy.sh` ya está en `main`, la primera prueba lanza un despliegue de verdad. Yo la hice antes de subir el script, con una llave temporal con las mismas opciones, que luego borré.

## Paso 4: el job de GitHub Actions {#workflow}

El workflow de los tests ya se ejecutaba en cada push. El despliegue es un job más, al final. Y como el workflow ya hace las dos cosas, lo renombré a *Run Tests & Deploy*:

```yaml title=".github/workflows/1_run_tests.yml"
  deploy:
    name: Deploy
    needs: tests
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    timeout-minutes: 20
    environment:
      name: production
      url: https://zalospace.com
    concurrency:
      group: production
    steps:
      # The server pins this key to one command (deploy.sh from origin/main),
      # so it can trigger a deploy and nothing else.
      - name: Deploy to production
        env:
          SSH_KEY: ${{ secrets.DEPLOY_SSH_KEY }}
          KNOWN_HOSTS: ${{ vars.DEPLOY_KNOWN_HOSTS }}
          DEPLOY_TARGET: ${{ vars.DEPLOY_USER }}@${{ vars.DEPLOY_HOST }}
        run: |
          umask 077
          mkdir -p ~/.ssh
          printf '%s\n' "$KNOWN_HOSTS" > ~/.ssh/known_hosts
          printf '%s\n' "$SSH_KEY" > ~/.ssh/deploy_key
          ssh -i ~/.ssh/deploy_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -T -n "$DEPLOY_TARGET"
```

- **`needs: tests`**: si fallan los tests, no se despliega.
- **`if: github.ref == 'refs/heads/main'`**: los tests se ejecutan en cualquier rama, pero el despliegue solo en `main`.
- **`environment: production`**: la llave y las variables viven en un *environment* de GitHub que solo puede usar la rama `main` (lo configuras en el paso siguiente). Si alguien sube a otra rama un workflow que intente leer la llave, GitHub no se la da. Y de paso, cada despliegue aparece en el panel *Deployments* del repositorio, con el enlace a la web.
- **`concurrency`**: un despliegue cada vez. Si haces dos push seguidos, el segundo espera, y si se acumulan varios, solo espera el último. El que está en marcha nunca se cancela: cortarlo a medias dejaría la web en mantenimiento.
- **`timeout-minutes: 20`**: sin él, un job colgado puede seguir así hasta seis horas.
- **Sin `checkout`, sin PHP, sin Node y sin actions de terceros.** El job no necesita el código, solo llamar a la puerta. Cuantas menos cosas se ejecuten junto a la llave, mejor.
- **`known_hosts` y `StrictHostKeyChecking=yes`**: la huella del servidor va fijada, y SSH se niega a conectar si responde otra máquina. No la saques con `ssh-keyscan` dentro del job: eso se fiaría de quien responda en ese momento.
- **`-T -n`**: sin terminal, que la llave no permite, y sin entrada estándar.

> [!NOTE]
> Solo la llave privada es un *secret*. El host, el usuario y `known_hosts` van como *variables*: no son secretos, y GitHub oculta como `***` cualquier aparición del valor de un secret en los logs.
> Si tu usuario se llama algo tan común como `web` o `user`, cada vez que esa palabra saliera en el log del despliegue verías `***`.

## Paso 5: configurar GitHub {#github}

Con el CLI de GitHub, desde la carpeta del proyecto (`gh api` cambia `{owner}` y `{repo}` por los del repositorio en el que estás):

```bash
# An environment that only the main branch can use
gh api -X PUT 'repos/{owner}/{repo}/environments/production' \
    --input - <<< '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
gh api -X POST 'repos/{owner}/{repo}/environments/production/deployment-branch-policies' \
    -f name=main -f type=branch

# The private key, the only secret
gh secret set DEPLOY_SSH_KEY --env production < github-deploy

# The rest are not secret
gh variable set DEPLOY_HOST --env production --body mi-web.com
gh variable set DEPLOY_USER --env production --body mi-usuario
ssh-keygen -F mi-web.com | grep -v '^#' | gh variable set DEPLOY_KNOWN_HOSTS --env production
```

`ssh-keygen -F mi-web.com` busca la huella del servidor en tu propio `known_hosts`, el de una máquina que ya se conecta a él y que ya confía en él.

Después, borra la llave privada de tu máquina. Solo tiene que estar en GitHub:

```bash
rm github-deploy
```

> [!TIP]
> Si prefieres la web de GitHub: *Settings → Environments → New environment*. En *Deployment branches and tags*, elige *Selected branches and tags* y añade `main`. En el mismo environment, añade el secret y las tres variables.

## El primer despliegue {#first_deploy}

El comando de la llave lee `deploy.sh` de `main`, así que no se puede probar a través de GitHub hasta que esté subido. Para no estrenarlo directamente en producción, primero lo probé con mi llave de siempre:
lo copié al servidor y lo ejecuté desde la carpeta de la web, desplegando el mismo commit que ya estaba en producción.

Funcionó, así que subí el commit con `deploy.sh`, el nuevo `Envoy.blade.php` y el job. Y ese commit se desplegó a sí mismo. Este es el log del job, resumido:

```text
Deploying 62423ca feat: deploy automatically on push to main via GitHub Actions in /home/mi-usuario/htdocs/mi-web.com
==> preflight
==> site-down
   INFO  Application is now in maintenance mode.
==> git
HEAD is now at 62423ca feat: deploy automatically on push to main via GitHub Actions
==> backend
==> frontend
==> site-up
   INFO  Application is now live.
```

Para terminar, lancé un despliegue a mano con Envoy, para comprobar que el otro camino también funcionaba.

## Limitaciones {#limitations}

- **No es atómico.** El despliegue se hace sobre la carpeta que sirve la web, así que la web pasa unos 15 segundos en mantenimiento. Y si un paso falla a medias, se queda en mantenimiento hasta que lo arregles: el job sale en rojo y GitHub te avisa por email. Si necesitas cero cortes y vuelta atrás automática, mira [Despliegues atómicos](/tutorials/es/atomic_deploys).
- **Si se corta la conexión, se corta el despliegue.** El script se ejecuta dentro de la conexión SSH. Si se cae a mitad, el servidor lo para y la web se queda en mantenimiento. Lanzarlo desacoplado, con `nohup` o `setsid`, lo evitaría, pero GitHub ya no sabría si ha ido bien.

## Código {#code}

**deploy.sh**

```bash
#!/usr/bin/env bash
#
# Deploys origin/main in place, on the server. Envoy (by hand) and the GitHub
# Actions deploy key (on every push to main) both start it the same way, from
# the app directory:
#
#   git fetch -q origin main && bash <(git show origin/main:deploy.sh)
#
# so the script that runs is always the one in the commit being deployed.

set -Eeuo pipefail

stage='preflight'

step() {
    stage="$1"
    echo "==> $stage"
}

on_error() {
    if [[ "$stage" == 'preflight' ]]; then
        echo "Deploy stopped at [$stage]. The site was not touched." >&2
    else
        echo "Deploy stopped at [$stage]. The site is still in maintenance mode: fix the cause and deploy again." >&2
    fi
}

trap on_error ERR

if [[ ! -f artisan ]]; then
    echo "Run this from the app directory, not from $PWD." >&2
    exit 1
fi

# A manual deploy and an automatic one can overlap: the second waits its turn.
exec 9> "$HOME/.zalospace-deploy.lock"
if ! flock -w 600 9; then
    echo 'Another deploy is still running after 10 minutes. The site was not touched.' >&2
    exit 1
fi

echo "Deploying $(git log -1 --format='%h %s' origin/main) in $PWD"

step 'preflight'
php -r 'if (PHP_VERSION_ID < 80300) { echo "PHP 8.3+ required, found ".PHP_VERSION."\n"; exit(1); }'
php -r 'foreach (["ctype", "dom", "fileinfo", "iconv", "mbstring", "openssl", "simplexml", "tokenizer"] as $extension) { if (! extension_loaded($extension)) { echo "Missing PHP extension: $extension\n"; exit(1); } }'
node -e 'const [major, minor] = process.versions.node.split(".").map(Number); if (!((major === 20 && minor >= 19) || (major === 22 && minor >= 13) || major >= 24)) { console.error("Node 20.19+, 22.13+ or 24+ required, found " + process.version); process.exit(1); }'
composer --version
yarn --version

step 'site-down'
php artisan down --render='errors::503' --retry=60

step 'git'
git reset --hard origin/main

step 'backend'
composer install --no-dev --no-interaction --no-plugins --no-progress --prefer-dist --optimize-autoloader
php artisan optimize:clear
# php artisan migrate --force
# CloudPanel answers LaRecipe's asset routes with a 404, so its assets must be
# published again on every deploy: a stale copy makes LaRecipe fall back to them.
php artisan vendor:publish --tag=larecipe-assets --force
php artisan optimize
php artisan queue:restart

step 'frontend'
yarn --frozen-lockfile --no-progress
yarn build

step 'site-up'
php artisan up
```

El resto de ficheros están en los apartados anteriores:

| Fichero | Apartado |
| :- | :- |
| `Envoy.blade.php` | [Paso 2](#entrypoint) |
| `~/.ssh/authorized_keys`, en el servidor | [Paso 3](#key) |
| `.github/workflows/1_run_tests.yml` | [Paso 4](#workflow) |

¡Y ya está!

Ahora cada push a `main` pasa los tests y llega solo a producción, y Envoy sigue ahí para cuando quieras desplegar a mano. Y si algún día la llave de GitHub acaba donde no debe, lo peor que puede pasar es un despliegue de más.
