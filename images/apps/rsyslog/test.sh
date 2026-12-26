#!/bin/bash
# Usage: test.sh IMAGE. Runs the netconsole relay with obs02's own config (tofu/files) and
# the Quadlet's restrictions, with a TCP listener standing in for Alloy: a raw UDP line must
# arrive as one octet-counted RFC 5424 message. A broken config must stop the container.
source "$(dirname "$0")/../testlib.sh"
image=$1

restrictions=(--user 1515:1515 --cap-drop ALL --security-opt no-new-privileges)

create "${restrictions[@]}" "$image"; c=$CID
docker cp "$REPO/infra/tofu/files/loki/rsyslog-relay.conf" "$c:/etc/rsyslog-relay.conf"
docker start "$c" >/dev/null

# Listening before the first line is sent: rsyslog waits 30 s before it retries a failed
# connection.
docker exec -d "$c" perl -MIO::Socket::INET -e '
  my $l = IO::Socket::INET->new(LocalAddr => "127.0.0.1:1514", Listen => 5, ReuseAddr => 1) or die;
  open(my $out, ">", "/tmp/received") or die;
  while (my $s = $l->accept) { while (sysread($s, my $b, 4096)) { syswrite($out, $b) } }'
wait_for "$c" 30 docker exec "$c" test -e /tmp/received
# The relay's UDP port (1515 = 05EB) is bound.
wait_for "$c" 30 docker exec "$c" grep -qi ':05EB ' /proc/net/udp

docker exec "$c" bash -c 'echo "usb 1-1: new high-speed device" > /dev/udp/127.0.0.1/1515'
wait_for "$c" 30 docker exec "$c" test -s /tmp/received
sleep 1
docker exec "$c" cat /tmp/received > "$TMP/received"
perl -0777 -ne '
  /^(\d+) (.*)$/s or exit 1;
  exit !(length($2) == $1 && $2 =~ /^<4>1 \d{4}-\d\d-\d\dT[\d:.]+(Z|[+-]\d\d:\d\d) \S+ netconsole - - - usb 1-1: new high-speed device$/);
' "$TMP/received" || fail "unexpected message: $(cat "$TMP/received")"
pass "relays a raw line as RFC 5424"
running "$c" || fail "rsyslog stopped"

echo 'action(type="no-such-module")' > "$TMP/broken.conf"; chmod 0644 "$TMP/broken.conf"
create "${restrictions[@]}" "$image"; broken=$CID
docker cp "$TMP/broken.conf" "$broken:/etc/rsyslog-relay.conf"
docker start "$broken" >/dev/null
for _ in $(seq 20); do running "$broken" || break; sleep 1; done
running "$broken" && fail "a broken config still starts"
[ "$(docker inspect -f '{{.State.ExitCode}}' "$broken")" -ne 0 ] || fail "a broken config exits 0"
pass "refuses a broken config"
