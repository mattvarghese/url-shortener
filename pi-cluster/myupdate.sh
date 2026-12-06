#!/usr/bin/env bash
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "Error: myupdate.sh must be run as root (e.g., sudo /usr/local/bin/myupdate.sh)" >&2
    exit 1
fi

export DEBIAN_FRONTEND=noninteractive
APT_LOCK_OPTS=(-o DPkg::Lock::Timeout=120)
APT_CONF_OPTS=(-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

echo ""
date
echo "apt-get update && apt-get upgrade -y"
echo ""
apt-get "${APT_LOCK_OPTS[@]}" update
apt-get "${APT_LOCK_OPTS[@]}" "${APT_CONF_OPTS[@]}" upgrade -y

echo ""
date
echo "apt-get clean && apt-get autoclean -y && apt-get autoremove --purge -y"
echo ""
apt-get clean
apt-get autoclean -y
apt-get "${APT_LOCK_OPTS[@]}" autoremove --purge -y

echo ""
date
echo "all done!"
