#!/usr/bin/env bash
# MonoPbx one-line install (Debian package `monopbx` from the MonoPbx APT repository):
#
#   curl -fsSL https://ilinaya.github.io/monopbx-apt/install.sh | sudo bash -s -- --domain pbx.example.com --email admin@example.com
#
# 1. checks the system: Ubuntu 24.04 LTS on amd64 (anything else is refused, nothing is changed)
# 2. adds the MonoPbx APT repository and its signing key (fingerprint pinned below and verified)
# 3. apt-get install monopbx (pulls in Ubuntu's docker.io and docker-compose-v2)
# 4. runs `monopbx setup` with the options given here (see `monopbx help`): --domain, --email, --no-tls, --relay URL,
#    --no-relay, --public-ip, --no-turn (TURN is on by default), --country CC, --yes. Without --domain the name is <a-b-c-d>.sslip.io (the public IP with dashes).
#
# Without --email (and without --no-tls) on a server that is not set up yet, the script asks for the address on the
# terminal (/dev/tty, so it also works through `curl | sudo bash`); with no terminal it stops with the error below.
#
# Re-running is safe. MONOPBX_REPO_URL overrides the repository (https only); --no-setup stops after step 3.
# The whole script is one function called on the last line, so a truncated download runs nothing.
set -euo pipefail

REPO_URL_DEFAULT="https://ilinaya.github.io/monopbx-apt"
# The MonoPbx APT signing key (RSA 4096). The downloaded key must have exactly this fingerprint.
KEY_FPR="320DC78EFDC8439C04F5FCA63E87FE3D4C715372"
KEYRING=/etc/apt/keyrings/monopbx.gpg
SOURCES=/etc/apt/sources.list.d/monopbx.sources

say()  { printf '==> %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Asks for the Let's Encrypt contact on the terminal. MONOPBX_TTY overrides /dev/tty (tests). Prints the address, or
# nothing when there is no terminal or no valid answer after three tries.
ask_email() {
  local tty="${MONOPBX_TTY:-/dev/tty}" answer=""
  { exec 3<"$tty"; } 2>/dev/null || return 0
  for _ in 1 2 3; do
    printf 'E-mail address for the Let'"'"'s Encrypt certificate (expiry notices; asking for a certificate accepts its Subscriber Agreement): ' >&2
    IFS= read -r answer <&3 || break
    if [[ "$answer" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]]; then exec 3<&-; printf '%s' "$answer"; return 0; fi
    printf 'That is not an e-mail address.\n' >&2
  done
  exec 3<&-
  return 0
}

# 0 when `monopbx setup` will need --email: a setup is wanted, none was given (or --no-tls), and the server is not set up yet
# (a finished install keeps its certificate contact). MONOPBX_ENV_FILE overrides the install's .env (tests).
email_needed() { # email_needed SETUP(0|1) [setup args...]
  local setup="$1" a; shift
  [ "$setup" -eq 1 ] || return 1
  ! grep -q '^MPBX_MASTER_KEY=.' "${MONOPBX_ENV_FILE:-/opt/mpbx/compose/prod/.env}" 2>/dev/null || return 1
  for a in "$@"; do
    case "$a" in --email|--email=*|--no-tls) return 1 ;; esac
  done
  return 0
}

# ---- network preflight (runs before Docker and the package are installed) ------------------------------------------
is_private_ip() {
  local ip="$1" a b
  IFS=. read -r a b _ _ <<<"$ip"
  case "$a" in
    10|127) return 0 ;;
    192) [ "$b" = 168 ] ;;
    172) [ "$b" -ge 16 ] && [ "$b" -le 31 ] ;;
    169) [ "$b" = 254 ] ;;
    100) [ "$b" -ge 64 ] && [ "$b" -le 127 ] ;;
    *) return 1 ;;
  esac
}

# 0 when something listens on PROTO PORT. MONOPBX_LISTEN_FILE (lines "tcp 80") replaces `ss` in tests.
port_busy() {
  local proto="$1" port="$2"
  if [ -n "${MONOPBX_LISTEN_FILE:-}" ]; then grep -qx "$proto $port" "$MONOPBX_LISTEN_FILE" 2>/dev/null; return; fi
  local flag=-ltn; [ "$proto" = udp ] && flag=-lun
  ss -H "$flag" 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$port\$"
}

# Prints the public IPv4 address phones reach, or nothing. --public-ip wins; a public address on the interface is it;
# behind NAT the address is looked up, then asked for on the terminal (MONOPBX_TTY overrides /dev/tty).
find_public_ip() { # find_public_ip GIVEN LOCAL
  local given="$1" local_ip="$2" ip="" tty="${MONOPBX_TTY:-/dev/tty}" a="" _
  if [ -n "$given" ]; then printf '%s' "$given"; return 0; fi
  if [ -n "$local_ip" ] && ! is_private_ip "$local_ip"; then printf '%s' "$local_ip"; return 0; fi
  if [ -z "${MONOPBX_NO_LOOKUP:-}" ]; then
    ip="$(curl -fsS -m 10 --proto '=https' https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]' || true)"
  fi
  if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then printf '%s' "$ip"; return 0; fi
  { exec 4<"$tty"; } 2>/dev/null || return 0
  for _ in 1 2 3; do
    printf 'The public IP lookup failed (behind NAT, local address %s). Public IPv4 address that phones reach: ' "$local_ip" >&2
    IFS= read -r a <&4 || break
    if [[ "$a" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && ! is_private_ip "$a"; then exec 4<&-; printf '%s' "$a"; return 0; fi
    printf 'That is not a public IPv4 address.\n' >&2
  done
  exec 4<&-
  return 0
}

# Checks that need no package: SIP and web ports free, the public address known, the name pointing at it. Stops with
# one line saying what to do. A finished MonoPbx install keeps its own ports (the check is skipped).
preflight_network() { # preflight_network SETUP(0|1) [setup args...]
  local setup="$1" a prev="" domain="" given="" force=0 skipdns=0 notls=0; shift
  [ "$setup" -eq 1 ] || return 0
  for a in "$@"; do
    case "$prev" in --domain) domain="$a" ;; --public-ip) given="$a" ;; esac
    case "$a" in
      --domain=*) domain="${a#*=}" ;; --public-ip=*) given="${a#*=}" ;;
      --force) force=1 ;; --skip-dns-check) skipdns=1 ;; --no-tls) notls=1 ;;
    esac
    prev="$a"
  done
  if ! systemctl is-active --quiet mpbx.service 2>/dev/null; then
    local busy="" p
    for p in 80 443 5061; do port_busy tcp "$p" && busy="$busy $p/tcp"; done
    port_busy tcp 5060 && busy="$busy 5060/tcp"
    port_busy udp 5060 && busy="$busy 5060/udp"
    [ -z "$busy" ] || { [ "$force" -eq 1 ] && printf 'WARNING: already in use:%s\n' "$busy" >&2; } || \
      die "these ports are already in use:$busy. Another web or SIP server (Apache, nginx, Asterisk, FreePBX?) is running here. Stop it and run the same command again, or add --force to continue anyway"
  fi
  local local_ip pub
  local_ip="${MONOPBX_LOCAL_IP:-$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1 || true)}"
  pub="$(find_public_ip "$given" "$local_ip")"
  [ -n "$pub" ] || die "cannot find this server's public IP address (it is behind NAT: ${local_ip:-no address}). Run the same command again with --public-ip <the address phones reach>, for example --public-ip 203.0.113.10"
  printf '    public address: %s\n' "$pub"
  if [ -n "$domain" ] && [ "$notls" -eq 0 ] && [ "$skipdns" -eq 0 ]; then
    local resolved
    resolved="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)"
    if [ -z "$resolved" ]; then
      die "$domain does not resolve yet. Create an A record $domain -> $pub, wait for DNS, and run the same command again (or add --skip-dns-check)"
    elif ! grep -qw "$pub" <<<"$resolved"; then
      die "$domain resolves to ${resolved}, not to this server ($pub). Fix the A record and run the same command again (or add --skip-dns-check)"
    fi
    printf '    DNS: %s -> %s\n' "$domain" "$pub"
  fi
}

monopbx_install() {
  local setup=1 args=()
  for a in "$@"; do
    case "$a" in
      --no-setup) setup=0 ;;
      *) args+=("$a") ;;
    esac
  done
  [ "$(uname -s)" = Linux ] || die "MonoPbx installs on Ubuntu 24.04 LTS servers only"
  [ "$(id -u)" -eq 0 ] || die "run as root: curl -fsSL $REPO_URL_DEFAULT/install.sh | sudo bash -s -- --domain ... --email ..."
  local id="" ver="" name=""
  # shellcheck disable=SC1091
  [ -r /etc/os-release ] && { id="$(. /etc/os-release && echo "${ID:-}")"; ver="$(. /etc/os-release && echo "${VERSION_ID:-}")"; name="$(. /etc/os-release && echo "${PRETTY_NAME:-}")"; }
  if [ "$id" != ubuntu ] || [ "$ver" != 24.04 ]; then
    die "unsupported system: ${name:-unknown}. MonoPbx supports Ubuntu 24.04 LTS only (Ubuntu 22.04 and Debian 12 are not supported yet). Nothing was changed"
  fi
  local arch; arch="$(dpkg --print-architecture)"
  [ "$arch" = amd64 ] || die "unsupported architecture $arch: the MonoPbx images are amd64 only. Nothing was changed"
  [ -d /run/systemd/system ] || die "systemd is not running as init; MonoPbx runs as a systemd service"

  # The certificate contact is needed by `monopbx setup` on a first install (not with --no-tls). Ask before the long apt
  # steps so the question is not buried; a re-run of a finished install never needs it.
  if email_needed "$setup" ${args[@]+"${args[@]}"}; then
    local email; email="$(ask_email)"
    [ -n "$email" ] || die "--email is needed for the Let's Encrypt certificate (expiry notices): curl -fsSL $REPO_URL_DEFAULT/install.sh | sudo bash -s -- --email admin@example.com (or --no-tls for Caddy's internal CA)"
    args+=(--email "$email")
  fi

  local repo="${MONOPBX_REPO_URL:-$REPO_URL_DEFAULT}"
  repo="${repo%/}"
  case "$repo" in https://*) ;; *) die "MONOPBX_REPO_URL must be https://" ;; esac

  export DEBIAN_FRONTEND=noninteractive
  say "[1/3] Prerequisites and checks"
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg iproute2 >/dev/null
  preflight_network "$setup" ${args[@]+"${args[@]}"}

  say "[2/3] MonoPbx APT repository: $repo"
  # Global, not `local`: the EXIT trap runs after this function has returned (set -u would
  # otherwise fail with "tmp: unbound variable" and hide the real error).
  APT_TMP="$(mktemp -d)"
  trap 'rm -rf "${APT_TMP:-}"' EXIT
  local tmp="$APT_TMP"
  curl -fsSL --proto '=https' --tlsv1.2 --retry 3 "$repo/key.gpg" -o "$tmp/key.gpg" || die "cannot download $repo/key.gpg"
  local fprs; fprs="$(gpg --show-keys --with-colons "$tmp/key.gpg" 2>/dev/null | awk -F: '$1=="fpr" {print $10}')"
  grep -qx "$KEY_FPR" <<<"$fprs" || die "the key at $repo/key.gpg does not have the expected fingerprint $KEY_FPR; refusing to trust it"
  install -d -m 0755 /etc/apt/keyrings
  install -m 0644 "$tmp/key.gpg" "$KEYRING"
  printf '    signing key verified: %s\n' "$KEY_FPR"
  cat >"$SOURCES" <<EOF
Types: deb
URIs: $repo
Suites: stable
Components: main
Architectures: amd64
Signed-By: $KEYRING
EOF
  apt-get update -qq
  say "[3/3] Installing monopbx (with Ubuntu's docker.io and docker-compose-v2 unless Docker is already installed; a few minutes)"
  apt-get install -y -qq monopbx >/dev/null || apt-get install -y monopbx
  systemctl enable --now docker.service >/dev/null 2>&1 || true
  printf '    %s\n' "$(monopbx version | head -n1)"

  if [ "$setup" -eq 0 ]; then
    say "Installed. Set it up with: sudo monopbx setup --domain pbx.example.com --email admin@example.com"
    return 0
  fi
  say "Setting up MonoPbx: sudo monopbx setup ${args[*]+"${args[*]}"} (safe to run again if anything stops it)"
  monopbx setup "${args[@]+"${args[@]}"}"
}

# MONOPBX_INSTALL_SOURCE_ONLY=1 lets deploy/apt/test/install-test.sh load the functions.
[ -n "${MONOPBX_INSTALL_SOURCE_ONLY:-}" ] || monopbx_install "$@"
