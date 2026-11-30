#!/bin/bash
# greenboot required check on mcpgw: after an update, agentgateway must answer HTTP on the MCP
# and UI ports (any status: both want a login). Up to 10 min. Self-contained on purpose: a pushed
# check must not depend on a helper an older deployment doesn't have.
deadline=$((SECONDS + 600))
while [ $SECONDS -lt $deadline ]; do
  mcp=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/mcp)
  ui=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:4001/)
  [ "$mcp" != 000 ] && [ "$ui" != 000 ] && exit 0
  sleep 5
done
echo "agentgateway not answering on 3000/4001 within 10 min" >&2
exit 1
