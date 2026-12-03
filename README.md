# Post-quantum TLS for Enterprise Linux 8 openssl 1.1.1 (EXPERIMENTAL)

> **EXPERIMENTAL.** This is an unofficial, experimental build. It is not
> from Red Hat or any Enterprise Linux distributor, has not had a security
> audit, and its ML-KEM code is not FIPS 140 validated. Test it before you
> rely on it, and do not deploy it anywhere you cannot roll back.

A drop-in replacement for the `openssl` packages of Enterprise Linux 8:
RHEL 8, CentOS Stream 8, Rocky Linux 8, AlmaLinux 8 and Oracle Linux 8. It
adds the hybrid post-quantum TLS 1.3 key exchange groups

| Group               | Code point | Key exchange              |
|---------------------|------------|---------------------------|
| `X25519MLKEM768`    | `0x11EC`   | X25519 + ML-KEM-768       |
| `SecP256r1MLKEM768` | `0x11EB`   | NIST P-256 + ML-KEM-768   |

as specified in
[draft-ietf-tls-ecdhe-mlkem](https://datatracker.ietf.org/doc/draft-ietf-tls-ecdhe-mlkem/).
These are the groups that current browsers, Cloudflare, Google and
OpenSSL 3.5+ use.

Existing programs get post-quantum key exchange after a package upgrade,
with no rebuild and no configuration. Examples are curl, python, dnf, and
anything else linked against `libssl.so.1.1`:

```
$ curl -s https://pq.cloudflareresearch.com/cdn-cgi/trace | grep kex
kex=X25519MLKEM768
```

See [Limitations](#limitations) before installing.

## What changes and what does not

- **ABI is unchanged.** `libssl.so.1.1` and `libcrypto.so.1.1` export
  exactly the same symbols, with the same symbol versions, as the stock
  packages. libcrypto's source is not modified at all.
- **On by default for TLS 1.3.** The default group list becomes
  `X25519MLKEM768:SecP256r1MLKEM768:X25519:P-256:X448:P-521:P-384`.
- **No extra round trips with servers that lack PQC support.** When a
  client's first group is a hybrid, it sends two key shares: one for the
  hybrid group and one for X25519. A server without hybrid support picks
  X25519, so it needs no HelloRetryRequest.
- **TLS 1.2 and below, and DTLS, are unaffected.** The hybrid groups are
  never offered or accepted there.
- **FIPS mode is unaffected.** The hybrid groups are disabled when the
  system runs in FIPS mode, and connections fall back to the
  FIPS-approved groups.
- **Bigger ClientHello.** A TLS 1.3 ClientHello grows to about 1.5 KB.
  This is the same size that Chrome and Firefox send. A few broken
  middleboxes mishandle ClientHellos larger than one packet.

### Servers such as nginx

Servers linked against the system libssl get hybrid key exchange too. For
RHEL 8's nginx (tested with the 1.14 and 1.24 module streams), RHEL's own
sample TLS server block works unchanged: browsers that send an
X25519MLKEM768 key share negotiate it. Two things to check:

- **Restart the service after upgrading.** `systemctl reload` is not
  enough, because the master process keeps the old library loaded.
  `needs-restarting -s` lists the services that still use it.
- **An explicit group list replaces the default.** If the config sets
  `ssl_ecdh_curve` to a list without the hybrid groups, connections stay
  classical. Add them at the front:

  ```
  ssl_ecdh_curve X25519MLKEM768:SecP256r1MLKEM768:X25519:prime256v1:secp384r1;
  ```

A client that sends only an X25519 key share gets X25519, even if it lists
the hybrid groups as supported. The server does not force an extra round
trip to upgrade it.

### For application developers

- Groups can be set by name in `SSL_CTX_set1_groups_list()`, in the
  `Groups` setting of `openssl.cnf`, and with `-groups` on the command
  line. Names are case-insensitive.
- The hybrid groups have no OpenSSL object NID. In the NID-based APIs,
  such as `SSL_CTX_set1_groups()`, `SSL_get_shared_group()` and
  `SSL_get1_groups()`, they appear as `TLSEXT_nid_X25519MLKEM768` and
  `TLSEXT_nid_SecP256r1MLKEM768`. These values are `TLSEXT_nid_unknown`
  combined with the code point, which is how 1.1.1 already reports
  unknown groups. `OBJ_nid2sn()` returns NULL for them.
- `SSL_get_negotiated_group(ssl)` returns the group used for the TLS 1.3
  key exchange, as in OpenSSL 3.0. It is a macro over `SSL_ctrl()`, so it
  adds no new library symbol.
- `SSL_get_peer_tmp_key()` returns the classical half of a hybrid key
  exchange: X25519 or P-256.
- `openssl s_client` prints `Negotiated TLS1.3 group: X25519MLKEM768`.

## Installing

Download the RPMs for your architecture from the
[releases](../../releases) page. Then upgrade:

```
sudo dnf upgrade ./openssl-libs-1.1.1k-*.pqc*.rpm ./openssl-1.1.1k-*.pqc*.rpm
```

Add `openssl-devel` if you build software against OpenSSL.

The release tag is `1.1.1k-19.el8_10.pqc1`. This version is newer than
the stock `1.1.1k-19.el8_10`, but older than any later Red Hat update. A
future security update from your distribution will therefore replace
these packages and remove PQC support. To stay on this build until a
matching PQC release exists, lock the version:

```
sudo dnf install python3-dnf-plugin-versionlock
sudo dnf versionlock add openssl openssl-libs openssl-devel
```

To go back to the stock packages:

```
sudo dnf versionlock delete openssl openssl-libs openssl-devel
sudo dnf downgrade openssl openssl-libs
```

## Building

You need git, curl, and podman or docker. The build itself runs in an
Enterprise Linux 8 container, so the host can be any Linux distribution.

```
./build.sh               # SRPM + RPMs, runs the full OpenSSL test suite
./build.sh --srpm-only   # just the SRPM
./build.sh --nocheck     # skip the test suite
```

Results are written to `out/`. The build does the following:

1. Clones the CentOS Stream 8 dist-git for openssl
   (`gitlab.com/redhat/centos-stream/rpms/openssl`, branch `c8s`) at the
   commit pinned in [`upstream.env`](upstream.env).
2. Downloads the source tarball from the CentOS lookaside cache and
   checks its SHA-512 against the dist-git `sources` file.
3. Downloads mlkem-native and checks its pinned SHA-256.
4. Applies [`patches/openssl.spec.patch`](patches/openssl.spec.patch) to
   the spec. This adds the PQC patch and the bundled mlkem-native, bumps
   the release, and adds a changelog entry.
5. Runs `rpmbuild -bs` and then `rpmbuild --rebuild` in a CentOS Stream 8
   build root ([`container/Containerfile`](container/Containerfile)). The
   release is built with `%dist` set to `.el8_10`.

To build for a different architecture, run `build.sh` on that
architecture. CI builds x86_64 and aarch64.

### Following a new CentOS release

When Red Hat ships a new openssl for Enterprise Linux 8:

1. Update `CENTOS_COMMIT` in `upstream.env`.
2. Rebase the two patches if they no longer apply.
3. Bump `pqc1` in `patches/openssl.spec.patch` if needed.
4. Run `./build.sh` and the tests.

## Testing

| What | How |
|------|-----|
| OpenSSL test suite, including the new `test_pqc_hybrid` | runs in `%check` during `./build.sh` |
| Drop-in upgrade on RHEL 8 (UBI 8 image) | `tests/dropin.sh out` |
| Interop with OpenSSL ≥ 3.5, both directions | `tests/interop.sh out` |
| Stock RHEL 8 nginx (1.14 and 1.24) serving hybrid TLS | `tests/nginx.sh out` |

`test_pqc_hybrid` (`test/pqchybridtest.c` in the patch) covers the
following:

- An ML-KEM-768 known-answer test whose expected values come from
  OpenSSL 3.5+, an independent implementation.
- Rejection of a malformed encapsulation key.
- Group configuration parsing.
- Handshakes for both groups, including the classical fallback share,
  HelloRetryRequest, resumption, a stateless (cookie) server, and
  TLS 1.2.

`tests/dropin.sh` upgrades the stock packages in a UBI 8 container and
then checks the following:

- Unmodified `curl` and `python3` negotiate X25519MLKEM768 with
  Cloudflare.
- Other TLS traffic, including dnf, still works.
- FIPS mode falls back to classical groups.

`tests/interop.sh` runs the Enterprise Linux 8 build against a Fedora
container with OpenSSL ≥ 3.5. It covers both groups, HelloRetryRequest in
both directions, the classical fallback and TLS 1.2.

`tests/nginx.sh` installs RHEL 8's own nginx on top of the new packages. It
checks the RHEL sample TLS config, an explicit `ssl_protocols`, and
`ssl_ecdh_curve` lists with and without the hybrid groups.

All three test scripts need network access.

## How it works

The patch ([`patches/openssl-1.1.1-pqc-hybrid-mlkem.patch`](patches/openssl-1.1.1-pqc-hybrid-mlkem.patch))
only touches libssl, the `openssl` command, the tests and the
documentation.

- **ML-KEM-768** comes from
  [mlkem-native](https://github.com/pq-code-package/mlkem-native) 2.1.0.
  - It is a C99 implementation of FIPS 203, formally verified for memory
    safety and type safety.
  - `ssl/mlkem768.c` compiles it into libssl as a single translation unit
    with every symbol `static`, so nothing new is exported.
  - Only the portable C code is used.
  - Randomness comes from `RAND_priv_bytes()`.
- **The hybrid key exchange** is in `ssl/tls13_hybrid.c`.
  - The ECDHE half of a hybrid key is an ordinary `EVP_PKEY`, held where
    libssl keeps any other key_share key. Existing code that inspects
    those keys therefore keeps working.
  - The ML-KEM key is wiped as soon as the key exchange completes.
  - Wire formats follow the draft:

    | Group | Client share | Server share | Shared secret |
    |---|---|---|---|
    | X25519MLKEM768 | ML-KEM ek ‖ X25519 | ML-KEM ct ‖ X25519 | ML-KEM ss ‖ X25519 ss |
    | SecP256r1MLKEM768 | P-256 point ‖ ML-KEM ek | P-256 point ‖ ML-KEM ct | ECDH ss ‖ ML-KEM ss |

- **Peer input is validated.**
  - Share lengths are checked.
  - P-256 points must be uncompressed and on the curve.
  - The client's encapsulation key must pass the FIPS 203 modulus check.
    Otherwise the handshake fails with `illegal_parameter`.

## Limitations

- **Experimental.** No independent security audit has been done. Treat
  this build as a way to try post-quantum TLS on Enterprise Linux 8, not
  as a supported product.
- **Not FIPS validated.** ML-KEM here is outside the RHEL 8 FIPS module
  boundary, which is why the hybrids are off in FIPS mode.
- **Interoperability with drafts.** The code points are final IANA
  assignments, but the specification is still an Internet-Draft. This
  build interoperates with OpenSSL 3.5+, Cloudflare and Google.
- **Two existing upstream tests were adjusted.** `70-test_clienthello`
  and `70-test_tls13cookie` assumed the old single-X25519 ClientHello.
  They are now pinned to classical groups and still test what they were
  written for.
- **Architecture coverage.** CI builds and tests x86_64 and aarch64.
  ppc64le and s390x are not built or tested here.

## Licensing

- The patch is under the OpenSSL license, like the code it modifies.
- mlkem-native is available under your choice of Apache-2.0, ISC or MIT.
  Its license is shipped in `openssl-libs` as `LICENSE.mlkem-native`, and
  the package declares `Provides: bundled(mlkem-native)`.
- The build tooling and tests in this repository are under the OpenSSL
  license.
