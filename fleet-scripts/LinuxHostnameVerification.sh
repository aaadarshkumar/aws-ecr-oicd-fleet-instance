#!/bin/bash
# List Hostname and OS of the Linux Devices

HOST=$(hostname)
OS=$(uname -s)

echo "Fleet test script ran successfully"
echo "Hostname : $HOST"
echo "OS       : $OS"
echo "User     : $(whoami)"
echo "Time     : $(date '+%Y-%m-%d %H:%M:%S %Z')"

exit 0
