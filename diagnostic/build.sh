#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/ibuilder-official"
PATCH="$ROOT/diagnostic/fc24-diag-v2.patch"
OUT="$ROOT/diagnostic-output"
COMMIT=fb523935f7647a4533ffedceedd37f09033a2fc7
NXNATIVE_REF=9f59267eda5fd6016e9987ccd9efe05566e543d0
FORK_TREE=dd6e075dbe176634eb4f1a577fdd18ad320d9557
EXPECT_CHAIN=bfe61e92d46e
APP_BUILD=202612231818
export IBUILDER_ENGINE_NEXT=1 NXNATIVE_REF FORK_TREE EXPECT_CHAIN
unset NX2APPLE_REF CHAIN_ANY IBUILDER_NEXT_DRIFT_OK IBUILDER_NO_OLD_HOST_OK
mkdir -p "$OUT"
rm -f "$OUT/FC24-diag-v2.ibhost" "$OUT/FC24-diag-v2.ibhost.sha256"
die() { echo "FAIL: $*" >&2; exit 1; }
if [[ ! -d "$APP/.git" ]]; then
  git init "$APP"
  git -C "$APP" remote add origin https://github.com/Absenti/iBuilder.git
  git -C "$APP" fetch --depth 1 origin "$COMMIT"
  git -C "$APP" checkout --detach "$COMMIT"
fi
[[ "$(git -C "$APP" rev-parse HEAD)" == "$COMMIT" ]] || die "iBuilder HEAD is not $COMMIT"
[[ "$(shasum -a 256 "$PATCH" | awk '{print $1}')" == b5fff344a5f7e44cdc5b3d61bf5a7fbdc4d52ead2f3d39d0bb662393b39b48b5 ]] || die "diagnostic patch checksum mismatch"
cd "$APP"
# make-next-base checks the fork tree BEFORE applying base patches and removing .git.
bash scripts/make-next-base.sh 2>&1 | tee "$OUT/make-next-base.log"
actual="$(git -C target/engine-sync/nxnative rev-parse 'HEAD^{tree}')"
echo "fork tree $actual expected $FORK_TREE" | tee "$OUT/tree.txt"
[[ "$actual" == "$FORK_TREE" ]] || die "fork tree differs; stop"
BASE="$APP/target/engine-sync/base-next"
[[ -f "$BASE/dm/gfx/nvn/nvn_mtl.m" ]] || die "official base missing"
chain="$(sed -n 's/.*DMSH_CHAIN "\([0-9a-f]*\)".*/\1/p' "$BASE/dm/gfx/nvn/dmsh_chain.h")"
[[ "$chain" == "$EXPECT_CHAIN" ]] || die "base chain $chain != $EXPECT_CHAIN"
# Apply ONLY the exact user patch. Allow line offsets, not context fuzz or rejects.
(cd "$BASE" && patch -p1 --dry-run --batch --forward --no-backup-if-mismatch -F 0 < "$PATCH") 2>&1 | tee "$OUT/patch-dry-run.log"
(cd "$BASE" && patch -p1 --batch --forward --no-backup-if-mismatch -F 0 < "$PATCH") 2>&1 | tee "$OUT/patch-apply.log"
leftovers="$(find "$BASE" \( -name '*.rej' -o -name '*.orig' \) -print)"
[[ -z "$leftovers" ]] || { printf '%s\n' "$leftovers" >&2; die "patch leftovers; stop"; }
echo "Official base and exact diagnostic patch verified." | tee "$OUT/preflight-ok.txt"
if [[ "${1:-}" == --preflight-only ]]; then exit 0; fi
# No substitutes for missing maintainer inputs; no bypass of official checks.
[[ "$(uname -s)" == Darwin ]] || die "macOS/Xcode required"
xcodebuild -version | tee "$OUT/xcode.txt"
sdk="$(xcrun --sdk iphoneos --show-sdk-version)"
echo "iPhoneOS SDK $sdk" | tee -a "$OUT/xcode.txt"
[[ "${sdk%%.*}" -ge 27 ]] || die "iPhoneOS SDK 27 or newer required; found $sdk"
: "${IBUILDER_HOST_WORKTREE:?FAIL: IBUILDER_HOST_WORKTREE is not set; official host build requires maintainer tools/load/paches and decoder archives}"
W="$IBUILDER_HOST_WORKTREE"
for f in load/prebuild_loadable.sh tools/build_host_ios.sh tools/fix_tlv.py; do
 [[ -f "$W/$f" ]] || die "missing official input $W/$f"
done
for d in tools load paches; do [[ -d "$W/$d" ]] || die "missing $W/$d"; done
for k in ios sim; do for l in libvpx libdav1d; do
 [[ -f "$W/out-stage/out-video/$l-$k.a" ]] || die "missing decoder $W/out-stage/out-video/$l-$k.a"
done; done
export NXPOCKET_ENGINE_BASE="$BASE" HOST_WORK="$APP/target/host-work-next" HOST_OUT="$APP/dist/host-next"
bash scripts/build-host-next.sh device 2>&1 | tee "$OUT/build-host.log"
HOST="$HOST_OUT/host-prebuilt-loadable-ios.dylib"
[[ -f "$HOST" && -f "$HOST_OUT/HOST-MANIFEST.txt" ]] || die "official build did not produce host and manifest"
cp "$HOST_OUT/HOST-MANIFEST.txt" "$OUT/"
# Ensure both switches survive the real build, not only the source patch.
strings "$HOST" > "$OUT/host-strings.txt"
grep -Fxq DM_FC24_DISPATCH_LOG "$OUT/host-strings.txt" || die "missing DM_FC24_DISPATCH_LOG"
grep -Fxq DM_FC24_ISOLATE "$OUT/host-strings.txt" || die "missing DM_FC24_ISOLATE"
grep -Fxq "$EXPECT_CHAIN" "$OUT/host-strings.txt" || die "shader chain not in final binary"
rm "$OUT/host-strings.txt"
cargo build --locked -p hc-ota --bin hc-ota-host --release
CLI="$APP/target/release/hc-ota-host"
"$CLI" inspect --host "$HOST" --platform ios | tee "$OUT/host-inspect.txt"
# A new publisher key for this test if no private CI secret is available. Never print or upload the seed.
export HC_HOST_SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
PACK_TMP="$(mktemp -d)"
trap 'rm -rf "$PACK_TMP"' EXIT
"$CLI" pack --host "$HOST" --key-env HC_HOST_SEED --version 3 --title "FC24 diagnostic v2" \
  --engine-base "iBuilderNX 0.2.7 fb523935 / nxnative 9f59267e" \
  --engine-series "official next engine + fc24-diag-v2 exactly" --engine-label "FC24 diagnostic v2" \
  --min-build "$APP_BUILD" --max-build "$APP_BUILD" --out "$PACK_TMP/FC24-diag-v2.ibhost" | tee "$OUT/pack.txt"
unset HC_HOST_SEED
fp="$(grep -Eo 'ed25519:[0-9a-f]{64}' "$OUT/pack.txt" | head -1)"
[[ "$fp" =~ ^ed25519:[0-9a-f]{64}$ ]] || die "missing public publisher fingerprint"
printf '%s\n' "$fp" > "$OUT/publisher-fingerprint.txt"
"$CLI" verify --pack "$PACK_TMP/FC24-diag-v2.ibhost" --trusted "$fp" --chain "$EXPECT_CHAIN" --build "$APP_BUILD" --platform ios | tee "$OUT/verify.txt"
mv "$PACK_TMP/FC24-diag-v2.ibhost" "$OUT/"
(cd "$OUT" && shasum -a 256 FC24-diag-v2.ibhost > FC24-diag-v2.ibhost.sha256)
cp "$ROOT/diagnostic/env.txt" "$OUT/env.txt"
