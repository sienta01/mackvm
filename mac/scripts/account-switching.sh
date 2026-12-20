#!/bin/bash
# Lets the laptop follow the Mac's screen across accounts, like a hardware KVM: log out,
# switch accounts, and log in to another account from the laptop.
#
#   sudo scripts/account-switching.sh install     # also after every MacKVM update
#   sudo scripts/account-switching.sh uninstall
#   scripts/account-switching.sh status
#
# Install MacKVM.app in /Applications first (scripts/build-app.sh --install). This adds:
#   - a copy of MacKVM that launchd runs, as root, at the login window only. It lives in a
#     folder that only root can change, because /Applications can be changed by any
#     administrator's programs without a password.
#   - MacKVM starting at login in every account.
#   - one access code and one set of network settings for all administrator accounts and the
#     login window, taken from the account that runs this.
set -euo pipefail

APP=/Applications/MacKVM.app
HELPER=/Library/PrivilegedHelperTools/MacKVM/MacKVM.app
SHARED_DIR="/Library/Application Support/MacKVM"
LOG_DIR=/Library/Logs/MacKVM
LOGIN_PLIST=/Library/LaunchAgents/dev.mackvm.loginwindow.plist
START_PLIST=/Library/LaunchAgents/dev.mackvm.autostart.plist

fail() { echo "Error: $*" >&2; exit 1; }
need_root() { [ "$(/usr/bin/id -u)" = 0 ] || fail "run this with sudo"; }
version_of() { /usr/bin/codesign -dvvv "$1" 2>&1 | /usr/bin/sed -n 's/^CDHash=//p'; }

# Everything this script ever deletes is spelled out in these two functions.
remove_helper() {
    /bin/rm -rf /Library/PrivilegedHelperTools/MacKVM/MacKVM.app
}
remove_settings_and_agents() {
    /bin/rm -f /Library/LaunchAgents/dev.mackvm.loginwindow.plist
    /bin/rm -f /Library/LaunchAgents/dev.mackvm.autostart.plist
    /bin/rm -f "/Library/Application Support/MacKVM/shared.json"
    /bin/rmdir "/Library/Application Support/MacKVM" 2>/dev/null || true
}

stop_login_window_copy() {
    # Only the copy in the helper folder; MacKVM in the accounts keeps running.
    /usr/bin/pkill -TERM -f '^/Library/PrivilegedHelperTools/MacKVM/MacKVM.app/Contents/MacOS/MacKVM' 2>/dev/null || true
}

install() {
    need_root
    local user="${SUDO_USER:-root}"
    [ "$user" != root ] || fail "run this with sudo from your own account, so its access code can be used"
    /usr/sbin/dseditgroup -o checkmember -m "$user" admin >/dev/null || fail "$user is not an administrator"
    [ -d "$APP" ] || fail "$APP not found; run scripts/build-app.sh --install first"
    /usr/bin/codesign --verify --strict "$APP" || fail "$APP has a broken signature"
    local help
    help="$(/usr/bin/sudo -u "$user" "$APP/Contents/MacOS/MacKVM" --help)"
    case "$help" in
        *--login-window*) ;;
        *) fail "the installed MacKVM is too old; run scripts/build-app.sh --install first" ;;
    esac
    if /usr/bin/codesign -dvv "$APP" 2>&1 | /usr/bin/grep '^Signature=adhoc' >/dev/null; then
        echo "Note: this build is ad-hoc signed, so macOS may ask for the permissions again after each update."
    fi

    echo "==> Copying MacKVM for the login window"
    /bin/mkdir -p /Library/PrivilegedHelperTools/MacKVM
    /usr/sbin/chown root:wheel /Library/PrivilegedHelperTools/MacKVM
    /bin/chmod 755 /Library/PrivilegedHelperTools/MacKVM
    remove_helper
    /usr/bin/ditto "$APP" "$HELPER"
    /usr/sbin/chown -R root:wheel "$HELPER"
    /bin/chmod -R go-w "$HELPER"
    /usr/bin/codesign --verify --strict "$HELPER" || fail "the copy has a broken signature"

    echo "==> Sharing $user's access code and network settings with the other accounts"
    /bin/mkdir -p "$SHARED_DIR" "$LOG_DIR"
    /usr/sbin/chown root:admin "$SHARED_DIR" "$LOG_DIR"
    /bin/chmod 770 "$SHARED_DIR"
    /bin/chmod 750 "$LOG_DIR"
    /usr/bin/sudo -u "$user" "$APP/Contents/MacOS/MacKVM" --share-settings || fail "could not save the shared settings"

    echo "==> Installing the launch agents"
    /bin/cat > "$LOGIN_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>dev.mackvm.loginwindow</string>
    <key>ProgramArguments</key>
    <array>
        <string>$HELPER/Contents/MacOS/MacKVM</string>
        <string>--login-window</string>
    </array>
    <key>LimitLoadToSessionType</key>
    <string>LoginWindow</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
PLIST
    /bin/cat > "$START_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>dev.mackvm.autostart</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/open</string>
        <string>-g</string>
        <string>$APP</string>
    </array>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
PLIST
    /usr/sbin/chown root:wheel "$LOGIN_PLIST" "$START_PLIST"
    /bin/chmod 644 "$LOGIN_PLIST" "$START_PLIST"
    /usr/bin/plutil -lint -s "$LOGIN_PLIST" "$START_PLIST"
    stop_login_window_copy   # launchd starts the new version if a login window is open

    echo
    echo "Done. Restart the Mac once, so that every account runs this version of MacKVM."
}

uninstall() {
    need_root
    remove_settings_and_agents
    stop_login_window_copy
    remove_helper
    /bin/rmdir /Library/PrivilegedHelperTools/MacKVM 2>/dev/null || true
    echo "Removed. Each account uses its own access code and settings again."
    echo "The log stays in $LOG_DIR. Restart the Mac to finish."
}

status() {
    if [ ! -f "$LOGIN_PLIST" ]; then
        echo "Account switching is not installed."
        return
    fi
    echo "Account switching is installed."
    if [ "$(version_of "$APP")" = "$(version_of "$HELPER")" ]; then
        echo "The login window runs the same version as $APP."
    else
        echo "The login window runs a DIFFERENT version than $APP. Run: sudo scripts/account-switching.sh install"
    fi
    if [ -r "$SHARED_DIR/shared.json" ]; then
        echo "Shared settings: readable"
    else
        echo "Shared settings: not readable by this account"
    fi
    echo "Running copies:"
    /bin/ps -axo user,pid,lstart,args | /usr/bin/grep '[M]acKVM.app/Contents/MacOS/MacKVM' || echo "  none"
    if [ -r "$LOG_DIR/login-window.log" ]; then
        echo "Last lines of the login-window log:"
        /usr/bin/tail -5 "$LOG_DIR/login-window.log"
    fi
}

case "${1:-}" in
    install) install ;;
    uninstall) uninstall ;;
    status) status ;;
    *) /usr/bin/sed -n '2,7p' "$0" | /usr/bin/sed 's/^# \{0,1\}//'; exit 2 ;;
esac
