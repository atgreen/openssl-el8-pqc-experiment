#!/bin/bash
# Interop matrix: the built Enterprise Linux 8 openssl against a modern OpenSSL (>= 3.5),
# in both directions, for both hybrid groups and the classical fallbacks.
#
#   tests/interop.sh <dir-with-rpms>
#
# The Enterprise Linux 8 side runs in $EL8_IMAGE with the RPMs installed; the modern side in
# $MODERN_IMAGE. Both use the host network.
set -u
RPMS=$(realpath "$1")
ENGINE=${CONTAINER_ENGINE:-$(command -v podman || command -v docker)}
EL8_IMAGE=${EL8_IMAGE:-registry.access.redhat.com/ubi8/ubi}
MODERN_IMAGE=${MODERN_IMAGE:-quay.io/fedora/fedora:latest}
TEST_IMAGE=openssl-pqc-interop
PKI=$(mktemp -d)
trap 'rm -rf "$PKI"; $ENGINE rm -f $(cat "$PKI.ids" 2>/dev/null) >/dev/null 2>&1; rm -f "$PKI.ids"' EXIT
# Below the Linux ephemeral port range (32768+), so servers can always bind
PORT=${PORT:-24330}
pass=0; fail=0

# Enterprise Linux 8 image with our RPMs installed
CTX=$(mktemp -d)
cp "$RPMS"/openssl-1*.rpm "$RPMS"/openssl-libs-1*.rpm "$CTX/"
rm -f "$CTX"/*.src.rpm "$CTX"/*debug*
cat > "$CTX/Containerfile" <<EOF
FROM $EL8_IMAGE
COPY *.rpm /tmp/rpms/
RUN dnf -y upgrade /tmp/rpms/*.rpm && dnf clean all
EOF
"$ENGINE" build -q -t "$TEST_IMAGE" "$CTX" >/dev/null || exit 1
rm -rf "$CTX"

printf 'FROM %s\nRUN command -v openssl || dnf -q -y install openssl\n' "$MODERN_IMAGE" \
    | "$ENGINE" build -q -t openssl-pqc-modern -f - . >/dev/null || exit 1
modern() {
    "$ENGINE" run --rm -i --network host -v "$PKI":/pki:Z openssl-pqc-modern bash -c "$1"
}
el8() {
    "$ENGINE" run --rm -i --network host -v "$PKI":/pki:Z "$TEST_IMAGE" bash -c "$1"
}
serve() {   # image, command: start a detached server, remember its id
    "$ENGINE" run -d --network host -v "$PKI":/pki:Z "$1" bash -c "sleep 60 | $2" \
        >> "$PKI.ids"
}
wait_port() {
    local i
    for i in $(seq 150); do
        (exec 3<>/dev/tcp/127.0.0.1/$1) 2>/dev/null && return 0
        sleep 0.2
    done
}
check() {   # name, expected-regex, output
    if grep -Eq "$2" <<<"$3"; then
        echo "PASS  $1"; pass=$((pass+1))
    else
        echo "FAIL  $1 (wanted /$2/)"; echo "$3" | sed 's/^/      /' | head -20; fail=$((fail+1))
    fi
}

modern "openssl version; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout /pki/key.pem -out /pki/cert.pem -days 1 -subj /CN=localhost 2>/dev/null"
el8 "openssl version"

modern_server_el8_client() {  # name, server-groups, client-args, expect
    PORT=$((PORT+1))
    serve openssl-pqc-modern "openssl s_server -quiet -accept $PORT -cert /pki/cert.pem \
           -key /pki/key.pem -tls1_3 -groups $2"
    wait_port $PORT
    check "$1" "$4" "$(el8 "echo Q | openssl s_client -connect 127.0.0.1:$PORT -brief $3 2>&1")"
}

el8_server_modern_client() {  # name, server-args, client-groups, expect, [client-args]
    PORT=$((PORT+1))
    serve "$TEST_IMAGE" "openssl s_server -accept $PORT -cert /pki/cert.pem \
           -key /pki/key.pem $2"
    wait_port $PORT
    check "$1" "$4" "$(modern "echo Q | openssl s_client -connect 127.0.0.1:$PORT \
                               -groups $3 ${5:-} -brief 2>&1")"
}

modern_server_el8_client "el8 default client -> X25519MLKEM768-only server" \
    X25519MLKEM768 "" "Negotiated TLS1.3 group: X25519MLKEM768"
modern_server_el8_client "el8 default client -> SecP256r1MLKEM768-only server (HRR)" \
    SecP256r1MLKEM768 "" "Negotiated TLS1.3 group: SecP256r1MLKEM768"
modern_server_el8_client "el8 -groups SecP256r1MLKEM768 -> modern" \
    "SecP256r1MLKEM768:X25519MLKEM768" "-groups SecP256r1MLKEM768" \
    "Negotiated TLS1.3 group: SecP256r1MLKEM768"
modern_server_el8_client "el8 default client -> X25519-only server (2nd share, no HRR)" \
    X25519 "" "Negotiated TLS1.3 group: X25519"
modern_server_el8_client "el8 default client -> P-256-only server (HRR)" \
    P-256 "" "Negotiated TLS1.3 group: (prime256v1|P-256)"
modern_server_el8_client "el8 -groups X25519 (classical only) -> modern default" \
    "X25519MLKEM768:X25519" "-groups X25519" "Negotiated TLS1.3 group: X25519$"

el8_server_modern_client "modern X25519MLKEM768 -> el8 default server" \
    "" X25519MLKEM768 "Negotiated TLS1.3 group: X25519MLKEM768"
el8_server_modern_client "modern SecP256r1MLKEM768 -> el8 default server" \
    "" SecP256r1MLKEM768 "Negotiated TLS1.3 group: SecP256r1MLKEM768"
el8_server_modern_client "modern default groups -> el8 default server" \
    "" "X25519MLKEM768:X25519:secp256r1" "Negotiated TLS1.3 group: X25519MLKEM768"
el8_server_modern_client "modern hybrid -> el8 server limited to X25519 (HRR from el8)" \
    "-groups X25519" "X25519MLKEM768:X25519" "(Temp Key|group): X25519,? "
el8_server_modern_client "modern X25519MLKEM768 -> el8 server preferring SecP256r1MLKEM768" \
    "-groups SecP256r1MLKEM768:X25519MLKEM768 -serverpref" \
    "X25519MLKEM768:SecP256r1MLKEM768" "Negotiated TLS1.3 group: (X25519|SecP256r1)MLKEM768"
el8_server_modern_client "modern TLS1.2 -> el8 server (no hybrid below TLS1.3)" \
    "" "X25519MLKEM768:X25519:P-256" "Protocol version: TLSv1.2" -tls1_2

echo "== $pass passed, $fail failed"
[ $fail -eq 0 ]
