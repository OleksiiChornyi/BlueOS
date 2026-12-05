#!/usr/bin/env bash

# Builds UGV Control for the Raspberry Pi 5, see deploy/ugv/README.md.
#   build.sh docker  builds the arm64 bootstrap and core images into deploy/pimod/images
#   build.sh image   turns them into deploy/ugv/out/<name>.img.xz, ready to flash
#   build.sh         does both
# Optional settings:
#   UGV_HOSTNAME          vehicle name shown as BOARD, also http://<name>.local (default: blueos)
#   UGV_EXTENSIONS        extensions to preinstall, format in install/kraken/set_default_extensions.sh
#   UGV_SSH_KEYS          public ssh keys allowed to log in as pi, separated by ";" or new lines
#   UGV_HOTSPOT_SSID      name of the vehicle Wi-Fi access point (default: BlueOS (<id>))
#   UGV_HOTSPOT_PASSWORD  its password, 8 to 63 ASCII characters (default: the public blueosap)
#   VERSION               tag of the docker images (default: ugv-<commit>)
#   DOCKER_USER           docker namespace of the images (default: owner of the origin remote)
#   SOURCE_URL            source code link of the interface footer (default: this commit on GitHub)

set -euo pipefail

ROOT_DIR=$(git rev-parse --show-toplevel)
cd "$ROOT_DIR"

PIMOD_VERSION=v0.7.0
BASE_IMAGE=raspios_lite_arm64/images/raspios_lite_arm64-2024-07-04/2024-07-04-raspios-bookworm-arm64-lite.img.xz
IMAGES_DIR=deploy/pimod/images
OUTPUT_DIR=deploy/ugv/out
# The pimod container reaches the host through the docker0 address, so the checkout is served only there
REMOTE_ADDRESS=172.17.0.1:8000

REPOSITORY=$(git remote get-url origin | sed -E 's#\.git$##; s#.*[:/]([^/]+/[^/]+)$#\1#')
UGV_HOSTNAME=${UGV_HOSTNAME:-blueos}
VERSION=${VERSION:-ugv-$(git rev-parse HEAD | cut -c1-8)}
DOCKER_USER=${DOCKER_USER:-$(echo "${REPOSITORY%%/*}" | tr '[:upper:]' '[:lower:]')}
SOURCE_URL=${SOURCE_URL:-https://github.com/$REPOSITORY/tree/$(git rev-parse HEAD)}

build_docker_images() {
    # Blue Robotics' Sentry only takes upstream shaped versions (1.2.3-4-gabcdef12), the prefix keeps this fork out
    local describe
    describe=$(git describe --tags --long --always --abbrev=8)
    [[ "$describe" == *-g* ]] || describe="0.0.0-0-g$describe"

    mkdir -p "$IMAGES_DIR"
    for component in bootstrap core; do
        local image="$DOCKER_USER/blueos-$component:$VERSION"
        echo "Building $image"
        docker buildx build \
            --platform linux/arm64/v8 \
            --build-arg GIT_DESCRIBE_TAGS="ugv-$describe" \
            --build-arg VITE_APP_GIT_DESCRIBE="$(git describe --long --always --dirty --abbrev=8)" \
            --build-arg VITE_SOURCE_URL="$SOURCE_URL" \
            --tag "$image" \
            --load \
            --file "$component/Dockerfile" "./$component"
        docker save --output "$IMAGES_DIR/blueos-$component.tar" "$image"
    done
}

beacon_settings() {
    python3 - "$UGV_HOSTNAME" core/services/beacon/default-settings.json <<'EOF'
import json
import sys

name, path = sys.argv[1:]
with open(path, encoding="utf-8") as file:
    settings = json.load(file)
settings["default"]["domain_names"] = [name]
for interface in settings["interfaces"]:
    names = [domain.replace("blueos", name, 1) for domain in interface["domain_names"]]
    # Beacon keeps blueos.local answering on the tether when the hostname changes, so does the image
    if interface["name"] == "eth0":
        names.append("blueos")
    interface["domain_names"] = list(dict.fromkeys(names))
print(json.dumps(settings, indent=2))
EOF
}

# Prints the keys of UGV_SSH_KEYS one per line, a cut or misplaced key fails the build instead of the login
ssh_keys() {
    python3 - <<'EOF'
import base64
import os
import struct
import sys


def key_fields(blob):
    while blob:
        (length,) = struct.unpack(">I", blob[:4])
        if len(blob) < 4 + length:
            raise ValueError("cut key")
        yield blob[4 : 4 + length]
        blob = blob[4 + length :]


for line in os.environ.get("UGV_SSH_KEYS", "").replace(";", "\n").splitlines():
    if not line.strip():
        continue
    fields = line.split()
    try:
        key = list(key_fields(base64.b64decode(fields[1], validate=True)))
        valid = len(key) > 1 and key[0].decode() == fields[0]
    except (IndexError, ValueError, struct.error):
        valid = False
    if not valid:
        sys.exit(f"UGV_SSH_KEYS: not a public ssh key: {line.strip()[:40]}...")
    print(" ".join(fields))
EOF
}

# Prints the Wi-Fi service settings with the hotspot of the image. create_ap refuses a name or password that WPA2
# does not allow and the vehicle would start without hotspot, so they fail the build instead
hotspot_settings() {
    python3 - <<'EOF'
import json
import os
import sys

ssid = os.environ.get("UGV_HOTSPOT_SSID", "")
password = os.environ.get("UGV_HOTSPOT_PASSWORD", "")
if ssid and (len(ssid.encode()) > 32 or not ssid.isprintable()):
    sys.exit(f"UGV_HOTSPOT_SSID {ssid!r} is not valid: use up to 32 bytes of printable characters.")
if password and not (8 <= len(password) <= 63 and all(" " <= char <= "~" for char in password)):
    sys.exit("UGV_HOTSPOT_PASSWORD is not valid: use 8 to 63 printable ASCII characters.")
# Empty values keep the defaults of the service, BlueOS (<id>) and blueosap
settings = {
    "VERSION": 1,
    "hotspot_enabled": None,
    "hotspot_ssid": ssid or None,
    "hotspot_password": password or None,
    "smart_hotspot_enabled": None,
}
print(json.dumps(settings, indent=4))
EOF
}

customize_image() {
    local image=$1 mount_dir mapper missing=()
    mount_dir=$(mktemp -d)
    mapper=/dev/mapper/$(sudo kpartx -avs "$image" | sed -E 's/.*(loop[0-9]+)p[0-9]+.*/\1/' | head -1)

    sudo mount "${mapper}p1" "$mount_dir"
    # Raspberry Pi OS applies it on the first boot: user pi, ssh and the vehicle name
    sed "s/^hostname = .*/hostname = \"$UGV_HOSTNAME\"/" install/boards/config.toml \
        | sudo tee "$mount_dir/custom.toml" > /dev/null
    # The board script still exits 0 when it misses the boot partition, only the image tells
    for line in "[pi5]" "dtoverlay=i2c3-pi5,baudrate=400000" "dtoverlay=spi1-3cs"; do
        sudo grep -qxF "$line" "$mount_dir/config.txt" || missing+=("config.txt: $line")
    done
    sudo grep -q "cgroup_enable=memory" "$mount_dir/cmdline.txt" || missing+=("cmdline.txt: cgroup_enable=memory")
    # Only the first boot script of Raspberry Pi OS applies custom.toml: the password of pi, ssh and the hostname
    sudo grep -q "init=/usr/lib/raspberrypi-sys-mods/firstboot" "$mount_dir/cmdline.txt" \
        || missing+=("cmdline.txt: init=/usr/lib/raspberrypi-sys-mods/firstboot")
    # The serial console would hold the autopilot port
    if sudo grep -q "console=serial" "$mount_dir/cmdline.txt"; then
        missing+=("cmdline.txt: console=serial is still there")
    fi
    sudo umount "$mount_dir"

    sudo mount "${mapper}p2" "$mount_dir"
    # BlueOS runs host commands, as reboot or DNS changes, over ssh as pi with a key it makes on its first start
    sudo grep -q "^pi:[^:]*:1000:1000:" "$mount_dir/etc/passwd" || missing+=("rootfs: user pi with uid 1000")
    sudo test -x "$mount_dir/usr/sbin/sshd" || missing+=("rootfs: the ssh server")
    if [[ -n "${UGV_SSH_KEYS:-}" ]]; then
        sudo install -d -m 700 -o 1000 -g 1000 "$mount_dir/home/pi/.ssh"
        ssh_keys | sudo tee -a "$mount_dir/home/pi/.ssh/authorized_keys" > /dev/null
        sudo chown 1000:1000 "$mount_dir/home/pi/.ssh/authorized_keys"
        sudo chmod 600 "$mount_dir/home/pi/.ssh/authorized_keys"
    fi
    if [[ "$UGV_HOSTNAME" != blueos ]]; then
        sudo mkdir -p "$mount_dir/root/.config/blueos/beacon"
        beacon_settings | sudo tee "$mount_dir/root/.config/blueos/beacon/settings-4.json" > /dev/null
    fi
    if [[ -n "${UGV_HOTSPOT_SSID:-}${UGV_HOTSPOT_PASSWORD:-}" ]]; then
        sudo mkdir -p "$mount_dir/root/.config/blueos/wifi-manager"
        hotspot_settings | sudo tee "$mount_dir/root/.config/blueos/wifi-manager/settings-1.json" > /dev/null
    fi
    if [[ -z "${UGV_HOTSPOT_PASSWORD:-}" ]]; then
        echo "${GITHUB_ACTIONS:+::warning::}No UGV_HOTSPOT_PASSWORD, the hotspot keeps the public blueosap password"
    fi
    sudo umount "$mount_dir"

    sudo kpartx -d "$image"
    rmdir "$mount_dir"
    if [[ ${#missing[@]} -ne 0 ]]; then
        echo "The image misses parts of the Raspberry Pi 5 configuration:"
        printf '  %s\n' "${missing[@]}"
        exit 1
    fi
}

build_raspberry_image() {
    if ! compgen -G "$IMAGES_DIR/*.tar" > /dev/null; then
        echo "No docker images in $IMAGES_DIR, build them first with: $0 docker"
        exit 1
    fi

    # The image installs from this checkout, as the remote $VERSION it would download otherwise
    local remote_dir
    remote_dir=$(mktemp -d)
    ln -sfn "$ROOT_DIR" "$remote_dir/$VERSION"
    python3 -m http.server "${REMOTE_ADDRESS#*:}" --bind "${REMOTE_ADDRESS%:*}" --directory "$remote_dir" \
        > "$remote_dir.log" 2>&1 &
    # shellcheck disable=SC2064
    trap "kill $! 2> /dev/null || true" EXIT
    curl -fsS --retry 5 --retry-connrefused -o /dev/null "http://$REMOTE_ADDRESS/$VERSION/install/install.sh"

    # The nested dockerd loads the images and pulls the extensions, iptables-nft can't initialize under qemu-user
    docker run --rm --privileged \
        -v "$ROOT_DIR:/files" \
        -e PATH=/pimod:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        -e GITHUB_REPOSITORY="$REPOSITORY" \
        -e VERSION="$VERSION" \
        -e REMOTE="http://$REMOTE_ADDRESS" \
        -e DOCKER_USER="$DOCKER_USER" \
        -e LOCAL_IMAGES_DIR=/root/blueos-images \
        -e BASE_IMAGE="$BASE_IMAGE" \
        -e BOARD=bcm_2712 \
        -e UGV_EXTENSIONS="${UGV_EXTENSIONS:-}" \
        -e DOCKER_EXTRA_OPTS="--iptables=false --ip6tables=false --bridge=none" \
        --workdir=/files \
        "nature40/pimod:$PIMOD_VERSION" pimod.sh deploy/pimod/blueos.Pifile

    customize_image deploy/pimod/blueos.img

    local name="UGV-Control-$VERSION-raspberry-pi5"
    mkdir -p "$OUTPUT_DIR"
    echo "Compressing $OUTPUT_DIR/$name.img.xz"
    xz -T0 -6 --stdout deploy/pimod/blueos.img > "$OUTPUT_DIR/$name.img.xz"
    rm deploy/pimod/blueos.img
    (cd "$OUTPUT_DIR" && sha256sum "$name.img.xz" | tee "$name.img.xz.sha256")
}

# The image settings are checked first, a typo would otherwise show up after the docker images were built
if ! [[ "$UGV_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
    echo "UGV_HOSTNAME '$UGV_HOSTNAME' is not valid: use lowercase letters, digits and inner dashes."
    exit 1
fi
ssh_keys > /dev/null
hotspot_settings > /dev/null

case "${1:-all}" in
    docker) build_docker_images ;;
    image) build_raspberry_image ;;
    all) build_docker_images && build_raspberry_image ;;
    *) echo "Usage: $0 [docker|image|all]" && exit 1 ;;
esac
