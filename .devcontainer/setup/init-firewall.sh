#!/bin/bash
set -euo pipefail
IFS=$'\n\t'

# ============================================================================
# Squid transparent firewall
#
# Uses Squid as a transparent proxy for all outbound HTTP/HTTPS traffic.
# iptables REDIRECT rules send ports 80/443 to Squid, which filters by
# domain using the allowed-domains.txt allowlist. Unlike an HTTP_PROXY-based
# approach, this catches ALL traffic regardless of whether the process
# respects proxy environment variables.
#
# - Port 80  (HTTP)  → Squid intercept port 3129 (reads Host header)
# - Port 443 (HTTPS) → Squid intercept port 3130 (reads SNI via peek-and-splice)
# ============================================================================

# --- Fix localhost IPv6 resolution ---
# Some tools (e.g. Tidewave CLI) resolve localhost to ::1 (IPv6) first,
# but services like Phoenix bind to 0.0.0.0 (IPv4 only). Ensure localhost
# resolves to 127.0.0.1 by commenting out the IPv6 entry in /etc/hosts.
# /etc/hosts is a Docker bind mount, so `sed -i` (rename) fails; copy over it.
# mktemp gives a fresh root-owned file: a fixed name in world-writable /tmp
# could be a file that dev created first.
if grep -q "^::1.*localhost" /etc/hosts 2>/dev/null; then
    HOSTS_TMP=$(mktemp)
    sed 's/^::1\(.*localhost\)/#::1\1/' /etc/hosts > "$HOSTS_TMP" && cp "$HOSTS_TMP" /etc/hosts && rm "$HOSTS_TMP"
    echo "Disabled IPv6 localhost in /etc/hosts"
fi

# --- Preserve Docker internal DNS before flushing ---
DOCKER_DNS_RULES=$(iptables-save -t nat | grep "127\.0\.0\.11" || true)

# --- Flush all existing rules ---
iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X
iptables -t mangle -F
iptables -t mangle -X

# --- Restore Docker DNS ---
if [ -n "$DOCKER_DNS_RULES" ]; then
    echo "Restoring Docker DNS rules..."
    iptables -t nat -N DOCKER_OUTPUT 2>/dev/null || true
    iptables -t nat -N DOCKER_POSTROUTING 2>/dev/null || true
    echo "$DOCKER_DNS_RULES" | xargs -L 1 iptables -t nat
else
    echo "No Docker DNS rules to restore"
fi

# --- Generate regex domain list for ssl_bump filtering ---
# Squid's ssl::server_name with .domain.com only matches subdomains, not the
# bare domain. And it rejects having both forms in one ACL. So we convert to
# regex patterns:
#   .github.com  -> (^|\.)github\.com$   (domain + subdomains)
#   google.com   -> ^google\.com$         (exact match only)
SSL_REGEX="/etc/squid/allowed-ssl-domains.regex"
> "$SSL_REGEX"
while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line// }" ]] && continue
    if [[ "$line" == .* ]]; then
        # Leading dot: match domain and all subdomains
        bare="${line#.}"
        escaped="${bare//./\\.}"
        echo "(^|\\.)${escaped}$" >> "$SSL_REGEX"
    else
        # No leading dot: exact domain match only
        escaped="${line//./\\.}"
        echo "^${escaped}$" >> "$SSL_REGEX"
    fi
done < /etc/squid/allowed-domains.txt
echo "Generated $(wc -l < "$SSL_REGEX") SSL regex rules"

# --- Start or reload Squid ---
# Reconfiguring in place avoids racing Squid's asynchronous shutdown and keeps
# existing proxy connections alive when the allowlist is refreshed.
SQUID_PID_FILE="/run/squid.pid"
SQUID_PID=$(cat "$SQUID_PID_FILE" 2>/dev/null || true)

if [[ "$SQUID_PID" =~ ^[0-9]+$ ]] && kill -0 "$SQUID_PID" 2>/dev/null; then
    echo "Reloading Squid configuration..."
    squid -k reconfigure
else
    # A stale PID file otherwise makes Squid report that it is already running.
    rm -f "$SQUID_PID_FILE"
    echo "Starting Squid..."
    squid
fi

sleep 2

SQUID_PID=$(cat "$SQUID_PID_FILE" 2>/dev/null || true)
if ! [[ "$SQUID_PID" =~ ^[0-9]+$ ]] || ! kill -0 "$SQUID_PID" 2>/dev/null; then
    echo "ERROR: Squid failed to start or reload. Check /var/log/squid/cache.log"
    cat /var/log/squid/cache.log 2>/dev/null | tail -20 || true
    exit 1
fi
echo "Squid is running"
chmod 644 /var/log/squid/access.log 2>/dev/null || true

# --- Base allow rules ---

# Allow loopback
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT

# Allow DNS only to the resolvers in /etc/resolv.conf (needed for Squid to
# resolve domains). Any other DNS server would be a channel out of the
# container. /etc/resolv.conf is root-owned, so dev cannot add a server.
DNS_SERVERS=$(awk '$1 == "nameserver" && $2 ~ /^[0-9.]+$/ {print $2}' /etc/resolv.conf | sort -u)
if [ -z "$DNS_SERVERS" ]; then
    echo "ERROR: No IPv4 nameserver in /etc/resolv.conf"
    exit 1
fi
for dns in $DNS_SERVERS; do
    echo "DNS allowed: $dns"
    iptables -A OUTPUT -p udp -d "$dns" --dport 53 -j ACCEPT
    iptables -A OUTPUT -p tcp -d "$dns" --dport 53 -j ACCEPT
    iptables -A INPUT -p udp -s "$dns" --sport 53 -j ACCEPT
done

# Allow established/related connections
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

# --- Docker host ---
# Inbound from the host network carries the published ports (Phoenix,
# Tidewave). Outbound to it reaches every service on the host's localhost, so
# only the TCP ports in allowed-host-ports.txt are open (for example Postgres).
HOST_IP=$(ip route | grep default | cut -d" " -f3)
if [ -z "$HOST_IP" ]; then
    echo "ERROR: Failed to detect host IP"
    exit 1
fi
HOST_NETWORK=$(echo "$HOST_IP" | sed "s/\.[0-9]*$/.0\/24/")
echo "Host network: $HOST_NETWORK"
HOST_DESTINATIONS="$HOST_NETWORK"
iptables -A INPUT -s "$HOST_NETWORK" -j ACCEPT

# host.docker.internal resolves to a different subnet on Docker Desktop and OrbStack
DOCKER_HOST_IPS=$(getent ahostsv4 host.docker.internal | awk '{print $1}' | sort -u || true)
for ip in $DOCKER_HOST_IPS; do
    echo "host.docker.internal: $ip"
    HOST_DESTINATIONS="$HOST_DESTINATIONS"$'\n'"$ip"
    iptables -A INPUT -s "$ip" -j ACCEPT
done

while IFS= read -r port; do
    [[ "$port" =~ ^[[:space:]]*# ]] && continue
    port="${port//[[:space:]]/}"
    [[ -z "$port" ]] && continue
    if ! [[ "$port" =~ ^[0-9]{1,5}$ ]]; then
        echo "WARNING: skipping invalid host port $port" >&2
        continue
    fi
    for destination in $HOST_DESTINATIONS; do
        echo "Host port allowed: $destination port $port"
        iptables -A OUTPUT -p tcp -d "$destination" --dport "$port" -j ACCEPT
    done
done < /etc/devcontainer/allowed-host-ports.txt

# --- Outbound SSH (port 22) ---
# Squid filters only HTTP/HTTPS, so SSH is allowed by IP: port 22 to the IPv4
# addresses each host in allowed-ssh-hosts.txt resolves to now. Run again
# (restart or `make dc.firewall.reload`) if a host's DNS changes.
while IFS= read -r host; do
    [[ "$host" =~ ^[[:space:]]*# ]] && continue
    host="${host//[[:space:]]/}"
    [[ -z "$host" ]] && continue
    if [[ "$host" == .* ]]; then
        echo "WARNING: skipping SSH wildcard $host; list exact hostnames" >&2
        continue
    fi
    ips=$(getent ahostsv4 "$host" | awk '{print $1}' | sort -u || true)
    if [ -z "$ips" ]; then
        echo "WARNING: could not resolve $host; SSH to it will be blocked" >&2
        continue
    fi
    for ip in $ips; do
        echo "SSH allowed: $host ($ip) port 22"
        iptables -A OUTPUT -p tcp -d "$ip" --dport 22 -j ACCEPT
    done
done < /etc/devcontainer/allowed-ssh-hosts.txt

# --- Squid transparent redirect rules ---

# Allow Squid (proxy user) to make direct outbound connections
# Without this, Squid's own outbound traffic would be redirected back to itself
iptables -A OUTPUT -p tcp --dport 80 -m owner --uid-owner proxy -j ACCEPT
iptables -A OUTPUT -p tcp --dport 443 -m owner --uid-owner proxy -j ACCEPT

# Allow redirected traffic to reach Squid's local ports
iptables -A OUTPUT -p tcp --dport 3129 -j ACCEPT
iptables -A OUTPUT -p tcp --dport 3130 -j ACCEPT

# Redirect all other outbound HTTP/HTTPS to Squid
iptables -t nat -A OUTPUT -p tcp --dport 80 -m owner ! --uid-owner proxy -j REDIRECT --to-port 3129
iptables -t nat -A OUTPUT -p tcp --dport 443 -m owner ! --uid-owner proxy -j REDIRECT --to-port 3130

# --- Set default DROP policy ---
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

# Explicit reject for clear error messages on non-allowed traffic
iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

# --- IPv6: loopback only ---
# Squid and every allowlist above are IPv4 only. Without these rules, IPv6
# traffic would go around the firewall as soon as the runtime gives the
# container an IPv6 address. Dropping all INPUT also stops router
# advertisements, so the container cannot configure an address by itself.
# A kernel without IPv6 has no IPv6 traffic, so there is nothing to block.
if [ -e /proc/net/if_inet6 ]; then
    ip6tables -F
    ip6tables -X
    ip6tables -t nat -F
    ip6tables -t nat -X
    ip6tables -t mangle -F
    ip6tables -t mangle -X

    ip6tables -A INPUT -i lo -j ACCEPT
    ip6tables -A OUTPUT -o lo -j ACCEPT

    ip6tables -P INPUT DROP
    ip6tables -P FORWARD DROP
    ip6tables -P OUTPUT DROP

    ip6tables -A OUTPUT -j REJECT --reject-with icmp6-adm-prohibited
    echo "IPv6 restricted to loopback"
else
    echo "IPv6 not enabled in the kernel, no IPv6 rules needed"
fi

# --- Verification ---
echo "Verifying firewall rules..."

allowed_url_reachable() {
    local url="$1"

    for attempt in 1 2 3; do
        if curl --connect-timeout 5 "$url" >/dev/null 2>&1; then
            return 0
        fi

        if [ "$attempt" -lt 3 ]; then
            sleep 1
        fi
    done

    return 1
}

if curl --connect-timeout 5 https://example.com >/dev/null 2>&1; then
    echo "ERROR: Firewall verification failed - was able to reach https://example.com"
    exit 1
else
    echo "PASS: example.com blocked"
fi

if ! allowed_url_reachable https://api.github.com/zen; then
    echo "ERROR: Firewall verification failed - unable to reach https://api.github.com"
    exit 1
else
    echo "PASS: api.github.com reachable"
fi

if ! allowed_url_reachable https://claude.ai; then
    echo "ERROR: Firewall verification failed - unable to reach https://claude.ai"
    exit 1
else
    echo "PASS: claude.ai reachable"
fi

if ! allowed_url_reachable https://google.com; then
    echo "ERROR: Firewall verification failed - unable to reach https://google.com"
    exit 1
else
    echo "PASS: google.com reachable (exact match)"
fi

if curl --connect-timeout 5 https://foo.google.com >/dev/null 2>&1; then
    echo "ERROR: Firewall verification failed - was able to reach https://foo.google.com"
    exit 1
else
    echo "PASS: foo.google.com blocked (subdomain of exact match)"
fi

if timeout 5 bash -c '</dev/tcp/example.com/22' 2>/dev/null; then
    echo "ERROR: Firewall verification failed - was able to reach example.com:22"
    exit 1
else
    echo "PASS: example.com:22 blocked (SSH only to allowed-ssh-hosts.txt)"
fi

# A raw DNS query (A record for google.com) over UDP. Success means a reply came back.
DNS_QUERY='\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x06google\x03com\x00\x00\x01\x00\x01'
dns_server_answers() {
    timeout 5 bash -c 'exec 3<>"/dev/udp/$1/53" && printf "$2" >&3 && head -c 1 <&3 >/dev/null' _ "$1" "$DNS_QUERY" 2>/dev/null
}

FIRST_DNS_SERVER="${DNS_SERVERS%%$'\n'*}"
if ! dns_server_answers "$FIRST_DNS_SERVER"; then
    echo "ERROR: Firewall verification failed - resolver $FIRST_DNS_SERVER does not answer"
    exit 1
else
    echo "PASS: resolver $FIRST_DNS_SERVER answers"
fi

if dns_server_answers 1.1.1.1; then
    echo "ERROR: Firewall verification failed - was able to query DNS at 1.1.1.1"
    exit 1
else
    echo "PASS: 1.1.1.1:53 blocked (DNS only to the resolver)"
fi

# Without an IPv6 route a connection test passes on its own, so check the
# policies themselves.
if [ -e /proc/net/if_inet6 ]; then
    for chain in INPUT FORWARD OUTPUT; do
        if ! ip6tables -S "$chain" | grep -qx -- "-P $chain DROP"; then
            echo "ERROR: Firewall verification failed - IPv6 $chain policy is not DROP"
            exit 1
        fi
    done
    echo "PASS: IPv6 policies are DROP (loopback only)"
fi

echo "Firewall configuration complete"
