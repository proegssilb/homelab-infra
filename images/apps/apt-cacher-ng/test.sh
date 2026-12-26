#!/bin/bash
# Usage: test.sh IMAGE. Runs apt-cacher-ng with aptcache01's own config (tofu/files) and the
# Quadlet's restrictions, with a stand-in repository: it must fetch and cache packages, and
# enforce the allowlist for plain HTTP and for tunnels.
source "$(dirname "$0")/../testlib.sh"
image=$1

# The stand-in repository: any path on :80 is the same "package"; :443 greets, for the tunnel.
create --user 0:0 --entrypoint perl "$image" -MIO::Socket::INET -e '
  $SIG{CHLD} = "IGNORE";
  if (!fork) {
    my $l = IO::Socket::INET->new(LocalPort => 443, Listen => 5, ReuseAddr => 1) or die;
    while (my $s = $l->accept) { print $s "tunnel works\n"; close $s }
  }
  my $l = IO::Socket::INET->new(LocalPort => 80, Listen => 5, ReuseAddr => 1) or die;
  while (my $s = $l->accept) {
    next if fork;
    my $body = "package contents";
    while (my $request = <$s>) {
      while (my $h = <$s>) { last if $h =~ /^\r?\n$/ }
      print $s "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n",
        "Last-Modified: Mon, 02 Nov 2026 10:00:00 GMT\r\nContent-Length: ", length($body), "\r\n\r\n",
        $request =~ /^HEAD/ ? "" : $body;
      $s->flush;
    }
    exit;
  }'
repo=$CID
docker start "$repo" >/dev/null
repo_ip=$(ip_of "$repo")

# One remap and one tunnel host, both the stand-in; the rest of the config is the VM's.
sed -E \
  -e '/^%\{ (for .*|endfor) ~\}$/d' \
  -e "s#^Remap-\\$\{r\.name\}: .*#Remap-standin: repo.test/debian ; http://$repo_ip/debian#" \
  -e "s#^PassThroughPattern: .*#PassThroughPattern: ^(${repo_ip//./\\\\.}):443\$#" \
  "$REPO/infra/tofu/files/aptcache/homelab.conf.tftpl" > "$TMP/homelab.conf"
rendered "$TMP/homelab.conf"
create --cap-drop ALL --security-opt no-new-privileges "$image"; c=$CID
docker cp "$TMP/homelab.conf" "$c:/etc/apt-cacher-ng/homelab.conf"
docker start "$c" >/dev/null

# request <request line>: the proxy's whole response.
request() {
  docker exec "$c" timeout 30 bash -c '
    exec 3<>/dev/tcp/127.0.0.1/3142
    printf "%s\r\nHost: repo.test\r\nConnection: close\r\n\r\n" "$1" >&3
    cat <&3' _ "$1" | tr -d '\r'
}
status() { request "$1" | sed -nE '1s#^HTTP/1\.[01] ([0-9]{3}).*#\1#p'; }
report_ok() { [ "$(status 'GET /acng-report.html HTTP/1.1')" = 200 ]; }

wait_for "$c" 30 report_ok
pass "the report page answers"

wait_for "$repo" 30 docker exec "$repo" bash -c 'exec 3<>/dev/tcp/127.0.0.1/80'
package='GET http://repo.test/debian/pool/main/s/standin/standin_1.0_all.deb HTTP/1.1'
request "$package" > "$TMP/first"
grep -q 'package contents' "$TMP/first" || fail "no package from an allowed repository: $(cat "$TMP/first")"
pass "fetches from an allowed repository"

s=$(status 'GET http://elsewhere.test/debian/pool/main/s/standin/standin_1.0_all.deb HTTP/1.1')
[ "$s" = 403 ] || fail "an unlisted repository gets '$s', not 403"
# Debian comes from the image's stock config. Without internet this is a gateway error, which
# is fine here; 403 would mean the image no longer knows the Debian mirrors.
s=$(status 'GET http://deb.debian.org/debian/dists/trixie/InRelease HTTP/1.1')
[ -n "$s" ] && [ "$s" != 403 ] || fail "deb.debian.org gets '$s'"
pass "allows Debian and refuses an unlisted repository"

request "CONNECT $repo_ip:443 HTTP/1.1" > "$TMP/tunnel"
grep -q 'tunnel works' "$TMP/tunnel" || fail "no tunnel to an allowed host: $(cat "$TMP/tunnel")"
s=$(status 'CONNECT elsewhere.test:443 HTTP/1.1')
[ "$s" = 403 ] || fail "a tunnel to an unlisted host gets '$s', not 403"
pass "tunnels only to allowed hosts"

docker stop -t 2 "$repo" >/dev/null
request "$package" > "$TMP/second"
grep -q 'package contents' "$TMP/second" || fail "no package from the cache with the repository down: $(cat "$TMP/second")"
pass "serves a fetched package from the cache"
running "$c" || fail "apt-cacher-ng stopped"
