#!/usr/bin/env bash
set -euo pipefail

export LC_ALL=C
unset PGDATABASE PGHOST PGHOSTADDR PGPASSFILE PGPASSWORD PGPORT
unset PGSERVICE PGSERVICEFILE PGUSER PGOPTIONS

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_DIR="$ROOT_DIR/supabase/migrations"
VERIFICATION_DIR="$ROOT_DIR/supabase/verification"
TEMP_DIR=""
DATA_DIR=""
SOCKET_DIR=""
POSTMASTER_LOG=""
ACTIVE_CHILD_PID=""
PG_BIN_DIR=""
INITDB=""
PG_CTL=""
PSQL=""
PG_DUMP=""
PG_RESTORE=""
CREATEDB=""
PG_PORT=5432

# CI runs the suite as parallel parts on separate runners. Every part replays the
# same migrations. "history" adds the released-predecessor restore proofs inside
# the replay, "drift" runs the rolled-back catalog drift refusals and "current"
# runs everything else. The default runs every part in one cluster.
SUITE_PART="${KOARYU_DB_SUITE_PART:-all}"
case "$SUITE_PART" in
  all | current | drift | history) ;;
  *)
    echo "ERROR: KOARYU_DB_SUITE_PART must be all, current, drift or history." >&2
    exit 2
    ;;
esac
part_enabled() {
  [[ "$SUITE_PART" == all || "$SUITE_PART" == "$1" ]]
}

cleanup() {
  local original_status=$?
  local cleanup_failed=0

  trap - EXIT
  trap '' INT TERM
  set +e

  if [[ -n "$PG_CTL" && -n "$DATA_DIR" && -s "$DATA_DIR/postmaster.pid" ]]; then
    echo "Stopping ephemeral PostgreSQL cluster..."
    "$PG_CTL" -D "$DATA_DIR" -m fast -t 10 -w stop >/dev/null 2>&1
    if [[ $? -ne 0 && -s "$DATA_DIR/postmaster.pid" ]]; then
      "$PG_CTL" -D "$DATA_DIR" -m immediate -t 10 -w stop >/dev/null 2>&1
    fi
    if [[ -s "$DATA_DIR/postmaster.pid" ]]; then
      echo "ERROR: PostgreSQL did not stop; inspect $DATA_DIR before removing it." >&2
      cleanup_failed=1
    fi
  fi

  if [[ -n "$TEMP_DIR" ]]; then
    case "$TEMP_DIR" in
      /tmp/koaryu-pg.*)
        if [[ $cleanup_failed -eq 0 ]]; then
          rm -rf -- "$TEMP_DIR"
          if [[ -e "$TEMP_DIR" ]]; then
            echo "ERROR: Failed to remove ephemeral PostgreSQL directory: $TEMP_DIR" >&2
            cleanup_failed=1
          fi
        fi
        ;;
      *)
        echo "ERROR: Refusing to remove unexpected temporary path: $TEMP_DIR" >&2
        cleanup_failed=1
        ;;
    esac
  fi

  if [[ $original_status -eq 0 && $cleanup_failed -ne 0 ]]; then
    original_status=1
  fi
  exit "$original_status"
}

on_interrupt() {
  local signal="$1"
  local child_pid="$ACTIVE_CHILD_PID"

  trap - INT TERM
  echo "Interrupted by $signal; cleaning up the ephemeral PostgreSQL cluster." >&2

  if [[ -n "$child_pid" ]]; then
    kill -s "$signal" "$child_pid" >/dev/null 2>&1 || true
    wait "$child_pid" >/dev/null 2>&1 || true
    ACTIVE_CHILD_PID=""
  fi

  if [[ "$signal" == "INT" ]]; then
    exit 130
  fi
  exit 143
}

trap cleanup EXIT
trap 'on_interrupt INT' INT
trap 'on_interrupt TERM' TERM

run_interruptible() {
  local status=0

  (
    trap - INT TERM
    exec "$@"
  ) <&0 &
  ACTIVE_CHILD_PID=$!
  if wait "$ACTIVE_CHILD_PID"; then
    status=0
  else
    status=$?
  fi
  ACTIVE_CHILD_PID=""
  return "$status"
}

is_postgres_17_binary() {
  local binary_path="$1"
  local version_output=""

  if [[ ! -x "$binary_path" ]]; then
    return 1
  fi
  version_output="$("$binary_path" --version 2>/dev/null)" || return 1
  [[ "$version_output" =~ (^|[^0-9])17\.[0-9] ]]
}

is_postgres_17_bindir() {
  local bindir="$1"
  local binary=""

  for binary in initdb pg_ctl psql; do
    if ! is_postgres_17_binary "$bindir/$binary"; then
      return 1
    fi
  done
  return 0
}

append_candidate_bindir() {
  local candidate="$1"
  local existing=""

  if [[ -z "$candidate" ]]; then
    return
  fi
  for existing in "${candidate_bindirs[@]-}"; do
    if [[ "$existing" == "$candidate" ]]; then
      return
    fi
  done
  candidate_bindirs+=("$candidate")
}

if [[ "$(id -u)" -eq 0 ]]; then
  echo "ERROR: PostgreSQL refuses to initialize or run a cluster as root." >&2
  echo "Run this verifier as an unprivileged operating-system user." >&2
  exit 1
fi

candidate_bindirs=()
if [[ -n "${KOARYU_PG_BIN_DIR:-}" ]]; then
  append_candidate_bindir "$KOARYU_PG_BIN_DIR"
else
  if command -v initdb >/dev/null 2>&1; then
    append_candidate_bindir "$(dirname "$(command -v initdb)")"
  fi
  if command -v pg_config >/dev/null 2>&1; then
    append_candidate_bindir "$(pg_config --bindir 2>/dev/null || true)"
  fi
  append_candidate_bindir "/opt/homebrew/opt/postgresql@17/bin"
  append_candidate_bindir "/usr/local/opt/postgresql@17/bin"
  append_candidate_bindir "/usr/lib/postgresql/17/bin"
fi

for candidate_bindir in "${candidate_bindirs[@]-}"; do
  if is_postgres_17_bindir "$candidate_bindir"; then
    PG_BIN_DIR="$candidate_bindir"
    break
  fi
done

if [[ -z "$PG_BIN_DIR" ]]; then
  echo "ERROR: A complete PostgreSQL 17 toolchain (initdb, pg_ctl, and psql) was not found." >&2
  if [[ -n "${KOARYU_PG_BIN_DIR:-}" ]]; then
    echo "KOARYU_PG_BIN_DIR does not contain three working PostgreSQL 17 binaries: $KOARYU_PG_BIN_DIR" >&2
  else
    echo "Put PostgreSQL 17 first on PATH or set KOARYU_PG_BIN_DIR to its bin directory." >&2
  fi
  exit 127
fi

INITDB="$PG_BIN_DIR/initdb"
PG_CTL="$PG_BIN_DIR/pg_ctl"
PSQL="$PG_BIN_DIR/psql"
PG_DUMP="$PG_BIN_DIR/pg_dump"
PG_RESTORE="$PG_BIN_DIR/pg_restore"
CREATEDB="$PG_BIN_DIR/createdb"

for restore_binary in "$PG_DUMP" "$PG_RESTORE" "$CREATEDB"; do
  if ! is_postgres_17_binary "$restore_binary"; then
    echo "ERROR: The PostgreSQL 17 dump/restore toolchain is incomplete: $restore_binary" >&2
    exit 127
  fi
done

node "$ROOT_DIR/scripts/check-supabase-contract-inventory.mjs"

shopt -s nullglob
migration_files=("$MIGRATION_DIR"/*.sql)
verification_files=("$VERIFICATION_DIR"/*.sql)
shopt -u nullglob

if [[ ${#migration_files[@]} -eq 0 ]]; then
  echo "ERROR: No migration files found in $MIGRATION_DIR" >&2
  exit 1
fi
if [[ ${#verification_files[@]} -eq 0 ]]; then
  echo "ERROR: No contract files found in $VERIFICATION_DIR" >&2
  exit 1
fi
if [[ ${#migration_files[@]} -ne 157 ]]; then
  echo "ERROR: Expected the canonical 157-migration chain, found ${#migration_files[@]}." >&2
  exit 1
fi
if [[ ${#verification_files[@]} -ne 78 ]]; then
  echo "ERROR: Expected the canonical 78-contract inventory, found ${#verification_files[@]}." >&2
  exit 1
fi
if [[ ! -f "$VERIFICATION_DIR/schedule_window_read_contract.sql" ]]; then
  echo "ERROR: The schedule-window contract is missing from the verified inventory." >&2
  exit 1
fi

umask 077
echo "[source setup] CHECK exact retained V57 source bodies"
run_interruptible python3 "$ROOT_DIR/scripts/test_v57_retained_function_verification.py"
run_interruptible python3 "$ROOT_DIR/scripts/check-v57-retained-source.py"
echo "[source setup] PASS exact retained V57 source bodies"

# PostgreSQL rejects long Unix socket paths, so this must not inherit a long
# workspace-specific TMPDIR.
TEMP_DIR="$(mktemp -d /tmp/koaryu-pg.XXXXXX)"
DATA_DIR="$TEMP_DIR/data"
SOCKET_DIR="$TEMP_DIR/socket"
POSTMASTER_LOG="$TEMP_DIR/postmaster.log"
mkdir -p "$SOCKET_DIR"

echo "Initializing ephemeral PostgreSQL 17 cluster..."
# Avoid consuming the host's finite SysV shared-memory identifier pool. Writing
# this through initdb makes the setting durable for the subsequent pg_ctl start.
if ! run_interruptible "$INITDB" \
  -D "$DATA_DIR" \
  --username=postgres \
  --encoding=UTF8 \
  --no-locale \
  --auth-local=trust \
  --auth-host=reject \
  -c shared_memory_type=mmap \
  --no-instructions; then
  echo "ERROR: initdb failed for the ephemeral cluster at $DATA_DIR" >&2
  exit 1
fi

echo "Starting PostgreSQL on private socket $SOCKET_DIR..."
if ! run_interruptible "$PG_CTL" \
  -D "$DATA_DIR" \
  -l "$POSTMASTER_LOG" \
  -o "-F -c listen_addresses= -c unix_socket_directories=$SOCKET_DIR -c port=$PG_PORT" \
  -t 15 \
  -w start; then
  echo "ERROR: PostgreSQL failed to start. Postmaster log follows:" >&2
  if [[ -f "$POSTMASTER_LOG" ]]; then
    sed -n '1,240p' "$POSTMASTER_LOG" >&2
  else
    echo "(no postmaster log was created)" >&2
  fi
  exit 1
fi

psql_args=(
  --host="$SOCKET_DIR"
  --port="$PG_PORT"
  --username=postgres
  --dbname=postgres
  --no-password
  --no-psqlrc
  --set=ON_ERROR_STOP=1
  --echo-errors
  --quiet
)

echo "[bootstrap] CHECK pgcrypto availability"
if run_interruptible "$PSQL" "${psql_args[@]}" <<'SQL'
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_available_extensions
    WHERE name = 'pgcrypto'
  ) THEN
    RAISE EXCEPTION 'PostgreSQL 17 pgcrypto extension files are unavailable';
  END IF;
END
$$;
SQL
then
  echo "[bootstrap] PASS pgcrypto availability"
else
  status=$?
  echo "[bootstrap] FAIL pgcrypto availability (psql exit $status)" >&2
  echo "ERROR: Install the PostgreSQL 17 contrib/pgcrypto package for this toolchain." >&2
  exit "$status"
fi

echo "[bootstrap] RUN Supabase compatibility shim"
if run_interruptible "$PSQL" "${psql_args[@]}" <<'SQL'
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supabase_auth_admin') THEN
    CREATE ROLE supabase_auth_admin NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN NOINHERIT BYPASSRLS;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticator') THEN
    CREATE ROLE authenticator NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supabase_admin') THEN
    CREATE ROLE supabase_admin NOLOGIN NOINHERIT;
  END IF;
END
$$;

GRANT anon, authenticated, service_role TO authenticator;

-- Supabase installs extensions into a dedicated `extensions` schema and puts it
-- on the database search_path. `gen_random_uuid()` is native from PostgreSQL 13
-- so the migrations pass without this, but `digest()` is pgcrypto-only and the
-- student-import contract calls it.
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
GRANT USAGE ON SCHEMA extensions TO anon, authenticated, service_role;
-- Takes effect for the subsequent psql invocations that run the migrations
-- and contracts, which is where digest() is actually resolved.
ALTER DATABASE postgres SET search_path TO "$user", public, extensions;

-- This ACL profile deliberately matches no Supabase project exactly. Older
-- projects grant ALL on tables, functions and sequences; newly provisioned
-- ones can have automatic Data API grants switched off altogether. CRUD is
-- the middle ground that lets this repository's contracts run, which means
-- privilege assertions are the one class of contract this harness cannot
-- settle -- in either direction. See docs/operator-tooling.md.
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role, supabase_auth_admin;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES
  TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES
  TO anon, authenticated, service_role;

CREATE SCHEMA auth AUTHORIZATION supabase_admin;
CREATE TABLE auth.users (
  id UUID PRIMARY KEY,
  aud VARCHAR(255),
  role VARCHAR(255),
  email VARCHAR(255),
  raw_app_meta_data JSONB,
  raw_user_meta_data JSONB,
  email_confirmed_at TIMESTAMPTZ,
  last_sign_in_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ,
  updated_at TIMESTAMPTZ
);

CREATE FUNCTION auth.uid()
RETURNS UUID
LANGUAGE sql
STABLE
AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::UUID
$$;

CREATE FUNCTION auth.role()
RETURNS TEXT
LANGUAGE sql
STABLE
AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.role', true), '')
$$;

CREATE FUNCTION auth.email()
RETURNS TEXT
LANGUAGE sql
STABLE
AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.email', true), '')
$$;

GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION auth.uid(), auth.role(), auth.email()
  TO anon, authenticated, service_role;

CREATE SCHEMA storage AUTHORIZATION supabase_admin;
CREATE TABLE storage.buckets (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL UNIQUE,
  public BOOLEAN NOT NULL DEFAULT false,
  file_size_limit BIGINT,
  allowed_mime_types TEXT[]
);

CREATE SCHEMA supabase_migrations AUTHORIZATION supabase_admin;
CREATE TABLE supabase_migrations.schema_migrations (
  version TEXT PRIMARY KEY,
  statements TEXT[] NOT NULL DEFAULT '{}',
  name TEXT
);
SQL
then
  echo "[bootstrap] PASS Supabase compatibility shim"
else
  status=$?
  echo "[bootstrap] FAIL Supabase compatibility shim (psql exit $status)" >&2
  exit "$status"
fi

migration_total=${#migration_files[@]}
migration_index=0
for migration_file in "${migration_files[@]}"; do
  migration_index=$((migration_index + 1))
  migration_filename="$(basename "$migration_file")"
  if [[ ! "$migration_filename" =~ ^([0-9]{14})_([A-Za-z0-9_]+)\.sql$ ]]; then
    echo "[migration $migration_index/$migration_total] FAIL invalid migration filename: $migration_filename" >&2
    exit 1
  fi
  migration_version="${BASH_REMATCH[1]}"
  migration_name="${BASH_REMATCH[2]}"

  if part_enabled history && [[ "$migration_filename" == "20260825042838_schedule_window_read_rpc.sql" ]]; then
    echo "[restored Payments V25] RUN V24 dump/restore then schedule migrations 118-119 and Payments migration 120"
    if run_interruptible bash \
      "$ROOT_DIR/scripts/verify-v24-v25-restore-contract.sh" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"; then
      echo "[restored Payments V25] PASS exact V24, schedule V25, and Payments V25 compatibility chain"
    else
      status=$?
      echo "[restored Payments V25] FAIL V24 through Payments V25 combined restore chain (exit $status)" >&2
      exit "$status"
    fi
  fi

  if [[ "$migration_filename" == "20260826030249_payments_adjustment_convergence.sql" ]]; then
    echo "[historical generation backfill] RUN generation-2 predecessor fixture"
    if run_interruptible "$PSQL" "${psql_args[@]}" <<'SQL'
INSERT INTO auth.users (
    id, aud, role, email, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) VALUES (
    '00000000-0000-4000-8000-000000009501'::UUID,
    'authenticated',
    'authenticated',
    'historical-generation-owner@example.invalid',
    '{}'::JSONB,
    '{}'::JSONB,
    now(),
    now()
);

INSERT INTO public.studios (id, name, slug, owner_id)
VALUES (
    '00000000-0000-4000-8000-000000009502'::UUID,
    'Historical Generation Backfill Contract',
    'historical-generation-backfill-contract',
    '00000000-0000-4000-8000-000000009501'::UUID
);

INSERT INTO public.studio_payment_accounts (
    studio_id,
    stripe_connected_account_id,
    status,
    charges_enabled,
    payouts_enabled,
    details_submitted,
    metadata
) VALUES (
    '00000000-0000-4000-8000-000000009502'::UUID,
    'acct_HistoricalGenerationBackfill2',
    'charges_enabled',
    true,
    true,
    true,
    '{"connect_account_generation":2}'::JSONB
);

INSERT INTO public.billing_payers (id, studio_id, display_name)
VALUES (
    '00000000-0000-4000-8000-000000009503'::UUID,
    '00000000-0000-4000-8000-000000009502'::UUID,
    'Historical Generation Payer'
);

INSERT INTO public.billing_payments (
    id,
    studio_id,
    payer_id,
    stripe_payment_intent_id,
    stripe_charge_id,
    stripe_account_id,
    status,
    amount_cents,
    currency,
    processed_at
) VALUES (
    '00000000-0000-4000-8000-000000009504'::UUID,
    '00000000-0000-4000-8000-000000009502'::UUID,
    '00000000-0000-4000-8000-000000009503'::UUID,
    'pi_HistoricalGenerationBackfill2',
    'ch_HistoricalGenerationBackfill2',
    'acct_HistoricalGenerationBackfill2',
    'succeeded',
    100,
    'usd',
    now()
);

INSERT INTO public.billing_payments (
    id,
    studio_id,
    payer_id,
    status,
    amount_cents,
    currency,
    idempotency_key,
    processed_at
) VALUES (
    '00000000-0000-4000-8000-000000009507'::UUID,
    '00000000-0000-4000-8000-000000009502'::UUID,
    '00000000-0000-4000-8000-000000009503'::UUID,
    'externally_recorded',
    100,
    'usd',
    'historical-ordinary-null-reason',
    now()
);

INSERT INTO public.billing_refunds (
    id,
    studio_id,
    payment_id,
    stripe_refund_id,
    stripe_charge_id,
    stripe_payment_intent_id,
    stripe_account_id,
    amount_cents,
    status
) VALUES (
    '00000000-0000-4000-8000-000000009505'::UUID,
    '00000000-0000-4000-8000-000000009502'::UUID,
    '00000000-0000-4000-8000-000000009504'::UUID,
    're_HistoricalGenerationBackfill2',
    'ch_HistoricalGenerationBackfill2',
    'pi_HistoricalGenerationBackfill2',
    'acct_HistoricalGenerationBackfill2',
    25,
    'succeeded'
);

INSERT INTO public.billing_disputes (
    id,
    studio_id,
    payment_id,
    stripe_dispute_id,
    stripe_charge_id,
    stripe_payment_intent_id,
    stripe_account_id,
    amount_cents,
    status
) VALUES (
    '00000000-0000-4000-8000-000000009506'::UUID,
    '00000000-0000-4000-8000-000000009502'::UUID,
    '00000000-0000-4000-8000-000000009504'::UUID,
    'dp_HistoricalGenerationBackfill2',
    'ch_HistoricalGenerationBackfill2',
    'pi_HistoricalGenerationBackfill2',
    'acct_HistoricalGenerationBackfill2',
    100,
    'needs_response'
);
SQL
    then
      echo "[historical generation backfill] PASS generation-2 predecessor fixture"
    else
      status=$?
      echo "[historical generation backfill] FAIL generation-2 predecessor fixture (psql exit $status)" >&2
      exit "$status"
    fi

    if part_enabled history; then
      echo "[restored V26] RUN V25 dump/restore then migration 121"
      if run_interruptible bash \
        "$ROOT_DIR/scripts/verify-v25-v26-restore-contract.sh" \
        "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
        "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"; then
        echo "[restored V26] PASS V25 dump/restore then migration 121"
      else
        status=$?
        echo "[restored V26] FAIL V25 dump/restore then migration 121 (exit $status)" >&2
        exit "$status"
      fi
    fi
  fi

  if part_enabled history && [[ "$migration_filename" == "20260826051527_billing_provider_operations_and_payer_consent.sql" ]]; then
    echo "[restored V27] RUN V26 dump/restore then migration 122"
    if run_interruptible bash \
      "$ROOT_DIR/scripts/verify-v26-v27-restore-contract.sh" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"; then
      echo "[restored V27] PASS V26 dump/restore then migration 122"
    else
      status=$?
      echo "[restored V27] FAIL V26 dump/restore then migration 122 (exit $status)" >&2
      exit "$status"
    fi
  fi

  if part_enabled history && [[ "$migration_filename" == "20260826073728_billing_provider_operation_steps.sql" ]]; then
    echo "[restored V28] RUN V27 dump/restore then migration 123"
    if run_interruptible bash \
      "$ROOT_DIR/scripts/verify-v27-v28-restore-contract.sh" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"; then
      echo "[restored V28] PASS V27 dump/restore then migration 123"
    else
      status=$?
      echo "[restored V28] FAIL V27 dump/restore then migration 123 (exit $status)" >&2
      exit "$status"
    fi
  fi

  if part_enabled history && [[ "$migration_filename" == "20260826102840_enrollment_period_safe_transitions.sql" ]]; then
    echo "[restored V29] RUN V28 dump/restore then migration 124"
    if run_interruptible bash \
      "$ROOT_DIR/scripts/verify-v28-v29-restore-contract.sh" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"; then
      echo "[restored V29] PASS V28 dump/restore then migration 124"
    else
      status=$?
      echo "[restored V29] FAIL V28 dump/restore then migration 124 (exit $status)" >&2
      exit "$status"
    fi
  fi

  if part_enabled history && [[ "$migration_filename" == "20260826155911_payments_workflow_catalog_and_replay_repairs.sql" ]]; then
    echo "[restored V30] RUN V29 dump/restore then migration 125"
    if run_interruptible bash \
      "$ROOT_DIR/scripts/verify-v29-v30-restore-contract.sh" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"; then
      echo "[restored V30] PASS V29 dump/restore then migration 125"
    else
      status=$?
      echo "[restored V30] FAIL V29 dump/restore then migration 125 (exit $status)" >&2
      exit "$status"
    fi
  fi

  if part_enabled history && [[ "$migration_filename" == "20260826185651_payment_refund_payer_sync_resource_ownership.sql" ]]; then
    echo "[restored V31-V37] RUN one V31 business proof with declared forward continuation"
    if run_interruptible bash \
      "$ROOT_DIR/scripts/verify-v30-v37-restore-contract.sh" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"; then
      echo "[restored V31-V37] PASS exact restored catalogs, readiness and trigger guard"
    else
      status=$?
      echo "[restored V31-V37] FAIL restored continuation (exit $status)" >&2
      exit "$status"
    fi
  fi

  if part_enabled history && [[ "$migration_filename" == "20260908080420_student_membership_preservation_v39.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v38-v39-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260908133504_rank_history_command_ownership_v40.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v39-v40-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260908183744_serialize_billing_payer_balance_v41.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v40-v41-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260910084231_independent_program_joining_dates_v42.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v41-v42-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260910093958_external_payment_command_ownership_v43.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v42-v43-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260910135133_local_plan_write_ownership_v44.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v43-v44-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260910185031_student_import_retry_ownership_v45.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v44-v45-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" \
      "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260914033337_refund_projection_recovery_v46.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v45-v46-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260914055301_refund_completion_locking_v47.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v46-v47-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi

  if part_enabled history && [[ "$migration_filename" == "20260920035023_enrollment_activation_execution_v48.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v47-v48-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if part_enabled history && [[ "$migration_filename" == "20260920052705_subscription_unknown_terms_v49.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v48-v49-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if part_enabled history && [[ "$migration_filename" == "20260920154441_billing_due_date_facts_v50.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v49-v50-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if part_enabled history && [[ "$migration_filename" == "20260925030000_invoice_closeout_lock_order_v51.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v50-v51-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if part_enabled history && [[ "$migration_filename" == "20260926194918_lead_commands_v52.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v51-v52-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if part_enabled history && [[ "$migration_filename" == "20260929152445_dashboard_roster_inactivity_v53.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v52-v53-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if part_enabled history && [[ "$migration_filename" == "20260930024404_student_profile_qa_v54.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v53-v54-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if part_enabled history && [[ "$migration_filename" == "20260930192626_converted_lead_enrollment_v55.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v54-v55-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if part_enabled history && [[ "$migration_filename" == "20261004220435_missed_class_automation_v56.sql" ]]; then
    run_interruptible python3 "$ROOT_DIR/scripts/verify-v55-v56-restore-contract.py" \
      "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  fi
  if [[ "$migration_filename" == "20261005105341_automation_workflow_graph_v57.sql" ]]; then
    final_v57_migration_file="$migration_file"
    break
  fi
  echo "[migration $migration_index/$migration_total] RUN $migration_filename"
  if run_interruptible "$PSQL" "${psql_args[@]}" \
    --single-transaction \
    --file="$migration_file" \
    --command="INSERT INTO supabase_migrations.schema_migrations (version, name) VALUES ('$migration_version', '$migration_name');"; then
    echo "[migration $migration_index/$migration_total] PASS $migration_filename"
  else
    status=$?
    echo "[migration $migration_index/$migration_total] FAIL $migration_filename (psql exit $status)" >&2
    exit "$status"
  fi

  if [[ "$migration_filename" == "20260826155911_payments_workflow_catalog_and_replay_repairs.sql" ]]; then
    echo "[V30 focused contract] RUN replay and invoice closeout behavior"
    if run_interruptible "$PSQL" "${psql_args[@]}" \
      --file="$ROOT_DIR/supabase/verification/payments_workflow_replay_repairs.sql"; then
      echo "[V30 focused contract] PASS replay and invoice closeout behavior"
    else
      status=$?
      echo "[V30 focused contract] FAIL replay and invoice closeout behavior (exit $status)" >&2
      exit "$status"
    fi
    v30_readiness="$("$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT ready::TEXT || '|' || migration_count::TEXT || '|' || migration_head || '|' ||
       cardinality(security_failures)::TEXT || '|' || manifest_version
FROM public.koaryu_release_schema_preflight_v11();
" | tr -d '\r\n')"
    if [[ "$v30_readiness" != "true|125|20260826155911|0|release-db-attestation-v30" ]]; then
      v30_failures="$("$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT COALESCE(array_to_string(security_failures, ','), '')
FROM public.koaryu_release_schema_preflight_v11();
" | tr -d '\r\n')"
      echo "[V30 readiness] FAIL exact release state: $v30_readiness failures=$v30_failures" >&2
      exit 1
    fi
    v29_compat_readiness="$("$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT ready::TEXT || '|' || migration_count::TEXT || '|' || migration_head || '|' ||
       cardinality(security_failures)::TEXT || '|' || manifest_version
FROM public.koaryu_release_schema_preflight_v10();
" | tr -d '\r\n')"
    if [[ "$v29_compat_readiness" != "true|124|20260826102840|0|release-db-attestation-v29" ]]; then
      echo "[V29 compatibility] FAIL exact predecessor state: $v29_compat_readiness" >&2
      exit 1
    fi
    echo "[V30 readiness] PASS exact release and V29 compatibility states"
  fi

  if [[ "$migration_filename" == "20260826185651_payment_refund_payer_sync_resource_ownership.sql" ]]; then
    v31_readiness="$("$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT ready::TEXT || '|' || migration_count::TEXT || '|' || migration_head || '|' ||
       cardinality(security_failures)::TEXT || '|' || manifest_version
FROM public.koaryu_release_schema_preflight_v12();
" | tr -d '\r\n')"
    if [[ "$v31_readiness" != "true|126|20260826185651|0|release-db-attestation-v31" ]]; then
      v31_failures="$("$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT COALESCE(array_to_string(security_failures, ','), '')
FROM public.koaryu_release_schema_preflight_v12();
" | tr -d '\r\n')"
      echo "[V31 readiness] FAIL exact release state: $v31_readiness failures=$v31_failures" >&2
      exit 1
    fi
    v30_compat_readiness="$("$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT ready::TEXT || '|' || migration_count::TEXT || '|' || migration_head || '|' ||
       cardinality(security_failures)::TEXT || '|' || manifest_version
FROM public.koaryu_release_schema_preflight_v11();
" | tr -d '\r\n')"
    if [[ "$v30_compat_readiness" != "true|125|20260826155911|0|release-db-attestation-v30" ]]; then
      echo "[V30 compatibility] FAIL exact predecessor state: $v30_compat_readiness" >&2
      exit 1
    fi
    echo "[V31 readiness] PASS exact release and V30 compatibility states"
  fi

  if [[ "$migration_filename" == "20260826030249_payments_adjustment_convergence.sql" ]]; then
    echo "[historical generation backfill] RUN fail-closed result"
    historical_generation_state="$(
      "$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT
    COALESCE(payment.connect_account_generation::TEXT, '') || ':' ||
    payment.adjustment_reconciliation_required::TEXT || ':' ||
    payment.adjustment_reconciliation_reason_code || ':' ||
    COALESCE(refund.connect_account_generation::TEXT, '') || ':' ||
    refund.reconciliation_required::TEXT || ':' ||
    refund.reconciliation_reason_code || ':' ||
    COALESCE(dispute.connect_account_generation::TEXT, '') || ':' ||
    dispute.reconciliation_required::TEXT || ':' ||
    dispute.reconciliation_reason_code
FROM public.billing_payments AS payment
JOIN public.billing_refunds AS refund
  ON refund.payment_id = payment.id
JOIN public.billing_disputes AS dispute
  ON dispute.payment_id = payment.id
WHERE payment.id = '00000000-0000-4000-8000-000000009504'::UUID;
"
    )"
    historical_generation_state="$(printf '%s' "$historical_generation_state" | tr -d '\r\n')"
    expected_historical_generation_state=":true:historical_connect_generation_unknown::true:historical_connect_generation_unknown::true:historical_connect_generation_unknown"
    if [[ "$historical_generation_state" != "$expected_historical_generation_state" ]]; then
      echo "[historical generation backfill] FAIL fail-closed result: $historical_generation_state" >&2
      exit 1
    fi
    ordinary_payment_state="$(
      "$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT
    gross_paid_amount_cents::TEXT || ':' ||
    refunded_amount_cents::TEXT || ':' ||
    disputed_amount_cents::TEXT || ':' ||
    net_collected_amount_cents::TEXT || ':' ||
    refundable_amount_cents::TEXT || ':' ||
    adjustment_reconciliation_required::TEXT || ':' ||
    COALESCE(adjustment_reconciliation_reason_code, '')
FROM public.billing_payments
WHERE id = '00000000-0000-4000-8000-000000009507'::UUID;
"
    )"
    ordinary_payment_state="$(printf '%s' "$ordinary_payment_state" | tr -d '\r\n')"
    if [[ "$ordinary_payment_state" != "100:0:0:100:0:false:" ]]; then
      echo "[historical generation backfill] FAIL ordinary null-reason result: $ordinary_payment_state" >&2
      exit 1
    fi
    "$PSQL" "${psql_args[@]}" --quiet --command="
DELETE FROM public.studios
WHERE id = '00000000-0000-4000-8000-000000009502'::UUID;
DELETE FROM auth.users
WHERE id = '00000000-0000-4000-8000-000000009501'::UUID;
"
    echo "[historical generation backfill] PASS fail-closed result"
  fi

  if [[ "$migration_filename" == "20260823193155_revoke_public_function_execute.sql" ]]; then
    echo "[restored V23 recovery] RUN exact migration-116 failure tuple"
    if restored_v23_readiness="$(
      "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet <<'SQL'
BEGIN;

CREATE OR REPLACE FUNCTION private.koaryu_release_operational_manifest_v7()
RETURNS TEXT
LANGUAGE sql
STABLE
SET search_path = pg_catalog
SET "TimeZone" = 'UTC'
AS $restored_manifest_fixture$
SELECT 'f9ce359c0ebf12039e8dfcb5308cd193ac18aa05cea23dad5b9f5208b0c51233'::TEXT
$restored_manifest_fixture$;

SELECT ready::text || '|' || migration_count::text || '|' || migration_head || '|' ||
       array_to_string(pending_versions, ',') || '|' ||
       cardinality(security_failures)::text || '|' ||
       coalesce(array_to_string(security_failures, ','), '') || '|' ||
       manifest_version
FROM public.koaryu_release_schema_preflight_v4();

ROLLBACK;
SQL
    )"; then
      restored_v23_readiness="$(printf '%s' "$restored_v23_readiness" | tr -d '\r\n')"
    else
      status=$?
      echo "[restored V23 recovery] FAIL tuple acquisition (psql exit $status)" >&2
      exit "$status"
    fi
    if (
      cd "$ROOT_DIR"
      node --input-type=module --eval '
        import { EXPECTED_RESTORED_V23_PENDING_V24_OPERATIONAL_READINESS } from "./scripts/studio-comp-migration-rollout.mjs";
        if (process.argv[1] !== EXPECTED_RESTORED_V23_PENDING_V24_OPERATIONAL_READINESS) process.exit(1);
      ' "$restored_v23_readiness"
    ); then
      echo "[restored V23 recovery] PASS exact migration-116 failure tuple"
    else
      echo "[restored V23 recovery] FAIL exact migration-116 failure tuple" >&2
      exit 1
    fi
  fi
done

if [[ "$SUITE_PART" == history ]]; then
  # The component/race path below intentionally starts at V56. Bring only this
  # owned history database forward so the V60 and V61 restores remain reachable.
  for history_migration in \
    20261005105341_automation_workflow_graph_v57.sql \
    20261013013243_live_billing_authority_repairs_v58.sql \
    20261014083106_timezone_names_reference_v59.sql; do
    history_version="${history_migration%%_*}"
    history_name="${history_migration#*_}"
    history_name="${history_name%.sql}"
    run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction \
      --file="$MIGRATION_DIR/$history_migration" \
      --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('$history_version','$history_name');"
  done
  echo "[V60 history upgrade/restore] RUN retained V59 rows and missed-class gap continuation"
  run_interruptible python3 "$ROOT_DIR/scripts/verify-v59-v60-restore-contract.py" \
    "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction \
    --file="$MIGRATION_DIR/20261021093000_missed_class_gap_guards_v60.sql" \
    --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('20261021093000','missed_class_gap_guards_v60');"
  echo "[V61 history upgrade/restore] RUN retained V60 import rows and provenance/replay continuation"
  run_interruptible python3 "$ROOT_DIR/scripts/verify-v60-v61-restore-contract.py" \
    "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction \
    --file="$MIGRATION_DIR/20261022190000_student_import_identity_guard_v61.sql" \
    --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('20261022190000','student_import_identity_guard_v61');"
  echo "[V62 history upgrade/restore] RUN retained V61 rows and MCP connection continuation"
  run_interruptible python3 "$ROOT_DIR/scripts/verify-v61-v62-restore-contract.py" \
    "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
  echo "PASS: history part verified released-predecessor restore proofs through V56 and the V60/V61/V62 proofs on ephemeral PostgreSQL 17."
  exit 0
fi

echo "[V33 hash parity] RUN Python stable_hash versus SQL canonical bytes"
v33_sql_hashes="$($PSQL "${psql_args[@]}" --tuples-only --no-align --command="
SELECT private.billing_invoice_retry_base_hash_v33(
 '00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
 'in_v33','acct_v33',1)
UNION ALL
SELECT private.billing_invoice_retry_base_hash_v33(
 '10000000-0000-4000-8000-000000000001','10000000-0000-4000-8000-000000000002',
 E'in_escaped\\\\quote\"',E'acct_escaped\\\\quote\"',27);")"
V33_SQL_HASHES="$v33_sql_hashes" python3 - <<'PY'
import hashlib,json,os
vectors=[
 {"connect_account_generation":1,"invoice_id":"00000000-0000-4000-8000-000000000002","operation_type":"invoice.retry","stripe_connected_account_id":"acct_v33","stripe_invoice_id":"in_v33","studio_id":"00000000-0000-4000-8000-000000000001"},
 {"connect_account_generation":27,"invoice_id":"10000000-0000-4000-8000-000000000002","operation_type":"invoice.retry","stripe_connected_account_id":"acct_escaped\\quote\"","stripe_invoice_id":"in_escaped\\quote\"","studio_id":"10000000-0000-4000-8000-000000000001"},
]
expected=[hashlib.sha256(json.dumps(v,sort_keys=True,separators=(",",":")).encode()).hexdigest() for v in vectors]
raw_hashes=os.getenv("V33_SQL_HASHES")
if not raw_hashes:
    raise SystemExit("V33 SQL hash output is missing or empty")
actual=raw_hashes.splitlines()
if actual!=expected: raise SystemExit(f"V33 SQL/Python hash mismatch: {actual!r} != {expected!r}")
PY
echo "[V33 hash parity] PASS Python stable_hash versus SQL canonical bytes"

echo "[V33 concurrency] RUN reclaim-first, consent-first, and consent rollback"
v33_base_hash="$($PSQL "${psql_args[@]}" --tuples-only --no-align --command="
SELECT private.billing_invoice_retry_base_hash_v33(
 '33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000004',
 'in_v33_concurrency','acct_v33concurrency',1);")"
$PSQL "${psql_args[@]}" --quiet --command="
INSERT INTO auth.users(id,aud,role,email,raw_app_meta_data,raw_user_meta_data,created_at,updated_at) VALUES
 ('33000000-0000-4000-8000-000000000001','authenticated','authenticated','v33-concurrency-a@example.invalid','{}','{}',now(),now()),
 ('33000000-0000-4000-8000-000000000011','authenticated','authenticated','v33-concurrency-b@example.invalid','{}','{}',now(),now());
INSERT INTO public.studios(id,name,slug,owner_id) VALUES
 ('33000000-0000-4000-8000-000000000002','V33 concurrency','v33-concurrency','33000000-0000-4000-8000-000000000001');
INSERT INTO public.staff_roles(studio_id,user_id,role) VALUES
 ('33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000001','admin'),
 ('33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000011','admin');
INSERT INTO public.studio_payment_accounts(studio_id,stripe_connected_account_id,metadata) VALUES
 ('33000000-0000-4000-8000-000000000002','acct_v33concurrency','{\"connect_account_generation\":1}');
INSERT INTO public.billing_payers(id,studio_id,display_name,stripe_account_id,stripe_customer_id,connect_account_generation)
 VALUES('33000000-0000-4000-8000-000000000003','33000000-0000-4000-8000-000000000002','V33 payer','acct_v33concurrency','cus_v33_concurrency',1);
INSERT INTO public.billing_invoices(id,studio_id,payer_id,invoice_type,status,amount_due_cents,amount_paid_cents,amount_remaining_cents,currency,stripe_invoice_id,stripe_account_id,stripe_customer_id,collection_method,external,metadata)
 VALUES('33000000-0000-4000-8000-000000000004','33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000003','manual','open',1000,0,1000,'usd','in_v33_concurrency','acct_v33concurrency','cus_v33_concurrency','send_invoice',false,'{\"connect_account_generation\":1}');
SELECT public.claim_billing_provider_operation_resource_v30(
 '33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000001','invoice.retry','invoice',
 '33000000-0000-4000-8000-000000000004','33000000-0000-4000-8000-000000000003','v33-concurrency',
 '$v33_base_hash','acct_v33concurrency',1,'33000000-0000-4000-8000-000000000005',300);"
v33_operation="$($PSQL "${psql_args[@]}" --tuples-only --no-align --command="SELECT operation_id FROM private.billing_invoice_retry_hash_ledger_v33 WHERE studio_id='33000000-0000-4000-8000-000000000002' AND caller_request_key='v33-concurrency';")"
v33_revision="$($PSQL "${psql_args[@]}" --tuples-only --no-align --command="SELECT revision FROM public.billing_provider_operations WHERE id='$v33_operation';")"
$PSQL "${psql_args[@]}" --quiet --command="SELECT public.release_billing_invoice_retry_preread_lease_v33(
 '$v33_operation','33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000001','v33-concurrency','$v33_base_hash','acct_v33concurrency',1,
 '33000000-0000-4000-8000-000000000005',$v33_revision,'provider_preread_failed');"
reclaim_log="$TEMP_DIR/v33-reclaim-first.log"
($PSQL "${psql_args[@]}" --quiet --command="BEGIN; SELECT public.claim_billing_provider_operation_resource_v1(
 '33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000001','invoice.retry','invoice',
 '33000000-0000-4000-8000-000000000004','33000000-0000-4000-8000-000000000003','v33-concurrency','$v33_base_hash','acct_v33concurrency',1,
 '33000000-0000-4000-8000-000000000006',300); SELECT pg_sleep(2); COMMIT;" >"$reclaim_log" 2>&1) &
reclaim_pid=$!
sleep 0.3
if $PSQL "${psql_args[@]}" --quiet --command="UPDATE public.billing_payers SET autopay_status='disabled' WHERE id='33000000-0000-4000-8000-000000000003';" >/dev/null 2>&1; then
  echo "Reclaim-first V33 consent mutation unexpectedly committed." >&2; exit 1
fi
wait "$reclaim_pid"
v33_revision="$($PSQL "${psql_args[@]}" --tuples-only --no-align --command="SELECT revision FROM public.billing_provider_operations WHERE id='$v33_operation';")"
$PSQL "${psql_args[@]}" --quiet --command="SELECT public.release_billing_invoice_retry_preread_lease_v33(
 '$v33_operation','33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000001','v33-concurrency','$v33_base_hash','acct_v33concurrency',1,
 '33000000-0000-4000-8000-000000000006',$v33_revision,'provider_preread_failed');"
if $PSQL "${psql_args[@]}" --quiet --command="BEGIN; UPDATE public.billing_payers SET autopay_status='pending' WHERE id='33000000-0000-4000-8000-000000000003'; SELECT 1/0; COMMIT;" >/dev/null 2>&1; then
  echo "Forced V33 consent rollback unexpectedly committed." >&2; exit 1
fi
if [[ "$($PSQL "${psql_args[@]}" --tuples-only --no-align --command="SELECT state||':'||(invoice_retry_preread_released_at IS NOT NULL)::TEXT FROM public.billing_provider_operations WHERE id='$v33_operation';")" != "started:true" ]]; then
  echo "Failed V33 consent transaction did not restore the release marker." >&2; exit 1
fi
consent_log="$TEMP_DIR/v33-consent-first.log"
($PSQL "${psql_args[@]}" --quiet --command="BEGIN; UPDATE public.billing_payers SET autopay_status='disabled' WHERE id='33000000-0000-4000-8000-000000000003'; SELECT pg_sleep(2); COMMIT;" >"$consent_log" 2>&1) &
consent_pid=$!
sleep 0.3
$PSQL "${psql_args[@]}" --quiet --command="SELECT public.claim_billing_invoice_closeout_operation_v1(
 '33000000-0000-4000-8000-000000000002','33000000-0000-4000-8000-000000000011','invoice.void','invoice_void',
 '33000000-0000-4000-8000-000000000004','33000000-0000-4000-8000-000000000003','v33-void-after-consent',repeat('f',64),
 'acct_v33concurrency',1,'33000000-0000-4000-8000-000000000007',30);"
wait "$consent_pid"
if [[ "$($PSQL "${psql_args[@]}" --tuples-only --no-align --command="SELECT state||':'||error_code FROM public.billing_provider_operations WHERE id='$v33_operation';")" != "definitive_rejected:invoice_retry_consent_changed_before_provider" ]]; then
  echo "Consent-first V33 terminalization was not durable." >&2; exit 1
fi
$PSQL "${psql_args[@]}" --quiet --command="
ALTER TABLE public.staff_roles DISABLE TRIGGER prevent_staff_admin_orphan_delete_trigger;
DELETE FROM public.studios WHERE id='33000000-0000-4000-8000-000000000002';
DELETE FROM auth.users WHERE id IN(
 '33000000-0000-4000-8000-000000000001','33000000-0000-4000-8000-000000000011');
ALTER TABLE public.staff_roles ENABLE TRIGGER prevent_staff_admin_orphan_delete_trigger;"
echo "[V33 concurrency] PASS reclaim-first, consent-first, and consent rollback"

echo "[operational manifest] RUN database-observable semantic and ACL signal"
operational_manifest="$(
  "$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT private.koaryu_release_operational_manifest_v7();
"
)"
if (
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { validateOperationalManifest } from './scripts/studio-comp-migration-rollout.mjs'; validateOperationalManifest(process.argv[1]);" \
    "$operational_manifest"
); then
  echo "[operational manifest] PASS database-observable semantic and ACL signal"
else
  status=$?
  echo "[operational manifest] FAIL database-observable semantic and ACL signal (exit $status)" >&2
  exit "$status"
fi

echo "[starting-belt manifest] RUN database-observable invariant signal"
starting_belt_manifest="$(
  "$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT private.koaryu_release_starting_belt_manifest_v9();
"
)"
if [[ "$starting_belt_manifest" != "0:9c1c8ea5e7ab6ce0d34d5654d17b056faba89234f0f2b945ff147c0462711be9" ]]; then
  echo "[starting-belt manifest] FAIL database-observable invariant signal: $starting_belt_manifest" >&2
  exit 1
fi
echo "[starting-belt manifest] PASS database-observable invariant signal"

echo "[student-rank manifest] RUN database-observable writer signal"
student_rank_manifest="$(
  "$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT private.koaryu_release_student_rank_writer_manifest_v13();
"
)"
if [[ "$student_rank_manifest" != "0:dc6043dd0992042b9e27d0fb73a49f4abe0acd06a6b9bfb500d68e7e85ab5daf" ]]; then
  echo "[student-rank manifest] FAIL database-observable writer signal: $student_rank_manifest" >&2
  exit 1
fi
echo "[student-rank manifest] PASS database-observable writer signal"



echo "[schedule-window manifest] RUN read RPC definition and ACL signal"
schedule_window_manifest="$(
  "$PSQL" "${psql_args[@]}" --tuples-only --no-align --command="
SELECT private.koaryu_release_schedule_window_manifest_v1();
"
)"
if [[ "$schedule_window_manifest" != "0:f4c66d3098dcb3210ac6cc92e1831eebaf9f2ed74b210e84ec773cb1d8e854a7" ]]; then
  echo "[schedule-window manifest] FAIL read RPC definition and ACL signal: $schedule_window_manifest" >&2
  exit 1
fi
echo "[schedule-window manifest] PASS read RPC definition and ACL signal"

echo "[V56 readiness] RUN exact final migration and manifest signal"
operational_readiness="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V56_OPERATIONAL_READINESS_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V56_OPERATIONAL_READINESS_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
if (
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { EXPECTED_V56_OPERATIONAL_READINESS } from './scripts/studio-comp-migration-rollout.mjs'; if (process.argv[1] !== EXPECTED_V56_OPERATIONAL_READINESS) process.exit(1);" \
    "$operational_readiness"
); then
  echo "[V56 readiness] PASS exact final migration and manifest signal"
else
  status=$?
  echo "[V56 readiness] actual=$operational_readiness" >&2
  echo "[V56 readiness] FAIL exact final migration and manifest signal (exit $status)" >&2
  exit "$status"
fi

echo "[V56 release] RUN exact read definitions and privileges"
v56_release_manifest="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V56_RELEASE_MANIFEST_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V56_RELEASE_MANIFEST_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
expected_v56_release_manifest="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { EXPECTED_V56_RELEASE_MANIFEST } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(EXPECTED_V56_RELEASE_MANIFEST);")"
if [[ "$v56_release_manifest" != "$expected_v56_release_manifest" ]]; then
  echo "[V56 release] FAIL exact read definitions and privileges: $v56_release_manifest" >&2
  exit 1
fi
echo "[V56 release] PASS exact read definitions and privileges"

# Drift refusals mutate the catalog only inside rolled-back transactions, so the
# remaining checks see the same database whether or not this block runs.
if part_enabled drift; then
assert_history_index_rejects() {
  local label="$1"
  local mutation_sql="$2"
  local result=""
  local raw_manifest=""
  local any_ready=""
  echo "[Billing history negative] RUN $label"
  result="$({
    printf 'BEGIN;\n%s\n' "$mutation_sql"
    (
      cd "$ROOT_DIR"
      node --input-type=module --eval \
        "import { V56_RELEASE_MANIFEST_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V56_RELEASE_MANIFEST_SQL);"
    )
    printf ';\nSELECT (SELECT ready FROM public.koaryu_release_schema_preflight_v37()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v36()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v35()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v34()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v33()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v32()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v31()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v30()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v29()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v28()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v27()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v26()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v25()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v24()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v23()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v22()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v21()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v20()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v19()) OR (SELECT ready FROM public.koaryu_release_schema_preflight_v18());\nROLLBACK;\n'
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  raw_manifest="$(printf '%s\n' "$result" | sed -n '1p')"
  any_ready="$(printf '%s\n' "$result" | sed -n '2p')"
  if [[ "$raw_manifest" == "$expected_v56_release_manifest" || "$any_ready" != "f" ]]; then
    echo "[Billing history negative] FAIL $label: $result" >&2
    exit 1
  fi
  echo "[Billing history negative] PASS $label"
}

for history_dataset in invoices payments; do
  history_index="idx_billing_${history_dataset}_studio_history"
  assert_history_index_rejects "$history_dataset missing index" \
    "DROP INDEX public.$history_index;"
  assert_history_index_rejects "$history_dataset wrong index order" \
    "DROP INDEX public.$history_index; CREATE INDEX $history_index ON public.billing_$history_dataset(studio_id,id DESC,created_at DESC);"
  for index_flag in indisvalid indisready indislive; do
    assert_history_index_rejects "$history_dataset $index_flag=false" \
      "UPDATE pg_catalog.pg_index SET $index_flag=false WHERE indexrelid='public.$history_index'::regclass;"
  done
done

echo "[catalog] RUN deterministic raw catalog security fingerprint"
catalog_state="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V40_CATALOG_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V40_CATALOG_STATE_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
if (
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { validateCatalogState } from './scripts/studio-comp-migration-rollout.mjs'; validateCatalogState(process.argv[1]);" \
    "$catalog_state"
); then
  echo "[catalog] PASS deterministic raw catalog security fingerprint"
else
  status=$?
  echo "[catalog] actual=$catalog_state" >&2
  echo "[catalog] FAIL deterministic raw catalog security fingerprint (exit $status)" >&2
  exit "$status"
fi

echo "[V56 semantics] RUN final semantic chain and retained backend contracts"
while IFS='|' read -r query_export expected_export; do
  actual="$({
    cd "$ROOT_DIR"
    node --input-type=module --eval \
      "import * as m from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(m[process.argv[1]]);" "$query_export"
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
  expected="$(cd "$ROOT_DIR" && node --input-type=module --eval \
    "import * as m from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(m[process.argv[1]]);" "$expected_export")"
  if [[ "$actual" != "$expected" ]]; then
    echo "[V56 semantics] FAIL $query_export" >&2
    exit 1
  fi
done <<'V56_CHECKS'
V55_STUDENT_PROFILE_STATE_SQL|EXPECTED_V55_STUDENT_PROFILE_STATE
V55_LEAD_CONVERSION_STATE_SQL|EXPECTED_V55_LEAD_CONVERSION_STATE
V55_LEAD_FOLLOW_UP_STATE_SQL|EXPECTED_V55_LEAD_FOLLOW_UP_STATE
V54_OPERATIONAL_READINESS_SQL|EXPECTED_V54_OPERATIONAL_READINESS
V53_DASHBOARD_DEFINITION_STATE_SQL|EXPECTED_V53_DASHBOARD_DEFINITION_SHA256
V53_OPERATIONAL_READINESS_SQL|EXPECTED_V53_OPERATIONAL_READINESS
V52_OPERATIONAL_READINESS_SQL|EXPECTED_V52_OPERATIONAL_READINESS
V52_LEAD_UPDATE_STATE_SQL|EXPECTED_V52_LEAD_UPDATE_STATE
V52_LEAD_RECEIPT_STATE_SQL|EXPECTED_V52_LEAD_RECEIPT_STATE
V51_CLOSEOUT_STATE_SQL|EXPECTED_V51_CLOSEOUT_STATE
V50_OPERATIONAL_READINESS_SQL|EXPECTED_V50_OPERATIONAL_READINESS
V30_OPERATIONAL_CONTRACT_SQL|EXPECTED_V52_V30_OPERATIONAL_CONTRACT
V30_REPLAY_REPAIRS_MANIFEST_SQL|EXPECTED_V52_V30_REPLAY_REPAIRS_MANIFEST
V50_INVOICE_FACTS_STATE_SQL|EXPECTED_V50_INVOICE_FACTS_STATE
V50_ATTENTION_STATE_SQL|EXPECTED_V50_ATTENTION_STATE
V29_OPERATIONAL_MANIFEST_SQL|EXPECTED_V56_OPERATIONAL_MANIFEST_V10
V30_OPERATIONAL_MANIFEST_SQL|EXPECTED_V56_OPERATIONAL_MANIFEST_V11
V49_OPERATIONAL_READINESS_SQL|EXPECTED_V49_OPERATIONAL_READINESS
V50_COLLECTION_FACTS_STATE_SQL|EXPECTED_V50_COLLECTION_FACTS_STATE
V50_PAYER_READ_STATE_SQL|EXPECTED_V50_PAYER_READ_STATE
V50_LANDING_STATE_SQL|EXPECTED_V50_LANDING_STATE
V48_OPERATIONAL_READINESS_SQL|EXPECTED_V48_OPERATIONAL_READINESS
V49_SUBSCRIPTION_TERMS_STATE_SQL|EXPECTED_V49_SUBSCRIPTION_TERMS_STATE
V47_OPERATIONAL_READINESS_SQL|EXPECTED_V47_OPERATIONAL_READINESS
V48_ACTIVATION_STATE_SQL|EXPECTED_V48_ACTIVATION_STATE
V46_OPERATIONAL_READINESS_SQL|EXPECTED_V46_OPERATIONAL_READINESS
V45_OPERATIONAL_READINESS_SQL|EXPECTED_V45_OPERATIONAL_READINESS
V44_OPERATIONAL_READINESS_SQL|EXPECTED_V44_OPERATIONAL_READINESS
V43_OPERATIONAL_READINESS_SQL|EXPECTED_V43_OPERATIONAL_READINESS
V42_OPERATIONAL_READINESS_SQL|EXPECTED_V42_OPERATIONAL_READINESS
V41_OPERATIONAL_READINESS_SQL|EXPECTED_V41_OPERATIONAL_READINESS
CRITICAL_SURFACE_MANIFEST_SQL|EXPECTED_V56_CRITICAL_SURFACE_MANIFEST
V40_OPERATIONAL_READINESS_SQL|EXPECTED_V40_OPERATIONAL_READINESS
V39_OPERATIONAL_READINESS_SQL|EXPECTED_V39_OPERATIONAL_READINESS
V40_RANK_COMMAND_STATE_SQL|EXPECTED_V40_RANK_COMMAND_STATE
V38_OPERATIONAL_READINESS_SQL|EXPECTED_V38_OPERATIONAL_READINESS
V37_OPERATIONAL_READINESS_SQL|EXPECTED_V37_OPERATIONAL_READINESS
V31_EXPECTATION_STATE_SQL|EXPECTED_V56_EXPECTATION_STATE
V31_RESOURCE_OWNERSHIP_MANIFEST_SQL|EXPECTED_V56_RESOURCE_OWNERSHIP_MANIFEST
V31_OPERATIONAL_CONTRACT_SQL|EXPECTED_V56_OPERATIONAL_CONTRACT
V31_OPERATIONAL_MANIFEST_SQL|EXPECTED_V56_OPERATIONAL_MANIFEST_V12
V55_OPERATIONAL_READINESS_SQL|EXPECTED_V55_OPERATIONAL_READINESS
V56_AUTOMATION_TABLE_STATE_SQL|EXPECTED_V56_AUTOMATION_TABLE_STATE
V56_AUTOMATION_FUNCTION_STATE_SQL|EXPECTED_V56_AUTOMATION_FUNCTION_STATE
V56_CHECKS
echo "[V56 semantics] PASS final semantic chain and retained backend contracts"

# Each payment writer has independent raw facts and an inherited preflight check.
readiness_snapshot_sql="SELECT jsonb_build_array(
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v37() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v36() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v35() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v34() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v33() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v32() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v31() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v30() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v29() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v28() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v27() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v26() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v25() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v24() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v23() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v22() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v21() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v20() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v19() r),
  (SELECT to_jsonb(r) FROM public.koaryu_release_schema_preflight_v18() r));"
readiness_before="$($PSQL "${psql_args[@]}" --tuples-only --no-align --quiet --command="$readiness_snapshot_sql")"
# Compatibility readiness forwards the current failure key, so the full V18-V37
# chain is proven once per key; every mutation still checks V37 and raw facts.
# Each mutation rolls back, so readiness is compared once after all of them.
compatibility_proven_keys=" "
assert_payment_writer_rejects() {
  local label="$1" mutation_sql="$2" writer_query="$3" expected_writer="$4" expected_failure="$5"
  local check_compatibility=false
  local raw="" after=""
  if [[ "$compatibility_proven_keys" != *" $expected_failure "* ]]; then
    check_compatibility=true
    compatibility_proven_keys+="$expected_failure "
  fi
  echo "[payment writer negative] RUN $label"
  raw="$({
    printf "BEGIN;\nSET LOCAL koaryu.writer_failure = '%s';\nSET LOCAL koaryu.check_compatibility = '%s';\n%s\n%s\n;\n" "$expected_failure" "$check_compatibility" "$mutation_sql" "$writer_query"
    cat <<'SQL'
DO $check$
DECLARE version INTEGER; result RECORD;
    versions INTEGER[] := CASE WHEN current_setting('koaryu.check_compatibility')::BOOLEAN
        THEN ARRAY[37,36,35,34,33,32,31,30,29,28,27,26,25,24,23,22,21,20,19,18] ELSE ARRAY[37] END;
BEGIN
  FOREACH version IN ARRAY versions LOOP
    EXECUTE format('SELECT * FROM public.koaryu_release_schema_preflight_v%s()',version) INTO result;
    IF result.ready IS DISTINCT FROM FALSE
       OR (current_setting('koaryu.writer_failure')=ANY(result.security_failures)) IS DISTINCT FROM TRUE THEN
      RAISE EXCEPTION 'Payment writer drift was not detected by readiness %: %',version,row_to_json(result);
    END IF;
  END LOOP;
END;
$check$;
ROLLBACK;
SQL
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ -z "$raw" || "$raw" == *$'\n'* || "$raw" == "$expected_writer" ]]; then
    echo "[payment writer negative] FAIL independent raw evidence did not reject $label: $raw" >&2
    exit 1
  fi
  after="$(printf '%s\n' "$writer_query" | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ "$after" != "$expected_writer" ]]; then
    echo "[payment writer negative] FAIL $label did not restore the exact raw baseline" >&2
    exit 1
  fi
  echo "[payment writer negative] PASS $label"
}
while IFS='|' read -r writer_name writer_rpc query_export expected_export failure_key wrong_security wrong_volatility overload; do
  writer_query="$(cd "$ROOT_DIR" && node --input-type=module --eval \
    "import * as m from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(m[process.argv[1]]);" "$query_export")"
  expected_writer="$(cd "$ROOT_DIR" && node --input-type=module --eval \
    "import * as m from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(m[process.argv[1]]);" "$expected_export")"
  writer_before="$(printf '%s\n' "$writer_query" | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ "$writer_before" != "$expected_writer" ]]; then
    echo "[payment writer raw] FAIL $writer_name: $writer_before" >&2
    exit 1
  fi
  while IFS='|' read -r mutation_name mutation_sql; do
    assert_payment_writer_rejects "$writer_name: $mutation_name" "$mutation_sql" "$writer_query" "$expected_writer" "$failure_key"
  done <<MUTATIONS
missing function|DROP FUNCTION $writer_rpc;
incorrect volatility|ALTER FUNCTION $writer_rpc $wrong_volatility;
incorrect security mode|ALTER FUNCTION $writer_rpc SECURITY $wrong_security;
incorrect owner|ALTER FUNCTION $writer_rpc OWNER TO service_role;
incorrect search path|ALTER FUNCTION $writer_rpc SET search_path=public;
PUBLIC execution|GRANT EXECUTE ON FUNCTION $writer_rpc TO PUBLIC;
browser execution|GRANT EXECUTE ON FUNCTION $writer_rpc TO authenticated;
service grant option|GRANT EXECUTE ON FUNCTION $writer_rpc TO service_role WITH GRANT OPTION;
missing service execution|REVOKE EXECUTE ON FUNCTION $writer_rpc FROM service_role;
changed body|UPDATE pg_proc SET prosrc=prosrc||chr(10)||'-- injected drift' WHERE oid='$writer_rpc'::regprocedure;
unexpected overload|$overload
MUTATIONS
 done <<'WRITERS'
lead update|public.update_lead_atomic(uuid,uuid,uuid,jsonb)|V52_LEAD_UPDATE_STATE_SQL|EXPECTED_V52_LEAD_UPDATE_STATE|update_lead_atomic_v52|DEFINER|STABLE|CREATE FUNCTION public.update_lead_atomic(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
lead conversion|public.convert_lead_to_student_atomic(uuid,uuid,uuid,uuid,uuid,text,date,uuid,uuid)|V55_LEAD_CONVERSION_STATE_SQL|EXPECTED_V55_LEAD_CONVERSION_STATE|convert_lead_to_student_atomic_v55|DEFINER|STABLE|CREATE FUNCTION public.convert_lead_to_student_atomic(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
lead follow-up|public.follow_up_lead_atomic(uuid,uuid,uuid,uuid,jsonb)|V55_LEAD_FOLLOW_UP_STATE_SQL|EXPECTED_V55_LEAD_FOLLOW_UP_STATE|follow_up_lead_atomic_v55|DEFINER|STABLE|CREATE FUNCTION public.follow_up_lead_atomic(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
activation|public.begin_billing_enrollment_activation_v1(uuid,uuid,uuid,text,text,text,text,integer,uuid,bigint,uuid,text,text)|V48_ACTIVATION_STATE_SQL|EXPECTED_V48_ACTIVATION_STATE|activation_begin_v48|INVOKER|STABLE|CREATE FUNCTION public.begin_billing_enrollment_activation_v1(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
payer balance|public.recompute_billing_payer_balance_v1(uuid,uuid)|V41_PAYER_BALANCE_STATE_SQL|EXPECTED_V50_PAYER_BALANCE_STATE|payer_balance_rpc_v41|INVOKER|STABLE|CREATE FUNCTION public.recompute_billing_payer_balance_v1(TEXT,TEXT) RETURNS VOID LANGUAGE plpgsql AS $$ BEGIN RETURN; END; $$;
external payment|public.record_external_payment_v1(uuid,uuid,uuid,integer,text,text,text,text,text)|V43_EXTERNAL_PAYMENT_STATE_SQL|EXPECTED_V43_EXTERNAL_PAYMENT_STATE|external_payment_rpc_v43|DEFINER|STABLE|CREATE FUNCTION public.record_external_payment_v1(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
local plan|public.write_billing_plan_v1(uuid,uuid,uuid,jsonb,uuid[])|V44_LOCAL_PLAN_STATE_SQL|EXPECTED_V44_LOCAL_PLAN_STATE|local_plan_rpc_v44|DEFINER|STABLE|CREATE FUNCTION public.write_billing_plan_v1(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
clear coordination|public.clear_studio_operational_data_atomic(uuid,boolean)|V44_CLEAR_STATE_SQL|EXPECTED_V44_CLEAR_STATE|local_plan_clear_coordination_v44|DEFINER|STABLE|CREATE FUNCTION public.clear_studio_operational_data_atomic(TEXT) RETURNS VOID LANGUAGE plpgsql AS $$ BEGIN RETURN; END; $$;
collection facts|public.billing_payer_balance_facts_v1(uuid,uuid,date)|V50_COLLECTION_FACTS_STATE_SQL|EXPECTED_V50_COLLECTION_FACTS_STATE|payer_collection_facts_v50|DEFINER|VOLATILE|CREATE FUNCTION public.billing_payer_balance_facts_v1(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
payer read|public.list_billing_payers_v1(uuid,uuid,date)|V50_PAYER_READ_STATE_SQL|EXPECTED_V50_PAYER_READ_STATE|payer_read_projection_v50|DEFINER|VOLATILE|CREATE FUNCTION public.list_billing_payers_v1(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
invoice facts|public.billing_invoice_collection_facts_v1(uuid,uuid,date)|V50_INVOICE_FACTS_STATE_SQL|EXPECTED_V50_INVOICE_FACTS_STATE|invoice_collection_facts_v50|DEFINER|VOLATILE|CREATE FUNCTION public.billing_invoice_collection_facts_v1(TEXT) RETURNS JSONB LANGUAGE SQL AS 'SELECT ''{}''::JSONB';
attention count|public.billing_attention_count_v1(uuid,date)|V50_ATTENTION_STATE_SQL|EXPECTED_V50_ATTENTION_STATE|billing_attention_count_v50|DEFINER|VOLATILE|CREATE FUNCTION public.billing_attention_count_v1(TEXT) RETURNS INTEGER LANGUAGE SQL AS 'SELECT 0';
WRITERS


automation_table_query="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { V56_AUTOMATION_TABLE_STATE_SQL as q } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(q);")"
automation_table_expected="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { EXPECTED_V56_AUTOMATION_TABLE_STATE as q } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(q);")"
while IFS='|' read -r label mutation; do
  assert_payment_writer_rejects "automation tables: $label" "$mutation" "$automation_table_query" "$automation_table_expected" automation_tables_v56
 done <<'AUTOMATION_TABLE_NEGATIVES'
unlogged outbox|ALTER TABLE public.automation_deliveries SET UNLOGGED;
missing index|DROP INDEX public.automation_deliveries_due;
wrong pending uniqueness|DROP INDEX public.automation_deliveries_pending_student; CREATE INDEX automation_deliveries_pending_student ON public.automation_deliveries(studio_id,student_id);
missing constraint|ALTER TABLE private.automation_email_credentials DROP CONSTRAINT automation_email_credentials_provider_key_check;
changed FK|ALTER TABLE public.automation_deliveries DROP CONSTRAINT automation_deliveries_student_id_fkey;
disabled RLS|ALTER TABLE private.automation_email_credentials DISABLE ROW LEVEL SECURITY;
client table grant|GRANT SELECT ON private.automation_email_credentials TO authenticated;
client column grant|GRANT SELECT(encrypted_credentials) ON private.automation_email_credentials TO authenticated;
service delete grant|GRANT DELETE ON public.automation_suppressions TO service_role;
missing default|ALTER TABLE public.automation_deliveries ALTER COLUMN attempts DROP DEFAULT;
nullable revision|ALTER TABLE private.automation_email_credentials ALTER COLUMN revision DROP NOT NULL;
disabled immutable trigger|ALTER TABLE public.automation_deliveries DISABLE TRIGGER automation_delivery_immutable;
missing membership guard|DROP POLICY reject_ambiguous_staff_membership_access ON public.automation_rules;
AUTOMATION_TABLE_NEGATIVES

automation_function_query="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { V56_AUTOMATION_FUNCTION_STATE_SQL as q } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(q);")"
automation_function_expected="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { EXPECTED_V56_AUTOMATION_FUNCTION_STATE as q } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(q);")"
while IFS= read -r signature; do
  assert_payment_writer_rejects "automation body: $signature" "UPDATE pg_proc SET prosrc=prosrc||chr(10)||'-- injected drift' WHERE oid='$signature'::regprocedure;" "$automation_function_query" "$automation_function_expected" automation_functions_v56
 done <<'AUTOMATION_FUNCTIONS'
private.automation_delivery_immutable()
private.automation_normalize_email(text)
private.automation_require_admin(uuid,uuid)
private.automation_core_entitled(uuid)
private.automation_has_actionable_work(text[])
private.missed_class_automation_candidates(uuid,integer,uuid,uuid,timestamp with time zone)
public.get_missed_class_automation_rule_v1(uuid,uuid)
public.save_missed_class_automation_rule_v1(uuid,uuid,bigint,boolean,integer,text,text,text)
public.preview_missed_class_automation_v1(uuid,uuid,integer)
public.get_missed_class_automation_activity_v1(uuid,uuid,integer)
public.enqueue_missed_class_automations_v1(integer,text[])
public.claim_missed_class_automations_v1(integer,text[])
public.defer_missed_class_automation_studio_v1(uuid,uuid,text,text[])
public.begin_missed_class_automation_v1(uuid,uuid,text[])
public.settle_missed_class_automation_v1(uuid,uuid,text,text,text,integer)
public.suppress_missed_class_automation_v1(text)
public.get_automation_email_credential_v1(text)
public.save_automation_email_credential_v1(text,bigint,text)
AUTOMATION_FUNCTIONS
while IFS='|' read -r label mutation; do
  assert_payment_writer_rejects "automation function: $label" "$mutation" "$automation_function_query" "$automation_function_expected" automation_functions_v56
 done <<'AUTOMATION_FUNCTION_NEGATIVES'
PUBLIC execution|GRANT EXECUTE ON FUNCTION public.get_automation_email_credential_v1(text) TO PUBLIC;
missing service execution|REVOKE EXECUTE ON FUNCTION public.get_automation_email_credential_v1(text) FROM service_role;
service grant option|GRANT EXECUTE ON FUNCTION public.get_automation_email_credential_v1(text) TO service_role WITH GRANT OPTION;
changed volatility|ALTER FUNCTION private.automation_normalize_email(text) VOLATILE;
changed security mode|ALTER FUNCTION public.begin_missed_class_automation_v1(uuid,uuid,text[]) SECURITY DEFINER;
changed search path|ALTER FUNCTION public.begin_missed_class_automation_v1(uuid,uuid,text[]) SET search_path=public;
unexpected overload|CREATE FUNCTION public.get_automation_email_credential_v1(integer) RETURNS JSONB LANGUAGE SQL AS 'SELECT NULL::JSONB';
AUTOMATION_FUNCTION_NEGATIVES

receipt_query="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { V52_LEAD_RECEIPT_STATE_SQL as q } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(q);")"
expected_receipt="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { EXPECTED_V52_LEAD_RECEIPT_STATE as q } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(q);")"
while IFS='|' read -r label mutation; do
  assert_payment_writer_rejects "lead receipt: $label" "$mutation" "$receipt_query" "$expected_receipt" lead_follow_up_operations_v52
 done <<'RECEIPT_MUTATIONS'
RLS disabled|ALTER TABLE public.lead_follow_up_operations DISABLE ROW LEVEL SECURITY;
browser grant|GRANT SELECT ON public.lead_follow_up_operations TO authenticated;
column grant|GRANT SELECT(result) ON public.lead_follow_up_operations TO authenticated;
missing ownership constraint|ALTER TABLE public.lead_follow_up_operations DROP CONSTRAINT lead_follow_up_operations_lead_id_fkey;
missing primary key|ALTER TABLE public.lead_follow_up_operations DROP CONSTRAINT lead_follow_up_operations_pkey;
unexpected policy|CREATE POLICY unexpected ON public.lead_follow_up_operations FOR SELECT TO authenticated USING (true);
RECEIPT_MUTATIONS

terms_query="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { V49_SUBSCRIPTION_TERMS_STATE_SQL as q } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(q);")"
expected_terms="$(cd "$ROOT_DIR" && node --input-type=module --eval "import { EXPECTED_V49_SUBSCRIPTION_TERMS_STATE as q } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(q);")"
for term in currency billing_interval; do
  default_value=usd
  if [[ "$term" == billing_interval ]]; then default_value=monthly; fi
  assert_payment_writer_rejects "$term invented default" \
    "ALTER TABLE public.billing_subscriptions ALTER COLUMN $term SET DEFAULT '$default_value';" \
    "$terms_query" "$expected_terms" subscription_terms_v49
  assert_payment_writer_rejects "$term refuses unknown" \
    "ALTER TABLE public.billing_subscriptions ALTER COLUMN $term SET NOT NULL;" \
    "$terms_query" "$expected_terms" subscription_terms_v49
done
if [[ "$($PSQL "${psql_args[@]}" --tuples-only --no-align --quiet --command="$readiness_snapshot_sql")" != "$readiness_before" ]]; then
  echo "[payment writer negative] FAIL rollback did not restore the exact V18-V37 readiness baseline" >&2
  exit 1
fi

# New receipt immutability, legacy markers and the private Auth helper must fail closed.
while IFS='|' read -r label failure_key mutation_sql; do
  echo "[import ownership negative] RUN $label"
  result="$({
    printf 'BEGIN;\n%s\n' "$mutation_sql"
    printf "SELECT NOT ready AND '%s'=ANY(security_failures) FROM public.koaryu_release_schema_preflight_v28();\nROLLBACK;\n" "$failure_key"
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ "$result" != "t" ]]; then
    echo "[import ownership negative] FAIL $label: $result" >&2
    exit 1
  fi
  echo "[import ownership negative] PASS $label"
done <<'IMPORT_MUTATIONS'
mutable receipts|import_receipts_v45|GRANT UPDATE, DELETE ON private.student_import_receipts TO service_role;
nullable legacy marker|import_receipts_v45|ALTER TABLE public.student_import_runs ALTER COLUMN receipts_enabled DROP NOT NULL;
browser Auth-lock access|import_private_lock_student_import_actor_v45|GRANT EXECUTE ON FUNCTION private.lock_student_import_actor(UUID) TO authenticated;
IMPORT_MUTATIONS
if [[ "$($PSQL "${psql_args[@]}" --tuples-only --no-align --quiet --command='SELECT ready FROM public.koaryu_release_schema_preflight_v28();')" != "t" ]]; then
  echo "[import ownership negative] FAIL rollback did not restore readiness" >&2
  exit 1
fi

# Read the same independently pinned catalog facts after each isolated drift.
expected_rank_command_state="$(cd "$ROOT_DIR" && node --input-type=module --eval \
  "import { EXPECTED_V40_RANK_COMMAND_STATE } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(EXPECTED_V40_RANK_COMMAND_STATE);")"
assert_rank_raw_rejects() {
  local label="$1"
  local mutation_sql="$2"
  local raw=""
  echo "[rank raw negative] RUN $label"
  raw="$({
    printf 'BEGIN;\n%s\n' "$mutation_sql"
    (
      cd "$ROOT_DIR"
      node --input-type=module --eval \
        "import { V40_RANK_COMMAND_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V40_RANK_COMMAND_STATE_SQL);"
    )
    printf '\nROLLBACK;\n'
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ "$raw" != column=6:* || "$raw" == *$'\n'* || "$raw" == "$expected_rank_command_state" ]]; then
    echo "[rank raw negative] FAIL $label: $raw" >&2
    exit 1
  fi
  echo "[rank raw negative] PASS $label"
}
rank_rpc='public.record_student_rank_transition_v3(uuid,uuid,uuid,uuid,uuid,uuid,text,text,uuid)'
rank_hash='private.rank_transition_fingerprint_v1(uuid,uuid,uuid,uuid,uuid,uuid,uuid,uuid,text,text)'
assert_rank_raw_rejects "missing command RPC" "DROP FUNCTION $rank_rpc;"
assert_rank_raw_rejects "browser command execution" "GRANT EXECUTE ON FUNCTION $rank_rpc TO authenticated;"
assert_rank_raw_rejects "missing service execution" "REVOKE EXECUTE ON FUNCTION $rank_rpc FROM service_role;"
assert_rank_raw_rejects "fingerprint body drift" \
  "UPDATE pg_proc SET prosrc=prosrc||chr(10)||'-- injected drift' WHERE oid='$rank_hash'::regprocedure;"
assert_rank_raw_rejects "fingerprint volatility drift" "ALTER FUNCTION $rank_hash STABLE;"
assert_rank_raw_rejects "command search path drift" "ALTER FUNCTION $rank_rpc SET search_path=public;"
assert_rank_raw_rejects "receipt default drift" "ALTER TABLE public.promotions ALTER COLUMN command_program_id SET DEFAULT gen_random_uuid();"
assert_rank_raw_rejects "receipt nullability drift" "ALTER TABLE public.promotions ALTER COLUMN command_program_id SET NOT NULL;"
assert_rank_raw_rejects "immutable receipt FK" \
  "ALTER TABLE public.promotions ADD CONSTRAINT unexpected_command_fk FOREIGN KEY(command_from_rank_id) REFERENCES public.belt_ranks(id) ON DELETE SET NULL;"
assert_rank_raw_rejects "missing actor cleanup FK" "ALTER TABLE public.promotions DROP CONSTRAINT promotions_promoted_by_fkey;"
assert_rank_raw_rejects "weakened receipt CHECK" \
  "ALTER TABLE public.promotions DROP CONSTRAINT promotions_command_evidence_check, ADD CONSTRAINT promotions_command_evidence_check CHECK(true);"
rank_unvalidated_check="$(cat <<'SQL'
DO $check$
DECLARE definition TEXT;
BEGIN
  SELECT pg_get_constraintdef(oid) INTO definition FROM pg_constraint
  WHERE conrelid='public.promotions'::regclass AND conname='promotions_command_evidence_check' AND convalidated;
  IF definition IS NULL THEN RAISE EXCEPTION 'Expected the validated receipt CHECK before mutation'; END IF;
  ALTER TABLE public.promotions DROP CONSTRAINT promotions_command_evidence_check;
  EXECUTE 'ALTER TABLE public.promotions ADD CONSTRAINT promotions_command_evidence_check ' || definition || ' NOT VALID';
END;
$check$;
SQL
)"
assert_rank_raw_rejects "unvalidated receipt CHECK" "$rank_unvalidated_check"
assert_rank_raw_rejects "disabled history trigger" \
  "ALTER TABLE public.promotions DISABLE TRIGGER snapshot_promotion_rank_identity_trigger;"
for rank_index_flag in indisvalid indisready indislive; do
  assert_rank_raw_rejects "operation index $rank_index_flag=false" \
    "UPDATE pg_index SET $rank_index_flag=false WHERE indexrelid='public.promotions_studio_operation_once'::regclass;"
done
rank_state_after_negatives="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V40_RANK_COMMAND_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V40_RANK_COMMAND_STATE_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
if [[ "$rank_state_after_negatives" != "$expected_rank_command_state" ]]; then
  echo "[rank raw negative] FAIL mutations did not roll back to the exact baseline" >&2
  exit 1
fi

echo "[V37 compatibility] RUN re-pinned V26 singleton expectation"
v26_expectation_state="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V26_EXPECTATION_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V26_EXPECTATION_STATE_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
if (
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { validateV37CompatV26ExpectationState } from './scripts/studio-comp-migration-rollout.mjs'; validateV37CompatV26ExpectationState(process.argv[1]);" \
    "$v26_expectation_state"
); then
echo "[V37 compatibility] PASS re-pinned V26 singleton expectation"

echo "[V27 expectation] RUN private singleton release expectation"
v27_expectation_state="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V27_EXPECTATION_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V27_EXPECTATION_STATE_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
if (
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { validateV37CompatV27ExpectationState } from './scripts/studio-comp-migration-rollout.mjs'; validateV37CompatV27ExpectationState(process.argv[1]);" \
    "$v27_expectation_state"
); then
  echo "[V27 expectation] PASS private singleton release expectation"
else
  status=$?
  echo "[V27 expectation] FAIL private singleton release expectation (exit $status)" >&2
  exit "$status"
fi

echo "[V28 expectation] RUN private singleton release expectation"
v28_expectation_state="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V28_EXPECTATION_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V28_EXPECTATION_STATE_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
if (
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { validateV37CompatV28ExpectationState } from './scripts/studio-comp-migration-rollout.mjs'; validateV37CompatV28ExpectationState(process.argv[1]);" \
    "$v28_expectation_state"
); then
  echo "[V28 expectation] PASS private singleton release expectation"
else
  status=$?
  echo "[V28 expectation] FAIL private singleton release expectation (exit $status)" >&2
  exit "$status"
fi

echo "[V29 expectation] RUN V30-compatible private singleton expectation"
v29_expectation_state="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V29_EXPECTATION_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V29_EXPECTATION_STATE_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
if (
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { validateV37CompatV29ExpectationState } from './scripts/studio-comp-migration-rollout.mjs'; validateV37CompatV29ExpectationState(process.argv[1]);" \
    "$v29_expectation_state"
); then
  echo "[V29 expectation] PASS V30-compatible private singleton expectation"
else
  status=$?
  echo "[V29 expectation] FAIL V30-compatible private singleton expectation (exit $status)" >&2
  exit "$status"
fi

echo "[V30 expectation] RUN exact private singleton expectation"
v30_expectation_state="$({
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { V30_EXPECTATION_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V30_EXPECTATION_STATE_SQL);"
} | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
if (
  cd "$ROOT_DIR"
  node --input-type=module --eval \
    "import { validateV37CompatV30ExpectationState } from './scripts/studio-comp-migration-rollout.mjs'; validateV37CompatV30ExpectationState(process.argv[1]);" \
    "$v30_expectation_state"
); then
  echo "[V30 expectation] PASS exact private singleton expectation"
else
  status=$?
  echo "[V30 expectation] FAIL exact private singleton expectation (exit $status)" >&2
  exit "$status"
fi
else
  status=$?
  echo "[V37 compatibility] FAIL re-pinned V26 singleton expectation (exit $status)" >&2
  exit "$status"
fi

assert_attestation_rejects() {
  local label="$1"
  local mutation_sql="$2"
  local expected_v31_ready="$3"
  local result=""
  local drifted_catalog_state=""
  local actual_v31_ready=""

  echo "[attestation negative] RUN $label"
  result="$({
    printf 'BEGIN;\n%s\n' "$mutation_sql"
    (
      cd "$ROOT_DIR"
      node --input-type=module --eval \
        "import { V40_CATALOG_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V40_CATALOG_STATE_SQL);"
    )
    printf ';\nSELECT ready FROM public.koaryu_release_schema_preflight_v12();\nROLLBACK;\n'
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  drifted_catalog_state="$(printf '%s\n' "$result" | sed -n '1p')"
  actual_v31_ready="$(printf '%s\n' "$result" | sed -n '2p')"

  if (
    cd "$ROOT_DIR"
    node --input-type=module --eval \
      "import { validateCatalogState } from './scripts/studio-comp-migration-rollout.mjs'; validateCatalogState(process.argv[1]);" \
      "$drifted_catalog_state" >/dev/null 2>&1
  ); then
    echo "[attestation negative] FAIL raw catalog accepted $label" >&2
    exit 1
  fi
  if [[ "$actual_v31_ready" != "$expected_v31_ready" ]]; then
    echo "[attestation negative] FAIL V31 readiness result for $label: $actual_v31_ready" >&2
    exit 1
  fi
  echo "[attestation negative] PASS $label"
}

assert_preflight_rejects() {
  local label="$1"
  local mutation_sql="$2"
  local actual_v31_ready=""

  echo "[attestation negative] RUN $label"
  actual_v31_ready="$({
    printf 'BEGIN;\n%s\n' "$mutation_sql"
    printf 'SELECT ready FROM public.koaryu_release_schema_preflight_v12();\nROLLBACK;\n'
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ "$actual_v31_ready" != "f" ]]; then
    echo "[attestation negative] FAIL V31 readiness result for $label: $actual_v31_ready" >&2
    exit 1
  fi
  echo "[attestation negative] PASS $label"
}

assert_v29_preflight_rejects() {
  local label="$1"
  local mutation_sql="$2"
  local actual_v29_ready=""

  echo "[V29 attestation negative] RUN $label"
  actual_v29_ready="$({
    printf 'BEGIN;\n%s\n' "$mutation_sql"
    printf 'SELECT ready FROM public.koaryu_release_schema_preflight_v10();\nROLLBACK;\n'
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ "$actual_v29_ready" != "f" ]]; then
    echo "[V29 attestation negative] FAIL $label: $actual_v29_ready" >&2
    exit 1
  fi
  echo "[V29 attestation negative] PASS $label"
}

assert_v30_preflight_rejects() {
  local label="$1"
  local mutation_sql="$2"
  local actual_v30_ready=""

  echo "[V30 attestation negative] RUN $label"
  actual_v30_ready="$({
    printf 'BEGIN;\n%s\n' "$mutation_sql"
    printf 'SELECT ready FROM public.koaryu_release_schema_preflight_v11();\nROLLBACK;\n'
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ "$actual_v30_ready" != "f" ]]; then
    echo "[V30 attestation negative] FAIL $label: $actual_v30_ready" >&2
    exit 1
  fi
  echo "[V30 attestation negative] PASS $label"
}

assert_v27_compat_v26_release_rejects() {
  local label="$1"
  local mutation_sql="$2"
  local result=""
  local drifted_catalog_state=""
  local drifted_expectation_state=""
  local actual_v26_ready=""
  local catalog_accepted=false
  local expectation_accepted=false

  echo "[V26 negative] RUN $label"
  result="$({
    printf 'BEGIN;\n%s\n' "$mutation_sql"
    (
      cd "$ROOT_DIR"
      node --input-type=module --eval \
        "import { V40_CATALOG_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V40_CATALOG_STATE_SQL);"
    )
    printf ';\n'
    (
      cd "$ROOT_DIR"
      node --input-type=module --eval \
        "import { V26_EXPECTATION_STATE_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V26_EXPECTATION_STATE_SQL);"
    )
    printf ';\nSELECT ready FROM public.koaryu_release_schema_preflight_v7();\nROLLBACK;\n'
  } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  drifted_catalog_state="$(printf '%s\n' "$result" | sed -n '1p')"
  drifted_expectation_state="$(printf '%s\n' "$result" | sed -n '2p')"
  actual_v26_ready="$(printf '%s\n' "$result" | sed -n '3p')"

  if (
    cd "$ROOT_DIR"
    node --input-type=module --eval \
      "import { validateCatalogState } from './scripts/studio-comp-migration-rollout.mjs'; validateCatalogState(process.argv[1]);" \
      "$drifted_catalog_state" >/dev/null 2>&1
  ); then
    catalog_accepted=true
  fi
  if (
    cd "$ROOT_DIR"
    node --input-type=module --eval \
      "import { validateV37CompatV26ExpectationState } from './scripts/studio-comp-migration-rollout.mjs'; validateV37CompatV26ExpectationState(process.argv[1]);" \
      "$drifted_expectation_state" >/dev/null 2>&1
  ); then
    expectation_accepted=true
  fi

  if [[ "$catalog_accepted" == true && "$expectation_accepted" == true ]]; then
    echo "[V26 negative] FAIL release fingerprints accepted $label" >&2
    exit 1
  fi
  if [[ "$actual_v26_ready" != "f" ]]; then
    echo "[V26 negative] FAIL V26 readiness result for $label: $actual_v26_ready" >&2
    exit 1
  fi
  echo "[V26 negative] PASS $label"
}

assert_v27_compat_v26_release_rejects \
  "missing V26 expectation row" \
  "DELETE FROM private.koaryu_release_v26_expectations;"
assert_v27_compat_v26_release_rejects \
  "mutated V26 expectation row" \
  "UPDATE private.koaryu_release_v26_expectations SET expected_sha256 = repeat('0', 64);"
assert_v27_compat_v26_release_rejects \
  "extra V26 expectation row" \
  "ALTER TABLE private.koaryu_release_v26_expectations DROP CONSTRAINT koaryu_release_v26_expectation_key_exact; INSERT INTO private.koaryu_release_v26_expectations(expectation_key, expected_sha256) VALUES ('unexpected', repeat('0', 64));"
assert_v27_compat_v26_release_rejects \
  "V26 expectation ACL broadening" \
  "GRANT SELECT ON private.koaryu_release_v26_expectations TO service_role;"
assert_preflight_rejects \
  "V7 preflight body tamper" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'public.koaryu_release_schema_preflight_v7()'::regprocedure;"
assert_preflight_rejects \
  "V8 compatibility preflight body tamper" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'public.koaryu_release_schema_preflight_v8()'::regprocedure;"
assert_preflight_rejects \
  "V9 compatibility preflight body tamper" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'public.koaryu_release_schema_preflight_v9()'::regprocedure;"
assert_preflight_rejects \
  "V10 compatibility preflight body tamper" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'public.koaryu_release_schema_preflight_v10()'::regprocedure;"
assert_preflight_rejects \
  "V11 compatibility preflight body tamper" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'public.koaryu_release_schema_preflight_v11()'::regprocedure;"

assert_preflight_rejects \
  "V27 expectation service-role ACL broadening" \
  "GRANT SELECT ON private.koaryu_release_v27_expectations TO service_role;"
assert_preflight_rejects \
  "V28 expectation browser-role ACL broadening" \
  "GRANT UPDATE ON private.koaryu_release_v28_expectations TO authenticated;"
assert_preflight_rejects \
  "V29 expectation custom-role ACL broadening" \
  "CREATE ROLE koaryu_v29_expectation_acl_probe NOLOGIN; GRANT SELECT ON private.koaryu_release_v29_expectations TO koaryu_v29_expectation_acl_probe;"
assert_preflight_rejects \
  "V30 expectation service-role GRANT OPTION drift" \
  "GRANT UPDATE ON private.koaryu_release_v30_expectations TO service_role WITH GRANT OPTION;"

assert_preflight_rejects \
  "due-transition claim custom-role EXECUTE drift" \
  "CREATE ROLE koaryu_due_claim_acl_probe NOLOGIN; GRANT EXECUTE ON FUNCTION public.claim_due_billing_enrollment_transitions_v1(uuid,integer,integer) TO koaryu_due_claim_acl_probe;"
assert_preflight_rejects \
  "due-transition claim service-role GRANT OPTION drift" \
  "GRANT EXECUTE ON FUNCTION public.claim_due_billing_enrollment_transitions_v1(uuid,integer,integer) TO service_role WITH GRANT OPTION;"
assert_preflight_rejects \
  "payer-autopay disable custom-role EXECUTE drift" \
  "CREATE ROLE koaryu_disable_autopay_acl_probe NOLOGIN; GRANT EXECUTE ON FUNCTION public.disable_billing_payer_autopay_v1(uuid,uuid,uuid,timestamp with time zone,text) TO koaryu_disable_autopay_acl_probe;"
assert_preflight_rejects \
  "payer-autopay disable service-role GRANT OPTION drift" \
  "GRANT EXECUTE ON FUNCTION public.disable_billing_payer_autopay_v1(uuid,uuid,uuid,timestamp with time zone,text) TO service_role WITH GRANT OPTION;"
assert_preflight_rejects \
  "payer-setup projection custom-role EXECUTE drift" \
  "CREATE ROLE koaryu_finalize_payer_acl_probe NOLOGIN; GRANT EXECUTE ON FUNCTION public.finalize_billing_payer_setup_projection_v1(uuid,uuid,uuid,uuid,uuid,text,text,text,integer) TO koaryu_finalize_payer_acl_probe;"
assert_preflight_rejects \
  "payer-setup projection service-role GRANT OPTION drift" \
  "GRANT EXECUTE ON FUNCTION public.finalize_billing_payer_setup_projection_v1(uuid,uuid,uuid,uuid,uuid,text,text,text,integer) TO service_role WITH GRANT OPTION;"

assert_attestation_rejects \
  "V31 schedule-identity RPC exact-signature omission" \
  "ALTER FUNCTION public.read_billing_enrollment_item_schedule_identity_v31(uuid,uuid) RENAME TO koaryu_schedule_identity_omitted_probe;" \
  "f"
assert_attestation_rejects \
  "V31 schedule-identity RPC service-role ACL loss" \
  "REVOKE EXECUTE ON FUNCTION public.read_billing_enrollment_item_schedule_identity_v31(uuid,uuid) FROM service_role;" \
  "f"
assert_attestation_rejects \
  "V31 activation-rejection RPC exact-signature omission" \
  "ALTER FUNCTION public.reject_billing_autopay_activation_without_provider_v31(uuid,uuid,uuid,uuid,uuid,uuid,text,text,text,integer,uuid,text,text,bigint) RENAME TO koaryu_activation_rejection_omitted_probe;" \
  "f"
assert_attestation_rejects \
  "V31 activation-rejection RPC service-role ACL loss" \
  "REVOKE EXECUTE ON FUNCTION public.reject_billing_autopay_activation_without_provider_v31(uuid,uuid,uuid,uuid,uuid,uuid,text,text,text,integer,uuid,text,text,bigint) FROM service_role;" \
  "f"
assert_attestation_rejects \
  "V31 activation-reservation RPC exact-signature omission" \
  "ALTER FUNCTION public.reserve_billing_autopay_activation_v31(uuid,uuid,uuid,uuid,uuid,text,integer,text,text,numeric) RENAME TO koaryu_activation_reservation_omitted_probe;" \
  "f"
assert_attestation_rejects \
  "V31 activation-reservation RPC service-role ACL loss" \
  "REVOKE EXECUTE ON FUNCTION public.reserve_billing_autopay_activation_v31(uuid,uuid,uuid,uuid,uuid,text,integer,text,text,numeric) FROM service_role;" \
  "f"
assert_attestation_rejects \
  "V31 provider-recovery authorization RPC exact-signature omission" \
  "ALTER FUNCTION public.authorize_billing_provider_operation_recovery_v2(uuid,uuid,uuid,text,text,text,text,integer,uuid,text,text,text,uuid,integer,bigint) RENAME TO koaryu_provider_recovery_authorization_omitted_probe;" \
  "f"
assert_attestation_rejects \
  "V31 provider-recovery authorization RPC service-role ACL loss" \
  "REVOKE EXECUTE ON FUNCTION public.authorize_billing_provider_operation_recovery_v2(uuid,uuid,uuid,text,text,text,text,integer,uuid,text,text,text,uuid,integer,bigint) FROM service_role;" \
  "f"
assert_attestation_rejects \
  "V31 provider-recovery reconciliation RPC exact-signature omission" \
  "ALTER FUNCTION public.mark_billing_provider_recovery_reconciliation_v2(uuid,uuid,uuid,text,text,text,text,integer,uuid,bigint,text) RENAME TO koaryu_provider_recovery_reconciliation_omitted_probe;" \
  "f"
assert_attestation_rejects \
  "V31 provider-recovery reconciliation RPC service-role ACL loss" \
  "REVOKE EXECUTE ON FUNCTION public.mark_billing_provider_recovery_reconciliation_v2(uuid,uuid,uuid,text,text,text,text,integer,uuid,bigint,text) FROM service_role;" \
  "f"
assert_attestation_rejects \
  "V31 provider-recovery source-drift RPC exact-signature omission" \
  "ALTER FUNCTION public.reject_billing_provider_recovery_source_drift_v2(uuid,uuid,uuid,text,text,text,text,integer,uuid,bigint,text) RENAME TO koaryu_provider_recovery_source_drift_omitted_probe;" \
  "f"
assert_attestation_rejects \
  "V31 provider-recovery source-drift RPC service-role ACL loss" \
  "REVOKE EXECUTE ON FUNCTION public.reject_billing_provider_recovery_source_drift_v2(uuid,uuid,uuid,text,text,text,text,integer,uuid,bigint,text) FROM service_role;" \
  "f"

assert_attestation_rejects \
  "stored function-body drift" \
  "UPDATE pg_proc SET prosrc = 'BEGIN RETURN false; END;' WHERE oid = 'private.live_billing_event_is_in_scope(text,text)'::regprocedure;" \
  "f"
assert_attestation_rejects \
  "Connect delivery response RPC body drift" \
  "UPDATE pg_proc SET prosrc = 'BEGIN RETURN; END;' WHERE oid = 'public.record_connect_onboarding_bootstrap_initial_link_response(uuid,uuid,text,integer,text,text,text,text,text,text)'::regprocedure;" \
  "f"
assert_attestation_rejects \
  "V4 helper self-body drift" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_operational_manifest_v4()'::regprocedure;" \
  "f"
assert_attestation_rejects \
  "V5 helper self-body drift" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_operational_manifest_v5()'::regprocedure;" \
  "f"
assert_attestation_rejects \
  "V6 helper self-body drift" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_operational_manifest_v6()'::regprocedure;" \
  "f"
assert_attestation_rejects \
  "V7 helper self-body drift under V29 readiness" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_operational_manifest_v7()'::regprocedure;" \
  "f"
assert_v29_preflight_rejects \
  "post-V29 operational manifest includes V7 body authority" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected V29 authority drift' WHERE oid = 'private.koaryu_release_operational_manifest_v7()'::regprocedure;"
assert_v30_preflight_rejects \
  "operation-aware authorization writer body drift" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected V30 writer drift' WHERE oid = 'public.set_studio_live_billing_authorization_operations_v1(uuid,text,boolean,timestamp with time zone,text,uuid,text[],text,text)'::regprocedure;"
assert_v30_preflight_rejects \
  "legacy authorization scope regained service execution" \
  "GRANT EXECUTE ON FUNCTION public.set_studio_live_billing_authorization_scope_v3(uuid,text,boolean,timestamp with time zone,text,uuid,text,text) TO service_role;"
assert_v30_preflight_rejects \
  "operation allowlist constraint missing" \
  "ALTER TABLE public.studio_live_billing_authorizations DROP CONSTRAINT studio_live_billing_authorizations_operation_set_exact;"
assert_v30_preflight_rejects \
  "operation allowlist column nullability drift" \
  "ALTER TABLE public.studio_live_billing_authorizations ALTER COLUMN allowed_operations DROP NOT NULL;"
assert_v30_preflight_rejects \
  "operation allowlist default drift" \
  "ALTER TABLE public.studio_live_billing_authorizations ALTER COLUMN allowed_operations DROP DEFAULT;"
assert_preflight_rejects \
  "starting-belt function-body drift" \
  "UPDATE pg_proc SET prosrc = 'BEGIN RETURN NULL; END;' WHERE oid = 'public.backfill_starting_belt_after_rank_delete()'::regprocedure;"
assert_preflight_rejects \
  "starting-belt trigger-definition drift" \
  "ALTER TABLE public.belt_ranks DISABLE TRIGGER backfill_starting_belt_after_rank_delete_trigger;"
assert_preflight_rejects \
  "student profile wrapper body drift" \
  "UPDATE pg_proc SET prosrc = 'BEGIN RETURN NULL; END;' WHERE oid = 'public.write_student_profile_atomic(uuid,uuid,uuid,jsonb,uuid[],jsonb,boolean,text)'::regprocedure;"
assert_preflight_rejects \
  "student import private writer body drift" \
  "UPDATE pg_proc SET prosrc = 'BEGIN RETURN; END;' WHERE oid = 'private.import_student_row_atomic(jsonb,uuid,uuid,text,integer,text,text,text,text,uuid[])'::regprocedure;"
assert_preflight_rejects \
  "promotion snapshot column type drift" \
  "ALTER TABLE public.promotions ALTER COLUMN from_rank_name_snapshot TYPE varchar(200);"
assert_preflight_rejects \
  "promotion snapshot column nullability drift" \
  "ALTER TABLE public.promotions ALTER COLUMN from_rank_color_snapshot SET NOT NULL;"
assert_preflight_rejects \
  "promotion snapshot column default drift" \
  "ALTER TABLE public.promotions ALTER COLUMN to_rank_name_snapshot SET DEFAULT '';"
assert_preflight_rejects \
  "promotion snapshot column missing" \
  "ALTER TABLE public.promotions DROP COLUMN to_rank_color_snapshot CASCADE;"
assert_preflight_rejects \
  "promotion target rank nullability drift" \
  "ALTER TABLE public.promotions ALTER COLUMN to_rank_id SET NOT NULL;"
assert_attestation_rejects \
  "V9 helper self-body drift (external authority only)" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_starting_belt_manifest_v9()'::regprocedure;" \
  "t"
assert_attestation_rejects \
  "V11 helper self-body drift (external authority only)" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_student_rank_writer_manifest_v11()'::regprocedure;" \
  "t"
assert_attestation_rejects \
  "V13 helper self-body drift (current definition pin)" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_student_rank_writer_manifest_v13()'::regprocedure;" \
  "f"
assert_attestation_rejects \
  "V16 helper self-body drift (current definition pin)" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_critical_surface_manifest_v16()'::regprocedure;" \
  "f"
assert_preflight_rejects \
  "dashboard RPC service-role grant drift" \
  "REVOKE EXECUTE ON FUNCTION public.dashboard_summary_facts(uuid, text, text, date, text) FROM service_role;"
assert_attestation_rejects \
  "schedule-window RPC body drift" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'public.schedule_window_read(uuid,date,date,text)'::regprocedure;" \
  "f"
assert_attestation_rejects \
  "schedule-window RPC service-role grant drift" \
  "REVOKE EXECUTE ON FUNCTION public.schedule_window_read(uuid,date,date,text) FROM service_role;" \
  "f"
assert_attestation_rejects \
  "schedule-window manifest helper self-body drift" \
  "UPDATE pg_proc SET prosrc = prosrc || chr(10) || '-- injected drift' WHERE oid = 'private.koaryu_release_schedule_window_manifest_v1()'::regprocedure;" \
  "f"
assert_attestation_rejects \
  "promotion operation receipt column drift" \
  "ALTER TABLE public.promotions ALTER COLUMN operation_id TYPE text USING operation_id::text;" \
  "f"
assert_attestation_rejects \
  "promotion operation receipt index drift" \
  "DROP INDEX public.promotions_studio_operation_once;" \
  "f"
assert_attestation_rejects \
  "promotion transition kind constraint drift" \
  "ALTER TABLE public.promotions DROP CONSTRAINT promotions_transition_kind_check;" \
  "f"
assert_attestation_rejects \
  "promotion transition kind column drift" \
  "ALTER TABLE public.promotions DROP COLUMN transition_kind CASCADE;" \
  "f"
assert_attestation_rejects \
  "checkpoint trigger-definition drift" \
  "ALTER TABLE public.stripe_live_billing_reconciliation_checkpoints DISABLE TRIGGER enforce_live_billing_checkpoint_processed_events;" \
  "f"
assert_attestation_rejects \
  "bootstrap index-definition drift" \
  "DROP INDEX public.idx_stripe_connect_onboarding_bootstraps_generation_once;" \
  "f"
assert_attestation_rejects \
  "bootstrap CHECK-expression drift" \
  "DO \$koaryu\$ DECLARE v_constraint name; BEGIN SELECT conname INTO v_constraint FROM pg_constraint WHERE conrelid = 'public.stripe_connect_onboarding_bootstraps'::regclass AND contype = 'c' ORDER BY conname LIMIT 1; EXECUTE format('ALTER TABLE public.stripe_connect_onboarding_bootstraps DROP CONSTRAINT %I', v_constraint); END \$koaryu\$;" \
  "f"
assert_attestation_rejects \
  "UTC-normalized reconciliation window CHECK drift" \
  "ALTER TABLE public.stripe_live_billing_reconciliation_checkpoints DROP CONSTRAINT stripe_live_checkpoint_window_contract; ALTER TABLE public.stripe_live_billing_reconciliation_checkpoints ADD CONSTRAINT stripe_live_checkpoint_window_contract CHECK (event_window_started_at IS NULL OR event_window_ended_at IS NOT NULL);" \
  "f"
assert_attestation_rejects \
  "Connect delivery column drift" \
  "ALTER TABLE public.stripe_connect_onboarding_bootstraps DROP COLUMN initial_link_support_required_at CASCADE;" \
  "f"
assert_attestation_rejects \
  "Connect delivery CHECK drift" \
  "ALTER TABLE public.stripe_connect_onboarding_bootstraps DROP CONSTRAINT stripe_connect_onboarding_bootstraps_receipt_expiry;" \
  "f"
assert_attestation_rejects \
  "Connect delivery index drift" \
  "DROP INDEX public.idx_stripe_connect_onboarding_bootstraps_delivery_receipt;" \
  "f"
assert_attestation_rejects \
  "private identity UNIQUE drift" \
  "ALTER TABLE private.stripe_connect_account_identity_guards DROP CONSTRAINT stripe_connect_account_identity_guards_mapped_studio_id_key;" \
  "f"
assert_attestation_rejects \
  "private identity FK drift" \
  "ALTER TABLE private.stripe_connect_account_identity_guards DROP CONSTRAINT stripe_connect_account_identity_guards_mapped_studio_id_fkey;" \
  "f"
assert_attestation_rejects \
  "private identity CHECK drift" \
  "DO \$koaryu\$ DECLARE v_constraint name; BEGIN SELECT conname INTO v_constraint FROM pg_constraint WHERE conrelid = 'private.stripe_connect_account_identity_guards'::regclass AND contype = 'c' ORDER BY conname LIMIT 1; EXECUTE format('ALTER TABLE private.stripe_connect_account_identity_guards DROP CONSTRAINT %I', v_constraint); END \$koaryu\$;" \
  "f"
assert_attestation_rejects \
  "public Connect mapping FK drift" \
  "DO \$koaryu\$ DECLARE v_constraint name; BEGIN SELECT conname INTO v_constraint FROM pg_constraint WHERE conrelid = 'public.studio_payment_accounts'::regclass AND contype = 'f' ORDER BY conname LIMIT 1; EXECUTE format('ALTER TABLE public.studio_payment_accounts DROP CONSTRAINT %I', v_constraint); END \$koaryu\$;" \
  "f"
assert_attestation_rejects \
  "public Connect exclusion CHECK drift" \
  "DO \$koaryu\$ DECLARE v_constraint name; BEGIN SELECT conname INTO v_constraint FROM pg_constraint WHERE conrelid = 'public.stripe_connect_account_dispositions'::regclass AND contype = 'c' ORDER BY conname LIMIT 1; EXECUTE format('ALTER TABLE public.stripe_connect_account_dispositions DROP CONSTRAINT %I', v_constraint); END \$koaryu\$;" \
  "f"
assert_attestation_rejects \
  "required service-role table ACL drift" \
  "REVOKE SELECT ON TABLE public.stripe_live_billing_reconciliation_account_evidence FROM service_role;" \
  "f"
assert_attestation_rejects \
  "unexpected custom-role table ACL drift" \
  "CREATE ROLE koaryu_attestation_custom_role NOLOGIN; GRANT SELECT ON TABLE public.stripe_live_billing_reconciliation_account_evidence TO koaryu_attestation_custom_role;" \
  "f"
assert_attestation_rejects \
  "service-role table GRANT OPTION drift" \
  "GRANT SELECT ON TABLE public.stripe_live_billing_reconciliation_account_evidence TO service_role WITH GRANT OPTION;" \
  "f"
assert_attestation_rejects \
  "anon private-column ACL drift" \
  "GRANT SELECT (stripe_connected_account_id) ON TABLE private.stripe_connect_account_identity_guards TO anon;" \
  "f"
assert_attestation_rejects \
  "authenticated private-column ACL drift" \
  "GRANT UPDATE (mapped_studio_id) ON TABLE private.stripe_connect_account_identity_guards TO authenticated;" \
  "f"
assert_attestation_rejects \
  "unexpected custom-role private-column ACL drift" \
  "CREATE ROLE koaryu_attestation_custom_role NOLOGIN; GRANT SELECT (excluded) ON TABLE private.stripe_connect_account_identity_guards TO koaryu_attestation_custom_role;" \
  "f"
assert_attestation_rejects \
  "service-role public-column GRANT OPTION drift" \
  "GRANT UPDATE (grant_reason) ON TABLE public.studio_live_billing_authorizations TO service_role WITH GRANT OPTION;" \
  "f"
assert_attestation_rejects \
  "unexpected custom-role public-column GRANT OPTION drift" \
  "CREATE ROLE koaryu_attestation_custom_role NOLOGIN; GRANT SELECT (error_reference) ON TABLE public.stripe_events TO koaryu_attestation_custom_role WITH GRANT OPTION;" \
  "f"
assert_attestation_rejects \
  "studio payment account custom-role ACL drift" \
  "CREATE ROLE koaryu_attestation_custom_role NOLOGIN; GRANT SELECT ON TABLE public.studio_payment_accounts TO koaryu_attestation_custom_role;" \
  "f"
assert_attestation_rejects \
  "studio payment account service-role GRANT OPTION drift" \
  "GRANT SELECT ON TABLE public.studio_payment_accounts TO service_role WITH GRANT OPTION;" \
  "f"
assert_attestation_rejects \
  "studio payment account browser structural ACL drift" \
  "GRANT TRIGGER ON TABLE public.studio_payment_accounts TO authenticated;" \
  "f"
assert_attestation_rejects \
  "Stripe event custom-role ACL drift" \
  "CREATE ROLE koaryu_attestation_custom_role NOLOGIN; GRANT SELECT ON TABLE public.stripe_events TO koaryu_attestation_custom_role;" \
  "f"
assert_attestation_rejects \
  "Stripe event service-role GRANT OPTION drift" \
  "GRANT SELECT ON TABLE public.stripe_events TO service_role WITH GRANT OPTION;" \
  "f"
assert_attestation_rejects \
  "Stripe event excessive service-role ACL drift" \
  "GRANT TRUNCATE ON TABLE public.stripe_events TO service_role;" \
  "f"
assert_attestation_rejects \
  "required service-role RPC ACL drift" \
  "REVOKE EXECUTE ON FUNCTION public.authorize_connect_onboarding_bootstrap_account_create_v2(uuid,uuid,text,integer,text,text) FROM service_role;" \
  "f"
assert_attestation_rejects \
  "Connect delivery required service-role RPC ACL drift" \
  "REVOKE EXECUTE ON FUNCTION public.acknowledge_connect_onboarding_bootstrap_initial_link_delivery(uuid,text,text) FROM service_role;" \
  "f"
assert_attestation_rejects \
  "Connect delivery unexpected custom-role RPC GRANT OPTION drift" \
  "CREATE ROLE koaryu_attestation_custom_role NOLOGIN; GRANT EXECUTE ON FUNCTION public.record_connect_onboarding_bootstrap_initial_link_response(uuid,uuid,text,integer,text,text,text,text,text,text) TO koaryu_attestation_custom_role WITH GRANT OPTION;" \
  "f"
assert_attestation_rejects \
  "forbidden browser/PUBLIC ACL drift" \
  "GRANT SELECT ON TABLE public.stripe_connect_onboarding_bootstraps TO anon;" \
  "f"
assert_attestation_rejects \
  "unexpected custom-role sequence ACL drift" \
  "CREATE ROLE koaryu_attestation_custom_role NOLOGIN; DO \$koaryu\$ BEGIN EXECUTE format('GRANT SELECT ON SEQUENCE %s TO koaryu_attestation_custom_role', pg_get_serial_sequence('public.stripe_events', 'live_billing_ingest_sequence')::REGCLASS); END \$koaryu\$;" \
  "f"
assert_attestation_rejects \
  "service-role sequence GRANT OPTION drift" \
  "DO \$koaryu\$ BEGIN EXECUTE format('GRANT USAGE ON SEQUENCE %s TO service_role WITH GRANT OPTION', pg_get_serial_sequence('public.stripe_events', 'live_billing_ingest_sequence')::REGCLASS); END \$koaryu\$;" \
  "f"
assert_attestation_rejects \
  "unmanifested permissive policy drift" \
  "CREATE POLICY koaryu_harness_forbidden_permissive_policy ON public.studio_live_billing_authorizations AS PERMISSIVE FOR SELECT TO anon USING (true);" \
  "f"

fi
if [[ "$SUITE_PART" == drift ]]; then
  echo "PASS: drift part verified every rolled-back catalog drift refusal on ephemeral PostgreSQL 17."
  exit 0
fi

echo "[concurrency] RUN Core checkout acceptance/reservation serialization"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-core-checkout-accept-reserve-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS Core checkout acceptance/reservation serialization"
else
  status=$?
  echo "[concurrency] FAIL Core checkout acceptance/reservation serialization (exit $status)" >&2
  exit "$status"
fi

echo "[concurrency] RUN Connect identity mapping/exclusion invariant"
if bash "$ROOT_DIR/scripts/verify-connect-identity-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT" postgres postgres; then
  echo "[concurrency] PASS Connect identity mapping/exclusion invariant"
else
  status=$?
  echo "[concurrency] FAIL Connect identity mapping/exclusion invariant (exit $status)" >&2
  exit "$status"
fi

echo "[concurrency] RUN rank transition replay and commit ordering"
run_interruptible python3 "$ROOT_DIR/scripts/verify-student-write-concurrency.py" "$PSQL" "$SOCKET_DIR" "$PG_PORT"

echo "[lead concurrency] RUN atomic stage and keyed follow-up commands"
run_interruptible python3 "$ROOT_DIR/scripts/verify-lead-command-concurrency.py" "$PSQL" "$SOCKET_DIR" "$PG_PORT"

echo "[automation concurrency] RUN retained dispatch and business-clock schedules"
run_interruptible python3 "$ROOT_DIR/scripts/verify-automation-concurrency.py" "$PSQL" "$SOCKET_DIR" "$PG_PORT" postgres

echo "[concurrency] RUN student profile/rank-plan lock ordering"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-student-profile-rank-plan-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS student profile/rank-plan lock ordering"
else
  status=$?
  echo "[concurrency] FAIL student profile/rank-plan lock ordering (exit $status)" >&2
  exit "$status"
fi

echo "[concurrency] RUN billing payment parent/child identity serialization"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-billing-payment-identity-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS billing payment parent/child identity serialization"
else
  status=$?
  echo "[concurrency] FAIL billing payment parent/child identity serialization (exit $status)" >&2
  exit "$status"
fi

echo "[concurrency] RUN payer setup single-owner serialization"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-billing-payer-setup-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS payer setup single-owner serialization"
else
  status=$?
  echo "[concurrency] FAIL payer setup single-owner serialization (exit $status)" >&2
  exit "$status"
fi

echo "[concurrency] RUN provider operation step single-attempt serialization"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-billing-provider-operation-step-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS provider operation step single-attempt serialization"
else
  status=$?
  echo "[concurrency] FAIL provider operation step single-attempt serialization (exit $status)" >&2
  exit "$status"
fi

echo "[concurrency] RUN enrollment period transition serialization"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-billing-enrollment-transition-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS enrollment period transition serialization"
else
  status=$?
  echo "[concurrency] FAIL enrollment period transition serialization (exit $status)" >&2
  exit "$status"
fi

echo "[concurrency] RUN autopay activation/disable serialization"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-billing-autopay-activation-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS autopay activation/disable serialization"
else
  status=$?
  echo "[concurrency] FAIL autopay activation/disable serialization (exit $status)" >&2
  exit "$status"
fi

# Each component owns and drops one clone of the exact V56 template. Its
# normal installer verifies the complete final guard before unique race cases.
for proof in verify-workflow-management-concurrency.py verify-trial-appointment-concurrency.py verify-belt-test-event-concurrency.py verify-belt-test-recipient-concurrency.py verify-workflow-domain-capture-concurrency.py; do
  echo "[V57 component] RUN $proof"
  run_interruptible python3 "$ROOT_DIR/scripts/$proof" "$PSQL" "$SOCKET_DIR" "$PG_PORT"
done
while IFS='|' read -r proof clone; do
  echo "[V57 component] RUN $proof"
  run_interruptible python3 "$ROOT_DIR/scripts/$proof" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "${clone}_$$"
done <<'V57_COMPONENTS'
verify-workflow-run-concurrency.py|koaryu_workflow_run
verify-workflow-rank-context-concurrency.py|koaryu_rank_context
verify-workflow-financial-authority-concurrency.py|koaryu_financial_authority
verify-workflow-current-facts-concurrency.py|koaryu_current_facts
verify-workflow-invoice-episodes-concurrency.py|koaryu_invoice_episode
verify-workflow-advance-concurrency.py|koaryu_workflow_advance
verify-workflow-timed-enrollment-concurrency.py|koaryu_workflow_timed
V57_COMPONENTS
# The unchanged expensive profile SQL runs once in the complete inventory below.
run_interruptible python3 "$ROOT_DIR/scripts/verify-workflow-student-payment-capture-concurrency.py" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "koaryu_student_payment_capture_$$" --skip-retained-profile
while IFS='|' read -r proof clone; do
  echo "[V57 sender/clear] RUN $proof"
  run_interruptible python3 "$ROOT_DIR/scripts/$proof" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "${clone}_$$" "$TEMP_DIR/${clone}_$$.json"
done <<'V57_SENDER_COMPONENTS'
verify-automation-legacy-cutover-concurrency.py|koaryu_legacy_cutover
verify-workflow-graph-mail-concurrency.py|koaryu_graph_mail
verify-automation-test-email-concurrency.py|koaryu_test_email
verify-automation-clear-concurrency.py|koaryu_automation_clear
V57_SENDER_COMPONENTS
run_interruptible python3 "$ROOT_DIR/scripts/verify-automation-sender-admission-concurrency.py" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "koaryu_sender_admission_$$" "$TEMP_DIR/sender-status-$$.json" --claim-status-only

echo "[V57 upgrade/restore] RUN actual V56 canonical and logical continuation"
run_interruptible python3 "$ROOT_DIR/scripts/verify-v56-v57-restore-contract.py" \
  "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
echo "[migration $migration_total/$migration_total] RUN complete V57"
run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction --file="$final_v57_migration_file" \
  --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('20261005105341','automation_workflow_graph_v57');"
echo "[V57 readiness] RUN complete installed catalog and genuine history"
final_readiness="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V57_OPERATIONAL_READINESS_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V57_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import assert from 'node:assert/strict'; import { EXPECTED_V57_OPERATIONAL_READINESS } from './scripts/studio-comp-migration-rollout.mjs'; assert.equal(process.argv[1], EXPECTED_V57_OPERATIONAL_READINESS);" "$final_readiness")
echo "[V57 readiness] PASS complete installed catalog and genuine history"


echo "[V57 raw facts] RUN complete catalog body configuration and privilege contracts"
while IFS='|' read -r query_export expected_export; do
  actual="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import * as m from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(m[process.argv[1]]);" "$query_export"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
  expected="$(cd "$ROOT_DIR" && node --input-type=module --eval "import * as m from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(m[process.argv[1]]);" "$expected_export")"
  if [[ "$actual" != "$expected" ]]; then echo "[V57 raw facts] FAIL $query_export" >&2; exit 1; fi
done <<'V57_RAW_FACTS'
V57_RELEASE_MANIFEST_SQL|EXPECTED_V57_RELEASE_MANIFEST
V57_AUTOMATION_TABLE_STATE_SQL|EXPECTED_V57_AUTOMATION_TABLE_STATE
V57_AUTOMATION_FUNCTION_STATE_SQL|EXPECTED_V57_AUTOMATION_FUNCTION_STATE
V57_CATALOG_STATE_SQL|EXPECTED_V57_CATALOG_STATE
V57_RAW_FACTS
while IFS='|' read -r label mutation failure; do
  echo "[V57 negative] RUN $label"
  result="$({ printf 'BEGIN;\n%s\n' "$mutation"; printf "SELECT NOT ready AND '%s'=ANY(security_failures) FROM public.koaryu_release_schema_preflight_v38();\nROLLBACK;\n" "$failure"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align --quiet)"
  if [[ "$result" != t ]]; then echo "[V57 negative] FAIL $label: $result" >&2; exit 1; fi
done <<'V57_NEGATIVES'
missing sender status owner|DROP FUNCTION public.get_automation_sender_status_v1(TEXT);|automation_functions_v57
changed terminal payload guard|UPDATE pg_proc SET prosrc=concat(prosrc,chr(10),'-- injected drift') WHERE oid='private.workflow_email_payload_delete_v1()'::REGPROCEDURE;|automation_functions_v57
changed retained VOID clear|UPDATE pg_proc SET prosrc=concat(prosrc,chr(10),'-- injected drift') WHERE oid='public.clear_studio_operational_data_atomic(uuid,boolean)'::REGPROCEDURE;|automation_functions_v57
unexpected owner|CREATE FUNCTION private.unexpected_v57_owner() RETURNS INTEGER LANGUAGE SQL AS 'SELECT 1';|automation_functions_v57
unexpected overload|CREATE FUNCTION public.get_automation_sender_status_v1(INTEGER) RETURNS JSONB LANGUAGE SQL AS 'SELECT NULL::JSONB';|automation_functions_v57
unexpected table|CREATE TABLE private.unexpected_v57_table(id INTEGER);|automation_tables_v57
client payload privilege|GRANT SELECT ON private.automation_test_email_payloads TO authenticated;|automation_tables_v57
client column privilege|GRANT SELECT(recipient_email) ON private.automation_email_attempt_reservations TO authenticated;|automation_tables_v57
new scope RLS disabled|ALTER TABLE private.automation_test_email_scopes DISABLE ROW LEVEL SECURITY;|automation_tables_v57
new scope unlogged|ALTER TABLE private.automation_test_email_payloads SET UNLOGGED;|automation_tables_v57
missing expiry index|DROP INDEX private.automation_email_attempts_workflow_expiry;|automation_tables_v57
preflight timezone drift|ALTER FUNCTION public.koaryu_release_schema_preflight_v38() SET TimeZone='America/Los_Angeles';|preflight_security_v57
V57_NEGATIVES
echo "[V57 raw facts] PASS all exact current catalog and drift refusals"

verification_total=${#verification_files[@]}
verification_index=0
for verification_file in "${verification_files[@]}"; do
  verification_index=$((verification_index + 1))
  verification_filename="$(basename "$verification_file")"
  case "$verification_filename" in
    live_billing_ga_contract.sql|timezone_names_reference_contract.sql|mcp_read_connections_contract.sql|belt_test_recipient_contract.sql|workflow_current_facts_contract.sql|workflow_invoice_episode_contract.sql|workflow_advance_contract.sql|missed_class_automation_contract.sql) continue ;;
  esac

  echo "[contract $verification_index/$verification_total] RUN $verification_filename"
  if run_interruptible "$PSQL" "${psql_args[@]}" --file="$verification_file"; then
    echo "[contract $verification_index/$verification_total] PASS $verification_filename"
  else
    status=$?
    echo "[contract $verification_index/$verification_total] FAIL $verification_filename (psql exit $status)" >&2
    exit "$status"
  fi
done

echo "[concurrency] RUN student bulk archive hard-delete/lock-order serialization"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-student-bulk-archive-concurrency.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS student bulk archive hard-delete/lock-order serialization"
else
  status=$?
  echo "[concurrency] FAIL student bulk archive hard-delete/lock-order serialization (exit $status)" >&2
  exit "$status"
fi

echo "[concurrency] RUN operational alert clear/completion serialization"
if run_interruptible bash \
  "$ROOT_DIR/scripts/verify-operational-alert-clear-complete-race.sh" \
  "$PSQL" "$SOCKET_DIR" "$PG_PORT"; then
  echo "[concurrency] PASS operational alert clear/completion serialization"
else
  status=$?
  echo "[concurrency] FAIL operational alert clear/completion serialization (exit $status)" >&2
  exit "$status"
fi

echo "[V58 upgrade/restore] RUN retained pilot rows and GA continuation"
run_interruptible python3 "$ROOT_DIR/scripts/verify-v57-v58-restore-contract.py" \
  "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction \
  --file="$MIGRATION_DIR/20261013013243_live_billing_authority_repairs_v58.sql" \
  --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('20261013013243','live_billing_authority_repairs_v58');"
v58_readiness="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V58_OPERATIONAL_READINESS_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V58_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import { EXPECTED_V58_OPERATIONAL_READINESS } from './scripts/studio-comp-migration-rollout.mjs'; if (process.argv[1] !== EXPECTED_V58_OPERATIONAL_READINESS) throw new Error('V58 readiness mismatch');" "$v58_readiness")
run_interruptible "$PSQL" "${psql_args[@]}" --file="$VERIFICATION_DIR/live_billing_ga_contract.sql"
echo "[V58 readiness] PASS complete GA catalog and authority"

echo "[V59 upgrade/restore] RUN retained V58 rows and timezone continuation"
run_interruptible python3 "$ROOT_DIR/scripts/verify-v58-v59-restore-contract.py" \
  "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction \
  --file="$MIGRATION_DIR/20261014083106_timezone_names_reference_v59.sql" \
  --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('20261014083106','timezone_names_reference_v59');"
v59_readiness="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V59_OPERATIONAL_READINESS_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V59_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import { EXPECTED_V59_OPERATIONAL_READINESS } from './scripts/studio-comp-migration-rollout.mjs'; if (process.argv[1] !== EXPECTED_V59_OPERATIONAL_READINESS) throw new Error('V59 readiness mismatch');" "$v59_readiness")
v58_compatibility="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V58_OPERATIONAL_READINESS_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V58_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import assert from 'node:assert/strict'; import { EXPECTED_V58_OPERATIONAL_READINESS } from './scripts/studio-comp-migration-rollout.mjs'; assert.equal(process.argv[1], EXPECTED_V58_OPERATIONAL_READINESS);" "$v58_compatibility")
echo "[V59 compatibility] PASS installed V39 returns exact V58 success rows"
run_interruptible python3 "$ROOT_DIR/scripts/check-timezone-names-parity.py" "$PSQL" "$SOCKET_DIR" "$PG_PORT" postgres
run_interruptible "$PSQL" "${psql_args[@]}" --file="$VERIFICATION_DIR/timezone_names_reference_contract.sql"
for verification_filename in belt_test_recipient_contract.sql workflow_current_facts_contract.sql workflow_invoice_episode_contract.sql workflow_advance_contract.sql; do
  echo "[V59 contract] RUN $verification_filename"
  run_interruptible "$PSQL" "${psql_args[@]}" --file="$VERIFICATION_DIR/$verification_filename"
  echo "[V59 contract] PASS $verification_filename"
done
echo "[V59 readiness] PASS exact catalog, V58 compatibility and timezone behavior"
echo "[V59 timing] RUN old catalog predicate and cached lookup"
run_interruptible "$PSQL" "${psql_args[@]}" --command="EXPLAIN ANALYZE SELECT 1 FROM pg_catalog.pg_timezone_names WHERE name='America/Los_Angeles'; EXPLAIN ANALYZE SELECT private.timezone_name_known('America/Los_Angeles');"

if part_enabled history; then
  echo "[V60 upgrade/restore] RUN retained V59 rows and missed-class gap continuation"
  run_interruptible python3 "$ROOT_DIR/scripts/verify-v59-v60-restore-contract.py" \
    "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
fi
run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction \
  --file="$MIGRATION_DIR/20261021093000_missed_class_gap_guards_v60.sql" \
  --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('20261021093000','missed_class_gap_guards_v60');"
v60_readiness="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V60_OPERATIONAL_READINESS_SQL } from './scripts/release-attestation/generated-readiness.mjs'; process.stdout.write(V60_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import assert from 'node:assert/strict'; import { EXPECTED_V60_OPERATIONAL_READINESS } from './scripts/release-attestation/generated-readiness.mjs'; assert.equal(process.argv[1], EXPECTED_V60_OPERATIONAL_READINESS);" "$v60_readiness")
v59_compatibility="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V59_OPERATIONAL_READINESS_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V59_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import assert from 'node:assert/strict'; import { EXPECTED_V59_OPERATIONAL_READINESS } from './scripts/studio-comp-migration-rollout.mjs'; assert.equal(process.argv[1], EXPECTED_V59_OPERATIONAL_READINESS);" "$v59_compatibility")
echo "[V60 compatibility] PASS installed V40 returns exact V59 success rows"
echo "[V60 contract] RUN missed_class_automation_contract.sql"
run_interruptible "$PSQL" "${psql_args[@]}" --file="$VERIFICATION_DIR/missed_class_automation_contract.sql"
echo "[V60 contract] PASS missed_class_automation_contract.sql"
echo "[V60 readiness] PASS exact catalog, V59 compatibility and missed-class gap rules"


if part_enabled history; then
  echo "[V61 upgrade/restore] RUN retained V60 import rows and provenance/replay continuation"
  run_interruptible python3 "$ROOT_DIR/scripts/verify-v60-v61-restore-contract.py" \
  "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
fi
run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction \
  --file="$MIGRATION_DIR/20261022190000_student_import_identity_guard_v61.sql" \
  --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('20261022190000','student_import_identity_guard_v61');"
v61_readiness="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V61_OPERATIONAL_READINESS_SQL } from './scripts/release-attestation/generated-readiness.mjs'; process.stdout.write(V61_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import assert from 'node:assert/strict'; import { EXPECTED_V61_OPERATIONAL_READINESS } from './scripts/release-attestation/generated-readiness.mjs'; assert.equal(process.argv[1], EXPECTED_V61_OPERATIONAL_READINESS);" "$v61_readiness")
run_interruptible "$PSQL" "${psql_args[@]}" --file="$VERIFICATION_DIR/student_import_row_atomic_contract.sql"
run_interruptible "$PSQL" "${psql_args[@]}" --file="$VERIFICATION_DIR/release_ui_atomic_contract.sql"
echo "[V61 readiness] PASS identity guard, guardian reuse, skipped receipts, legacy calls and V60 compatibility"
echo "[import identity concurrency] RUN competing V61 imports"
run_interruptible python3 "$ROOT_DIR/scripts/verify-student-import-identity-concurrency.py" "$PSQL" "$SOCKET_DIR" "$PG_PORT"


echo "[V62 upgrade/restore] RUN retained V61 rows and MCP connection continuation"
run_interruptible python3 "$ROOT_DIR/scripts/verify-v61-v62-restore-contract.py" \
  "$PG_DUMP" "$PG_RESTORE" "$CREATEDB" "$PSQL" "$SOCKET_DIR" "$PG_PORT" "$TEMP_DIR" "$ROOT_DIR"
run_interruptible "$PSQL" "${psql_args[@]}" --single-transaction \
  --file="$MIGRATION_DIR/20261022233855_flexible_read_mcp.sql" \
  --command="INSERT INTO supabase_migrations.schema_migrations(version,name) VALUES('20261022233855','flexible_read_mcp');"
run_interruptible "$PSQL" "${psql_args[@]}" --file="$VERIFICATION_DIR/mcp_read_connections_contract.sql"
run_interruptible "$PSQL" "${psql_args[@]}" --file="$VERIFICATION_DIR/release_ui_atomic_contract.sql"
final_readiness="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { FINAL_OPERATIONAL_READINESS_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(FINAL_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import { validateOperationalReadiness } from './scripts/studio-comp-migration-rollout.mjs'; validateOperationalReadiness(process.argv[1]);" "$final_readiness")
# The bridges keep already-deployed applications ready: v42 must answer with the exact V61 row and v40 with the exact V59 row.
v62_v61_compatibility="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V61_OPERATIONAL_READINESS_SQL } from './scripts/release-attestation/generated-readiness.mjs'; process.stdout.write(V61_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import assert from 'node:assert/strict'; import { EXPECTED_V61_OPERATIONAL_READINESS } from './scripts/release-attestation/generated-readiness.mjs'; assert.equal(process.argv[1], EXPECTED_V61_OPERATIONAL_READINESS);" "$v62_v61_compatibility")
v62_v59_compatibility="$({ cd "$ROOT_DIR"; node --input-type=module --eval "import { V59_OPERATIONAL_READINESS_SQL } from './scripts/studio-comp-migration-rollout.mjs'; process.stdout.write(V59_OPERATIONAL_READINESS_SQL);"; } | "$PSQL" "${psql_args[@]}" --tuples-only --no-align)"
(cd "$ROOT_DIR" && node --input-type=module --eval "import assert from 'node:assert/strict'; import { EXPECTED_V59_OPERATIONAL_READINESS } from './scripts/studio-comp-migration-rollout.mjs'; assert.equal(process.argv[1], EXPECTED_V59_OPERATIONAL_READINESS);" "$v62_v59_compatibility")
echo "[V62 readiness] PASS exact MCP catalog, native token hook, and installed V42/V40 return exact V61/V59 success rows"

echo "[concurrency] RUN billing command ownership and lock ordering"
run_interruptible python3 "$ROOT_DIR/scripts/verify-billing-command-concurrency.py" "$PSQL" "$SOCKET_DIR" "$PG_PORT"

echo "PASS: $migration_total migrations and $verification_total Supabase contracts verified ($SUITE_PART part) on ephemeral PostgreSQL 17."
