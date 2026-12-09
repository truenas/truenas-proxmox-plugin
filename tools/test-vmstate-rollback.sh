#!/usr/bin/env bash
#
# Snapshot-with-memory-state + rollback regression test
#
# Verifies that a VM on a truenasplugin storage can be snapshotted with its
# RAM (`qm snapshot --vmstate 1`) and rolled back, and that the rollback
# restores BOTH the guest's memory and its disk contents.
#
# Usage: ./test-vmstate-rollback.sh STORAGE_ID [VMID] [ISO_VOLID]
#
#   STORAGE_ID  truenasplugin storage to test (iSCSI or NVMe/TCP)
#   VMID        VM ID for the temporary test VM (default: 890)
#   ISO_VOLID   bootable ISO that stops at a text prompt and accepts
#               keyboard input (default: FreeBSD bootonly ISO on `local`)
#
# Run on a Proxmox node with the plugin installed. Exit code 0 = pass.
#
# How it proves a memory restore without a guest agent:
#   1. Type marker A into the guest console (it lands in guest RAM).
#   2. Write pattern A to the VM's disk from the host.
#   3. Snapshot with --vmstate 1.
#   4. Type marker B, write pattern B.
#   5. Roll back.
#   6. Dump guest RAM from the host (QEMU pmemsave) and search for the
#      markers: A must be present, B must be absent. The disk must hold
#      pattern A again, and the guest must still accept input.
# Step 4's "B is in RAM" check is the control: without it, a dump that
# never contains B would make step 6 pass for the wrong reason.
#
# The test creates one VM named `vmstate-rollback-test`, one 1 GiB volume and
# one state volume on STORAGE_ID, and removes them all afterwards. It refuses
# to run if VMID already belongs to a VM with a different name.

set -uo pipefail

STORAGE="${1:-}"
ID="${2:-890}"
ISO="${3:-local:iso/FreeBSD-15.0-RELEASE-amd64-bootonly.iso}"
VM_NAME="vmstate-rollback-test"
MEM_MB=512
MARK_A="zqxalpha7391"
MARK_B="zqxbravo5824"
MARK_C="zqxcharlie1146"
NODE="$(hostname)"
DUMP="/var/tmp/${VM_NAME}-${ID}-ram.bin"
LOG="/var/tmp/${VM_NAME}-${STORAGE}.log"
RESULT=PASS
CREATED=0

if [[ -z "$STORAGE" || "$STORAGE" == "-h" || "$STORAGE" == "--help" ]]; then
    sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi

: > "$LOG"
say()   { echo "$@" | tee -a "$LOG"; }
check() {
    if [[ "$2" == "$3" ]]; then say "  ok   $1 ($2)"
    else say "  FAIL $1: got '$2', expected '$3'"; RESULT=FAIL; fi
}
mon() { pvesh create "/nodes/${NODE}/qemu/${ID}/monitor" --command "$1" 2>&1; }

# Type a lowercase string plus Enter into the guest console.
typestr() {
    local s="$1" c i
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:$i:1}"
        case "$c" in " ") c=spc ;; "=") c=equal ;; esac
        mon "sendkey $c" >/dev/null
    done
    mon "sendkey ret" >/dev/null
}

# Dump guest RAM and report how often each marker occurs: "A=<n> B=<n>".
ramcount() {
    rm -f "$DUMP"
    mon "pmemsave 0 $((MEM_MB * 1024 * 1024)) \"$DUMP\"" >/dev/null
    sleep 2
    if [[ ! -s "$DUMP" ]]; then echo "DUMP-MISSING"; return; fi
    printf 'A=%s B=%s' "$(grep -c -a "$MARK_A" "$DUMP")" "$(grep -c -a "$MARK_B" "$DUMP")"
    rm -f "$DUMP"
}

# Parse "A=<n> B=<n>" into RAM_A / RAM_B; mark the run failed if unusable.
parse_ram() {
    RAM_A=x; RAM_B=x
    if [[ "$1" =~ ^A=([0-9]+)\ B=([0-9]+)$ ]]; then
        RAM_A="${BASH_REMATCH[1]}"; RAM_B="${BASH_REMATCH[2]}"
    else
        say "  FAIL no usable RAM dump ($1)"; RESULT=FAIL
    fi
}
present() { [[ "$1" =~ ^[0-9]+$ && "$1" -gt 0 ]] && echo yes || echo no; }

disk_pattern() { dd if="$1" bs=1M skip=8 count=1 iflag=direct status=none | head -c 4; }
write_pattern() { head -c 1048576 /dev/zero | tr '\0' "$2" | dd of="$1" bs=1M seek=8 oflag=direct status=none; sync; }

cleanup() {
    rm -f "$DUMP"
    if [[ "$CREATED" == "1" ]]; then
        qm stop "$ID" >/dev/null 2>&1
        qm destroy "$ID" --purge >/dev/null 2>&1
    fi
}
trap cleanup EXIT

# ---- preconditions -------------------------------------------------------
if [[ $EUID -ne 0 ]]; then echo "must run as root on a Proxmox node" >&2; exit 2; fi
if ! pvesm status --storage "$STORAGE" 2>/dev/null | awk 'NR==2{exit !($2=="truenasplugin" && $3=="active")}'; then
    echo "storage '$STORAGE' is not an active truenasplugin storage" >&2; exit 2
fi
if ! pvesm path "$ISO" >/dev/null 2>&1; then
    echo "ISO '$ISO' not found; pass a bootable ISO volid as the third argument" >&2; exit 2
fi
if qm config "$ID" >/dev/null 2>&1; then
    existing=$(qm config "$ID" | awk '/^name:/{print $2}')
    if [[ "$existing" != "$VM_NAME" ]]; then
        echo "VMID $ID is in use by '$existing'; refusing to touch it. Pass another VMID." >&2; exit 2
    fi
    say "== removing leftover test VM $ID from an earlier run =="
    qm unlock "$ID" >/dev/null 2>&1; qm stop "$ID" >/dev/null 2>&1; qm destroy "$ID" --purge >/dev/null 2>&1
fi

# ---- setup ---------------------------------------------------------------
say "== setup: VM $ID on $STORAGE (node $NODE) =="
qm create "$ID" --name "$VM_NAME" --memory "$MEM_MB" --scsihw virtio-scsi-pci \
    --scsi0 "$STORAGE:1" --ide2 "$ISO,media=cdrom" --boot order=ide2 --vga std \
    --net0 virtio,bridge=vmbr0 2>&1 | tail -1 | tee -a "$LOG"
CREATED=1
VOLID=$(qm config "$ID" | awk '/^scsi0:/{print $2}' | cut -d, -f1)
say "  disk volume: $VOLID"
qm start "$ID" 2>&1 | tail -1 | tee -a "$LOG"
DEV=$(pvesm path "$VOLID")
say "  host device: $DEV"
if [[ ! -b "$DEV" ]]; then
    say "  FAIL $DEV is not a block device; aborting before any write"
    exit 1
fi

say "== boot to a text prompt =="
sleep 25
mon "sendkey 3" >/dev/null      # FreeBSD boot menu: 3 = escape to loader prompt
sleep 4
PID_BEFORE=$(cat "/run/qemu-server/${ID}.pid" 2>/dev/null)

# ---- state A -------------------------------------------------------------
say "== state A: marker A in RAM, pattern A on disk =="
typestr "set m=$MARK_A"
write_pattern "$DEV" A
R=$(ramcount); say "  RAM before snapshot: $R"; parse_ram "$R"
check "marker A reached guest RAM" "$(present "$RAM_A")" "yes"
check "marker B not yet in RAM" "$RAM_B" "0"

say "== snapshot s1 with memory state =="
T0=$(date +%s)
qm snapshot "$ID" s1 --vmstate 1 2>&1 | tail -4 | tee -a "$LOG"
say "  snapshot took $(($(date +%s) - T0))s"
VMSTATE=$(qm config "$ID" --snapshot s1 | awk '/^vmstate:/{print $2}')
say "  vmstate volume: ${VMSTATE:-<none>}"
check "snapshot listed" "$(qm listsnapshot "$ID" | grep -c ' s1 ')" "1"
check "vmstate volume is on $STORAGE" "${VMSTATE%%:*}" "$STORAGE"
check "VM still running after snapshot" "$(qm status "$ID" | awk '{print $2}')" "running"

# ---- state B -------------------------------------------------------------
say "== state B: marker B in RAM, pattern B on disk =="
typestr "set n=$MARK_B"
write_pattern "$DEV" B
R=$(ramcount); say "  RAM before rollback: $R"; parse_ram "$R"
check "marker B reached guest RAM (control)" "$(present "$RAM_B")" "yes"
check "disk holds pattern B before rollback" "$(disk_pattern "$DEV")" "BBBB"

# ---- rollback ------------------------------------------------------------
say "== rollback to s1 =="
T0=$(date +%s)
qm rollback "$ID" s1 2>&1 | tail -6 | tee -a "$LOG"
say "  rollback took $(($(date +%s) - T0))s"
sleep 5
check "VM running after rollback" "$(qm status "$ID" | awk '{print $2}')" "running"
R=$(ramcount); say "  RAM after rollback: $R"; parse_ram "$R"
check "marker A present in RAM after rollback" "$(present "$RAM_A")" "yes"
check "marker B absent from RAM after rollback" "$RAM_B" "0"
check "disk holds pattern A after rollback" "$(disk_pattern "$(pvesm path "$VOLID")")" "AAAA"
say "  qemu pid before/after: $PID_BEFORE / $(cat "/run/qemu-server/${ID}.pid" 2>/dev/null)" \
    "(a new pid is expected: rollback restarts QEMU and loads the saved state)"

# The guest must be live, not frozen: type again and see it arrive in RAM.
typestr "set p=$MARK_C"
rm -f "$DUMP"; mon "pmemsave 0 $((MEM_MB * 1024 * 1024)) \"$DUMP\"" >/dev/null; sleep 2
check "guest accepts input after rollback" \
    "$([[ -s "$DUMP" && $(grep -c -a "$MARK_C" "$DUMP") -gt 0 ]] && echo yes || echo no)" "yes"
rm -f "$DUMP"

# ---- cleanup and leak check ----------------------------------------------
say "== volumes on $STORAGE for VM $ID before cleanup =="
pvesm list "$STORAGE" --vmid "$ID" 2>&1 | tail -n +2 | awk '{print "  "$1, $4}' | tee -a "$LOG"

say "== cleanup: delete snapshot, destroy VM =="
qm delsnapshot "$ID" s1 2>&1 | tail -3 | tee -a "$LOG"
check "snapshot gone" "$(qm listsnapshot "$ID" | grep -c ' s1 ')" "0"
sleep 3
check "state volume removed with the snapshot" \
    "$(pvesm list "$STORAGE" --vmid "$ID" 2>/dev/null | grep -c -- '-state-')" "0"
qm stop "$ID" >/dev/null 2>&1
qm destroy "$ID" --purge 2>&1 | tail -1 | tee -a "$LOG"
CREATED=0
sleep 15
check "no volumes left for VM $ID" "$(pvesm list "$STORAGE" --vmid "$ID" 2>/dev/null | tail -n +2 | wc -l)" "0"

say "RESULT=$RESULT   (log: $LOG)"
[[ "$RESULT" == "PASS" ]]
