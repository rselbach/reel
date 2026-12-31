#!/usr/bin/env bash
# Deploy the static Reel landing site (site/) to rselbach.exe.xyz at
# https://rselbach.com/reel/.

set -euo pipefail

readonly HOST="${DEPLOY_HOST:-rselbach.exe.xyz}"
readonly REMOTE_DIR="/var/www/reel"
readonly SNIPPET_PATH="/etc/nginx/snippets/reel.conf"
readonly SITE_CONF="/etc/nginx/sites-enabled/default"

readonly SSH_OPTS=(
  -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new
)

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

check_inputs() {
  local repo_root="$1"
  local required=(
    "${repo_root}/site/index.html"
    "${repo_root}/site/site.css"
    "${repo_root}/site/demo.js"
    "${repo_root}/site/icon.png"
    "${repo_root}/scripts/reel.nginx.conf"
  )
  local path
  for path in "${required[@]}"; do
    if [[ ! -f "${path}" ]]; then
      die "missing required file: ${path}"
    fi
  done
}

sync_site_files() {
  local site_dir="$1"
  ssh "${SSH_OPTS[@]}" "${HOST}" \
    "sudo install -d -o exedev -g www-data -m 0755 '${REMOTE_DIR}'"

  if command -v rsync >/dev/null 2>&1; then
    rsync -avz --delete \
      -e "ssh ${SSH_OPTS[*]}" \
      "${site_dir}/" "${HOST}:${REMOTE_DIR}/"
  else
    tar -C "${site_dir}" -cf - . \
      | ssh "${SSH_OPTS[@]}" "${HOST}" \
          "find '${REMOTE_DIR}' -mindepth 1 -delete && tar -C '${REMOTE_DIR}' -xf -"
  fi
}

install_nginx_config() {
  local snippet_src="$1"
  ssh "${SSH_OPTS[@]}" "${HOST}" \
    "sudo tee '${SNIPPET_PATH}' >/dev/null && sudo chmod 0644 '${SNIPPET_PATH}'" \
    < "${snippet_src}"

  ssh "${SSH_OPTS[@]}" "${HOST}" bash -s -- \
    "${SITE_CONF}" "${SNIPPET_PATH}" <<'REMOTE'
set -euo pipefail
site_conf="$1"
snippet_path="$2"
include_line="    include ${snippet_path};"

backup="$(mktemp)"
trap 'rm -f "${backup}"' EXIT
sudo cp "${site_conf}" "${backup}"

if ! grep -Fq "include ${snippet_path};" "${site_conf}"; then
  tmp="$(mktemp)"
  trap 'rm -f "${backup}" "${tmp}"' EXIT
  awk -v inc="${include_line}" '
    { print }
    !inserted && /^[[:space:]]*server_name[[:space:]]+rselbach\.com;/ {
      print inc
      inserted = 1
    }
    END {
      if (!inserted) {
        exit 2
      }
    }
  ' "${site_conf}" > "${tmp}"
  sudo install -o root -g root -m 0644 "${tmp}" "${site_conf}"
fi

if ! sudo nginx -t; then
  sudo install -o root -g root -m 0644 "${backup}" "${site_conf}"
  exit 1
fi

sudo systemctl reload nginx
REMOTE
}

main() {
  local script_dir repo_root
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  repo_root="$(cd "${script_dir}/.." && pwd)"

  check_inputs "${repo_root}"
  sync_site_files "${repo_root}/site"
  install_nginx_config "${repo_root}/scripts/reel.nginx.conf"

  printf 'Deployed Reel landing page to https://rselbach.com/reel/\n'
}

main "$@"
