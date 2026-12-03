#!/bin/bash
# Upgrade the stock openssl in a clean Enterprise Linux 8 container (default: Red Hat UBI 8,
# i.e. real RHEL 8 packages) to the built RPMs, and check that unmodified
# system consumers (curl, python3) get PQC with no rebuild or configuration.
#
#   tests/dropin.sh <dir-with-rpms>
set -u
RPMS=$(realpath "$1")
ENGINE=${CONTAINER_ENGINE:-$(command -v podman || command -v docker)}
IMAGE=${EL8_IMAGE:-registry.access.redhat.com/ubi8/ubi}
"$ENGINE" run --rm -v "$RPMS":/rpms:Z "$IMAGE" bash -c '
set -u
dnf -q -y install python3 openssl >/dev/null 2>&1
dnf -q -y upgrade openssl-libs openssl >/dev/null 2>&1
echo "stock: $(rpm -q openssl-libs)"
dnf -q -y upgrade $(ls /rpms/openssl-libs-1*.rpm /rpms/openssl-1*.rpm | grep -v -e src.rpm -e debug) >/dev/null 2>&1 \
  || { echo "dnf upgrade over stock FAILED"; exit 1; }
echo "installed: $(rpm -q openssl-libs openssl)"
rpm -V openssl-libs && echo "rpm -V openssl-libs: clean"
pass=0; fail=0
t() { if eval "$2"; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1"; fail=$((fail+1)); fi; }
TRACE=https://pq.cloudflareresearch.com/cdn-cgi/trace
t "curl (unrebuilt, links libssl.so.1.1) negotiates X25519MLKEM768" \
  "curl -s $TRACE | tee /tmp/trace | grep -q ^kex=X25519MLKEM768"
grep -E "^(kex|tls)=" /tmp/trace | sed "s/^/      /"
t "python3 ssl/urllib negotiates X25519MLKEM768" \
  "python3 -c \"import urllib.request;print(urllib.request.urlopen(\\\"$TRACE\\\").read().decode())\" | grep -q ^kex=X25519MLKEM768"
t "curl to another site still works (www.redhat.com)" \
  "curl -s -o /dev/null -w %{http_code} https://www.redhat.com/ | grep -q ^[23]"
t "dnf metadata over TLS still works" "dnf -q makecache >/dev/null 2>&1"
t "FIPS mode: hybrids disabled, falls back to classical" \
  "echo Q | OPENSSL_FORCE_FIPS_MODE=1 openssl s_client -connect pq.cloudflareresearch.com:443 -servername pq.cloudflareresearch.com -brief 2>&1 | tee /tmp/fips | grep -q \"Negotiated TLS1.3 group: \\(prime256v1\\|secp384r1\\|secp521r1\\|P-\\)\""
grep -E "Negotiated|Protocol" /tmp/fips | sed "s/^/      /"
t "FIPS mode: explicit hybrid group list is refused" \
  "! (echo Q | OPENSSL_FORCE_FIPS_MODE=1 openssl s_client -groups X25519MLKEM768 -connect pq.cloudflareresearch.com:443 -brief >/dev/null 2>&1)"
echo "== $pass passed, $fail failed"
[ $fail -eq 0 ]
'
