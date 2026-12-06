#!/usr/bin/env bash

# Builds UGV Control for the Raspberry Pi 5, see deploy/ugv/README.md.
#   build.sh docker  builds the arm64 bootstrap and core images into deploy/pimod/images
#   build.sh image   turns them into deploy/ugv/out/<name>.img.xz, ready to flash
#   build.sh         does both
# Required setting, the vehicle only answers through ZeroTier:
#   UGV_ZEROTIER_NETWORK  ZeroTier network the vehicle joins on its first boot, its 16 hexadecimal digits
# Optional settings:
#   UGV_HOSTNAME          vehicle name shown as BOARD (default: blueos)
#   UGV_EXTENSIONS        extensions to preinstall with ZeroTier, format in install/kraken/set_default_extensions.sh
#   UGV_SSH_PASSWORD      password of pi, ssh only answers through ZeroTier (default: random)
#   UGV_SSH_KEYS          public ssh keys allowed to log in as pi, separated by ";" or new lines
#   UGV_OPERATOR_USER     login of the web interface (default: operator)
#   UGV_OPERATOR_PASSWORD its password (default: random)
#   UGV_PUBLIC_LOGS       true when others can read the build log (default: true in CI, false otherwise). The image
#                         build prints the random passwords at its end, a public log gets them encrypted with age for
#                         the ssh-ed25519 and ssh-rsa keys of UGV_SSH_KEYS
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
UGV_ZEROTIER_NETWORK=${UGV_ZEROTIER_NETWORK:-}
UGV_ZEROTIER_NETWORK=${UGV_ZEROTIER_NETWORK,,}
UGV_OPERATOR_USER=${UGV_OPERATOR_USER:-operator}
UGV_PUBLIC_LOGS=${UGV_PUBLIC_LOGS:-${GITHUB_ACTIONS:-false}}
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

# Prints the Wi-Fi service settings without hotspot. The image turns the radio and the service off, these keep a Wi-Fi
# turned back on from bringing up the BlueOS hotspot with its public blueosap password
wifi_settings() {
    cat <<'EOF'
{
    "VERSION": 1,
    "hotspot_enabled": false,
    "hotspot_ssid": null,
    "hotspot_password": null,
    "smart_hotspot_enabled": false
}
EOF
}

# Prints the startup.json of the bootstrap it reads, with the Wi-Fi service of the core turned off. The interface then
# shows Wi-Fi as disabled instead of asking a service that has no radio
startup_without_wifi() {
    python3 -c '
import json
import sys

config = json.load(sys.stdin)
config["core"]["environment"] = [*config["core"].get("environment", []), "BLUEOS_DISABLE_SERVICES=wifi"]
print(json.dumps(config, indent=4))
'
}

# The keys age can encrypt for, it takes neither ecdsa nor security keys
age_recipients() {
    ssh_keys | grep -E "^(ssh-ed25519|ssh-rsa) " || true
}

# A given password goes through custom.toml, openssl and the login form, only printable ASCII survives them all
check_password() {
    python3 - "$1" <<'EOF'
import os
import sys

name = sys.argv[1]
password = os.environ.get(name, "")
if password and not (8 <= len(password) <= 128 and all(" " <= char <= "~" for char in password)):
    sys.exit(f"{name} is not valid: use 8 to 128 printable ASCII characters.")
EOF
}

# Four groups of four letters and digits, about 92 bits, without the characters easy to misread once written down
random_password() {
    python3 -c '
import secrets

alphabet = "23456789abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ"
print("-".join("".join(secrets.choice(alphabet) for _ in range(4)) for _ in range(4)))'
}

# Prints the custom.toml Raspberry Pi OS applies on the first boot, with the vehicle name and the password of pi
first_boot_config() {
    PASSWORD_HASH=$SSH_PASSWORD_HASH python3 - "$UGV_HOSTNAME" install/boards/config.toml <<'EOF'
import os
import re
import sys

hostname, path = sys.argv[1:]
with open(path, encoding="utf-8") as file:
    config = file.read()
# A crypt hash only has characters a TOML string takes as they are
for key, value in (("hostname", hostname), ("password", os.environ["PASSWORD_HASH"])):
    config, count = re.subn(rf"^{key} = .*$", lambda _: f'{key} = "{value}"', config, flags=re.MULTILINE)
    if count != 1:
        sys.exit(f"{path} has {count} '{key} = ' lines instead of one.")
print(config, end="")
EOF
}

# Prints the auth service settings with the operator account, hashed as hash_password of core/services/auth/main.py
auth_settings() {
    OPERATOR_PASSWORD=$OPERATOR_PASSWORD python3 - "$UGV_OPERATOR_USER" <<'EOF'
import hashlib
import json
import os
import secrets
import sys

iterations = 200_000
salt = secrets.token_bytes(16)
digest = hashlib.pbkdf2_hmac("sha256", os.environ["OPERATOR_PASSWORD"].encode(), salt, iterations)
settings = {
    "VERSION": 1,
    "enabled": True,
    "username": sys.argv[1],
    "password_hash": f"pbkdf2_sha256${iterations}${salt.hex()}${digest.hex()}",
    "sessions": {},
}
print(json.dumps(settings, indent=4))
EOF
}

# The random passwords exist only in this output, the image keeps nothing but their hashes
print_passwords() {
    local name=$1
    [[ -n "$PRINTED_PASSWORDS" ]] || return 0
    echo
    if [[ "$UGV_PUBLIC_LOGS" == true ]]; then
        printf '%s' "$PRINTED_PASSWORDS" | age --armor -R <(age_recipients) > "$OUTPUT_DIR/$name.passwords.age"
        echo "Passwords of $name, encrypted for the ssh keys of the image and saved next to it as $name.passwords.age."
        echo "Only the private key reads them: age -d -i ~/.ssh/id_ed25519 $name.passwords.age"
        cat "$OUTPUT_DIR/$name.passwords.age"
    else
        echo "Passwords of $name, write them down, the image only keeps their hashes:"
        printf '%s' "$PRINTED_PASSWORDS"
    fi
}

customize_image() {
    local image=$1 mount_dir mapper startup startup_config missing=()
    mount_dir=$(mktemp -d)
    mapper=/dev/mapper/$(sudo kpartx -avs "$image" | sed -E 's/.*(loop[0-9]+)p[0-9]+.*/\1/' | head -1)

    sudo mount "${mapper}p1" "$mount_dir"
    first_boot_config | sudo tee "$mount_dir/custom.toml" > /dev/null
    # No Wi-Fi at all, neither hotspot nor client: the vehicle is reached through ZeroTier over Ethernet
    printf '\n[all]\ndtoverlay=disable-wifi\n' | sudo tee -a "$mount_dir/config.txt" > /dev/null
    # The firmware loads disable-wifi-pi5 in its place on the Pi 5, an image without that would keep its Wi-Fi on
    if ! sudo test -f "$mount_dir/overlays/disable-wifi-pi5.dtbo" \
        || ! sudo grep -qas disable-wifi-pi5 "$mount_dir/overlays/overlay_map.dtb"; then
        missing+=("overlays: disable-wifi-pi5 and its overlay_map.dtb entry")
    fi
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
    sudo mkdir -p "$mount_dir/root/.config/blueos/wifi-manager"
    wifi_settings | sudo tee "$mount_dir/root/.config/blueos/wifi-manager/settings-1.json" > /dev/null
    startup=$mount_dir/root/.config/blueos/bootstrap/startup.json
    if sudo test -f "$startup"; then
        startup_config=$(sudo cat "$startup")
        startup_without_wifi <<< "$startup_config" | sudo tee "$startup" > /dev/null
    else
        missing+=("rootfs: /root/.config/blueos/bootstrap/startup.json")
    fi
    # Made at build, so no visitor of the web interface gets to create the operator account first
    sudo install -d -m 700 "$mount_dir/root/.config/blueos/auth"
    auth_settings | sudo tee "$mount_dir/root/.config/blueos/auth/settings-1.json" > /dev/null
    # The ZeroTier extension joins the networks of networks.d when it starts, as zerotier-cli join would
    sudo install -d "$mount_dir/usr/blueos/extensions/zerotier/networks.d"
    sudo touch "$mount_dir/usr/blueos/extensions/zerotier/networks.d/$UGV_ZEROTIER_NETWORK.conf"
    sudo install -D -m 755 deploy/ugv/firewall/ugv-firewall "$mount_dir/usr/local/sbin/ugv-firewall"
    sudo install -D -m 644 deploy/ugv/firewall/ugv-firewall.service \
        "$mount_dir/etc/systemd/system/ugv-firewall.service"
    sudo ln -sfn /etc/systemd/system/ugv-firewall.service \
        "$mount_dir/etc/systemd/system/multi-user.target.wants/ugv-firewall.service"
    # The iptables links are absolute and point at the build machine from here, the binaries tell instead
    [[ -n "$(sudo find "$mount_dir/usr/sbin" -maxdepth 1 -name "xtables-*-multi")" ]] \
        || missing+=("rootfs: iptables for the firewall")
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

    # Made and hashed before the long build, so a missing tool fails early
    SSH_PASSWORD=${UGV_SSH_PASSWORD:-$(random_password)}
    OPERATOR_PASSWORD=${UGV_OPERATOR_PASSWORD:-$(random_password)}
    SSH_PASSWORD_HASH=$(openssl passwd -5 -stdin <<< "$SSH_PASSWORD")
    # Only the random ones are printed at the end, the given ones are known already
    PRINTED_PASSWORDS=""
    [[ -n "${UGV_SSH_PASSWORD:-}" ]] || PRINTED_PASSWORDS+="ssh through ZeroTier: pi / $SSH_PASSWORD"$'\n'
    [[ -n "${UGV_OPERATOR_PASSWORD:-}" ]] \
        || PRINTED_PASSWORDS+="web interface: $UGV_OPERATOR_USER / $OPERATOR_PASSWORD"$'\n'
    if [[ "$UGV_PUBLIC_LOGS" == true && -n "$PRINTED_PASSWORDS" ]]; then
        if ! command -v age > /dev/null; then
            echo "age encrypts the passwords for the public log, install it first."
            exit 1
        fi
        # Hidden from the rest of the log too, as the secrets of the workflow are
        if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
            echo "::add-mask::$SSH_PASSWORD"
            echo "::add-mask::$OPERATOR_PASSWORD"
        fi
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
    print_passwords "$name"
}

# The image settings are checked first, a typo would otherwise show up after the docker images were built
if ! [[ "$UGV_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
    echo "UGV_HOSTNAME '$UGV_HOSTNAME' is not valid: use lowercase letters, digits and inner dashes."
    exit 1
fi
# The firewall only lets ZeroTier in, an image without its network could only be reached with a keyboard
if [[ -z "$UGV_ZEROTIER_NETWORK" ]]; then
    echo "UGV_ZEROTIER_NETWORK is missing: the vehicle only answers through ZeroTier, give the ID of its network."
    exit 1
fi
if ! [[ "$UGV_ZEROTIER_NETWORK" =~ ^[0-9a-f]{16}$ ]]; then
    echo "UGV_ZEROTIER_NETWORK '$UGV_ZEROTIER_NETWORK' is not valid: use the 16 hex digits of the network ID."
    exit 1
fi
# The networks.d prepared in the image is the folder of this extension, another one may keep it elsewhere
if [[ -n "${UGV_EXTENSIONS:-}" && "$UGV_EXTENSIONS" != *"|williangalvani/zerotier|"* ]]; then
    echo "UGV_ZEROTIER_NETWORK needs the ZeroTier extension of williangalvani/zerotier in UGV_EXTENSIONS."
    exit 1
fi
if ! [[ "$UGV_OPERATOR_USER" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
    echo "UGV_OPERATOR_USER '$UGV_OPERATOR_USER' is not valid: use up to 64 letters, digits, dots, dashes, underscores."
    exit 1
fi
ssh_keys > /dev/null
check_password UGV_SSH_PASSWORD
check_password UGV_OPERATOR_PASSWORD
# A random password leaves the build only through its log, a log others read needs a key to encrypt it for
if [[ "$UGV_PUBLIC_LOGS" == true && -z "$(age_recipients)" ]] \
    && [[ -z "${UGV_SSH_PASSWORD:-}" || -z "${UGV_OPERATOR_PASSWORD:-}" ]]; then
    echo "The build log is public, it can't show the random passwords. Give UGV_SSH_KEYS an ssh-ed25519 or ssh-rsa"
    echo "key to get them encrypted for it, or set UGV_SSH_PASSWORD and UGV_OPERATOR_PASSWORD."
    exit 1
fi

case "${1:-all}" in
    docker) build_docker_images ;;
    image) build_raspberry_image ;;
    all) build_docker_images && build_raspberry_image ;;
    *) echo "Usage: $0 [docker|image|all]" && exit 1 ;;
esac
