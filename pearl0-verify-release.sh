#!/usr/bin/env bash
# pearl0-verify-release.sh: verify a downloaded or mirrored pearl0 release offline, with OpenSSL 3 only.
# The same check runs in the GitHub Action before it executes a downloaded binary, and in the release
# pipeline before anything is published. Needs bash, OpenSSL 3 (Ed25519) and sha256sum or shasum;
# optionally cosign, to verify the container images saved in the release.
#
#   pearl0-verify-release.sh --keys HEX[,HEX...] [--dir DIR] [--sums FILE] [--sig FILE] [--pins FILE] [FILE...]
#   pearl0-verify-release.sh --keys-file pearl0-release-keys.txt --dir pearl0-0.4.1 --cosign-key cosign.pub --images
#
#   --keys / --keys-file   the release public keys you trust: 64 hex characters each. Get them out of band (the
#                          download page, security.txt, `pearl0 selfcheck` of a pearl0 you already trust), never
#                          only from the same place as the download. A keys file holds one key per line; anything
#                          after the key on a line, and lines starting with #, are ignored.
#   --dir                  the release directory (default .)
#   --sums, --sig          the manifest and its signature (default RELEASE_SHA256SUMS if present, else SHA256SUMS;
#                          signature default <sums>.sig)
#   --pins                 a second list of expected SHA-256 values (sha256  name), such as the GitHub Action's
#                          pins.txt; a listed file must match both
#   FILE...                check only these files (default: every file the manifest lists)
#   --cosign-key, --images also verify every image under DIR/images/ (NAME.oci.tar archives of cosign save
#                          layouts, or the unpacked layout directories) against cosign.pub
# Exit codes: 0 verified, 1 a check failed, 2 usage or missing tool.
set -uo pipefail

KEYS=""; DIR=.; SUMS=""; SIG=""; PINS=""; COSIGN_KEY=""; IMAGES=0; FILES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --keys) KEYS="$KEYS,$2"; shift 2 ;;
    --keys-file) KEYS="$KEYS,$(grep -v '^\s*#' "$2" | awk 'NF {print $1}' | paste -sd, -)"; shift 2 ;;
    --dir) DIR=$2; shift 2 ;;
    --sums) SUMS=$2; shift 2 ;;
    --sig) SIG=$2; shift 2 ;;
    --pins) PINS=$2; shift 2 ;;
    --cosign-key) COSIGN_KEY=$2; shift 2 ;;
    --images) IMAGES=1; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) FILES+=("$1"); shift ;;
  esac
done
fail() { echo "FAIL: $*" >&2; exit 1; }
usage() { echo "$*" >&2; exit 2; }
KEYS=$(echo "$KEYS" | tr ',' '\n' | tr -d ' \t\r' | grep -E '^[0-9a-fA-F]{64}$' | tr 'A-F' 'a-f' | sort -u)
[ -n "$KEYS" ] || usage "no release key given: pass --keys HEX or --keys-file FILE (64 hex characters per key)"
command -v openssl >/dev/null || usage "openssl is required"
if [ -z "$SUMS" ]; then if [ -f "$DIR/RELEASE_SHA256SUMS" ]; then SUMS="$DIR/RELEASE_SHA256SUMS"; else SUMS="$DIR/SHA256SUMS"; fi; fi
[ -n "$SIG" ] || SIG="$SUMS.sig"
[ -f "$SUMS" ] || fail "manifest $SUMS not found"
[ -f "$SIG" ] || fail "signature $SIG not found"
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
hexbin() { printf "$(printf '%s' "$1" | sed 's/../\\x&/g')"; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT

# ---- 1. the signature over the manifest
# Two formats: "pearl0-release-sig v2 <key id> <base64>" signs "pearl0-release-v2" NUL sha256(manifest);
# a single base64 line (releases up to 0.4.0) signs the manifest bytes themselves.
read -r -a F < "$SIG"
if [ "${#F[@]}" = 4 ] && [ "${F[0]}" = pearl0-release-sig ] && [ "${F[1]}" = v2 ]; then
  WANTID=${F[2]}; B64=${F[3]}
  { printf 'pearl0-release-v2\000'; openssl dgst -sha256 -binary "$SUMS"; } > "$W/msg"
elif [ "${#F[@]}" = 1 ]; then
  WANTID=""; B64=${F[0]}
  cp "$SUMS" "$W/msg"
else
  fail "unrecognised signature format in $SIG"
fi
printf '%s' "$B64" | openssl base64 -d -A > "$W/sig" 2>/dev/null
[ "$(wc -c < "$W/sig" | tr -d ' ')" = 64 ] || fail "$SIG does not hold an Ed25519 signature"
keyid() { hexbin "$1" | openssl dgst -sha256 -binary | od -An -tx1 | tr -d ' \n' | cut -c1-16; }
OKID=""; IDS=""
for k in $KEYS; do
  id=$(keyid "$k"); IDS="$IDS $id"
  [ -n "$WANTID" ] && [ "$id" != "$WANTID" ] && continue
  { hexbin 302a300506032b6570032100; hexbin "$k"; } > "$W/pub.der"
  openssl pkey -pubin -inform DER -in "$W/pub.der" -out "$W/pub.pem" 2>/dev/null || usage "this openssl cannot read Ed25519 keys; OpenSSL 3 is required (macOS: brew install openssl@3)"
  if openssl pkeyutl -verify -pubin -inkey "$W/pub.pem" -rawin -in "$W/msg" -sigfile "$W/sig" >/dev/null 2>&1; then OKID=$id; break; fi
done
if [ -z "$OKID" ]; then
  case " $IDS " in *" $WANTID "*) ;; *) [ -n "$WANTID" ] && fail "$(basename "$SUMS") is signed by key $WANTID, which is not one of the keys you trust ($IDS )" ;; esac
  fail "the signature on $(basename "$SUMS") does not verify against the keys you trust"
fi
echo "signature: ok ($(basename "$SUMS") signed by release key $OKID)"

# ---- 2. every file against the signed manifest (and the pins, when given)
BASE=$(dirname "$SUMS")
n=0
check() { # name expected
  local name=$1 want=$2 path
  path="$BASE/${name#./}"
  [ -f "$path" ] || fail "$name is listed in the manifest but missing"
  [ "$(sha "$path")" = "$want" ] || fail "$name does not match the signed manifest"
  if [ -n "$PINS" ]; then
    local pin; pin=$(awk -v f="${name#./}" '{n=$2; sub(/^\.\//, "", n); sub(/^\*/, "", n)} n == f {print $1}' "$PINS" | head -1)
    if [ -n "$pin" ] && [ "$pin" != "$want" ]; then fail "$name does not match its pinned checksum in $(basename "$PINS")"; fi
  fi
  n=$((n + 1))
}
if [ ${#FILES[@]} -gt 0 ]; then
  for f in "${FILES[@]}"; do
    want=$(awk -v f="$f" '{n=$2; sub(/^\.\//, "", n); sub(/^\*/, "", n)} n == f {print $1}' "$SUMS" | head -1)
    [ -n "$want" ] || fail "$f is not in the signed manifest"
    check "$f" "$want"
  done
else
  while read -r want name; do [ -n "$name" ] && check "${name#\*}" "$want"; done < "$SUMS"
fi
echo "checksums: ok ($n file(s) match the signed manifest${PINS:+ and the pins})"

# ---- 3. container images (optional): cosign signatures saved next to each image
if [ $IMAGES = 1 ]; then
  [ -n "$COSIGN_KEY" ] || usage "--images needs --cosign-key cosign.pub"
  command -v cosign >/dev/null || usage "cosign is required for --images"
  found=0
  for t in "$DIR"/images/*.oci.tar "$DIR"/images/*/; do
    [ -e "$t" ] || continue
    if [ -f "$t" ]; then name=$(basename "$t" .oci.tar); d="$W/img/$name"; mkdir -p "$d"; tar -xf "$t" -C "$d" || fail "cannot unpack $t"
    else name=$(basename "$t"); d=${t%/}; fi
    [ -f "$d/index.json" ] || continue
    found=1
    cosign verify --key "$COSIGN_KEY" --insecure-ignore-tlog --offline --local-image "$d" >/dev/null 2>"$W/cosign.err" \
      || fail "image $name does not verify against $(basename "$COSIGN_KEY"): $(tail -1 "$W/cosign.err")"
    echo "image: ok ($name signature verifies)"
  done
  [ $found = 1 ] || fail "no images found under $DIR/images/"
fi
echo "VERIFIED"
