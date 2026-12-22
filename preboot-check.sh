#!/usr/bin/env bash
# preboot-check.sh — Is this Proxmox host safe to reboot into the newest kernel,
# with dropbear-initramfs remote LUKS unlock intact?
#
# Usage: sudo bash preboot-check.sh [kernel-version]
#   With no argument it checks the newest /boot/vmlinuz-*-pve.
#   Run it AFTER updating and BEFORE rebooting.
#
# The script only reads. It installs, removes or rebuilds nothing.
# Exit code: 0 = safe / probably safe, 1 = not safe, 2 = not run as root.

# Treat use of an unset variable as an error (catches typos in variable names).
# No "set -e": a failing check must be reported, not stop the script.
set -u

# Terminal color codes for the status labels. $'...' turns \e into a real escape character.
RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[36m'; RST=$'\e[0m'

# Counters that decide the final verdict.
FAILS=0; WARNS=0

# Helpers to print one result line. warn and fail also bump their counter.
pass(){ echo "${GRN}[ OK ]${RST} $*"; }
warn(){ echo "${YLW}[WARN]${RST} $*"; WARNS=$((WARNS+1)); }
fail(){ echo "${RED}[FAIL]${RST} $*"; FAILS=$((FAILS+1)); }
info(){ echo "${BLU}[INFO]${RST} $*"; }

# Stop unless we are root (user id 0). Several commands below need root to read their files.
[[ $EUID -eq 0 ]] || { echo "Run as root."; exit 2; }

# The kernel the host is running right now. This is the known-good fallback.
RUNNING=$(uname -r)

# The kernel to check. Use the first argument if given; otherwise list the kernels in
# /boot, strip the "/boot/vmlinuz-" prefix, sort by version number, and take the highest.
NEW=${1:-$(ls /boot/vmlinuz-*-pve 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -1)}
echo "Running kernel: $RUNNING"
echo "Target kernel:  $NEW"
echo

# Private temporary folder for the initramfs file lists.
# trap ... EXIT deletes it automatically when the script ends, however it ends.
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# ---------- 1. Package state ----------
echo "== Packages =="

# dpkg --audit lists packages that are half-installed or not configured.
# Empty output means the package system is clean (this is what failed when /boot was full).
AUDIT=$(dpkg --audit 2>/dev/null)
if [[ -z $AUDIT ]]; then
  pass "dpkg: no half-installed or unconfigured packages"
else
  fail "dpkg has broken packages — run: dpkg --configure -a"
  # Show the first 15 lines of the problem, indented under the FAIL line.
  echo "$AUDIT" | head -15 | sed 's/^/       /'
fi

# dpkg -s shows a package's status. "install ok installed" means it finished setting up.
# Proxmox names kernels "proxmox-kernel-<ver>-signed" (Secure Boot) or without -signed, so try both.
if dpkg -s "proxmox-kernel-$NEW-signed" 2>/dev/null | grep -q 'Status: install ok installed' \
   || dpkg -s "proxmox-kernel-$NEW" 2>/dev/null | grep -q 'Status: install ok installed'; then
  pass "kernel package for $NEW fully installed"
else
  fail "kernel package for $NEW is not fully installed"
fi

# DKMS builds third-party drivers (e.g. NVIDIA, some NIC drivers) for each kernel.
# Only check if DKMS is installed at all.
if command -v dkms >/dev/null 2>&1; then
  # Find the module names built for the running kernel.
  # dkms status lines look like: "nvidia/550, 7.0.14-16-pve, x86_64: installed"
  # cut takes the part before the first comma, then before the slash -> "nvidia".
  mods=$(dkms status 2>/dev/null | grep -F "$RUNNING" | grep ': installed' | cut -d, -f1 | cut -d/ -f1 | sort -u)
  if [[ -z $mods ]]; then
    pass "DKMS: no modules in use on running kernel"
  else
    # Every module used now must also be built for the new kernel, or that driver will be missing after reboot.
    for m in $mods; do
      if dkms status 2>/dev/null | grep -E "^${m}[/,]" | grep -F "$NEW" | grep -q ': installed'; then
        pass "DKMS module '$m' built for $NEW"
      else
        fail "DKMS module '$m' NOT built for $NEW"
      fi
    done
  fi
fi
echo

# ---------- 2. Boot files ----------
echo "== /boot =="

# Both the new kernel and the fallback need a kernel image (vmlinuz) and an initramfs (initrd.img).
# [[ -s file ]] is true when the file exists and is not empty.
for k in "$NEW" "$RUNNING"; do
  label=$([[ $k == "$NEW" ]] && echo "new" || echo "fallback")
  [[ -s /boot/vmlinuz-$k ]]    && pass "vmlinuz-$k present ($label)"    || fail "vmlinuz-$k missing ($label)"
  # du -h shows the file size, cut keeps just the size column.
  [[ -s /boot/initrd.img-$k ]] && pass "initrd.img-$k present ($label, $(du -h /boot/initrd.img-$k | cut -f1))" \
                               || fail "initrd.img-$k missing or empty ($label)"
done

# Free space on /boot in MB. df prints a header line, so tail -1 keeps the number; tr removes spaces.
# One kernel + initramfs needs roughly 150 MB here, so less than that will break the next update.
AVAIL=$(df --output=avail -m /boot | tail -1 | tr -d ' ')
if (( AVAIL >= 150 )); then pass "/boot free space: ${AVAIL} MB"
elif (( AVAIL >= 50 )); then warn "/boot free space low: ${AVAIL} MB (next kernel update may fail)"
else fail "/boot nearly full: ${AVAIL} MB"; fi
echo

# ---------- 3. Bootloader ----------
echo "== Bootloader =="

# If this file has content, proxmox-boot-tool copies kernels to the EFI partition itself,
# and the GRUB checks below may not tell the whole story.
if [[ -s /etc/kernel/proxmox-boot-uuids ]]; then
  warn "proxmox-boot-tool manages boot — run 'proxmox-boot-tool refresh' and check 'proxmox-boot-tool kernel list'"
fi

# grub.cfg is the boot menu that update-grub generates. Both kernels must appear in it:
# the new one to boot into, the running one so you can pick it if the new one fails.
GRUBCFG=/boot/grub/grub.cfg
if [[ -f $GRUBCFG ]]; then
  grep -qF "vmlinuz-$NEW" "$GRUBCFG"     && pass "GRUB has entry for $NEW"              || fail "GRUB has no entry for $NEW — run update-grub"
  grep -qF "vmlinuz-$RUNNING" "$GRUBCFG" && pass "GRUB has fallback entry for $RUNNING" || fail "GRUB has no fallback entry for $RUNNING"
else
  warn "$GRUBCFG not found — can't verify boot entries"
fi
echo

# ---------- 4. Dropbear config ----------
echo "== Dropbear =="

# dropbear-initramfs adds a small SSH server to the initramfs so you can unlock LUKS remotely.
if dpkg -s dropbear-initramfs 2>/dev/null | grep -q 'Status: install ok installed'; then
  pass "dropbear-initramfs installed"
else
  fail "dropbear-initramfs not installed"
fi

# Newer Debian keeps dropbear's config in /etc/dropbear/initramfs, older in /etc/dropbear-initramfs.
KEYDIR=/etc/dropbear/initramfs; [[ -d $KEYDIR ]] || KEYDIR=/etc/dropbear-initramfs

# Count non-comment lines that contain a public key (ssh-ed25519, ssh-rsa, ecdsa-..., sk-...).
# Lines may start with options like command="..." before the key, which the pattern allows.
# If the file is missing, grep prints nothing, so default the count to 0.
NKEYS=$(grep -cE '^[^#]*(ssh-|ecdsa-|sk-)' "$KEYDIR/authorized_keys" 2>/dev/null)
NKEYS=${NKEYS:-0}
(( NKEYS > 0 )) && pass "$NKEYS key(s) in $KEYDIR/authorized_keys" || fail "no keys in $KEYDIR/authorized_keys"
echo

# ---------- 5. Initramfs contents ----------
echo "== Initramfs for $NEW (reading, takes a moment) =="

# lsinitramfs lists every file packed inside an initramfs (without unpacking it to disk).
# Save the list for the new kernel, and for the running kernel to compare against later.
lsinitramfs "/boot/initrd.img-$NEW" > "$TMP/new" 2>/dev/null
[[ $NEW != "$RUNNING" ]] && lsinitramfs "/boot/initrd.img-$RUNNING" > "$TMP/run" 2>/dev/null

# has <description> <pattern>: OK if the pattern matches a file in the new initramfs, FAIL if not.
has(){ grep -qE "$2" "$TMP/new" && pass "contains $1" || fail "missing $1"; }
has "dropbear binary"        '(^|/)sbin/dropbear$'      # the SSH server itself
has "authorized_keys"        'authorized_keys$'         # your public key, so dropbear lets you in
has "cryptsetup binary"      '(^|/)sbin/cryptsetup$'    # the tool that unlocks LUKS
has "crypttab (cryptroot)"   'cryptroot/crypttab$'      # which disk to unlock and how

# mod_ok <module>: check a kernel module is available at early boot.
# It is fine if the module is built into the kernel, or if its .ko file is in the initramfs.
mod_ok(){
  local m=$1 path
  # modinfo -n prints the module's file path for that kernel, or "(builtin)".
  path=$(modinfo -k "$NEW" -n "$m" 2>/dev/null)
  # Also check modules.builtin directly. Module names can use - or _ interchangeably, so match either.
  if [[ $path == "(builtin)" ]] || grep -qE "/${m//-/[-_]}\.ko$" "/lib/modules/$NEW/modules.builtin" 2>/dev/null; then
    pass "module $m (built into kernel)"
  # Otherwise the module's file name (e.g. dm-crypt.ko) must appear in the initramfs list.
  elif [[ -n $path ]] && grep -qF "$(basename "$path")" "$TMP/new"; then
    pass "module $m"
  else
    fail "module $m NOT in initramfs"
  fi
}

# dm-crypt is the kernel side of LUKS encryption.
mod_ok dm-crypt

# resolve_phys <interface>: find the physical network card(s) behind an interface.
# Your default route usually goes through a bridge (vmbr0), which may sit on a bond or VLAN.
# This follows that chain down to the real hardware, using the info under /sys/class/net.
resolve_phys(){
  local i=$1 p l
  # A "device" link means this is real hardware: print it and stop.
  if [[ -e /sys/class/net/$i/device ]]; then echo "$i"; return; fi
  # A bridge: check each port attached to it (VM tap/veth ports have no hardware and are skipped).
  if [[ -d /sys/class/net/$i/brif ]]; then
    for p in /sys/class/net/$i/brif/*; do [[ -e $p ]] && resolve_phys "${p##*/}"; done; return
  fi
  # A bond: check each member interface.
  if [[ -f /sys/class/net/$i/bonding/slaves ]]; then
    for p in $(cat /sys/class/net/$i/bonding/slaves); do resolve_phys "$p"; done; return
  fi
  # A VLAN or similar: follow the "lower_" link to the interface underneath.
  for l in /sys/class/net/$i/lower_*; do [[ -e $l ]] && resolve_phys "${l##*/lower_}"; done
}

# The interface named after "dev" in the default route, e.g. "vmbr0".
DEFIF=$(ip route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
# Physical NICs behind it, without duplicates.
NICS=$(resolve_phys "$DEFIF" | sort -u)
if [[ -z $NICS ]]; then
  warn "couldn't find physical NIC behind '$DEFIF' — check the network driver manually"
else
  # Without the NIC driver in the initramfs, dropbear has no network and you can't SSH in to unlock.
  for n in $NICS; do
    # The driver's "module" link names the kernel module (e.g. igb, ixgbe). No link means built in.
    if [[ -e /sys/class/net/$n/device/driver/module ]]; then
      drv=$(basename "$(readlink -f /sys/class/net/$n/device/driver/module)")
      echo "       NIC $n uses driver: $drv"
      mod_ok "$drv"
    else
      pass "NIC $n driver is built into kernel"
    fi
  done
fi

# Network config for early boot. The IP can be set in two places:
#   IP=...  in the initramfs-tools config, or
#   ip=...  on the kernel command line in /etc/default/grub.
IPCONF=$(grep -hE '^\s*IP=' /etc/initramfs-tools/initramfs.conf /etc/initramfs-tools/conf.d/* 2>/dev/null | tail -1)
CMDIP=$(grep -hoE 'ip=[^ "]+' /etc/default/grub /etc/default/grub.d/*.cfg 2>/dev/null | head -1)
if [[ -n $IPCONF ]]; then
  pass "initramfs IP config: $IPCONF"
elif [[ -n $CMDIP ]]; then
  pass "kernel cmdline IP config: $CMDIP"
  # The ip= setting only takes effect if update-grub copied it into the new kernel's boot entry.
  if [[ -f $GRUBCFG ]] && ! grep -E "linux.*vmlinuz-$NEW" "$GRUBCFG" | head -1 | grep -qF "$CMDIP"; then
    fail "GRUB entry for $NEW doesn't include '$CMDIP' — run update-grub"
  fi
else
  warn "no static IP set for initramfs — dropbear will rely on DHCP"
fi

# Compare the dropbear/SSH/crypt files in the new initramfs against the one that boots fine today.
# Anything present before but missing now is a red flag.
if [[ $NEW != "$RUNNING" && -s $TMP/run ]]; then
  # norm <list> <kernel-version>: keep only dropbear/ssh/crypt files, then make the lists comparable:
  #   - replace the kernel version in module paths with "KVER" (it always differs between kernels)
  #   - dropbear's hook names root's home root-<random> on every rebuild, so replace that with "root-X"
  norm(){ grep -E 'dropbear|ssh|crypt' "$1" | sed -e "s/${2//./\\.}/KVER/g" -e 's/root-[A-Za-z0-9]*/root-X/' | sort -u; }
  # diff prints nothing when the two lists are the same. <( ... ) feeds a command's output to diff as a file.
  DIFF=$(diff <(norm "$TMP/run" "$RUNNING") <(norm "$TMP/new" "$NEW"))
  if [[ -z $DIFF ]]; then
    pass "dropbear/crypt files match the working $RUNNING initramfs"
  else
    warn "dropbear/crypt files differ from working initramfs (< old, > new):"
    # Show only the changed lines (< = only in old, > = only in new), up to 20, indented.
    echo "$DIFF" | grep -E '^[<>]' | head -20 | sed 's/^/       /'
  fi
fi
echo

# ---------- 6. Guests ----------
echo "== Guests =="
# Count running VMs and containers. NR>1 skips the header line.
# In "qm list" the status is the 3rd column; in "pct list" it's the 2nd.
RVM=$(qm list 2>/dev/null | awk 'NR>1 && $3=="running"' | wc -l)
RCT=$(pct list 2>/dev/null | awk 'NR>1 && $2=="running"' | wc -l)
info "$RVM VM(s) and $RCT container(s) running — they will be shut down by the reboot"
echo

# ---------- Verdict ----------
# Any FAIL -> not safe. Only WARNs -> probably safe, read them. Nothing flagged -> safe.
echo "========================================"
if (( FAILS > 0 )); then
  echo "${RED}NOT SAFE TO REBOOT${RST} — $FAILS failure(s), $WARNS warning(s). Fix the [FAIL] items first."
  exit 1
elif (( WARNS > 0 )); then
  echo "${YLW}PROBABLY SAFE TO REBOOT${RST} — $WARNS warning(s). Review them above."
  echo "Fallback: pick $RUNNING under 'Advanced options' in GRUB."
  exit 0
else
  echo "${GRN}SAFE TO REBOOT${RST} into $NEW."
  echo "Fallback: pick $RUNNING under 'Advanced options' in GRUB."
  exit 0
fi
