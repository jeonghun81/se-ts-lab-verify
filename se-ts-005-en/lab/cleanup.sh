#!/usr/bin/env bash
# SE-TS-005 lab cleanup: removes only the files, services, addresses and rules lab.sh created (packages stay).
# To get the VM fully back to its earlier state, restore the VM snapshot after the cleanup.
#   sudo bash cleanup.sh        # shows what will be removed and asks first
#   sudo bash cleanup.sh -y     # goes ahead without asking
exec bash "$(dirname "$(readlink -f "$0")")/lab.sh" cleanup "${1:-}"
