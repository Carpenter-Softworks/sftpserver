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

# sshd must not pass the variable on to the processes that talk to clients, and
# sftp-user refuses to change the password of its user while it is set
password=${CARPENTER_SFTP_PASSWORD-}
unset CARPENTER_SFTP_PASSWORD

# The variables own their user: every start writes its password
if [ -n "$password" ]; then
    table=$(sftp-user list)
    case $table in
    *"$newline$user "*) verb=password ;;
    *) verb=add ;;
    esac
    # printf is a builtin, so the password is in no argument list
    printf '%s' "$password" | sftp-user "$verb" "$user" ||
        refuse "Could not set up CARPENTER_SFTP_USER '$user' with CARPENTER_SFTP_PASSWORD"
elif [ ! -f "$users" ]; then
    refuse "Set CARPENTER_SFTP_PASSWORD, or mount a users file at $users"
fi

sftp-user apply
table=$(sftp-user list)

# A mounted volume can hold files of other owners. This is the only time to
# change that: a user who is logged in could swap a folder for a link while root
# walks through it. -h changes a symlink itself and not its target. A failure is
# only reported, or a user could keep the server from starting, such as with a
# path that is too long.
gid=${CARPENTER_SFTP_GID:-1000}
# All of a home, since a shared folder can be mounted next to data. Once for each:
# its users have the same user ID.
printf '%s\n' "$table" | awk 'NR > 1 && !seen[$3]++ { print $3, $2 }' | while read -r home uid; do
    # The home itself stays root's. One walk per folder in it, to name the one
    # that failed.
    find "/home/$home" -mindepth 1 -maxdepth 1 | while IFS= read -r folder; do
        # The exit status misses a failure in all but the last batch of files.
        # The messages are only counted, because they hold names that users chose.
        failures=$(find "$folder" \( ! -user "$uid" -o ! -group "$gid" \) -exec chown -h "$uid:$gid" {} + 2>&1 | wc -l)
        [ "$failures" -eq 0 ] || echo "Some files in $folder could not be given to $uid:$gid" >&2
    done
done

# Generate missing host keys; mount a volume here to keep them across containers
mkdir -p /etc/ssh/keys
for type in rsa ecdsa ed25519; do
    key=/etc/ssh/keys/ssh_host_${type}_key
    [ -f "$key" ] || ssh-keygen -q -t "$type" -N '' -f "$key"
done

echo "Starting sshd for:$(printf '%s\n' "$table" | awk '$NF == "enabled" { printf " %s", $1 }')"
exec /usr/sbin/sshd -D -e
