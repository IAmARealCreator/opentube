#!/bin/sh
# Single-container runtime for OpenTube.
#
# Starts everything the platform normally spreads across docker-compose
# (PostgreSQL, Redis/Valkey, migrations, FFmpeg worker, API + SPA server)
# inside one container, then keeps the API process in the foreground so the
# platform health check probes the port it exposes.
#
# Set DATABASE_URL / REDIS_URL to use managed services instead of the
# embedded ones (for example a Supabase Postgres connection string).
set -eu

log() { printf '[opentube] %s\n' "$*"; }

DATA_DIR="${OPENTUBE_DATA_DIR:-/app/data}"
export STORAGE_ROOT="${STORAGE_ROOT:-$DATA_DIR/storage}"
export FRONTEND_DIST="${FRONTEND_DIST:-/app/apps/frontend/dist}"
export NODE_ENV="${NODE_ENV:-production}"
export BACKEND_PORT="${PORT:-3000}"
export WORKER_HEALTH_PORT="${WORKER_HEALTH_PORT:-3002}"
export COOKIE_SECURE="${COOKIE_SECURE:-false}"

mkdir -p "$DATA_DIR" "$STORAGE_ROOT"

if [ -z "${VIEW_HASH_SECRET:-}" ]; then
  VIEW_HASH_SECRET="$(node -e 'process.stdout.write(require("node:crypto").randomBytes(32).toString("hex"))')"
  export VIEW_HASH_SECRET
fi

pg_tool() {
  tool="$1"
  if command -v "$tool" >/dev/null 2>&1; then
    command -v "$tool"
    return 0
  fi
  for candidate in /usr/libexec/postgresql*/"$tool" /usr/lib/postgresql/*/bin/"$tool" /usr/bin/"$tool"; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

PG_PID=""

if [ -z "${DATABASE_URL:-}" ]; then
  PGDATA_DIR="$DATA_DIR/pgdata"
  SOCKET_DIR="$DATA_DIR/pgsock"
  INITDB="$(pg_tool initdb)" || { log "postgres initdb binary not found"; exit 1; }
  POSTGRES_BIN="$(pg_tool postgres)" || { log "postgres server binary not found"; exit 1; }
  PG_ISREADY="$(pg_tool pg_isready)" || { log "postgres pg_isready binary not found"; exit 1; }

  mkdir -p "$PGDATA_DIR" "$SOCKET_DIR"

  if [ ! -s "$PGDATA_DIR/PG_VERSION" ]; then
    log "initialising embedded PostgreSQL cluster in $PGDATA_DIR"
    if ! "$INITDB" -D "$PGDATA_DIR" -U opentube --auth=trust --encoding=UTF8 --locale=C \
         >"$DATA_DIR/initdb.log" 2>&1; then
      log "initdb failed"
      tail -n 40 "$DATA_DIR/initdb.log" 2>/dev/null || true
      exit 1
    fi
  fi

  log "starting embedded PostgreSQL on 127.0.0.1:5432"
  "$POSTGRES_BIN" -D "$PGDATA_DIR" \
    -c listen_addresses=127.0.0.1 \
    -c port=5432 \
    -c unix_socket_directories="$SOCKET_DIR" \
    -c shared_buffers=64MB \
    -c max_connections=25 \
    -c fsync=off \
    -c synchronous_commit=off \
    -c full_page_writes=off \
    -c log_min_messages=WARNING \
    >>"$DATA_DIR/postgres.log" 2>&1 &
  PG_PID=$!

  ready=0
  tries=0
  while [ "$tries" -lt 60 ]; do
    if ! kill -0 "$PG_PID" 2>/dev/null; then
      break
    fi
    if "$PG_ISREADY" -h 127.0.0.1 -p 5432 -q >/dev/null 2>&1; then
      ready=1
      break
    fi
    tries=$((tries + 1))
    sleep 1
  done

  if [ "$ready" -ne 1 ]; then
    log "embedded PostgreSQL failed to start"
    tail -n 40 "$DATA_DIR/postgres.log" 2>/dev/null || true
    exit 1
  fi
  log "embedded PostgreSQL is accepting connections"

  CREATEDB="$(pg_tool createdb)" || { log "postgres createdb binary not found"; exit 1; }
  "$CREATEDB" -h 127.0.0.1 -p 5432 -U opentube opentube >/dev/null 2>&1 || true
  export DATABASE_URL="postgresql://opentube@127.0.0.1:5432/opentube?schema=public&connection_limit=10"
else
  log "using external PostgreSQL from DATABASE_URL"
fi

if [ -z "${REDIS_URL:-}" ]; then
  REDIS_SERVER="$(command -v redis-server || command -v valkey-server || true)"
  if [ -z "$REDIS_SERVER" ]; then
    log "no redis-server binary found"
    exit 1
  fi
  log "starting embedded Redis on 127.0.0.1:6379"
  "$REDIS_SERVER" \
    --bind 127.0.0.1 \
    --port 6379 \
    --dir "$DATA_DIR" \
    --save '' \
    --appendonly no \
    --maxmemory 96mb \
    --maxmemory-policy noeviction \
    --daemonize yes
  export REDIS_URL="redis://127.0.0.1:6379"
else
  log "using external Redis from REDIS_URL"
fi

log "applying database migrations"
attempt=1
while :; do
  if ./node_modules/.bin/prisma migrate deploy --schema apps/backend/prisma/schema.prisma; then
    break
  fi
  if [ "$attempt" -ge 5 ]; then
    log "database migrations failed after $attempt attempts"
    exit 1
  fi
  attempt=$((attempt + 1))
  sleep 3
done

log "starting video worker"
node apps/worker/dist/worker.js &
WORKER_PID=$!

log "starting API + web server on port $BACKEND_PORT"
node apps/backend/dist/server.js &
BACKEND_PID=$!

shutdown() {
  log "shutting down"
  kill -TERM "$BACKEND_PID" "$WORKER_PID" 2>/dev/null || true
  if [ -n "$PG_PID" ]; then
    kill -TERM "$PG_PID" 2>/dev/null || true
  fi
  wait 2>/dev/null || true
  exit 0
}
trap shutdown TERM INT

wait "$BACKEND_PID" || true
log "API server exited; stopping worker"
kill -TERM "$WORKER_PID" 2>/dev/null || true
exit 1
