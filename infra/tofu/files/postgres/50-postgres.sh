#!/bin/bash
# greenboot required check on a Postgres VM (pg01, coderdb; files/postgres/): after an update,
# PostgreSQL must accept connections. Up to 10 min. Self-contained on purpose: a pushed check
# must not depend on a helper an older deployment doesn't have. pg01's NFS dump share is not
# checked: a NAS outage is no reason to roll back the OS (PostgresBackupStale reports it).
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  podman exec postgres pg_isready -q -U postgres -h /var/run/postgresql && exit 0
  sleep 5
done
echo "PostgreSQL not accepting connections within 10 min" >&2
exit 1
