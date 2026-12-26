#!/bin/bash
# Usage: test.sh IMAGE. Runs unbound with homeassistant's own config (tofu/files) against a
# second unbound standing in for the gateway: it must forward, cache, and keep answering from
# expired entries while the gateway is away (why Home Assistant has it).
source "$(dirname "$0")/../testlib.sh"
image=$1

cat > "$TMP/upstream.conf" <<'CONF'
server:
    interface: 0.0.0.0
    access-control: 0.0.0.0/0 allow
    do-daemonize: no
    chroot: ""
    use-syslog: no
    local-zone: "example." static
    local-data: "probe.example. 5 IN A 192.0.2.7"
CONF
chmod 0644 "$TMP/upstream.conf"
create "$image"; upstream=$CID
docker cp "$TMP/upstream.conf" "$upstream:/etc/unbound/unbound.conf"
docker start "$upstream" >/dev/null

sed "s/\${upstream}/$(ip_of "$upstream")/" \
  "$REPO/infra/tofu/files/homeassistant/unbound.conf.tftpl" > "$TMP/unbound.conf"
rendered "$TMP/unbound.conf"
create "$image"; c=$CID
docker cp "$TMP/unbound.conf" "$c:/etc/unbound/unbound.conf"
docker start "$c" >/dev/null

# One A query over UDP to 127.0.0.1; succeeds if the answer carries 192.0.2.7.
resolves() {
  docker exec "$1" perl -MIO::Socket::INET -e '
    my $s = IO::Socket::INET->new(PeerAddr => "127.0.0.1:53", Proto => "udp") or die;
    $s->send(pack("n6", 4242, 0x0100, 1, 0, 0, 0) . pack("(C/a)*", "probe", "example", "") . pack("n2", 1, 1));
    alarm 3;
    defined $s->recv(my $r, 512) or die;
    my ($id, $flags, undef, $answers) = unpack("n4", $r);
    exit !($id == 4242 && ($flags & 15) == 0 && $answers == 1 && substr($r, -4) eq pack("C4", 192, 0, 2, 7));'
}

wait_for "$upstream" 30 resolves "$upstream"
wait_for "$c" 30 resolves "$c"
pass "forwards to the upstream"

docker stop -t 2 "$upstream" >/dev/null
resolves "$c" || fail "no answer from the cache with the upstream down"
pass "answers from the cache with the upstream down"

# Past cache-min-ttl (30 s), so the entry has expired.
sleep 33
resolves "$c" || fail "no answer from an expired entry with the upstream down"
pass "serves expired answers with the upstream down"
running "$c" || fail "unbound stopped"
