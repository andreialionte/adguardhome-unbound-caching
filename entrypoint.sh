#!/bin/sh
set -e

echo "Starting initialization script..."

# --- 0. Safe defaults (exported so generate-unbound-config.sh inherits them) ---
# Reachable plain-UDP forwarders so Unbound always resolves out of the box, even
# when no UNBOUND_FORWARD_ADDR is provided by the host/Dokploy env.
export UNBOUND_FORWARD_ADDR="${UNBOUND_FORWARD_ADDR:-1.1.1.1,1.0.0.1,8.8.8.8,8.8.4.4}"
# Log to container stdout (stderr) instead of syslog so errors are visible in
# `docker logs` / Dokploy logs. Set UNBOUND_USE_SYSLOG=yes to revert.
export UNBOUND_USE_SYSLOG="${UNBOUND_USE_SYSLOG:-no}"

# --- 1. Create necessary directories ---
mkdir -p /config/keydb /config/keydb/data /config/unbound /config/unbound/unbound.conf.d /config/AdGuardHome /config/userfilters /opt/adguardhome/work
chmod 755 /opt/adguardhome/work

# --- 2. Copy/Merge default configurations ---
if [ ! -f "/config/keydb/keydb.conf" ]; then
  echo "Initializing default KeyDB configuration files..."
  mkdir -p /config/keydb
  cp /config_default/keydb/keydb.conf /config/keydb/keydb.conf
fi

if [ -z "$(ls -A /config/AdGuardHome 2>/dev/null)" ]; then
  echo "Initializing default AdGuardHome configuration files..."
  if [ -d "/config_default/AdGuardHome" ]; then
    cp -r /config_default/AdGuardHome/* /config/AdGuardHome/
  else
    echo "No default AdGuardHome config found - AdGuard will generate on first run"
  fi
fi

if [ ! -f "/config/unbound/unbound.conf" ]; then
  echo "Initializing default Unbound configuration (new user)..."
  cp -r /config_default/unbound/* /config/unbound/
else
  echo "Existing Unbound configuration found. Checking for upgrades..."
  NEW_FILES_STRING="dnssec.conf aggressive-nsec.conf privacy.conf doh.conf doq.conf"
  IFS=' '
  for file_name in $NEW_FILES_STRING; do
    src_file="/config_default/unbound/unbound.conf.d/$file_name"
    dest_file="/config/unbound/unbound.conf.d/$file_name"
    if [ -f "$src_file" ] && [ ! -f "$dest_file" ]; then
      echo "Adding new default config file: $file_name..."
      cp "$src_file" "$dest_file"
    fi
  done
  unset IFS
fi

# --- 3. Set Permissions ---
echo "Setting permissions on /config directory..."
chown -R root:root /config

# --- 4. Initialize DNSSEC Root Anchor ---
ROOT_KEY_FILE="/etc/unbound/var/root.key"
if [ ! -f "$ROOT_KEY_FILE" ]; then
  echo "Initializing DNSSEC root trust anchor file at $ROOT_KEY_FILE..."
  TEMP_RESOLV="/tmp/temp_resolv.conf"
  echo "nameserver 1.1.1.1" > "$TEMP_RESOLV"
  echo "nameserver 1.0.0.1" >> "$TEMP_RESOLV"
  MAX_ANCHOR_RETRIES=5
  RETRY_COUNT=0
  until /usr/sbin/unbound-anchor -a "$ROOT_KEY_FILE" -f "$TEMP_RESOLV" || [ $RETRY_COUNT -eq $MAX_ANCHOR_RETRIES ]; do
    RETRY_COUNT=$((RETRY_COUNT+1))
    echo "unbound-anchor failed (network not ready?), retrying ($RETRY_COUNT/$MAX_ANCHOR_RETRIES) in 2s..."
    sleep 2
  done
  rm "$TEMP_RESOLV"
  if [ ! -f "$ROOT_KEY_FILE" ]; then
      echo "FATAL: Could not initialize DNSSEC root anchor after $MAX_ANCHOR_RETRIES retries. Exiting."
      exit 1
  fi
  echo "DNSSEC root trust anchor initialized."
else
  echo "DNSSEC root trust anchor already exists."
fi

# --- 5. Generate Unbound Config from Environment Variables ---
echo "Generating Unbound configuration from environment variables..."
/usr/local/bin/generate-unbound-config.sh

# Validate the generated config BEFORE starting anything. A bad config makes
# unbound exit silently, leaving AdGuard Home with a dead upstream (127.0.0.1:5335)
# and every DNS query timing out.
echo "Checking Unbound configuration..."
if ! /usr/sbin/unbound-checkconf /config/unbound/unbound.conf; then
  echo "FATAL: Unbound configuration is invalid. Not starting services."
  exit 1
fi

# Ensure the filters directory exists (AdGuard writes filter files here).
mkdir -p /config/data/filters

# --- 6. Start Services ---
echo "Starting KeyDB (Redis-compatible cache) with Unix socket..."

# Build KeyDB command from environment variables
KEYDB_CMD="keydb-server /config/keydb/keydb.conf \
  --unixsocket /tmp/keydb.sock \
  --unixsocketperm 777 \
  --bind ${KEYDB_BIND:-127.0.0.1} \
  --port ${KEYDB_PORT:-6379} \
  --loglevel ${KEYDB_LOGLEVEL:-notice}"

# Memory configuration
[ -n "${KEYDB_MEMORY_SIZE:-}" ] && KEYDB_CMD="${KEYDB_CMD} --maxmemory ${KEYDB_MEMORY_SIZE}"
[ -n "${KEYDB_MAX_MEMORY_POLICY:-}" ] && KEYDB_CMD="${KEYDB_CMD} --maxmemory-policy ${KEYDB_MAX_MEMORY_POLICY}"

# Persistence configuration
[ "${KEYDB_SAVE_900_1:-yes}" = "yes" ] && KEYDB_CMD="${KEYDB_CMD} --save 900 1"
[ "${KEYDB_SAVE_300_10:-yes}" = "yes" ] && KEYDB_CMD="${KEYDB_CMD} --save 300 10"
[ "${KEYDB_SAVE_60_10000:-yes}" = "yes" ] && KEYDB_CMD="${KEYDB_CMD} --save 60 10000"
[ "${KEYDB_RDB_COMPRESSION:-yes}" = "yes" ] && KEYDB_CMD="${KEYDB_CMD} --rdbcompression yes" || KEYDB_CMD="${KEYDB_CMD} --rdbcompression no"
[ "${KEYDB_RDB_CHECKSUM:-yes}" = "yes" ] && KEYDB_CMD="${KEYDB_CMD} --rdbchecksum yes" || KEYDB_CMD="${KEYDB_CMD} --rdbchecksum no"

# AOF configuration
[ "${KEYDB_AOF_ENABLED:-no}" = "yes" ] && KEYDB_CMD="${KEYDB_CMD} --appendonly yes --appendfsync ${KEYDB_AOF_FSYNC:-everysec}"
[ "${KEYDB_AOF_ENABLED:-no}" = "no" ] && KEYDB_CMD="${KEYDB_CMD} --appendonly no"

# Security
[ -n "${KEYDB_PASSWORD:-}" ] && KEYDB_CMD="${KEYDB_CMD} --requirepass ${KEYDB_PASSWORD}"
[ "${KEYDB_TLS_ENABLED:-false}" = "true" ] && KEYDB_CMD="${KEYDB_CMD} --tls-port 6380 --tls-cert-file /config/keydb/cert.pem --tls-key-file /config/keydb/key.pem"
[ "${KEYDB_PROTECTED_MODE:-yes}" = "yes" ] && KEYDB_CMD="${KEYDB_CMD} --protected-mode yes" || KEYDB_CMD="${KEYDB_CMD} --protected-mode no"

# Directory
KEYDB_CMD="${KEYDB_CMD} --dir /config/keydb/data"

eval ${KEYDB_CMD} &
KEYDB_PID=$!

# Wait for KeyDB to be ready (check both Unix socket and TCP)
echo "Waiting for KeyDB to be ready..."
MAX_RETRIES=30
RETRY_COUNT=0
while [ $RETRY_COUNT -lt $MAX_RETRIES ]; do
  if nc -z 127.0.0.1 6379 2>/dev/null; then
    break
  fi
  RETRY_COUNT=$((RETRY_COUNT+1))
  if [ $RETRY_COUNT -ge $MAX_RETRIES ]; then
    echo "ERROR: KeyDB failed to start after $MAX_RETRIES retries. Exiting."
    kill $KEYDB_PID 2>/dev/null || true
    exit 1
  fi
  echo "Waiting for KeyDB... $RETRY_COUNT/$MAX_RETRIES"
  sleep 1
done

echo "✓ KeyDB is ready on Unix socket /tmp/keydb.sock and TCP 127.0.0.1:6379"

echo "Starting Unbound DNS server..."
unbound -d -c /config/unbound/unbound.conf &
UNBOUND_PID=$!

# Wait for Unbound to actually listen on its port. If it died (bad config,
# missing root.key, port in use, ...) we must fail loudly instead of bringing
# up AdGuard with a dead upstream.
echo "Waiting for Unbound to be ready on port ${UNBOUND_PORT:-5335}..."
UNBOUND_MAX_RETRIES=30
UNBOUND_RETRY_COUNT=0
while [ $UNBOUND_RETRY_COUNT -lt $UNBOUND_MAX_RETRIES ]; do
  if ! kill -0 "$UNBOUND_PID" 2>/dev/null; then
    echo "ERROR: Unbound process exited during startup. Aborting."
    exit 1
  fi
  if nc -z 127.0.0.1 "${UNBOUND_PORT:-5335}" 2>/dev/null; then
    break
  fi
  UNBOUND_RETRY_COUNT=$((UNBOUND_RETRY_COUNT+1))
  if [ $UNBOUND_RETRY_COUNT -ge $UNBOUND_MAX_RETRIES ]; then
    echo "ERROR: Unbound did not start listening after $UNBOUND_MAX_RETRIES retries. Aborting."
    kill "$UNBOUND_PID" 2>/dev/null || true
    exit 1
  fi
  sleep 1
done

echo "✓ Unbound is ready on 127.0.0.1:${UNBOUND_PORT:-5335}"

echo "Starting AdGuardHome..."
exec /opt/AdGuardHome/AdGuardHome -c /config/AdGuardHome/AdGuardHome.yaml -w /config