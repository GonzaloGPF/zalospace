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
