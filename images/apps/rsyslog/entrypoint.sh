#!/bin/sh
# Check the whole config first: a broken one fails the container (and its restart loop
# shows why) instead of starting an rsyslog that silently drops lines.
set -e
conf=/etc/rsyslog-relay.conf
rsyslogd -N1 -f "$conf"
# -n foreground, -iNONE no pidfile (nothing else manages this process).
exec rsyslogd -n -iNONE -f "$conf"
