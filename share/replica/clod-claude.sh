#!/bin/sh
# The claude.bin of an evaluation of the replica, as clod-claude.sh of the clod
# recipe of trog-provisioner is on the host: it runs claude with the Claude
# token of the agent, which only that account can read.
# App::Clod::Replica::evaluate puts the token there.
CLAUDE_CODE_OAUTH_TOKEN="$(cat /opt/replica/agents/clod-agent/.claude-token)" || exit 1
export CLAUDE_CODE_OAUTH_TOKEN
exec claude "$@"
