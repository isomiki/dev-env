#!/bin/sh
# Restricted `herdr-bridge` account: the ai-zone VM logs in as this user only to hold
# a reverse unix-socket forward (ssh -N -R /home/herdr-bridge/herdr.sock:<local herdr.sock>),
# which is how voiceline in this container reaches the VM's herdr. No shell, no command,
# no TCP forwarding, no agent forwarding. Installed at /usr/local/sbin/herdr-bridge.
#
#   herdr-bridge install    image build: create the user + sshd config
#   herdr-bridge sync-key   every boot (entrypoint.sh): publish the key from the /root volume
set -eu

USER_NAME=herdr-bridge
# Source of truth: on the /root volume, so the key survives redeploys.
VOLUME_KEYS=/root/.config/herdr-bridge/authorized_keys
# What sshd actually reads. sshd drops to the *target* user before opening
# AuthorizedKeysFile, and /root is mode 700, so a path under /root is unreadable for
# herdr-bridge (and StrictModes would reject it anyway). A root-owned copy outside
# /root avoids both.
KEYS_DIR=/etc/ssh/authorized_keys.d

case "${1:-}" in
install)
    useradd --system --create-home --home-dir "/home/$USER_NAME" \
        --shell /usr/sbin/nologin "$USER_NAME"
    # "*" = no usable password. useradd's default "!" is a *locked* account, which
    # sshd with UsePAM yes treats as login-refused even for pubkey.
    usermod -p '*' "$USER_NAME"
    install -d -m 0755 -o root -g root "$KEYS_DIR"
    # StreamLocalBindUnlink is global-only (not valid inside Match). It makes sshd
    # unlink a stale herdr.sock left by a dropped VM connection, so the reconnect can
    # bind; without it every reconnect fails with "remote port forwarding failed".
    # The only other unix-socket forwards here would be root's own, where it is harmless.
    sed -i '/^[#[:space:]]*StreamLocalBindUnlink/d' /etc/ssh/sshd_config
    # AllowTcpForwarding no would also kill the unix-socket forward: sshd shares one
    # per-direction admin gate between TCP and streamlocal (verified: `-R /path` is
    # "denied" under `no`). So allow the remote direction and make it unusable for TCP
    # with PermitListen none; local (-L, direct-tcpip/streamlocal) stays denied.
    # Match must be last: it scopes everything after it.
    cat >> /etc/ssh/sshd_config <<CONF

StreamLocalBindUnlink yes

Match User $USER_NAME
    AuthorizedKeysFile $KEYS_DIR/%u
    AllowStreamLocalForwarding remote
    AllowTcpForwarding remote
    PermitListen none
    PermitTTY no
    X11Forwarding no
    AllowAgentForwarding no
    PermitTunnel no
    ForceCommand /usr/sbin/nologin
CONF
    ;;
sync-key)
    # Non-blank-line check, not [ -s ]: a whitespace-only file must count as no key.
    if [ -f "$VOLUME_KEYS" ] && grep -q '[^[:space:]]' "$VOLUME_KEYS"; then
        install -m 0644 -o root -g root "$VOLUME_KEYS" "$KEYS_DIR/$USER_NAME"
        echo "herdr-bridge: key(s) published from $VOLUME_KEYS"
    else
        # No key on the volume = bridge disabled. Also revokes a removed key.
        rm -f "$KEYS_DIR/$USER_NAME"
        # Removing the key only stops new logins; an established -N -R session would
        # keep forwarding. Evict it: SIGTERM every process owned by the bridge uid
        # (sshd's per-session child, so sshd unlinks the socket on exit). No procps in
        # the image, so scan /proc.
        uid=$(id -u "$USER_NAME")
        for st in /proc/[0-9]*/status; do
            [ -r "$st" ] || continue
            if [ "$(awk '/^Uid:/ {print $2}' "$st" 2>/dev/null)" = "$uid" ]; then
                pid=${st#/proc/}; pid=${pid%/status}
                kill -TERM "$pid" 2>/dev/null || true
            fi
        done
        echo "herdr-bridge: no key in $VOLUME_KEYS; bridge login disabled, live sessions dropped"
    fi
    ;;
*)
    echo "usage: herdr-bridge install|sync-key" >&2
    exit 2
    ;;
esac
