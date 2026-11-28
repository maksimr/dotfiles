#!/usr/bin/env bash
# Usage: login_cliproxyapi.sh user@host --claude-login (or another CLIProxyAPI login flag)
set -eo pipefail
if [[ $# -lt 2 || $1 != ?*@?* || $1 == -* ]]; then
  echo "Usage: ${0##*/} user@host <cli-proxy-api arguments...>" >&2
  exit 2
fi
target=$1
shift

# Claude and Codex use fixed browser redirect URLs even if the remote listener changes.
provider= override=0 previous=
for arg in "$@"; do
  if [[ $previous == -oauth-callback-port || $previous == --oauth-callback-port ]]; then
    override=$arg
  else
    flag=${arg#-}; flag=${flag#-}
    case $flag in
      claude-login|codex-login|antigravity-login|devin-login) provider=$flag ;;
      oauth-callback-port=*) override=${arg#*=} ;;
    esac
  fi
  previous=$arg
done
if [[ ! $override =~ ^(0|[1-9][0-9]{0,4})$ ]] || (( override > 65535 )); then
  echo 'Invalid OAuth callback port (expected 0 through 65535).' >&2
  exit 2
fi
if [[ $override == 0 ]]; then override=; fi
ssh_args=(-t -o ExitOnForwardFailure=yes)
case $provider in
  claude-login) local_port=54545 ;;
  codex-login) local_port=1455 ;;
  antigravity-login) local_port=${override:-51121} ;;
  devin-login)
    # Devin otherwise chooses an ephemeral port after SSH has already connected.
    if [[ -z $override ]]; then override=54545; set -- "$@" --oauth-callback-port=54545; fi
    local_port=$override ;;
  *) local_port= ;;
esac
if [[ -n $local_port ]]; then
  ssh_args+=(-L "127.0.0.1:$local_port:127.0.0.1:${override:-$local_port}")
fi

remote='admin=; if [ "$(id -u)" != 0 ]; then admin=sudo; fi
exec $admin nsenter -t "$(systemctl show -p MainPID --value cliproxyapi.service)" --mount --wd -- \
  runuser -u cliproxyapi -- /usr/local/bin/cli-proxy-api \
  -config /run/credentials/cliproxyapi.service/config.yaml --no-browser'
# SSH passes a command string to the remote shell, not an argv array.
quote="'" escaped_quote="'\"'\"'"
for arg in "$@"; do remote+=" '${arg//$quote/$escaped_quote}'"; done
exec ssh "${ssh_args[@]}" -- "$target" "$remote"
