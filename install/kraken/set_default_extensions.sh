#!/usr/bin/env bash

# Pulls the extensions every UGV Control vehicle starts with and registers them in Kraken.
# Entries are "identifier|name|docker image|tag" separated by ";", UGV_EXTENSIONS replaces the whole list
# and "none" installs no extension.

set -e

DEFAULT_EXTENSIONS="williangalvani.zerotier|ZeroTier|williangalvani/zerotier|v1.14.3"

SETTINGS_BASE_DIR="/root/.config/blueos/kraken"

pull_image() {
  for attempt in 1 2 3 4 5; do
    docker pull "$1" && return 0
    echo "Pulling $1 failed (attempt $attempt), retrying in 20 seconds."
    sleep 20
  done
  return 1
}

extensions=""
IFS=';' read -ra entries <<< "${UGV_EXTENSIONS:-$DEFAULT_EXTENSIONS}"
[[ "${UGV_EXTENSIONS}" == "none" ]] && entries=()
for entry in "${entries[@]}"; do
  [[ -z "$entry" ]] && continue
  IFS='|' read -r identifier name image tag <<< "$entry"
  if [[ -z "$identifier" || -z "$name" || -z "$image" || -z "$tag" ]]; then
    echo "Invalid extension entry '$entry', expected identifier|name|docker image|tag"
    exit 1
  fi
  echo "Installing extension $name: $image:$tag"
  pull_image "$image:$tag"
  # The image declares the container configuration it needs, the same the extensions store would use
  permissions=$(docker inspect --format '{{ json (index .Config.Labels "permissions") }}' "$image:$tag")
  if [[ "$permissions" == '""' || "$permissions" == "null" ]]; then
    permissions='"{}"'
  fi
  [[ -n "$extensions" ]] && extensions+=","
  extensions+="
    {
      \"docker\": \"$image\",
      \"enabled\": true,
      \"identifier\": \"$identifier\",
      \"name\": \"$name\",
      \"permissions\": $permissions,
      \"tag\": \"$tag\",
      \"user_permissions\": \"\"
    }"
done

mkdir -p "${SETTINGS_BASE_DIR}"

# Check if the directory creation was successful
if [[ ! -d "${SETTINGS_BASE_DIR}" ]]; then
  echo "Failed to create directory ${SETTINGS_BASE_DIR}"
  exit 1
fi

# Creates kraken V2 settings with default extensions

cat > "${SETTINGS_BASE_DIR}/settings-2.json" <<EOF
{
  "VERSION": 2,
  "extensions": [${extensions}
  ],
  "manifests": []
}
EOF

echo "Default extensions settings configured successfully."
