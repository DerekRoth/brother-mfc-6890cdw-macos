#!/bin/sh
# Removes the MFC-6890CDW driver: printer, scanner, background service and files.
if [ "$(id -u)" != 0 ]; then echo "Removing the MFC-6890CDW driver. Enter your Mac password if asked."; exec sudo "$0"; fi
for q in $(lpstat -e 2>/dev/null); do
	lpstat -v "$q" 2>/dev/null | grep -Eq 'ipp://localhost:8289/|dnssd://Brother%20MFC-6890CDW\._ipp\._tcp' && lpadmin -x "$q" && echo "Removed printer $q"
done
launchctl bootout system/local.mfc6890.driver 2>/dev/null
rm -f /Library/LaunchDaemons/local.mfc6890.driver.plist
rm -rf /Library/Printers/MFC6890
pkgutil --forget local.mfc6890.driver >/dev/null 2>&1
echo "Done."
