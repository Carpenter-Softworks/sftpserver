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

# An empty value is not test: MODE=$FORGOTTEN would start a server without limits
mode=${CARPENTER_SFTP_MODE-test}
case $mode in
test)
    config=/etc/ssh/sshd_config
    notice='Test mode: failed logins are not rate-limited. CARPENTER_SFTP_MODE=production limits them.'
    ;;
production)
    config=/etc/ssh/sshd_config.production
    notice='Production mode: too many failed logins block an address for a while.'
    ;;
*) refuse "CARPENTER_SFTP_MODE must be test or production, not '$mode'" ;;
esac

# sshd must not pass the variable on to the processes that talk to clients, and
# sftp-user refuses to change the password of its user while it is set
password=${CARPENTER_SFTP_PASSWORD-}
unset CARPENTER_SFTP_PASSWORD

# Whether PATH is a mount point that lasts. A parent does not count: a volume at
# /etc/ssh would keep the sshd configuration of an old image. Nor does a tmpfs,
# unless it is read-only, as Kubernetes mounts its secrets.
has_volume() {
    awk -v path="$1" '$2 == path && !($3 == "tmpfs" && $4 ~ /^rw/) { found = 1 } END { exit !found }' /proc/mounts
}

# All of this before anything is written
if [ "$mode" = production ]; then
    way_out='is refused in production mode. Add users with: docker exec -it CONTAINER sftp-user add NAME'
    [ -z "$password" ] || refuse "CARPENTER_SFTP_PASSWORD $way_out"
    [ -z "${CARPENTER_SFTP_USER-}" ] || refuse "CARPENTER_SFTP_USER $way_out"
    missing=
    has_volume /home || missing=' /home'
    has_volume /etc/sftpserver || has_volume "$users" || missing="$missing /etc/sftpserver"
    has_volume /etc/ssh/keys || missing="$missing /etc/ssh/keys"
    [ -z "$missing" ] || refuse "Production mode needs volumes, or this is lost with the container:$missing"
    # Only these two levels are root's: a user can put a link deeper down, and the
    # next volume lands where it leads. The message leaves out the names there,
    # because users choose them.
    nested=$(awk 'split($2, dir, "/") > 4 && dir[2] == "home" && !seen[dir[3], dir[4]]++ {
        printf " /home/%s/%s", dir[3], dir[4]
    }' /proc/mounts)
    [ -z "$nested" ] || refuse "Production mode refuses volumes below data or a shared folder, where users can redirect them with a link. Mount them next to data. Found below:$nested"
fi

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
# In production mode, users are added to the running server
elif [ "$mode" = test ] && [ ! -f "$users" ]; then
    refuse "Set CARPENTER_SFTP_PASSWORD, or mount a users file at $users"
fi

sftp-user apply
table=$(sftp-user list)

# A mounted volume can hold files of other owners. This is the only time to walk
# through all of it: a user who is logged in could swap a folder for a link while
# root is there. -h changes a symlink itself and not its target. A failure is
# only reported, or a user could keep the server from starting, such as with a
# path that is too long.
gid=${CARPENTER_SFTP_GID:-1000}
# The home itself stays root's. Once for each: its users have the same user ID.
printf '%s\n' "$table" | awk 'NR > 1 && !seen[$3]++ { print $3, $2 }' | while read -r home uid; do
    home=/home/$home
    # Next to data only what is root's, such as a new volume: tests mount folders
    # of the host there, whose files keep their owner.
    # The exit status misses a failure in all but the last batch of files. The
    # messages are only counted, because they hold names that users chose.
    failures=$({
        find "$home/data" \( ! -user "$uid" -o ! -group "$gid" \) -exec chown -h "$uid:$gid" {} +
        find "$home" -mindepth 1 -path "$home/data" -prune -o -user 0 -exec chown -h "$uid:$gid" {} +
    } 2>&1 | wc -l)
    [ "$failures" -eq 0 ] || echo "Some files in $home could not be given to $uid:$gid" >&2
done

# Generate missing host keys; mount a volume here to keep them across containers
mkdir -p /etc/ssh/keys
for type in rsa ecdsa ed25519; do
    key=/etc/ssh/keys/ssh_host_${type}_key
    [ -f "$key" ] || ssh-keygen -q -t "$type" -N '' -f "$key"
done

echo "$notice"
names=$(printf '%s\n' "$table" | awk '$NF == "enabled" { printf " %s", $1 }')
if [ -n "$names" ]; then
    echo "Starting sshd for:$names"
else
    echo "Starting sshd, but no user is enabled. Add one with: docker exec -it CONTAINER sftp-user add NAME"
fi
exec /usr/sbin/sshd -D -e -f "$config"
