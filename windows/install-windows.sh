#!/bin/bash
# Install Windows 11 from the ISO in this directory into windows11.qcow2.
# The answer file creates local admin clab / clab@123, enables RDP, and
# registers a startup script that turns on wired 802.1X (PEAP-MSCHAPv2)
# for every adapter except the containerlab management NIC.
set -euo pipefail

# Directory containing this script, after resolving symlinks. $0 is not used:
# it changes when the script is invoked through a relative path or a link.
# CDPATH is cleared so a caller's cd path does not redirect the lookup.
script_dir() {
    local src=${BASH_SOURCE[0]}
    local dir
    while [[ -L $src ]]; do
        dir=$(CDPATH= cd -- "$(dirname -- "$src")" && pwd)
        src=$(readlink -- "$src")
        [[ $src == /* ]] || src=$dir/$src
    done
    (CDPATH= cd -- "$(dirname -- "$src")" && pwd)
}

ORIG_CWD=$(pwd)
ROOT=$(script_dir)

# Absolute, symlink-free path. A relative value that exists from the caller's
# working directory is kept (so WIN_ISO=../images/Win11.iso works). Anything
# else is relative to this script, not to a fixed home directory.
abspath() {
    local p=$1
    case $p in
        /*) ;;
        *)
            if [[ -e "$ORIG_CWD/$p" ]]; then
                p=$ORIG_CWD/$p
            else
                p=$ROOT/$p
            fi
            ;;
    esac
    if command -v realpath >/dev/null 2>&1; then
        realpath -m -- "$p"
    else
        python3 -c 'import os,sys; print(os.path.abspath(os.path.expanduser(sys.argv[1])))' "$p"
    fi
}

cd "$ROOT"
DISK=$(abspath "${WIN_DISK:-windows11.qcow2}")
BUILD=$(abspath "${BUILD_DIR:-build}")
MNT="$BUILD/iso"
ANSWER="$BUILD/answer"
LOG="$BUILD/install.log"
CODE=""
VARS_SRC=""
DISK_NAME=$(basename "$DISK")

mkdir -p "$BUILD" "$MNT"
exec > >(tee -a "$LOG") 2>&1
echo "---- $(date -Is) install-windows.sh ----"

RESUME=0
if [[ -f "$BUILD/INSTALLED" && -f "$DISK" && "${REBUILD:-0}" != "1" ]]; then
    echo "$DISK_NAME is already installed. Set REBUILD=1 to install again."
    exit 0
fi
if [[ -f "$DISK" && "${REBUILD:-0}" != "1" ]]; then
    bytes=$(qemu-img info --output=json "$DISK" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("actual-size", 0))')
    if [[ "$bytes" -gt 1000000000 ]]; then
        RESUME=1
        echo "Disk already has Windows ($(numfmt --to=iec "$bytes" 2>/dev/null || echo "$bytes")). Resuming at specialize."
    fi
fi

if [[ -n ${WIN_ISO:-} ]]; then
    ISO=$(abspath "$WIN_ISO")
    if [[ ! -f "$ISO" ]]; then
        echo "WIN_ISO does not exist: $ISO"
        exit 1
    fi
else
    mapfile -t ISOS < <(find "$ROOT" -maxdepth 1 -type f -name '*.iso' | sort)
    if [[ ${#ISOS[@]} -eq 0 ]]; then
        echo "Put a Windows 11 ISO in $ROOT, or set WIN_ISO, and run make."
        exit 1
    fi
    ISO=${ISOS[0]}
    if [[ ${#ISOS[@]} -gt 1 ]]; then
        echo "More than one ISO in $ROOT. Using $(basename "$ISO"). Set WIN_ISO to choose another."
    fi
fi

iso_bytes() {
    isoinfo -d -i "$1" | awk '/^Volume size is:/ {printf "%.0f\n", $4 * 2048}'
}

if ! expected_bytes=$(iso_bytes "$ISO") || [[ ! $expected_bytes =~ ^[1-9][0-9]*$ ]]; then
    echo "Could not read the expected size of $ISO. Check that isoinfo is installed and the file has a valid ISO header."
    exit 1
fi

echo "Waiting for $ISO to finish copying."
deadline=$((SECONDS + 3 * 3600))
while true; do
    copied_bytes=$(stat -c %s "$ISO")
    if (( copied_bytes >= expected_bytes )); then
        break
    fi
    if (( SECONDS > deadline )); then
        echo "Timed out waiting for the ISO to reach $expected_bytes bytes."
        exit 1
    fi
    echo "  $(date -Is) $copied_bytes / $expected_bytes"
    sleep 20
done
sleep 15
if (( $(stat -c %s "$ISO") < expected_bytes )); then
    echo "ISO shrank or is still short after the settle wait."
    exit 1
fi
echo "ISO is complete ($(stat -c %s "$ISO") bytes)."

if [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    echo "/dev/kvm is not usable by $(id -un). Add this user to the kvm group and log in again."
    exit 1
fi

# Debian, Ubuntu, Fedora, and RHEL ship the same firmware under different
# directories. OVMF_CODE and OVMF_VARS override the search.
find_ovmf() {
    if [[ -n ${OVMF_CODE:-} || -n ${OVMF_VARS:-} ]]; then
        CODE=$(abspath "${OVMF_CODE:-}")
        VARS_SRC=$(abspath "${OVMF_VARS:-}")
        return
    fi
    local dir pair code vars
    local dirs=()
    [[ -n ${OVMF_DIR:-} ]] && dirs+=("$(abspath "$OVMF_DIR")")
    dirs+=(/usr/share/OVMF /usr/share/ovmf /usr/share/edk2/ovmf /usr/share/edk2/ovmf/x64 /usr/share/edk2/x64 /usr/share/qemu)
    for dir in "${dirs[@]}"; do
        [[ -d "$dir" ]] || continue
        for pair in \
            OVMF_CODE_4M.secboot.fd:OVMF_VARS_4M.ms.fd \
            OVMF_CODE_4M.secboot.fd:OVMF_VARS_4M.fd \
            OVMF_CODE.secboot.4m.fd:OVMF_VARS.4m.fd \
            OVMF_CODE.secboot.fd:OVMF_VARS.secboot.fd \
            OVMF_CODE.secboot.fd:OVMF_VARS.ms.fd \
            OVMF_CODE_4M.ms.fd:OVMF_VARS_4M.ms.fd \
            OVMF_CODE_4M.fd:OVMF_VARS_4M.fd \
            OVMF_CODE.4m.fd:OVMF_VARS.4m.fd \
            OVMF_CODE.fd:OVMF_VARS.fd
        do
            code=${pair%%:*}
            vars=${pair#*:}
            if [[ -f "$dir/$code" && -f "$dir/$vars" ]]; then
                CODE=$dir/$code
                VARS_SRC=$dir/$vars
                return
            fi
        done
    done
}
find_ovmf
if [[ -z "$CODE" || ! -f "$CODE" || -z "$VARS_SRC" || ! -f "$VARS_SRC" ]]; then
    echo "OVMF firmware was not found. Install ovmf, or set OVMF_CODE and OVMF_VARS."
    exit 1
fi
echo "Firmware code $CODE"
echo "Firmware vars $VARS_SRC"

as_root() {
    if [[ $(id -u) -eq 0 ]]; then
        "$@"
    else
        sudo -n "$@"
    fi
}
if ! mountpoint -q "$MNT"; then
    if ! as_root mount -o loop,ro "$ISO" "$MNT"; then
        echo "Could not mount $ISO. Run this script as root, or allow passwordless sudo for mount and umount."
        exit 1
    fi
fi
cleanup() {
    if [[ -f "$BUILD/qemu.pid" ]] && kill -0 "$(cat "$BUILD/qemu.pid")" 2>/dev/null; then
        kill "$(cat "$BUILD/qemu.pid")" 2>/dev/null || true
    fi
    if [[ -f "$BUILD/swtpm.pid" ]]; then
        kill "$(cat "$BUILD/swtpm.pid")" 2>/dev/null || true
    fi
    as_root umount "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

wait_for() {
    local pid=$1 minutes=$2 i
    for ((i = 0; i < minutes; i++)); do
        if ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid"
            return $?
        fi
        echo "  $(date -Is) qemu $pid still running (${i}m)"
        sleep 60
    done
    echo "qemu timed out after ${minutes}m"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return 1
}

WIM="$MNT/sources/install.wim"
if [[ ! -f "$WIM" ]]; then
    echo "No install.wim on the ISO."
    exit 1
fi

# Prefer a Pro edition. Home cannot accept incoming Remote Desktop.
mapfile -t EDITIONS < <(wiminfo "$WIM" | awk '
    /^Index:/ { idx = $2 }
    /^Name:/ {
        name = $0
        sub(/^Name:[[:space:]]*/, "", name)
        print idx "\t" name
    }
')
if [[ ${#EDITIONS[@]} -eq 0 ]]; then
    echo "wiminfo returned no editions."
    wiminfo "$WIM" || true
    exit 1
fi
printf 'Editions:\n'
printf '  %s\n' "${EDITIONS[@]}"

pick=""
for want in \
    "Windows 11 Pro" \
    "Windows 11 Pro for Workstations" \
    "Windows 11 Enterprise" \
    "Windows 11 Education" \
    "Windows 11 Pro N" \
    "Windows 11 Enterprise N" \
    "Windows 11 Education N" \
    "Windows 11 Home" \
    "Windows 11 Home Single Language" \
    "Windows 11 Home N"
do
    for row in "${EDITIONS[@]}"; do
        name=${row#*$'\t'}
        if [[ "$name" == "$want" ]]; then
            pick=$name
            break 2
        fi
    done
done
if [[ -z "$pick" ]]; then
    pick=${EDITIONS[0]#*$'\t'}
fi

declare -A KEYS=(
    ["Windows 11 Pro"]="W269N-WFGWX-YVC9B-4J6C9-T83GX"
    ["Windows 11 Pro for Workstations"]="NRG8B-VKK3Q-CXVCJ-9G2XF-6Q84J"
    ["Windows 11 Pro N"]="MH37W-N47XK-V7XM9-C7227-GCQG9"
    ["Windows 11 Enterprise"]="NPPR9-FWDCX-D2C8J-H872K-2YT43"
    ["Windows 11 Enterprise N"]="DPH2V-TTNVB-4X9Q3-TJR4H-KHJW4"
    ["Windows 11 Education"]="NW6C2-QMPVW-D7KKK-3GKT6-VCFB2"
    ["Windows 11 Education N"]="2WH4N-8QGBV-H22JP-CT43Q-MDWWJ"
    ["Windows 11 Home"]="YTMG3-N6DKC-DKB77-7M9GH-8HVX7"
    ["Windows 11 Home Single Language"]="BT79Q-G7N6G-PGBYW-4YWX6-6F4BT"
    ["Windows 11 Home N"]="4CPRK-NM3K3-X6XXQ-RXX86-WXCHW"
)
PRODUCT_KEY=${KEYS[$pick]:-}
if [[ -z "$PRODUCT_KEY" ]]; then
    echo "No setup key is known for edition '$pick'."
    exit 1
fi
echo "Installing $pick"
as_root umount "$MNT" || true

rm -rf "$ANSWER"
mkdir -p "$ANSWER"
python3 "$ROOT/answer/make-unattend.py" \
    --image-name "$pick" \
    --product-key "$PRODUCT_KEY" \
    --output "$ANSWER/autounattend.xml"
cp "$ROOT/answer/install.cmd" "$ROOT/answer/enable-dot1x.ps1" "$ANSWER/"
rm -f "$BUILD/answer.iso"
genisoimage -J -joliet-long -iso-level 3 -V ANSWER -o "$BUILD/answer.iso" "$ANSWER"

start_swtpm() {
    if [[ -f "$BUILD/swtpm.pid" ]] && kill -0 "$(cat "$BUILD/swtpm.pid")" 2>/dev/null && [[ -S "$BUILD/swtpm.sock" ]]; then
        return
    fi
    if [[ -f "$BUILD/swtpm.pid" ]]; then
        kill "$(cat "$BUILD/swtpm.pid")" 2>/dev/null || true
    fi
    rm -f "$BUILD/swtpm.sock"
    if [[ ! -f "$BUILD/tpm/tpm2-00.permall" ]]; then
        mkdir -p "$BUILD/tpm"
        swtpm_setup --tpm2 --tpm-state "$BUILD/tpm" --lock-nvram
    fi
    swtpm socket --tpm2 --tpmstate "dir=$BUILD/tpm" \
        --ctrl "type=unixio,path=$BUILD/swtpm.sock" \
        --pid "file=$BUILD/swtpm.pid" --daemon
    for _ in $(seq 1 50); do
        [[ -S "$BUILD/swtpm.sock" ]] && return
        sleep 0.1
    done
    echo "swtpm socket did not appear"
    exit 1
}

if [[ "$RESUME" == "0" ]]; then
    rm -rf "$BUILD/tpm" "$BUILD/OVMF_VARS.fd" "$DISK"
    cp "$VARS_SRC" "$BUILD/OVMF_VARS.fd"
    qemu-img create -f qcow2 "$DISK" "${WIN_DISK_SIZE:-64G}"
fi

run_qemu() {
    local vars=$1
    shift
    exec qemu-system-x86_64 \
        -machine q35,accel=kvm \
        -cpu host \
        -smp "${WIN_SMP:-4}",sockets=1,cores="${WIN_SMP:-4}",threads=1 \
        -m "${WIN_RAM:-8192}" \
        -display "vnc=${WIN_VNC:-127.0.0.1:71}" \
        -serial file:"$BUILD/serial.log" \
        -monitor "unix:$BUILD/qemu.mon,server,nowait" \
        -drive "if=pflash,format=raw,readonly=on,file=$CODE" \
        -drive "if=pflash,format=raw,file=$vars" \
        -drive "if=none,id=disk,file=$DISK,format=qcow2" \
        -device ich9-ahci,id=ahci \
        -device ide-hd,drive=disk,bus=ahci.0,bootindex=1 \
        -chardev "socket,id=chrtpm,path=$BUILD/swtpm.sock" \
        -tpmdev emulator,id=tpm0,chardev=chrtpm \
        -device tpm-tis,tpmdev=tpm0 \
        -netdev user,id=net0,restrict=on \
        -device e1000e,netdev=net0 \
        "$@"
}

if [[ "$RESUME" == "0" ]]; then
echo "Phase 1: copy Windows onto the disk."
start_swtpm
rm -f "$BUILD/qemu.mon"
run_qemu "$BUILD/OVMF_VARS.fd" -no-reboot \
    -drive "file=$ISO,media=cdrom,if=none,id=inst,readonly=on" \
    -device ide-cd,drive=inst,bus=ahci.1,bootindex=0 \
    -drive "file=$BUILD/answer.iso,media=cdrom,if=none,id=ans,readonly=on" \
    -device ide-cd,drive=ans,bus=ahci.2 &
echo $! >"$BUILD/qemu.pid"
# Windows bootmgr waits for a key before leaving the ISO. Phase 1 is the only
# time that prompt appears; later boots use the installed disk.
python3 - "$BUILD/qemu.mon" <<'PY' &
import socket, sys, time
path = sys.argv[1]
time.sleep(3)
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.settimeout(5)
sock.connect(path)
sock.recv(1024)
for _ in range(40):
    sock.sendall(b"sendkey ret\n")
    time.sleep(1)
PY
wait_for "$(cat "$BUILD/qemu.pid")" 50 || echo "Phase 1 qemu exited non-zero"
echo "Phase 1 finished"
actual=$(qemu-img info --output=json "$DISK" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("actual-size", 0))')
if (( actual < 1000000000 )); then
    echo "Install did not write a Windows image (disk actual size $actual)."
    exit 1
fi
fi

echo "Phase 2: specialize, OOBE, 802.1X startup script, shutdown."
start_swtpm
cp "$VARS_SRC" "$BUILD/OVMF_VARS.phase2.fd"
rm -f "$BUILD/qemu.mon"
run_qemu "$BUILD/OVMF_VARS.phase2.fd" \
    -drive "file=$BUILD/answer.iso,media=cdrom,if=none,id=ans,readonly=on" \
    -device ide-cd,drive=ans,bus=ahci.2 &
echo $! >"$BUILD/qemu.pid"
wait_for "$(cat "$BUILD/qemu.pid")" 90 || { echo "Phase 2 did not shut down cleanly"; exit 1; }
echo "Phase 2 finished"

echo "Compacting $DISK"
qemu-img convert -O qcow2 -c "$DISK" "$DISK.compact"
mv "$DISK.compact" "$DISK"
touch "$BUILD/INSTALLED"
echo "Installed $(qemu-img info "$DISK" | awk '/virtual size|disk size/')"
