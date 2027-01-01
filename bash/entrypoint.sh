#!/bin/sh
 
# Exit on any error
set -e
 
: "${CARPENTER_SFTP_PASSWORD:?must be set and not empty}"
 
echo "Setting up Carpenter SFTP Server..."
 
# Create group unless the image already has one with this GID
if ! getent group "$CARPENTER_SFTP_GID" >/dev/null 2>&1; then
    addgroup -g "$CARPENTER_SFTP_GID" sftp
fi
SFTP_GROUP=$(getent group "$CARPENTER_SFTP_GID" | cut -d: -f1)
 
# Create user if it doesn't exist
if ! getent passwd "$CARPENTER_SFTP_USER" >/dev/null 2>&1; then
    adduser -D -u "$CARPENTER_SFTP_UID" -G "$SFTP_GROUP" -s /bin/sh "$CARPENTER_SFTP_USER"
fi
 
# Set password for the user
echo "$CARPENTER_SFTP_USER:$CARPENTER_SFTP_PASSWORD" | chpasswd
 
# Create home directory with proper chroot structure
# For chroot to work, the chroot directory must be owned by root and not writable by the user
mkdir -p "/home/$CARPENTER_SFTP_USER"
chown root:root "/home/$CARPENTER_SFTP_USER"
chmod 755 "/home/$CARPENTER_SFTP_USER"
 
# Create writable directories inside the chroot
mkdir -p "/home/$CARPENTER_SFTP_USER/data"
chown "$CARPENTER_SFTP_USER:$SFTP_GROUP" "/home/$CARPENTER_SFTP_USER/data"
chmod 755 "/home/$CARPENTER_SFTP_USER/data"
 
# Fix ownership of all subdirectories under data (dynamically)
# This handles any mounted volumes from the host that might be owned by root
if [ -d "/home/$CARPENTER_SFTP_USER/data" ]; then
    find "/home/$CARPENTER_SFTP_USER/data" -mindepth 1 -maxdepth 1 -type d -exec chown -R "$CARPENTER_SFTP_USER:$SFTP_GROUP" {} \;
fi
 
# Generate missing host keys; mount a volume here to keep them across containers
mkdir -p /etc/ssh/keys
for type in rsa ecdsa ed25519; do
    key="/etc/ssh/keys/ssh_host_${type}_key"
    [ -f "$key" ] || ssh-keygen -q -t "$type" -N '' -f "$key"
done
 
# Write sshd_config to restrict user to SFTP only and chroot them
cat > /etc/ssh/sshd_config << EOF
Port 22
Protocol 2
HostKey /etc/ssh/keys/ssh_host_rsa_key
HostKey /etc/ssh/keys/ssh_host_ecdsa_key
HostKey /etc/ssh/keys/ssh_host_ed25519_key
SyslogFacility AUTH
LogLevel INFO
LoginGraceTime 120
PermitRootLogin no
StrictModes yes
PubkeyAuthentication no
PasswordAuthentication yes
PermitEmptyPasswords no
ChallengeResponseAuthentication no
X11Forwarding no
PrintMotd no
Subsystem sftp internal-sftp
UseDNS no
# Clients behind the published port share one source IP, so a few failed
# logins would otherwise lock all of them out
PerSourcePenalties no
 
# SFTP-only configuration
Match User $CARPENTER_SFTP_USER
    ForceCommand internal-sftp
    ChrootDirectory /home/$CARPENTER_SFTP_USER
    PasswordAuthentication yes
    PermitTunnel no
    AllowAgentForwarding no
    AllowTcpForwarding no
    X11Forwarding no
EOF
 
echo "SSH configuration:"
cat /etc/ssh/sshd_config
echo "Checking SSH config..."
/usr/sbin/sshd -t -f /etc/ssh/sshd_config
 
echo "Starting SSHD..."
exec /usr/sbin/sshd -D -e
