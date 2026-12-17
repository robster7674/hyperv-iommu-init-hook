#!/bin/bash
#
# Reproducer: since Linux 7.4 (commit 2690d4156b51), a guest kernel that
# detects Hyper-V replaces the emulated VT-d's init hook with
# hv_iommu_init(), so intel_iommu_init() never runs.
#
#   ./repro.sh <out-dir> <bzImage> [<bzImage> ...]
#
# Each kernel is booted four times under QEMU/KVM with an emulated VT-d:
# with intel_iommu=on and with intel_iommu=off, each with the Hyper-V
# enlightenments as QEMU gives them by default (the guest detects KVM, so
# the Hyper-V code is not involved) and with kvm=off (the guest detects
# Hyper-V).  A busybox initramfs reports what the kernel set up:
#
#   groups         number of IOMMU groups
#   iommus         entries in /sys/class/iommu
#   intel_debugfs  whether /sys/kernel/debug/iommu/intel exists, which
#                  intel_iommu_init() creates whether or not DMA
#                  remapping is on (needs CONFIG_INTEL_IOMMU_DEBUGFS)
#
# A kernel passes when, for both command lines, the kvm=off boot reports
# the same as the KVM boot.  Exit status: 0 all kernels pass, 1 some
# kernel fails (the bug), 2 a boot did not complete or the setup is wrong.
#
# Needs qemu-system-x86_64, /dev/kvm, and a static busybox (BUSYBOX, by
# default the one on PATH; Debian/Ubuntu: busybox-static).  QEMU is
# qemu-system-x86_64 unless QEMU is set.
#
set -euo pipefail

QEMU="${QEMU:-qemu-system-x86_64}"
BUSYBOX="${BUSYBOX:-$(command -v busybox || true)}"
HV="hv-relaxed,hv-vpindex,hv-time,hv-synic"

[ $# -gt 1 ] || { echo "usage: $0 <out-dir> <bzImage> [<bzImage> ...]" >&2; exit 2; }
[ -x "$BUSYBOX" ] || { echo "no busybox: install busybox-static or set BUSYBOX" >&2; exit 2; }
if ! file -L "$BUSYBOX" | grep -q 'statically linked'; then
	echo "$BUSYBOX is not statically linked" >&2
	exit 2
fi
[ -w /dev/kvm ] || { echo "/dev/kvm is missing or not writable" >&2; exit 2; }
OUT="$1"
shift
for k in "$@"; do
	[ -f "$k" ] || { echo "no such kernel: $k" >&2; exit 2; }
done
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

# The initramfs: report, then power off.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/root/bin" "$work/root/proc" "$work/root/sys" "$work/root/dev"
cp "$BUSYBOX" "$work/root/bin/busybox"
cat > "$work/root/init" <<'EOF'
#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t debugfs debugfs /sys/kernel/debug
groups=$(ls /sys/kernel/iommu_groups | wc -l)
iommus=$(ls /sys/class/iommu | tr '\n' ' ')
[ -d /sys/kernel/debug/iommu/intel ] && dbg=yes || dbg=no
echo "REPRO: groups=$groups iommus=[${iommus% }] intel_debugfs=$dbg"
poweroff -f
EOF
chmod 755 "$work/root/init"
(cd "$work/root" && find . | cpio -o -H newc --quiet) | gzip > "$work/initrd.gz"

exec > >(tee "$OUT/summary.txt") 2>&1
"$QEMU" --version | head -1
status=0

boot() { # <kernel> <cpu> <cmdline> <log>
	timeout 180 "$QEMU" -accel kvm \
		-machine q35,kernel-irqchip=split -m 1G -smp 2 -cpu "$2" \
		-device intel-iommu,intremap=on,caching-mode=on \
		-kernel "$1" -initrd "$work/initrd.gz" \
		-append "console=ttyS0 $3 panic=-1" \
		-nographic -no-reboot > "$4" 2>&1 || true
	grep -aoE 'REPRO: .*' "$4" | tr -d '\r' | head -1 | sed 's/^REPRO: //'
}

for k in "$@"; do
	name=$(basename "$k")
	ver=""
	fail=0
	err=0
	for opt in intel_iommu=on intel_iommu=off; do
		r=()
		for cpu in "host,$HV" "host,kvm=off,$HV"; do
			tag=$([ "${cpu#*kvm=off}" = "$cpu" ] && echo kvm || echo kvmoff)
			log="$OUT/$name-${opt#intel_iommu=}-$tag.log"
			res=$(boot "$k" "$cpu" "$opt" "$log")
			if [ -z "$res" ]; then
				echo "$name  $opt  $tag: ERROR: no report, see $log"
				err=1
				continue 2
			fi
			[ -n "$ver" ] || ver=$(grep -aoE 'Linux version [^ ]+' "$log" | head -1 | cut -d' ' -f3)
			hv=$(grep -aoE 'Hypervisor detected: .*' "$log" | tr -d '\r' | head -1 | sed 's/^Hypervisor detected: //')
			echo "$name  $opt  $tag  (${hv:-no hypervisor line}): $res"
			r+=("$res")
		done
		# The KVM boot is the reference.  It must show the emulated VT-d
		# and its debugfs, or the comparison would prove nothing.
		if [ "$opt" = intel_iommu=on ] && [[ "${r[0]}" == "groups=0 "* ]]; then
			echo "$name  $opt: ERROR: no IOMMU groups even when the guest detects KVM"
			err=1
			continue
		fi
		if [[ "${r[0]}" != *"intel_debugfs=yes" ]]; then
			echo "$name  $opt: ERROR: no VT-d debugfs even when the guest detects KVM (CONFIG_INTEL_IOMMU_DEBUGFS?)"
			err=1
			continue
		fi
		if [ "${r[0]}" != "${r[1]}" ]; then
			echo "$name  $opt: DIFFERS: kvm=off reports [${r[1]}], KVM reports [${r[0]}]"
			fail=1
		fi
	done
	if [ "$err" = 1 ]; then
		echo "RESULT $name ($ver): ERROR, see above"
		status=2
	elif [ "$fail" = 1 ]; then
		echo "RESULT $name ($ver): FAIL, the Hyper-V guest loses the VT-d's init"
		[ "$status" = 2 ] || status=1
	else
		echo "RESULT $name ($ver): PASS"
	fi
done
exit "$status"
