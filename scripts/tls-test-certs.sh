#!/usr/bin/env bash
# Generate a throwaway CA, a server certificate for `lean-test.local` and a
# client certificate in directory $1, for the TLS part of
# scripts/integration-test.sh. Valid for one day.
set -euo pipefail
dir="$1"
mkdir -p "$dir"
cd "$dir"
cat >ca.ext <<'X'
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
X
cat >server.ext <<'X'
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:lean-test.local
authorityKeyIdentifier=keyid
X
cat >client.ext <<'X'
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=clientAuth
authorityKeyIdentifier=keyid
X
openssl req -newkey rsa:2048 -nodes -subj "/CN=lean-test-ca" -keyout ca-key.pem -out ca.csr 2>/dev/null
openssl x509 -req -in ca.csr -signkey ca-key.pem -days 1 -extfile ca.ext -out ca.pem 2>/dev/null
for who in server client; do
  openssl req -newkey rsa:2048 -nodes -subj "/CN=lean-test-$who" -keyout "$who-key.pem" \
    -out "$who.csr" 2>/dev/null
  openssl x509 -req -in "$who.csr" -CA ca.pem -CAkey ca-key.pem -CAcreateserial -days 1 \
    -extfile "$who.ext" -out "$who.pem" 2>/dev/null
done
