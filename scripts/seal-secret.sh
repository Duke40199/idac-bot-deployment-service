#!/usr/bin/env bash
#
# Generate the committable SealedSecret for a project from its local secret.env.
#
# Usage:
#   ./scripts/seal-secret.sh [project]
#     project: idac-amane-bot (default) | cloudflared-tunnel | any scaffolded
#              service (defaults its Secret name to <project>-secret)
#
# Runs from any directory (paths are anchored to the repo root). Requires:
#   - kubeseal installed locally (brew install kubeseal / dnf install kubeseal)
#   - the sealed-secrets controller running in the target cluster
#   - your kubectl context pointing at that cluster (kubeseal fetches its public
#     key over the kube API)
#
# What it does: builds a plain Secret manifest in-memory from secret.env, pipes it
# through kubeseal to ENCRYPT it with the cluster's public key, and writes the
# result to the project's overlay. secret.env never leaves your machine; only the
# encrypted sealed-secret.yaml is committed (safe for a public repo — only this
# cluster can decrypt it).
#
# After running: commit overlays/local/sealed-secret.yaml and push. To update a
# value later, edit secret.env, re-run this, commit + push — same loop as config.
set -euo pipefail

# Share the NS default with new-service.sh via the repo-root .env (gitignored; copy
# from .env.example). Sealing for the wrong namespace makes the SealedSecret
# undecryptable, so both scripts must agree on NS.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "$ROOT/.env" ]]; then
  set -a; . "$ROOT/.env"; set +a
fi

PROJECT="${1:-idac-amane-bot}"

# All apps share one namespace (see applicationsets/apps.yaml), so the SealedSecret
# is sealed for that namespace. The Secret NAME differs per project.
NS="${NS:-idac-amane}"
case "$PROJECT" in
  idac-amane-bot) NAME="idac-amane-bot-secret" ;;
  cloudflared-tunnel)    NAME="cloudflared-tunnel-token" ;;
  *)
    # Default convention for services scaffolded by scripts/new-service.sh:
    # <project>-secret. idac-amane-bot and cloudflared-tunnel are pinned above
    # because their Secret names predate this convention. A typo'd project name
    # falls through here and is caught by the secret.env existence check below.
    NAME="${PROJECT}-secret"
    ;;
esac

# Anchored to the repo root (not the CWD), so the script runs from any directory.
ENV_FILE="$ROOT/projects/$PROJECT/base/secret.env"
OUT="$ROOT/projects/$PROJECT/overlays/local/sealed-secret.yaml"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "error: $ENV_FILE not found. Copy ${ENV_FILE}.example to $ENV_FILE and fill it in." >&2
  exit 1
fi

# Normalize secret.env before sealing: strip trailing CRs and SURROUNDING matched
# quotes from each KEY=value line. godotenv strips these at runtime, so a quoted
# value works in local dev — but `kubectl --from-env-file` keeps the quotes
# LITERALLY, which silently corrupts hosts/URLs/ports inside the sealed Secret
# (e.g. SEGA_IDAC_HOST="https://host" became the literal value "https://host", and
# url.Parse then choked on the leading quote). Comments and blank lines pass through
# untouched (kubectl ignores them). Inner quotes are left alone; only a fully
# wrapping pair is removed.
STRIPPED="$(mktemp)"
trap 'rm -f "$STRIPPED"' EXIT
sed -E \
  -e 's/\r$//' \
  -e 's/^([[:space:]]*[A-Za-z_][A-Za-z0-9_]*=)"(.*)"[[:space:]]*$/\1\2/' \
  -e "s/^([[:space:]]*[A-Za-z_][A-Za-z0-9_]*=)'(.*)'[[:space:]]*\$/\1\2/" \
  "$ENV_FILE" > "$STRIPPED"

kubectl create secret generic "$NAME" \
  --namespace "$NS" \
  --from-env-file="$STRIPPED" \
  --dry-run=client -o yaml \
| kubeseal --format yaml \
  > "$OUT"

echo "wrote $OUT (secret '$NAME' in namespace '$NS')"
echo "next: uncomment the sealed-secret.yaml line in projects/$PROJECT/overlays/local/kustomization.yaml (first run only), then commit + push."