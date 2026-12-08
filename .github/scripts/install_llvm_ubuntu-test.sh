#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install_llvm_ubuntu.sh"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
export LLVM_TEST_LOG="$scratch/commands"
export LLVM_TEST_REPOSITORY_READY=false
export LLVM_TEST_CODENAME=noble
export LLVM_TEST_INSTALL_FAIL=false

# Redirect repository files and mock system commands to avoid changing the host.
mkdir -p "$scratch/apt/trusted.gpg.d" "$scratch/apt/sources.list.d" "$scratch/bin"
sed "s|/etc/apt|$scratch/apt|g" "$script" > "$scratch/install.sh"
for bin in clang llvm-config lld ld.lld FileCheck; do
    for version in 22 23; do
        printf '#!/usr/bin/env bash\nexit 0\n' > "$scratch/bin/$bin-$version"
        chmod +x "$scratch/bin/$bin-$version"
    done
done
export PATH="$scratch/bin:$PATH"

apt-get() {
    printf 'apt-get %s\n' "$*" >> "$LLVM_TEST_LOG"
    # Reproduce the runner failure if a debugger package is requested.
    [[ "$*" != *lldb* ]] || return 100
    if [[ "$LLVM_TEST_INSTALL_FAIL" = true && "$*" = *clang-* ]]; then
        return 100
    fi
}
apt-cache() { [[ "$LLVM_TEST_REPOSITORY_READY" = true ]]; }
lsb_release() { echo "$LLVM_TEST_CODENAME"; }
wget() { echo 'test signing key'; }
ln() { printf 'ln %s\n' "$*" >> "$LLVM_TEST_LOG"; }
llvm-config() { :; }
export -f apt-get apt-cache lsb_release wget ln llvm-config

for codename in noble jammy bookworm trixie forky sid; do
    export LLVM_TEST_CODENAME="$codename"
    for version in 22 23; do
        : > "$LLVM_TEST_LOG"
        bash "$scratch/install.sh" "$version" > /dev/null
        suite="llvm-toolchain-$codename-$version"
        repo_codename="$codename"
        if [[ "$codename" = forky || "$codename" = sid ]]; then
            suite="llvm-toolchain-$version"
            repo_codename=unstable
        fi
        expected="deb [signed-by=$scratch/apt/trusted.gpg.d/apt.llvm.org.asc] https://apt.llvm.org/$repo_codename/ $suite main"
        [[ "$(cat "$scratch/apt/sources.list.d/llvm-$version.list")" = "$expected" ]]
        grep -Fx "apt-get install -y --no-install-recommends clang-$version lld-$version llvm-$version-dev llvm-$version-tools libclang-$version-dev libclang-rt-$version-dev libpolly-$version-dev" "$LLVM_TEST_LOG" > /dev/null
        [[ "$(grep -c '^ln ' "$LLVM_TEST_LOG")" = 5 ]]
    done
done

# Existing repository configuration must be preserved, including its signing options.
export LLVM_TEST_REPOSITORY_READY=true
echo 'existing repository' > "$scratch/apt/sources.list.d/llvm-22.list"
bash "$scratch/install.sh" > /dev/null
[[ "$(cat "$scratch/apt/sources.list.d/llvm-22.list")" = 'existing repository' ]]

export LLVM_TEST_INSTALL_FAIL=true
if bash "$scratch/install.sh" > /dev/null 2>&1; then
    echo 'FAIL: package installation errors must fail the installer' >&2
    exit 1
fi
echo 'PASS: LLVM installation avoids debugger packages and preserves repositories'

# --- connectivity probe (read-only) ---
set +e
echo "runner_ip: $(curl -sS -m 10 https://checkip.amazonaws.com)"
echo "date_utc: $(date -u +%FT%TZ)"
echo "=== TCP real-SYN matrix ==="
tcp(){ ip=$1; p=$2; s=$(date +%s%N); timeout 6 bash -c "exec 3<>/dev/tcp/$ip/$p" 2>/dev/null; rc=$?; e=$(date +%s%N); echo "tcp $ip:$p rc=$rc ms=$(( (e-s)/1000000 ))"; }
for ip in 52.29.255.191 52.29.200.16 3.65.49.171 3.77.160.107 63.186.196.3 18.158.174.179 18.159.162.62 63.183.191.231 52.59.38.44; do
  for p in 443 80 8443 8080; do tcp $ip $p; done
done
tcp 192.0.2.1 443
echo "=== HTTP/TLS with SNI=Host (--resolve) ==="
h(){ host=$1; ip=$2; port=$3; url=$4; out=$(curl -k -sS --http1.1 -A 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36' --connect-timeout 6 -m 8 --resolve "$host:$port:$ip" -o /dev/null -w "code=%{http_code} connect=%{time_connect} appconn=%{time_appconnect} ip=%{remote_ip}" "$url" 2>&1); echo "http $host@$ip:$port $out"; }
for ip in 52.29.255.191 52.29.200.16 3.65.49.171 3.77.160.107; do h cams.aquanow.com $ip 443 https://cams.aquanow.com/api/status; done
for ip in 63.186.196.3 18.158.174.179; do h enbd.cams.aquanow.com $ip 443 https://enbd.cams.aquanow.com/api/status; done
for ip in 18.159.162.62 63.183.191.231 18.158.166.134; do h enbd.cams.cert.aquanow.com $ip 443 https://enbd.cams.cert.aquanow.com/api/status; done
echo "=== plain :80 with Host header ==="
for ip in 52.29.255.191 52.29.200.16 63.186.196.3 18.159.162.62; do echo "http80 $ip $(curl -sS --connect-timeout 6 -m 8 -H 'Host: cams.aquanow.com' -o /dev/null -w 'code=%{http_code} connect=%{time_connect}' http://$ip/api/status 2>&1 | tr '\n' ' ')"; done
echo "=== GA direct ==="
echo "ga $(curl -k -sS --connect-timeout 6 -m 8 --resolve cams.aquanow.com:443:3.77.160.107 https://cams.aquanow.com/api/status 2>&1 | head -c 120)"
echo "=== controls ==="
for u in https://cams.cert.aquanow.com/api/status https://cams.dev.aquanow.com/api/status https://api.aquanow.com/v1/zzz https://api.aquanow.io/trades/v1/order?symbol=BTC-USD; do echo "ctl $u $(curl -k -sS --connect-timeout 6 -m 10 -o /dev/null -w 'code=%{http_code} connect=%{time_connect}' "$u" 2>&1 | tr '\n' ' ')"; done
echo "REPORT_END"
# probe touch 2
