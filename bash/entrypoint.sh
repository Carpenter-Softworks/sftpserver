#!/bin/sh
# Applies the users from the environment and the users file, then starts sshd.
set -e

user=${CARPENTER_SFTP_USER:-carpenter}
users=/etc/sftpserver/users
newline='
'

refuse() {
    echo "$*" >&2
    exit 1
}

# The variables own their user: every start writes its password
if [ -n "${CARPENTER_SFTP_PASSWORD-}" ]; then
    table=$(sftp-user list)
    case $table in
    *"$newline$user "*) verb=password ;;
    *) verb=add ;;
    esac
    # printf is a builtin, so the password is in no argument list. sftp-user must
    # not see the variable: it refuses to change the password of its user.
    printf '%s' "$CARPENTER_SFTP_PASSWORD" | env -u CARPENTER_SFTP_PASSWORD sftp-user "$verb" "$user" ||
        refuse "Could not set up CARPENTER_SFTP_USER '$user' with CARPENTER_SFTP_UID ${CARPENTER_SFTP_UID:-1000}"
elif [ ! -f "$users" ]; then
    refuse "Set CARPENTER_SFTP_PASSWORD, or mount a users file at $users"
fi

sftp-user apply

# Generate missing host keys; mount a volume here to keep them across containers
mkdir -p /etc/ssh/keys
for type in rsa ecdsa ed25519; do
    key=/etc/ssh/keys/ssh_host_${type}_key
    [ -f "$key" ] || ssh-keygen -q -t "$type" -N '' -f "$key"
done

table=$(sftp-user list)
echo "Starting sshd for:$(printf '%s\n' "$table" | awk 'NR > 1 { printf " %s", $1 }')"
exec /usr/sbin/sshd -D -e
