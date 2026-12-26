#!/usr/bin/env bash
# age-key.sh: make a new age X25519 key pair for the functional test, and
# print it as two lines: the identity (AGE-SECRET-KEY-1...), then the
# recipient (age1...).
#
# The image has no age-keygen (neither has upstream's), and a functional
# test may not bring a tool image of its own for this, so the key is made on
# the host, as images/mariadb-*/functional makes its TLS keys: openssl makes
# the X25519 key, and this script writes its two 32-byte halves in age's
# format, Bech32 (BIP 173) with the HRPs age-secret-key- and age
# (https://age-encryption.org/v1, "The X25519 recipient type"). The key never
# leaves the run: the test passes it to the pod on the command line of one
# kubectl exec.
#
# OPENSSL: the openssl to use (default openssl). It must make X25519 keys
# (OpenSSL 1.1.1 or later; macOS's LibreSSL does not).
set -Eeuo pipefail
OPENSSL=${OPENSSL:-openssl}

CHARSET=qpzry9x8gf2tvdw0s3jn54khce6mua7l

# bech32 <hrp> <hex bytes>: the Bech32 string of the bytes, lower case.
bech32() {
  local hrp=$1 hex=$2 data=() acc=0 bits=0 i b v chk top out c
  # bytes -> 5-bit groups, padded
  for ((i = 0; i < ${#hex}; i += 2)); do
    acc=$(((acc << 8) | 16#${hex:i:2}))
    bits=$((bits + 8))
    while ((bits >= 5)); do
      bits=$((bits - 5))
      data+=($(((acc >> bits) & 31)))
    done
    acc=$((acc & ((1 << bits) - 1)))
  done
  if ((bits > 0)); then data+=($(((acc << (5 - bits)) & 31))); fi
  # checksum over the expanded HRP, the data and six zeros
  local values=()
  for ((i = 0; i < ${#hrp}; i++)); do
    c=$(printf '%d' "'${hrp:i:1}")
    values+=($((c >> 5)))
  done
  values+=(0)
  for ((i = 0; i < ${#hrp}; i++)); do
    c=$(printf '%d' "'${hrp:i:1}")
    values+=($((c & 31)))
  done
  values+=("${data[@]}" 0 0 0 0 0 0)
  local gen=(0x3b6a57b2 0x26508e6d 0x1ea119fa 0x3d4233dd 0x2a1462b3)
  chk=1
  for v in "${values[@]}"; do
    top=$((chk >> 25))
    chk=$((((chk & 0x1ffffff) << 5) ^ v))
    for b in 0 1 2 3 4; do
      if (((top >> b) & 1)); then chk=$((chk ^ gen[b])); fi
    done
  done
  chk=$((chk ^ 1))
  out="${hrp}1"
  for v in "${data[@]}"; do out+=${CHARSET:v:1}; done
  for b in 0 1 2 3 4 5; do
    v=$(((chk >> (5 * (5 - b))) & 31))
    out+=${CHARSET:v:1}
  done
  printf '%s\n' "$out"
}

# last32 <DER on stdin>: its last 32 bytes, as hex. The DER of an X25519
# private key (PKCS#8) and of its public key (SPKI) both end in the raw key.
last32() { tail -c 32 | od -An -v -tx1 | tr -d ' \n'; }

key=$("$OPENSSL" genpkey -algorithm X25519 2>/dev/null) || {
  echo "age-key.sh: $OPENSSL cannot make an X25519 key (OpenSSL 1.1.1 or later is needed; set OPENSSL)" >&2
  exit 1
}
secret=$(printf '%s\n' "$key" | "$OPENSSL" pkey -outform DER | last32)
public=$(printf '%s\n' "$key" | "$OPENSSL" pkey -pubout -outform DER | last32)
[ ${#secret} -eq 64 ] && [ ${#public} -eq 64 ] || {
  echo "age-key.sh: could not read the key's two halves from openssl" >&2
  exit 1
}
bech32 age-secret-key- "$secret" | tr '[:lower:]' '[:upper:]'
bech32 age "$public"
