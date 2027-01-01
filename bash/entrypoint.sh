#!/bin/sh
# Creates the SFTP user from the environment, then starts sshd.
set -e

: "${CARPENTER_SFTP_PASSWORD:?must be set and not empty}"
user=${CARPENTER_SFTP_USER:-carpenter}
uid=${CARPENTER_SFTP_UID:-1000}
gid=${CARPENTER_SFTP_GID:-1000}
home=/home/$user

refuse() {
    echo "$*" >&2
    exit 1
}

[ "$uid" -gt 0 ] || refuse "CARPENTER_SFTP_UID must be a number above 0, not '$uid'"

# After a restart the user exists already. Any other existing user belongs to
# the image, such as root or sshd, and none of those has this home.
entry=$(getent passwd "$user" | cut -d: -f3,6)
if [ -z "$entry" ]; then
    ! getent passwd "$uid" >/dev/null || refuse "CARPENTER_SFTP_UID $uid belongs to a user of the image"
    # The image may have a group with this GID already
    getent group "$gid" >/dev/null || addgroup -g "$gid" sftp
    adduser -D -H -h "$home" -s /sbin/nologin -u "$uid" -G "$(getent group "$gid" | cut -d: -f1)" "$user"
    # sshd_config admits this group only
    addgroup "$user" sftpusers
elif [ "$entry" != "$uid:$home" ]; then
    refuse "CARPENTER_SFTP_USER '$user' is a user of the image; choose another name"
fi

printf '%s:%s\n' "$user" "$CARPENTER_SFTP_PASSWORD" | chpasswd

# sshd requires that the chroot belongs to root, so users write to data/ only
mkdir -p "$home/data"
chown root:root "$home"
chmod 755 "$home" "$home/data"

# A mounted volume can hold files of other owners. -h changes a symlink itself
# and not its target, which could be any file of the container.
find "$home/data" \( ! -user "$uid" -o ! -group "$gid" \) -exec chown -h "$uid:$gid" {} +

# Generate missing host keys; mount a volume here to keep them across containers
mkdir -p /etc/ssh/keys
for type in rsa ecdsa ed25519; do
    key=/etc/ssh/keys/ssh_host_${type}_key
    [ -f "$key" ] || ssh-keygen -q -t "$type" -N '' -f "$key"
done

echo "Starting sshd for user $user ($uid:$gid)"
exec /usr/sbin/sshd -D -e
