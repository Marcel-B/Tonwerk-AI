#!/bin/sh
# Sends Gitea's log to Loki: on the Proxmox host that holds both containers, gives Gitea a password for the push gate
# (loki-push-user.sh in the monitoring container) and installs Grafana Alloy in Gitea's container with
# gitea/config.alloy. Running it again keeps the password and only refreshes the config (--new-password makes a new one).
#   GITEA_CT=118 MONITORING_CT=110 PUSH_URL=http://192.168.2.106:3101/loki/api/v1/push ./gitea-alloy.sh
# DROP_POLLER is the act_runner whose successful polls are left out (default 192.168.2.71, empty keeps them).
set -eu
cd "$(dirname "$0")"

GITEA_CT="${GITEA_CT:-118}"
MONITORING_CT="${MONITORING_CT:-110}"
PUSH_URL="${PUSH_URL:-http://192.168.2.106:3101/loki/api/v1/push}"
DROP_POLLER="${DROP_POLLER-192.168.2.71}"
new=0
[ "${1:-}" = "--new-password" ] && new=1

in_gitea() { pct exec "$GITEA_CT" -- "$@"; }

# Alloy from Grafana's apt repository (the package brings the user alloy and the systemd unit).
if ! in_gitea sh -c 'command -v alloy >/dev/null'; then
  in_gitea sh -c '
    set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -q
    apt-get install -y -q gpg curl ca-certificates
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/grafana.gpg
    echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" > /etc/apt/sources.list.d/grafana.list
    apt-get update -q
    apt-get install -y -q alloy'
fi
# The journal is readable for its group only.
in_gitea usermod -a -G systemd-journal alloy

# The password: only made when none is there yet, so a second run does not cut off the first.
if [ "$new" = 1 ] || ! in_gitea test -s /etc/alloy/loki-push.password; then
  password="$(pct exec "$MONITORING_CT" -- /opt/monitoring/loki-push-user.sh gitea | sed -n 's/^  password = "\(.*\)"$/\1/p')"
  [ -n "$password" ] || { echo "loki-push-user.sh gave no password" >&2; exit 1; }
  printf '%s' "$password" | in_gitea sh -c 'umask 027; cat > /etc/alloy/loki-push.password; chown root:alloy /etc/alloy/loki-push.password'
fi

poller="$(printf '%s' "$DROP_POLLER" | sed 's/\./\\\\./g')"
[ -n "$poller" ] || poller='none-left-out'
sed -e "s#PUSH_URL#$PUSH_URL#" -e "s#DROP_POLLER#$poller#" gitea/config.alloy | in_gitea sh -c 'cat > /etc/alloy/config.alloy'

in_gitea systemctl enable alloy >/dev/null 2>&1
in_gitea systemctl restart alloy
sleep 5
in_gitea systemctl is-active alloy
echo "Alloy runs in CT $GITEA_CT. In Grafana: {app=\"gitea\"}; its own state: pct exec $GITEA_CT -- journalctl -u alloy -n 30"
