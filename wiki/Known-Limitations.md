# Known Limitations

Important limitations, restrictions, and workarounds for the TrueNAS Proxmox VE Storage Plugin.

## Table of Contents

- [Storage Feature Limitations](#storage-feature-limitations)
  - [Only linked clones are instant](#only-linked-clones-are-instant)
  - [No Volume Shrinking](#no-volume-shrinking)
  - [Resize Headroom Limit](#resize-headroom-limit)
- [Content Type Limitations](#content-type-limitations)
  - [Supported content types](#supported-content-types)
  - [Not supported (and probably shouldn't be, in this plugin)](#not-supported-and-probably-shouldnt-be-in-this-plugin)
- [Snapshot Limitations](#snapshot-limitations)
  - [Rollback only to the most recent snapshot](#rollback-only-to-the-most-recent-snapshot)
  - [vzdump captures live state, not snapshot history](#vzdump-captures-live-state-not-snapshot-history)
- [Live Migration Limitations](#live-migration-limitations)
  - [Requires Shared Storage](#requires-shared-storage)
  - [vmstate Storage Considerations](#vmstate-storage-considerations)
- [TrueNAS Specific Limitations](#truenas-specific-limitations)
  - [nvmet-tcp missing .get_mdts → large-transfer I/O errors](#nvmet-tcp-missing-get_mdts--large-transfer-io-errors)
  - [TrueNAS HA + NVMe/TCP needs tn_nvme_manage_ports 0](#truenas-ha--nvmetcp-needs-tn_nvme_manage_ports-0)
  - [TrueNAS login rate limit](#truenas-login-rate-limit)
  - [Idle API connections are closed after 60 seconds](#idle-api-connections-are-closed-after-60-seconds)
  - [TrueNAS version](#truenas-version)
- [Proxmox Specific Limitations](#proxmox-specific-limitations)
  - [Proxmox Version Requirements](#proxmox-version-requirements)
  - ["Older storage API" warning after a Proxmox upgrade](#older-storage-api-warning-after-a-proxmox-upgrade)
  - [Not in the Proxmox repositories](#not-in-the-proxmox-repositories)
- [Network Limitations](#network-limitations)
  - [No NFS/CIFS Support](#no-nfscifs-support)
  - [IPv6 Considerations](#ipv6-considerations)
- [Security Limitations](#security-limitations)
  - [No Mutual CHAP (iSCSI)](#no-mutual-chap-iscsi)
  - [API Key Storage](#api-key-storage)
  - [No SCSI persistent reservations for HA fencing](#no-scsi-persistent-reservations-for-ha-fencing)
  - [`rename_volume` not implemented](#rename_volume-not-implemented)
- [Performance Limitations](#performance-limitations)
  - [Full Clone Performance](#full-clone-performance)
  - [Snapshot Overhead](#snapshot-overhead)
  - [Network-Bound Performance](#network-bound-performance)
  - [Multipath Read Performance Limitation](#multipath-read-performance-limitation)
- [Platform Limitations](#platform-limitations)
  - [Proxmox VE Only](#proxmox-ve-only)
  - [ZFS Dependency](#zfs-dependency)
- [Operational Limitations](#operational-limitations)
  - [No Storage Overcommit Protection](#no-storage-overcommit-protection)
- [Workarounds Summary](#workarounds-summary)

---

## Storage Feature Limitations

### Only linked clones are instant

**Limitation**: Only linked clones from a template are instant. Full
clones and cross-storage moves copy every block over the network.

The plugin exposes `clone_image()`, which performs an instant ZFS
clone on TrueNAS via `pool.snapshot.clone` — no data copy, metadata
only. PVE invokes it for **linked clones from a template**:

1. `qm template VMID` runs the plugin's `create_base`, which
   renames the source zvol to `base-VMID-disk-N` and takes an
   immutable `@__base__` snapshot.
2. `qm clone BASE_VMID NEW_VMID` (linked clone) calls the plugin's
   `clone_image()`, which clones the `@__base__` snapshot on
   TrueNAS.

Full clones (`qm clone --full`) and cross-storage disk moves
(`qm move_disk`) are routed by PVE through its own data-copy
mechanisms, not through our `clone_image()`. For cross-storage
*moves*, prefer `pvesm export | pvesm import` or
`qm migrate … --targetstorage`, which route through the plugin's
`volume_export`/`volume_import` methods.

### No Volume Shrinking

**Limitation**: Cannot reduce volume size, only grow

**Explanation**: ZFS does not support zvol shrinking

**Impact**:
- Can only use `qm resize VMID diskN +SIZE` (grow)
- Cannot use `qm resize VMID diskN SIZE` (set absolute size smaller)

**Workaround**:
```bash
# To "shrink" a disk:
# 1. Create new smaller volume
pvesm alloc truenas-storage 100 vm-100-disk-1 32G

# 2. Clone data from old disk to new disk (within VM or using rescue)
# 3. Detach old disk, attach new disk
qm set 100 --scsi1 truenas-storage:vm-100-disk-1

# 4. Delete old disk
pvesm free truenas-storage:vm-100-disk-0-lun1
```

### Resize Headroom Limit

**Limitation**: Can only resize volumes up to 80% of available dataset space

**Explanation**: Pre-flight checks enforce 20% safety margin for ZFS overhead

**Example**:
```
Dataset has 100GB free
Maximum resize: 80GB
Safety margin: 20GB (for ZFS metadata, snapshots, etc.)
```

**Impact**:
- Cannot resize volume to consume all available space
- Prevents pool exhaustion

**Workaround**:
```bash
# If you need more space:
# 1. Add storage to ZFS pool
# 2. Or free up space by deleting snapshots/volumes
# 3. Or use different dataset with more space
```

## Content Type Limitations

### Supported content types

The plugin ships block storage over iSCSI or NVMe/TCP. Two PVE
content types are supported:

- **`images`** — VM virtual disks (default; always available).
- **`rootdir`** — LXC container root volumes (opt-in; add `rootdir`
  to the storage's `content` field in `storage.cfg`). The plugin
  allocates a zvol per container, formats it ext4, mounts it on the
  node under `/mnt/<storage>/pct-<vmid>-rootdir/` during
  `activate_volume`, and tears the mount down in `deactivate_volume`.
  Tested end-to-end by the Proxmox storage-plugin-validation suite:
  container create, start, backup to PBS, restore round-trip.

### Not supported (and probably shouldn't be, in this plugin)

- **`iso`** (ISO images), **`vztmpl`** (LXC templates), **`snippets`**
  (cloud-init hook scripts and user-data).
- **`backup`** (vzdump archives).
- **`import`** (OVF/VMA staging).

**Why not here**: all of these are file-level content, not block.
PVE has first-class storage types (NFS, dir, CephFS, PBS) that are
better fits — point one of those at a TrueNAS NFS share, PBS
datastore, or local directory. Running these through this plugin
would mean growing a parallel NFS-mount code path next to the
iSCSI/NVMe one.

**Workaround — split by content type in `storage.cfg`:**

```ini
truenasplugin: truenas-storage
    # ... VM disks and LXC root volumes ...
    content images,rootdir

nfs: truenas-iso
    server 192.168.1.100
    export /mnt/tank/pve-iso
    content iso,vztmpl,snippets

pbs: pbs
    server 192.168.0.145
    datastore main
    content backup
    # ... fingerprint/username/password elsewhere ...
```

## Snapshot Limitations

### Rollback only to the most recent snapshot

**Limitation**: `qm rollback` and `pct rollback` only work for the
newest snapshot of a guest. Rolling back to an older one fails with
`can't rollback, '<name>' is not most recent snapshot`.

**Explanation**: ZFS snapshots of a zvol form a linear chain, and a
`zfs rollback` to an older snapshot destroys every snapshot taken after
it. The plugin refuses that, the same way Proxmox's built-in ZFS
storage does, so a rollback never deletes newer snapshots behind your
back.

**Workaround**: delete the newer snapshots first, then roll back. To
keep them, make a linked or full clone from the older snapshot and use
that.

This also applies to snapshots taken on the TrueNAS side (periodic
snapshot tasks) on the plugin's dataset: they count as newer snapshots
of the same zvol. See
[Best Practices](Best-Practices.md#snapshot-coexistence-with-truenas-auto-snapshots).

### vzdump captures live state, not snapshot history

`vzdump` (and PBS backup) always captures the **current** VM disk
state. The ZFS snapshot history on TrueNAS is separate — it stays on
TrueNAS, not in the backup archive. This is standard PVE behavior,
same as any other block-based storage plugin.

**What this means in practice:**

- `vzdump → PBS` and `vzdump → local directory` both work end-to-end
  for VMs with disks on this plugin, in both `--mode stop` and
  `--mode snapshot`. For running VMs in snapshot mode, the plugin's
  `volume_snapshot` is called to create an ephemeral ZFS snapshot and
  `_expose_snapshot_device` publishes a clone-of-snapshot as a device
  the backup can read, then both are torn down after.
- Restoring a backup produces a VM with the **disk contents as of
  backup time**. It does NOT recreate the chain of ZFS snapshots that
  existed on TrueNAS at backup time.

**If you want snapshot history preserved offsite:**

- Set up TrueNAS-side snapshot schedules on `tank/proxmox` (or
  whatever dataset the plugin manages). TrueNAS keeps the full
  snapshot chain under its retention rules.
- Add a TrueNAS replication task to replicate `tank/proxmox` to
  another TrueNAS. ZFS send/recv preserves the full snapshot chain.
- Keep PBS as your Proxmox-side VM backup (fast dedup, cross-storage
  restore). It will keep its own history of backup snapshots.

The two mechanisms are complementary, not substitutes. Use PBS for
"restore the VM", TN replication for "preserve the ZFS snapshot
chain for forensics or long-term rollback".

## Live Migration Limitations

### Requires Shared Storage

**Limitation**: Live migration requires `shared 1` configuration

**Configuration**:
```ini
# Required for live migration
shared 1
```

**Impact**:
- Cannot live migrate VMs between nodes if `shared 0`
- Offline migration still works (VM stopped during migration)

### vmstate Storage Considerations

**Limitation**: Live migration with existing snapshots requires vmstate to be reachable from the target node.

**Explanation**:
- If VM has snapshots with vmstate on local storage
- Live migration fails (vmstate not accessible from target node)

> ⚠️ `tn_vmstate_storage` is not currently implemented by this plugin (see [Configuration Reference](Configuration.md#tn_vmstate_storage)) — vmstate placement is controlled entirely by Proxmox core, not by this setting.

**Workaround**:
```ini
# Use shared storage for vmstate in environments requiring migration
# (configure via Proxmox's own vmstate storage selection, not this plugin)

# Or delete snapshots before migration
# Or use offline migration (stop VM, migrate, start)
```

## TrueNAS Specific Limitations

### `nvmet-tcp` missing `.get_mdts` → large-transfer I/O errors

**Tracking:** GitHub #45 (original report, 2026-06), GitHub #96
(current tracking issue with upstream analysis).

**Affected:** NVMe/TCP transport on TrueNAS 25.10.x and TN 26.0 BETA.x.
Does not affect iSCSI.

**Symptom:** vzdump streaming backups, `qemu-img convert -t none`
disk moves, `pvesm export | pvesm import` transfers, and any other
large direct-I/O workload against an NVMe/TCP namespace can fail
with `err -5 - Input/output error` partway through. On the Proxmox
node:

```
nvme0c0n2: I/O Cmd(0x2) @ LBA ..., 32768 blocks, I/O Error (sct 0x0 / sc 0x6)
```

Matching entries on TrueNAS:

```
nvmet_tcp: queue N: failed to map data
nvmet_tcp_map_data+... [nvmet_tcp]
nvmet_tcp_try_recv_pdu+... [nvmet_tcp]
nvmet_tcp_io_work+... [nvmet_tcp]
```

Oversized requests from the client have, in some reports, also led
to silent corruption on offline (stopped-VM) disk moves — see #96
and #32 for examples.

**Root cause:** The `nvmet-tcp` kernel module does not implement
the `.get_mdts` (Maximum Data Transfer Size) callback, so the target
advertises an unlimited transfer size. Linux's nvme block layer
chooses a default `max_sectors_kb` of 32768 (16 MB per request).
When a request arrives, `nvmet_tcp_map_data()` cannot allocate the
scatter-gather map and returns Internal Error (sct 0x0 / sc 0x6).

**Status:** Kernel patch exists upstream and has received Reviewed-by
from the NVMe maintainer. Not yet in a released TrueNAS point
version at the time of writing.

**Workaround — cap `max_sectors_kb` on every PVE node, heads and paths:**

```bash
cat > /etc/udev/rules.d/60-nvme-tcp-max-sectors.rules <<'EOF'
# Namespace heads (nvme0n1)
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme[0-9]*n[0-9]*", ENV{DEVTYPE}=="disk", \
  ATTRS{subsysnqn}=="nqn.*truenas*", ATTR{queue/max_sectors_kb}="1024"
# Per-path devices of native multipath (nvme0c0n1)
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme*c*n*", ENV{DEVTYPE}=="disk", \
  ATTR{device/subsysnqn}=="nqn.*truenas*", ATTR{queue/max_sectors_kb}="1024"
EOF
udevadm control --reload
udevadm trigger --subsystem-match=block --action=change
```

- `KERNEL=="nvme[0-9]*n[0-9]*"` matches namespace heads (`nvme0n1`); the
  `nvme*c*n*` rule matches per-path devices (`nvme0c0n1`). On some kernels the head
  rule's `ATTRS{}` walk already reaches the path devices through their controller; the
  explicit path rule makes the cap on the paths independent of that.
- `ENV{DEVTYPE}=="disk"` — whole disks only; without it, udev tries to write
  `max_sectors_kb` on every partition and logs an error per partition.
- `ATTRS{subsysnqn}` (heads) and `ATTR{device/subsysnqn}` (paths) — scope the cap
  to TrueNAS subsystems. The path NQN is read from `/sys/block/nvmeXcYnZ/device/subsysnqn`;
  `device/../subsysnqn` does not exist for path devices. Adjust the glob if your
  subsystem NQNs don't contain "truenas".
- `ATTR{queue/max_sectors_kb}="1024"` — 1024 KiB is the value validated against
  TN 25.10.4 and TN 26.0 BETA.x. If you still see sporadic errors with 1024, drop to
  128 (used by the original #45 reporter).

**Trap:** `ATTRS{transport}=="tcp"` as a scope filter **does not work** with
native NVMe multipath. The `transport` attribute lives on the per-path controllers,
not on the namespace head that carries the queue limits.

**Capping the head alone is not enough.** The head splits requests, but the path
devices can re-merge them above the head's limit. Reported in #96 on TrueNAS 25.10.6:
a head-only rule left the path devices uncapped and the target logged `failed to map
data` during an 8 GiB restore.

**Verify** every head and every path, not just one, and again after a path
reconnect (a recreated path device starts with the default limit until udev re-applies
the rule):

```bash
grep . /sys/block/nvme*/queue/max_sectors_kb   # all must print 1024
cat /sys/block/nvme0c0n1/device/subsysnqn      # confirms the path rule's NQN glob
nvme id-ctrl /dev/nvme0 | grep mdts            # 0 = no limit announced by the target
```

**TrueNAS 25.10.8 and later** announce `mdts: 8` (1 MiB), so the host limits requests
without the rule. That is confirmed on a single path only; keep the rule until the
path devices are checked on your array. It is harmless on 25.10.8+.

**Remove the rule** once every TrueNAS you mount reports a non-zero `mdts` and the
heads and paths show the expected limit.

### TrueNAS HA + NVMe/TCP needs `tn_nvme_manage_ports 0`

**Affected:** NVMe/TCP against a TrueNAS HA pair (dual controller)
on 25.10.x. iSCSI is not affected.

**Symptom:** the subsystem connects, but no namespaces appear as
block devices on the Proxmox host. `nvme list-subsys` shows the
controller as live; `nvme list` shows nothing from that subsystem.
On the TrueNAS side the middlewared log contains a stack ending in
`KeyError` out of `map_attrs()` whenever the plugin tries to create
an `nvmet.port` record.

**Root cause:** the `nvmet` middleware's `map_attrs()` validates
each `nvmet.port` record's `addr_traddr` against a hard-coded
`choices` dict. On HA, that dict contains only the pair's VIP, so a
record whose `addr_traddr` is a physical controller IP trips a
`KeyError` inside `write_config()`. The exception aborts the entire
configfs render, which includes every port AND every namespace in
the subsystem. By default this plugin creates one `nvmet.port` per
configured portal, and those portals naturally carry physical IPs —
exactly the pattern that triggers the KeyError. On a single-head
TrueNAS the dict accepts the controller IP and the default works.

**Workaround:** set `tn_nvme_manage_ports 0` on the HA pair's
storage stanza and pre-provision one VIP-based `nvmet.port` by
hand. With `manage_ports=0` the plugin skips every `nvmet.port.*`
mutation; the subsystem lookup, the namespace lifecycle, and the
initiator-side connect still work as before.

See
[Best-Practices.md#nvmetcp-ha-failover](Best-Practices.md#nvmetcp-ha-failover)
for the full setup, including the three `midclt` calls that
bootstrap the TrueNAS side.

**Status:** this is a TrueNAS middleware constraint, not a plugin
bug. The workaround stays as long as the HA `map_attrs()` dict
only accepts the VIP.

### TrueNAS login rate limit

**Limitation**: TrueNAS limits API-key logins to 20 per 60 seconds per
source IP address. A client that exceeds it is refused further logins
for a cooldown period.

The limit is on **logins**, not on API calls in general. In normal
operation the plugin does not come near it: all Proxmox processes on a
node talk to TrueNAS through the `truenas-plugin-broker` service, which
holds a small pool of authenticated connections and reuses them.

**When you can still hit it**:
- The broker is not running. The plugin then refuses to talk to
  TrueNAS at all and says so (`broker socket missing`), because logging
  in from every Proxmox process would trip the limit within seconds.
  Install from the package, not by copying the module, and check
  `systemctl status truenas-plugin-broker`.
- Many nodes behind one NAT address share a single source IP from
  TrueNAS's point of view, and share the limit.
- On 2.1.24 and earlier, idle connections expired between calls (next
  section), so quiet nodes logged in far more often than they needed
  to.

**Recovery**: wait for the cooldown to end; the plugin reconnects on
its own. On TrueNAS, `/var/log/middlewared.log` shows the refused
logins.

### Idle API connections are closed after 60 seconds

**Affected:** plugin 2.1.24 and earlier. Fixed in 2.1.25.

TrueNAS closes an API WebSocket that has carried no client traffic for
60 seconds. On 2.1.24 and earlier the broker sent nothing on an idle
connection, so on a quiet node the connection was closed between
calls and nearly every call logged in again. On a small cluster this
is invisible. With tens of nodes pointed at one TrueNAS, the constant
logins load the TrueNAS middleware and slow every API call
([#170](https://github.com/truenas/truenas-proxmox-plugin/issues/170)).

From 2.1.25 the broker sends a WebSocket ping on idle connections and
keeps them open. There is nothing to configure.

### TrueNAS version

**Limitation**: TrueNAS 25.10 or later is required. The plugin talks
to TrueNAS only through the WebSocket JSON-RPC API; the older REST API
is not supported. NVMe/TCP also needs 25.10 or later.

## Proxmox Specific Limitations

### Proxmox Version Requirements

**Limitation**: Proxmox VE 8.x or later is required; 9.x is
recommended.

- The Add Storage dialog in the web UI only knows about the plugin's
  fields on `pve-manager` 9.2.29 and later. On older versions, add the
  storage with `pvesm add` or by editing `/etc/pve/storage.cfg`.
- Proxmox's `snapshot-as-volume-chain` storage feature is not
  supported. Snapshots are always ZFS snapshots on TrueNAS.

### "Older storage API" warning after a Proxmox upgrade

**Symptom**: after upgrading Proxmox VE, every `pvesm` command prints

```
Plugin "PVE::Storage::Custom::TrueNASPlugin" is implementing an older storage API, an upgrade is recommended
```

**Explanation**: Proxmox raises its storage API version with most
minor releases, and each plugin release declares the newest version it
was tested against. When Proxmox moves ahead of the installed plugin,
it prints this warning. The storage keeps working as long as the
plugin's version is inside the range Proxmox still accepts, which
covers several Proxmox releases.

**Workaround**: none needed for function. Upgrade the plugin when a
release that declares the new API version is available
([#143](https://github.com/truenas/truenas-proxmox-plugin/issues/143)).

### Not in the Proxmox repositories

**Limitation**: The plugin is a third-party storage plugin. It is not
shipped or updated by Proxmox.

**Impact**:
- Install it from the TrueNAS APT repository or a release `.deb`, on
  **every** node of a cluster. A node without it cannot use the
  storage.
- The APT repository carries stable releases only. Pre-releases are
  installed from the release page.
- Install the package, not just `TrueNASPlugin.pm`. The plugin needs
  the `truenas-plugin-broker` service and its dependencies, which only
  the package provides.

See the [Installation Guide](Installation.md).

## Network Limitations

### No NFS/CIFS Support

**Limitation**: Plugin only supports iSCSI and NVMe/TCP block storage

**Not Supported**:
- NFS file shares
- SMB/CIFS file shares
- Direct ZFS dataset mounting

**Explanation**: Plugin architecture designed specifically for block storage (iSCSI and NVMe/TCP)

**Workaround**:
```bash
# Use separate TrueNAS NFS/SMB shares for file-based storage
# Example /etc/pve/storage.cfg:

# Block storage for VM disks and container root volumes
truenasplugin: truenas-vms
    content images,rootdir
    # ... config ...

# NFS for ISO images, container templates and backups
nfs: truenas-files
    server 192.168.1.100
    export /mnt/tank/nfs-share
    content iso,vztmpl,backup
```

### IPv6 Considerations

**Limitation**: IPv6 iSCSI portals work from 2.1.24, with two things
to get right.

**Portal format** — IPv6 addresses must be in brackets:
```ini
tn_discovery_portal [2001:db8::100]:3260
tn_portals [2001:db8::101]:3260,[2001:db8::102]:3260
```

**Settings**:
```ini
tn_prefer_ipv4 0
tn_use_by_path 1
```

`tn_ipv6_by_path` is accepted in `storage.cfg` but has no effect; see
[Configuration Reference](Configuration.md#tn_ipv6_by_path).

## Security Limitations

### No Mutual CHAP (iSCSI)

**Limitation**: Only one-way CHAP authentication supported for iSCSI transport

**Explanation**:
- iSCSI transport supports CHAP authentication (initiator → target)
- Mutual CHAP (target → initiator) not implemented for iSCSI

**Note**: NVMe/TCP transport supports full bidirectional DH-HMAC-CHAP authentication (host + controller secrets). See [NVMe Setup Guide](NVMe-Setup.md#authentication) for details.

**Impact**: Slightly reduced security in high-security iSCSI environments

**Mitigation**:
- Use NVMe/TCP transport for bidirectional authentication
- Use network segmentation (VLANs)
- Firewall rules restricting iSCSI access
- Strong CHAP passwords

### API Key Storage

**Limitation**: API key stored in plaintext in `/etc/pve/storage.cfg`

**Impact**: Anyone with root access to a Proxmox node can read the API
key, and so can the `www-data` group that the Proxmox web services run
as

**Mitigation**:
- Restrict TrueNAS API user permissions (least privilege)
- Use dedicated API user (not root)
- Monitor TrueNAS audit logs
- Rotate API keys regularly

**File Permissions**:
```bash
# /etc/pve/storage.cfg is readable by root and the www-data group
ls -la /etc/pve/storage.cfg
# -rw-r----- 1 root www-data
```

### No SCSI persistent reservations for HA fencing

**Limitation**: The plugin does not acquire or release SCSI
persistent reservations on `activate_volume` / `deactivate_volume`.

**Explanation**: In a Proxmox HA cluster, when a node is fenced
out, the fenced node's iSCSI target-extent mapping stays as-is on
TrueNAS. HA will restart the VM on another node, which re-activates
the same LUN. If the fenced node ever comes back and re-enters the
cluster before TrueNAS has invalidated the stale initiator session,
both nodes briefly have the LUN visible — split-brain write risk,
bounded only by what the TrueNAS target enforces at the SCST layer
(which, without reservations configured, is nothing).

**Impact**: Serious HA deployments on top of this plugin do not get
plugin-level split-brain protection. The TN target itself does not
currently drive persistent reservations on behalf of the plugin.

**Mitigation**:
- Rely on PVE's own fencing (watchdog + corosync membership
  consensus) to ensure the fenced node is truly down before the
  surviving node takes over.
- Keep storage-network and corosync-network reliable; most "false
  fence" scenarios come from flaky corosync, not storage.
- Driving SCSI persistent reservations from the plugin is not
  implemented.

### `rename_volume` not implemented

**Limitation**: The plugin does not implement PVE's
`rename_volume()` method.

**Impact**: A few housekeeping paths in PVE core die with
`not implemented in storage plugin 'PVE::Storage::Custom::TrueNASPlugin'`:

- Changing a VM's VMID (`qm set --newid`-style flows).
- Some edge cases of PVE's volume-renaming utilities.

**Workaround**: These are uncommon operations. For VMID change,
clone → verify → destroy old is the stable workflow until
`rename_volume` lands. The implementation path exists on the
TrueNAS side (`zfs rename` + iSCSI extent `name` update); the
plugin just doesn't expose it yet.

## Performance Limitations

### Full Clone Performance

**Limitation**: A full clone (`qm clone --full`) copies every block of
the source disk through the Proxmox node and back to TrueNAS, so it
takes as long as the network allows. See
[Only linked clones are instant](#only-linked-clones-are-instant).

**Workaround**: clone from a template. Linked clones are created on
TrueNAS without copying data.

### Snapshot Overhead

**Limitation**: Many snapshots can impact performance

**Explanation**:
- Each snapshot creates metadata overhead
- Write performance degrades with many snapshots
- Space usage increases as data diverges from snapshots

**Recommendation**:
```bash
# Manage snapshot lifecycle
# Delete old snapshots regularly
# TrueNAS automated snapshot retention policy

# Example: Keep 7 daily snapshots
# In TrueNAS: Storage > Snapshots > Add
# Lifetime: 1 week
```

### Network-Bound Performance

**Limitation**: Performance limited by network speed and latency

**Impact**:
- VM disk I/O limited by network bandwidth
- Latency affects random I/O performance

**Mitigation**:
- Use 10GbE or faster network
- Jumbo frames (MTU 9000)
- Dedicated storage network
- Multiple paths (multipath I/O)

### Multipath Read Performance Limitation

**Limitation**: Multipath read performance is constrained by iSCSI protocol limitations in TrueNAS

**Explanation**:
- TrueNAS (as of version 25.04) sets `MaxOutstandingR2T=1` on iSCSI targets
- This limits each iSCSI session to **1 outstanding read request** at a time
- Even with multiple paths configured, read operations cannot fully utilize aggregate bandwidth
- Write operations are **not affected** (use immediate/unsolicited data transfer)

**Observed Behavior**:
```
Configuration: 2x 1GbE multipath (theoretical 250 MB/s aggregate)

Write Performance: ~100-110 MB/s ✅
- Both paths utilized simultaneously
- Full aggregate bandwidth achieved

Sequential Read Performance: ~50-100 MB/s ⚠️
- Paths alternate handling requests (round-robin)
- Limited by serialized read operations (one R2T per session)
- Both paths ARE being used, but not fully in parallel

Parallel Read Performance: ~100-110 MB/s ✅
- Multiple parallel I/O streams (e.g., fio with numjobs=4)
- Can achieve near-full aggregate bandwidth
```

**Technical Details**:
- `MaxOutstandingR2T=1` is an iSCSI protocol parameter
- Controls how many read requests can be in-flight simultaneously per session
- TrueNAS does not currently expose this parameter for configuration
- Configuration files (`/etc/ctl.conf`, `/etc/scst.conf`) are auto-generated and manual edits are overwritten
- This is a **known limitation** with an active feature request in the TrueNAS community

**Impact**:
- Single-threaded sequential reads (e.g., disk benchmarks like kdiskmark) show lower performance
- Real-world workloads with multiple VMs or parallel I/O see better performance
- Write-heavy workloads are not affected
- Random I/O workloads naturally create parallelism and perform better

**Workarounds**:

1. **Upgrade to 10GbE Network** (Recommended)
   - Single 10GbE path provides ~1000 MB/s
   - Bypasses R2T bottleneck entirely
   - Best long-term solution

2. **Accept Current Performance**
   - ~100 MB/s read is still reasonable for many workloads
   - Most real-world applications do parallel I/O
   - Multiple VMs naturally create parallel load

3. **Add More Network Paths**
   - 4x 1GbE = 4 concurrent read operations possible
   - Diminishing returns, but may help read-heavy workloads

4. **Optimize Workloads for Parallelism**
   - Applications that issue multiple concurrent reads perform better
   - Databases and random I/O workloads less affected
   - Avoid single-threaded sequential read benchmarks as sole metric

5. **Monitor TrueNAS Feature Requests**
   - Feature request exists for configurable iSCSI parameters
   - May be addressed in future TrueNAS releases
   - Check TrueNAS forums for updates

**Available Solution: NVMe/TCP**:
- Use NVMe over TCP (NVMe-oF) to eliminate this limitation
- NVMe protocol supports native parallelism and higher queue depths
- Fully supported in this plugin version (requires TrueNAS 25.10+)

**Note**: This is a TrueNAS platform limitation, not a plugin configuration issue. Multipath is configured correctly and both paths are being utilized - the bottleneck is at the iSCSI protocol layer.

## Platform Limitations

### Proxmox VE Only

**Limitation**: Plugin is Proxmox VE specific

**Not Supported**:
- Generic Linux systems
- Other hypervisors (VMware, Hyper-V, etc.)
- FreeBSD/BSD systems

**Explanation**: Plugin uses Proxmox storage plugin API

### ZFS Dependency

**Limitation**: Requires TrueNAS with ZFS

**Not Supported**:
- TrueNAS CORE and any TrueNAS release older than 25.10 (no WebSocket
  JSON-RPC API)
- Other iSCSI or NVMe targets (not designed for them)
- Non-ZFS storage backends

**Explanation**: Plugin assumes ZFS dataset/zvol semantics

## Operational Limitations

### No Storage Overcommit Protection

**Limitation**: Plugin doesn't prevent overcommitting storage

**Explanation**:
- Thin provisioning allows allocating more virtual capacity than physical
- Plugin enforces 20% safety margin on individual operations
- But doesn't track total allocated vs available

**Mitigation**:
```bash
# Monitor actual space usage
zfs list tank/proxmox

# Set ZFS quotas/reservations if needed
zfs set quota=500G tank/proxmox
```

## Workarounds Summary

| Limitation | Recommended Workaround |
|------------|------------------------|
| Full clones copy data | Clone from a template (linked clone) |
| No volume shrink | Create new smaller volume, migrate data, delete old |
| Rollback only to the newest snapshot | Delete newer snapshots first, or clone from the older one |
| Block content only (`images`, `rootdir`) | Use NFS, a directory or PBS storage for ISO, templates and backups |
| Snapshot history not in backups | TrueNAS replication for the snapshot chain, PBS for VM restore |
| "Older storage API" warning | Cosmetic; upgrade the plugin when a matching release is out |
| TrueNAS login rate limit | Keep `truenas-plugin-broker` running; install from the package |
| Idle connections closed after 60 s | Upgrade to 2.1.25 or later |
| TrueNAS HA + NVMe/TCP shows no namespaces | `tn_nvme_manage_ports 0` and one VIP-based port on TrueNAS |
| Multipath read performance | Upgrade to 10GbE, accept ~100 MB/s, or use parallel workloads |
| nvmet-tcp large-transfer I/O errors | Cap `max_sectors_kb=1024` via udev rule on PVE nodes until kernel patch ships |

## See Also
- [Troubleshooting Guide](Troubleshooting.md) - Solutions to common issues
- [Advanced Features](Advanced-Features.md) - Performance optimization
- [Configuration Reference](Configuration.md) - All configuration options
- [Multi-Tenancy](Multi-Tenancy.md) - Sharing a TrueNAS system across multiple clusters
