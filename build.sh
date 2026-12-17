#!/bin/bash
#
# Build one kernel twice, as is and with fix.patch.
#
#   ./build.sh <sha> <work-dir> <out-dir>
#
# Fetches <sha> from the mainline GitHub mirror (REPO overrides it) into
# <work-dir>, configures x86_64_defconfig + kvm_guest.config with Hyper-V,
# its pvIOMMU, VT-d and VT-d's debugfs (repro.sh reads it) built in, and
# writes <out-dir>/bzImage-base and <out-dir>/bzImage-fix.  J sets make's
# job count (default: nproc).
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${REPO:-https://github.com/torvalds/linux}"
J="${J:-$(nproc)}"

[ $# -eq 3 ] || { echo "usage: $0 <sha> <work-dir> <out-dir>" >&2; exit 2; }
SHA="$1"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "sha must be 40 hex digits" >&2; exit 2; }
mkdir -p "$2" "$3"
WT="$(cd "$2" && pwd)"
OUT="$(cd "$3" && pwd)"

cd "$WT"
[ -d .git ] || git init -q .
git fetch -q --depth 1 "$REPO" "$SHA"
git -c advice.detachedHead=false checkout -q -f FETCH_HEAD
git clean -qfdx
git log -1 --format='Building %H (%s)'

grep -q 'iommu_init = hv_iommu_init;' arch/x86/hyperv/hv_init.c || {
	echo "arch/x86/hyperv/hv_init.c does not set hv_iommu_init as the hook:"
	echo "this tree predates 2690d4156b51 or has a fix already"
	exit 1
}

make -s x86_64_defconfig kvm_guest.config
scripts/config -e HYPERVISOR_GUEST -e HYPERV -e HYPERV_PVIOMMU \
	-e INTEL_IOMMU -e IRQ_REMAP -e DEBUG_FS -e BLK_DEV_INITRD \
	-e IOMMU_DEBUGFS -e INTEL_IOMMU_DEBUGFS
make -s olddefconfig
for c in HYPERV HYPERV_PVIOMMU INTEL_IOMMU DEBUG_FS INTEL_IOMMU_DEBUGFS; do
	grep -q "^CONFIG_$c=y" .config || { echo "CONFIG_$c is not =y" >&2; exit 1; }
done

make -s -j"$J" bzImage
cp arch/x86/boot/bzImage "$OUT/bzImage-base"
git apply --index "$HERE/fix.patch"
make -s -j"$J" bzImage
cp arch/x86/boot/bzImage "$OUT/bzImage-fix"
git reset -q --hard
echo "Built $OUT/bzImage-base and $OUT/bzImage-fix"
