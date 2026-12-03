#!/bin/bash
# Stock Enterprise Linux 8 nginx, unmodified, on top of the built openssl:
# check which nginx configurations negotiate the hybrid groups with a modern
# (OpenSSL >= 3.5) client.
#
#   tests/nginx.sh <dir-with-rpms>
#
# NGINX_STREAMS selects the nginx module streams to test (default: the oldest
# and newest, "1.14 1.24").
set -u
RPMS=$(realpath "$1")
ENGINE=${CONTAINER_ENGINE:-$(command -v podman || command -v docker)}
EL8_IMAGE=${EL8_IMAGE:-registry.access.redhat.com/ubi8/ubi}
MODERN_IMAGE=${MODERN_IMAGE:-quay.io/fedora/fedora:latest}
NGINX_STREAMS=${NGINX_STREAMS:-"1.14 1.24"}
# Below the Linux ephemeral port range (32768+), so servers can always bind
PORT=${PORT:-24600}
PKI=$(mktemp -d)
IDS=$(mktemp)
trap '$ENGINE rm -f $(cat "$IDS") >/dev/null 2>&1; rm -rf "$PKI" "$IDS"' EXIT
pass=0; fail=0

modern() {
    "$ENGINE" run --rm -i --network host -v "$PKI":/pki:Z openssl-pqc-modern bash -c "$1"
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
        echo "FAIL  $1 (wanted /$2/)"; echo "$3" | sed 's/^/      /' | head -12; fail=$((fail+1))
    fi
}

printf 'FROM %s\nRUN command -v openssl || dnf -q -y install openssl\n' "$MODERN_IMAGE" \
    | "$ENGINE" build -q -t openssl-pqc-modern -f - . >/dev/null || exit 1
modern "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout /pki/key.pem -out /pki/cert.pem -days 1 -subj /CN=localhost 2>/dev/null \
        && chmod 644 /pki/key.pem"

# RHEL's sample TLS server block from /etc/nginx/nginx.conf, uncommented
SAMPLE='ssl_certificate /pki/cert.pem;
        ssl_certificate_key /pki/key.pem;
        ssl_session_cache shared:SSL:1m;
        ssl_session_timeout 10m;
        ssl_ciphers PROFILE=SYSTEM;
        ssl_prefer_server_ciphers on;'
TLS13='ssl_protocols TLSv1.2 TLSv1.3;'

nginx_case() {  # image, name, extra-config, client-groups, expect
    PORT=$((PORT+1))
    local conf="server {
        listen $PORT ssl;
        server_name localhost;
        $SAMPLE
        $3
        location / { return 200 \"ok\\n\"; }
    }"
    "$ENGINE" run -d --network host -v "$PKI":/pki:Z "$1" bash -c "
        # Move the stock port-80 server off privileged ports
        sed -E -i 's/listen +80([ ;])/listen 127.0.0.1:$((PORT+500))\1/; s/listen +\[::\]:80([ ;])/listen [::1]:$((PORT+500))\1/' /etc/nginx/nginx.conf
        cat > /etc/nginx/conf.d/pqc.conf <<'EOF'
$conf
EOF
        exec nginx -g 'daemon off;'" >> "$IDS"
    wait_port $PORT
    check "$2" "$5" "$(modern "echo Q | openssl s_client -connect 127.0.0.1:$PORT \
                               -groups $4 -brief 2>&1")"
}

for stream in $NGINX_STREAMS; do
    image=openssl-pqc-nginx-$stream
    ctx=$(mktemp -d)
    cp "$RPMS"/openssl-1*.rpm "$RPMS"/openssl-libs-1*.rpm "$ctx/"
    rm -f "$ctx"/*.src.rpm "$ctx"/*debug*
    cat > "$ctx/Containerfile" <<EOF
FROM $EL8_IMAGE
COPY *.rpm /tmp/rpms/
RUN dnf -y upgrade /tmp/rpms/*.rpm \
 && dnf -y module enable nginx:$stream && dnf -y install nginx && dnf clean all
EOF
    "$ENGINE" build -q -t "$image" "$ctx" >/dev/null || exit 1
    rm -rf "$ctx"
    echo "-- $("$ENGINE" run --rm "$image" rpm -q nginx openssl-libs | tr '\n' ' ')"

    nginx_case "$image" "nginx $stream, RHEL sample TLS config: browser-like client gets hybrid" \
        "" "X25519MLKEM768:X25519" "Negotiated TLS1.3 group: X25519MLKEM768"
    nginx_case "$image" "nginx $stream, ssl_protocols with TLSv1.3: X25519MLKEM768" \
        "$TLS13" "X25519MLKEM768:X25519" "Negotiated TLS1.3 group: X25519MLKEM768"
    nginx_case "$image" "nginx $stream, ssl_protocols with TLSv1.3: SecP256r1MLKEM768" \
        "$TLS13" "SecP256r1MLKEM768" "Negotiated TLS1.3 group: SecP256r1MLKEM768"
    nginx_case "$image" "nginx $stream, classical ssl_ecdh_curve list: no hybrid" \
        "$TLS13 ssl_ecdh_curve X25519:prime256v1:secp384r1;" "X25519MLKEM768:X25519" \
        "(Temp Key|group): X25519,? "
    nginx_case "$image" "nginx $stream, ssl_ecdh_curve list naming the hybrids" \
        "$TLS13 ssl_ecdh_curve X25519MLKEM768:SecP256r1MLKEM768:X25519:prime256v1;" \
        "X25519MLKEM768:X25519" "Negotiated TLS1.3 group: X25519MLKEM768"
done

echo "== $pass passed, $fail failed"
[ $fail -eq 0 ]
