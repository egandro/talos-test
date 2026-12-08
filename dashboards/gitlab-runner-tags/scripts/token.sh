#!/usr/bin/env bash
# Create/remove the read_api token the exporter uses (Secret gitlab-runner-tags-token).
#   token.sh create   idempotent: keeps an existing Secret
#   token.sh remove   deletes the Secret and the token in GitLab
# The token belongs to the built-in admin (instance-wide job listing is admin only)
# and can only read the API. It is created through the toolbox pod, as the other
# install scripts do, so no password or ingress access is needed.
set -Eeuo pipefail
NS="${GITLAB_NAMESPACE:-gitlab}"
SECRET=gitlab-runner-tags-token
PAT_NAME=gitlab-runner-tags-exporter
rails() { kubectl -n "$NS" exec deployment/gitlab-toolbox -c toolbox -- gitlab-rails runner "$1" 2>/dev/null; }

case "${1:-}" in
create)
  if kubectl -n "$NS" get secret "$SECRET" >/dev/null 2>&1; then
    echo "==> token secret exists, keeping it"; exit 0
  fi
  pat="$(rails '
    u = User.find_by_username("root")
    u.personal_access_tokens.where(name: "'"$PAT_NAME"'").destroy_all
    t = u.personal_access_tokens.create!(name: "'"$PAT_NAME"'", scopes: ["read_api"], expires_at: 364.days.from_now)
    t.set_token(SecureRandom.hex(20)); t.save!; puts t.token' | grep -E '^[A-Za-z0-9_-]{20,}$' | tail -1)"
  [[ -n "$pat" ]] || { echo "error: could not create token" >&2; exit 1; }
  kubectl -n "$NS" create secret generic "$SECRET" --from-literal=token="$pat" >/dev/null
  echo "==> created $SECRET (read_api, expires in 364 days)";;
remove)
  kubectl -n "$NS" delete secret "$SECRET" --ignore-not-found
  rails 'PersonalAccessToken.where(name: "'"$PAT_NAME"'").destroy_all' >/dev/null || true;;
*) echo "usage: $0 create|remove" >&2; exit 2;;
esac
