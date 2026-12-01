#!/usr/bin/env bash
# Deploy EHRbase to the local Docker Desktop Kubernetes, the same way as to the dev cluster:
# PostgreSQL (stand-in for the existing one) -> ehrbase-db-setup.sql -> kubectl apply -k.
#
#   k8s/local/up.sh            # deploy / update
#   k8s/local/up.sh down       # remove everything (incl. database volume)
#
# Afterwards: kubectl -n openehr port-forward svc/ehrbase 8081:8080
#             -> http://localhost:8081/ehrbase  (8080 is used by docker compose)
set -euo pipefail
cd "$(dirname "$0")/../.."

CONTEXT=docker-desktop
kc() { kubectl --context "$CONTEXT" "$@"; }

if [[ "${1:-}" == "down" ]]; then
  kc delete -k k8s/local --ignore-not-found
  kc delete -f k8s/local/postgres.yaml --ignore-not-found   # namespace "database" incl. its volume
  exit 0
fi

echo "== PostgreSQL"
kc apply -f k8s/local/postgres.yaml
kc -n database rollout status statefulset/postgres --timeout=180s

echo "== Database setup"
if kc -n database exec postgres-0 -- psql -U postgres -tAc "SELECT 1 FROM pg_database WHERE datname = 'ehrbase'" | grep -q 1; then
  echo "database ehrbase exists – skipped"
else
  # Users/passwords must match the secret in k8s/local/kustomization.yaml
  kc -n database exec -i postgres-0 -- psql -U postgres \
    -v db_user=ehrbase_restricted -v db_pass=ehrbase_restricted \
    -v db_user_admin=ehrbase -v db_pass_admin=ehrbase \
    -f - < k8s/db/ehrbase-db-setup.sql
fi

echo "== EHRbase"
kc apply -k k8s/local
kc -n openehr rollout status deployment/ehrbase --timeout=600s
kc -n openehr get pods -o wide
echo
echo "Access: kubectl -n openehr port-forward svc/ehrbase 8081:8080   ->   http://localhost:8081/ehrbase"
