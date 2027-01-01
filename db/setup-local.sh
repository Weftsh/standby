#!/usr/bin/env bash
# Reproducible local Postgres setup for Standby (dev).
#
#   db/setup-local.sh
#
# Idempotent and re-runnable: installs Postgres if missing, starts the
# local cluster if it is down, creates the `standby` role and the
# `standby` dev database if missing, and applies db/schema.sql.
# Everything the gateway needs locally:
#   role     standby / password standby (LOGIN, CREATEDB — CREATEDB is
#            a local-dev convenience so check.sh and smoke can create
#            throwaway databases; never grant it outside dev)
#   database standby (owner standby)
#   URL      postgresql://standby:standby@127.0.0.1:5432/standby
#
# check.sh calls this script on every run as its ensure step.
set -euo pipefail
cd "$(dirname "$0")"

SUDO=""
if [ "$(id -u)" != "0" ]; then
  if command -v sudo >/dev/null 2>&1; then SUDO="sudo"; else
    echo "setup-local: need root or sudo to install/start Postgres" >&2; exit 1
  fi
fi

# 1. Install (Ubuntu/Debian apt path).
if ! command -v psql >/dev/null 2>&1; then
  echo "setup-local: installing postgresql + libpq-dev"
  $SUDO apt-get update -qq
  DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq postgresql libpq-dev
fi

# 2. Start the cluster if it is not accepting connections.
if ! pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1; then
  echo "setup-local: starting Postgres cluster"
  if command -v pg_lsclusters >/dev/null 2>&1; then
    VER=$(pg_lsclusters --porcelain 2>/dev/null | awk -F: '$3 != "online" {print $1; exit}')
    [ -n "$VER" ] && $SUDO pg_ctlcluster "$VER" main start || true
  fi
  if ! pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1; then
    $SUDO service postgresql start || true
  fi
  for i in $(seq 1 30); do
    pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1 && break
    sleep 1
  done
fi
pg_isready -h 127.0.0.1 -p 5432 >/dev/null 2>&1 || { echo "setup-local: Postgres did not come up" >&2; exit 1; }

# 3. Role + dev database (as the postgres superuser, idempotent).
as_postgres() {
  if [ "$(id -u)" = "0" ]; then su postgres -c "$1"; else sudo -u postgres bash -c "$1"; fi
}
as_postgres "psql -v ON_ERROR_STOP=1 -q" <<'SQL'
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'standby') THEN
    CREATE ROLE standby LOGIN PASSWORD 'standby' CREATEDB;
  END IF;
END $$;
SQL
if ! as_postgres "psql -tAc \"SELECT 1 FROM pg_database WHERE datname = 'standby'\"" | grep -q 1; then
  as_postgres "createdb -O standby standby"
fi

# 4. Schema on the dev database.
PGPASSWORD=standby psql -h 127.0.0.1 -U standby -d standby -v ON_ERROR_STOP=1 -q -f schema.sql

echo "setup-local: Postgres ready — postgresql://standby:standby@127.0.0.1:5432/standby"
