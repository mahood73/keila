#!/bin/sh
# Disposable startup acceptance only: no subscriber data or mail sends.
set -eu
image=${1:?Usage: sh ops/smoke-image.sh IMAGE}
postgres='postgres:17.11-alpine@sha256:b0f9560a2de083e2cc7382e75f808c7381a32852a7ec49117deedb300e552b24'
name="keila-image-smoke-$$"
app="$name-app"
db="$name-db"
env_file=$(mktemp)
cleanup() {
  docker rm -f -v "$app" "$db" >/dev/null 2>&1 || true
  docker network rm "$name" >/dev/null 2>&1 || true
  rm -f "$env_file"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

[ "$(docker image inspect "$image" --format '{{.Os}}/{{.Architecture}}')" = linux/arm64 ]
docker pull --platform linux/arm64 "$postgres" >/dev/null
docker network create --internal "$name" >/dev/null
[ "$(docker network inspect "$name" --format '{{.Internal}}')" = true ]
docker run -d --name "$db" --network "$name" --network-alias db \
  --tmpfs /var/lib/postgresql/data \
  -e POSTGRES_USER=keila -e POSTGRES_DB=keila \
  -e POSTGRES_PASSWORD=disposable-smoke-only "$postgres" >/dev/null

attempt=0
until docker exec "$db" pg_isready -U keila -d keila >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  [ "$attempt" -lt 60 ] || { echo 'Postgres startup timed out' >&2; exit 1; }
  sleep 1
done

chmod 600 "$env_file"
{
  echo 'DB_URL=postgres://keila:disposable-smoke-only@db/keila'
  printf 'SECRET_KEY_BASE='
  od -An -N64 -tx1 /dev/urandom | tr -d ' \n'
  printf '\n'
  echo 'KEILA_USER=smoke@example.invalid'
  echo 'KEILA_PASSWORD=disposable-smoke-password-only'
  echo 'URL_HOST=localhost'
  echo 'URL_SCHEMA=http'
  echo 'URL_PORT=4000'
  echo 'DISABLE_REGISTRATION=true'
  echo 'DISABLE_UPDATE_CHECKS=true'
  echo 'DISABLE_TZDATA_UPDATES=true'
  echo 'MAILER_SMTP_HOST=127.0.0.1'
  echo 'MAILER_SMTP_PORT=2525'
  echo 'MAILER_SMTP_FROM_EMAIL=smoke@example.invalid'
  echo 'MAILER_SMTP_AUTH_METHOD=none'
  echo 'MAILER_SMTP_TLS_MODE=none'
} > "$env_file"
docker run -d --name "$app" --network "$name" --env-file "$env_file" "$image" >/dev/null

wait_for_login() {
  attempt=0
  until docker exec "$app" wget -q -O /dev/null http://127.0.0.1:4000/auth/login >/dev/null 2>&1; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 90 ] || [ "$(docker inspect "$app" --format '{{.State.Running}}')" != true ]; then
      echo 'Keila startup failed; final application log lines:' >&2
      docker logs --tail 30 "$app" 2>&1 | tail -c 4000 >&2
      return 1
    fi
    sleep 1
  done
}
wait_for_login
migrations=$(docker exec "$db" psql -U keila -d keila -Atc 'select count(*) from schema_migrations')
[ "$migrations" -gt 0 ]
[ "$(docker exec "$db" psql -U keila -d keila -Atc 'select count(*) from mailings_campaigns')" = 0 ]
docker restart "$app" >/dev/null
wait_for_login
[ "$(docker exec "$db" psql -U keila -d keila -Atc 'select count(*) from schema_migrations')" = "$migrations" ]
echo "ARM64 smoke passed: login endpoint, $migrations migrations, zero campaigns, application restart."
