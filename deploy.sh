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
