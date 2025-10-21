#!/usr/bin/env bash
# deploy.sh - HNG-13 Stage 1 DevOps automated deployment script
# Author: Prince Osi
# POSIX-friendly Bash script (uses bash features but avoids nonportable constructs where possible)
set -o errexit
set -o pipefail
set -o nounset

# ----------------------
# Logging & timestamp
# ----------------------
TIMESTAMP="$(date +'%Y%m%d_%H%M%S')"
LOG_FILE="deploy_${TIMESTAMP}.log"
exec > >(tee -a "$LOG_FILE") 2>&1

# Exit codes:
# 0 success
# 1 user/input error
# 2 ssh/remote connection error
# 3 clone/pull error
# 4 remote preparation error
# 5 deploy/run error
# 6 validation error

# ----------------------
# Helpers
# ----------------------
info() { printf "%s [INFO] %s\n" "$(date +'%Y-%m-%d %H:%M:%S')" "$*"; }
err()  { printf "%s [ERROR] %s\n" "$(date +'%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()  { err "$*"; exit "${2:-1}"; }

trap 'ret=$?; if [ $ret -ne 0 ]; then err "Script failed with code $ret (see $LOG_FILE)"; fi; exit $ret' EXIT

# ----------------------
# Parse optional flags
# ----------------------
CLEANUP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --cleanup) CLEANUP=1; shift ;;
    --help|-h) printf "Usage: %s [--cleanup]\n" "$0"; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

# ----------------------
# Prompt user for inputs (non-interactive envs could set env vars)
# ----------------------
read_input() {
  var_name="$1"; prompt_msg="$2"; default="${3:-}"
  val=""
  if [ -n "${!var_name:-}" ]; then
    val="${!var_name}"
    info "Using environment value for $var_name"
  else
    printf "%s " "$prompt_msg"
    if [ -n "$default" ]; then
      printf "(default: %s) " "$default"
    fi
    read -r val
    if [ -z "$val" ] && [ -n "$default" ]; then
      val="$default"
    fi
  fi
  printf -v "$var_name" '%s' "$val"
}

info "=== HNG-13 Stage 1 Automated Deployment ==="

# Ask interactively
read_input GIT_REPO_URL "Git repository URL (HTTPS, e.g. https://github.com/user/repo.git):"
read_input GIT_PAT "Personal Access Token (PAT) for repo (will be used in clone URL):"
read_input GIT_BRANCH "Branch name (press Enter for 'main'):" "main"
read_input REMOTE_USER "Remote SSH username (e.g. ubuntu):"
read_input REMOTE_HOST "Remote server IP or hostname:"
read_input SSH_KEY_PATH "Path to SSH private key (local), e.g. ~/.ssh/id_rsa:"
read_input APP_PORT "Application internal container port (e.g. 3000):"

# Basic validation
[ -n "$GIT_REPO_URL" ] || die "Git repo URL is required." 1
[ -n "$GIT_PAT" ] || die "Personal Access Token is required." 1
[ -n "$REMOTE_USER" ] || die "Remote SSH username required." 1
[ -n "$REMOTE_HOST" ] || die "Remote host required." 1
[ -n "$SSH_KEY_PATH" ] || die "SSH key path required." 1
[ -n "$APP_PORT" ] || die "App port required." 1

if [ ! -f "$SSH_KEY_PATH" ]; then
  die "SSH key not found at $SSH_KEY_PATH" 1
fi

# Derive repo name from URL
REPO_NAME="$(basename -s .git "$GIT_REPO_URL")"
if [ -z "$REPO_NAME" ]; then
  die "Could not determine repo name from URL: $GIT_REPO_URL" 1
fi
LOCAL_CLONE_DIR="./${REPO_NAME}"

info "Repository: $GIT_REPO_URL"
info "Repository name: $REPO_NAME"
info "Branch: $GIT_BRANCH"
info "Remote: $REMOTE_USER@$REMOTE_HOST"
info "SSH key: $SSH_KEY_PATH"
info "App internal port: $APP_PORT"
info "Log file: $LOG_FILE"

# ----------------------
# SSH connectivity check
# ----------------------
info "Checking SSH connectivity to $REMOTE_USER@$REMOTE_HOST..."
ssh -i "$SSH_KEY_PATH" -o BatchMode=yes -o ConnectTimeout=10 "$REMOTE_USER@$REMOTE_HOST" "echo ssh-ok" >/dev/null 2>&1 || die "SSH connection failed. Ensure the server allows your key and has SSH up." 2
info "SSH connection OK."

# ----------------------
# Clone or update repository locally
# ----------------------
# Use PAT to clone with HTTPS (avoid exposing on process list by using env GIT_ASKPASS? Simpler approach used here)
CLONE_URL="$GIT_REPO_URL"
# If URL starts with https:// and PAT provided, inject PAT into URL (note: PAT may appear in logs - be careful)
if printf "%s" "$GIT_REPO_URL" | grep -qE '^https://'; then
  # remove protocol part and prefix with PAT
  url_no_proto="${GIT_REPO_URL#https://}"
  CLONE_URL="https://${GIT_PAT}@${url_no_proto}"
fi

if [ -d "$LOCAL_CLONE_DIR/.git" ]; then
  info "Local repo exists; pulling latest changes..."
  (
    cd "$LOCAL_CLONE_DIR"
    git fetch --all --prune || die "git fetch failed" 3
    git checkout "$GIT_BRANCH" || die "Failed to checkout branch $GIT_BRANCH" 3
    git pull origin "$GIT_BRANCH" || die "git pull failed" 3
  )
else
  info "Cloning repository..."
  git clone --branch "$GIT_BRANCH" "$CLONE_URL" "$LOCAL_CLONE_DIR" || die "git clone failed" 3
fi
info "Repository ready at $LOCAL_CLONE_DIR"

# ----------------------
# Verify Dockerfile or docker-compose.yml exists
# ----------------------
if [ -f "${LOCAL_CLONE_DIR}/Dockerfile" ]; then
  DEPLOY_MODE="dockerfile"
  info "Found Dockerfile; will use docker build/run."
elif [ -f "${LOCAL_CLONE_DIR}/docker-compose.yml" ] || [ -f "${LOCAL_CLONE_DIR}/docker-compose.yaml" ]; then
  DEPLOY_MODE="compose"
  info "Found docker-compose.yml; will use docker-compose up -d."
else
  die "Neither Dockerfile nor docker-compose.yml found in repo root." 3
fi

# ----------------------
# Remote deployment variables
# ----------------------
REMOTE_PROJECT_DIR="/opt/${REPO_NAME}"
NGINX_SITE_NAME="${REPO_NAME}.conf"

# ----------------------
# Remote commands (run via ssh) - prepare environment
# ----------------------
info "Preparing remote environment..."

REMOTE_PREP_SCRIPT=$(cat <<'EOF'
set -o errexit
set -o pipefail
set -o nounset

USER="${1}"
APP_DIR="${2}"
NGINX_SITE="${3}"
# Determine package manager
if command -v apt-get >/dev/null 2>&1; then
  PKG="apt"
  sudo apt-get update -y
  sudo apt-get install -y ca-certificates curl gnupg lsb-release
  # Install Docker
  if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sudo sh /tmp/get-docker.sh
    rm -f /tmp/get-docker.sh
  fi
  # Docker Compose v2 plugin (docker compose)
  if ! docker compose version >/dev/null 2>&1; then
    sudo apt-get install -y docker-compose-plugin || true
  fi
  # Nginx
  if ! command -v nginx >/dev/null 2>&1; then
    sudo apt-get install -y nginx
  fi
elif command -v yum >/dev/null 2>&1; then
  PKG="yum"
  sudo yum install -y yum-utils
  if ! command -v docker >/dev/null 2>&1; then
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
    sudo sh /tmp/get-docker.sh
    rm -f /tmp/get-docker.sh
  fi
  if ! command -v nginx >/dev/null 2>&1; then
    sudo yum install -y epel-release
    sudo yum install -y nginx
  fi
else
  echo "Unsupported distro - please install docker & nginx manually" >&2
  exit 4
fi

# Add user to docker group if necessary
if ! groups "$USER" | grep -qw docker; then
  sudo usermod -aG docker "$USER" || true
fi

# Create project dir if not exists
sudo mkdir -p "$APP_DIR"
sudo chown -R "$USER":"$USER" "$APP_DIR"

# Enable & start services
if command -v systemctl >/dev/null 2>&1; then
  sudo systemctl enable docker || true
  sudo systemctl start docker || true
  sudo systemctl enable nginx || true
  sudo systemctl start nginx || true
fi

# Print versions
docker --version || true
docker compose version || docker-compose --version || true
nginx -v || true

EOF
)

# Run remote prep script
ssh -i "$SSH_KEY_PATH" -o BatchMode=yes "$REMOTE_USER@$REMOTE_HOST" "bash -s" -- "$REMOTE_USER" "$REMOTE_PROJECT_DIR" "$NGINX_SITE_NAME" <<< "$REMOTE_PREP_SCRIPT" || die "Remote preparation failed" 4
info "Remote environment prepared."

# ----------------------
# If cleanup flag: run remote cleanup then exit
# ----------------------
if [ "$CLEANUP" -eq 1 ]; then
  info "Running remote cleanup..."
  REMOTE_CLEAN_SCRIPT=$(cat <<'EOF'
set -e
APP_DIR="$1"
REPO="$2"
NGINX_CONF="$3"
# Stop containers by label or by name
sudo docker ps -a --format '{{.Names}}' | grep -E "^${REPO}" || true
# Attempt docker compose down
if [ -f "${APP_DIR}/docker-compose.yml" ] || [ -f "${APP_DIR}/docker-compose.yaml" ]; then
  (cd "${APP_DIR}" && sudo docker compose down --remove-orphans) || true
fi
# Remove containers with name prefix
sudo docker ps -a --format '{{.Names}}' | grep -E "^${REPO}" | xargs -r -n1 sudo docker rm -f || true
# Remove images optionally (careful): remove images built from path by label - skipping to be safe
# Remove project files
sudo rm -rf "${APP_DIR}"
# Remove nginx site
if [ -f "/etc/nginx/sites-enabled/${NGINX_CONF}" ]; then
  sudo rm -f "/etc/nginx/sites-enabled/${NGINX_CONF}"
fi
if [ -f "/etc/nginx/sites-available/${NGINX_CONF}" ]; then
  sudo rm -f "/etc/nginx/sites-available/${NGINX_CONF}"
fi
sudo systemctl reload nginx || true
echo "CLEANUP_DONE"
EOF
)
  ssh -i "$SSH_KEY_PATH" -o BatchMode=yes "$REMOTE_USER@$REMOTE_HOST" "bash -s" -- "$REMOTE_PROJECT_DIR" "$REPO_NAME" "$NGINX_SITE_NAME" <<< "$REMOTE_CLEAN_SCRIPT" || die "Remote cleanup failed" 4
  info "Cleanup finished on remote."
  exit 0
fi

# ----------------------
# Transfer project files to remote (rsync - efficient & idempotent)
# ----------------------
info "Syncing project files to remote ($REMOTE_HOST:$REMOTE_PROJECT_DIR)..."
# Use rsync over ssh. Exclude .git to reduce transfer
rsync -azh -e "ssh -i $SSH_KEY_PATH -o StrictHostKeyChecking=no" --delete --exclude '.git' "$LOCAL_CLONE_DIR"/ "$REMOTE_USER@$REMOTE_HOST:$REMOTE_PROJECT_DIR/" || die "rsync failed" 5
info "Files synced."

# ----------------------
# Remote deployment script (build/run containers and create nginx config)
# ----------------------
REMOTE_DEPLOY_SCRIPT=$(cat <<'EOF'
set -o errexit
set -o pipefail
set -o nounset

APP_DIR="$1"
REPO="$2"
APP_PORT="$3"
NGINX_CONF_NAME="$4"
USER="$5"

cd "$APP_DIR" || exit 5

# Stop previous deployment gracefully
if [ -f docker-compose.yml ] || [ -f docker-compose.yaml ]; then
  echo "Using docker compose to stop any previous containers"
  sudo docker compose down --remove-orphans || true
else
  # Find containers with REPO name prefix and remove
  sudo docker ps -a --format '{{.Names}}' | grep -E "^${REPO}" | xargs -r -n1 sudo docker rm -f || true
fi

# Build and run
if [ -f docker-compose.yml ] || [ -f docker-compose.yaml ]; then
  echo "Bringing up with docker compose..."
  sudo docker compose pull || true
  sudo docker compose up -d --build
else
  # Build image and run (image named repo:latest)
  sudo docker build -t "${REPO}:latest" .
  # Stop and remove any running container named "${REPO}-app"
  sudo docker rm -f "${REPO}-app" || true
  sudo docker run -d --name "${REPO}-app" -p 127.0.0.1:${APP_PORT}:${APP_PORT} "${REPO}:latest" || true
fi

# Wait a bit and check container status
sleep 5
# Confirm docker service
if ! sudo systemctl is-active --quiet docker; then
  echo "docker service not active" >&2
  exit 6
fi

# Basic health check: list containers
sudo docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

# Create Nginx config that proxies / to localhost:APP_PORT
NGINX_CONF_PATH="/etc/nginx/sites-available/${NGINX_CONF_NAME}"
sudo tee "${NGINX_CONF_PATH}" > /dev/null <<NGINXCONF
server {
    listen 80;
    server_name _;
    location / {
        proxy_pass http://127.0.0.1:${APP_PORT};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
    }
    access_log /var/log/nginx/${REPO}_access.log;
    error_log /var/log/nginx/${REPO}_error.log;
}
NGINXCONF

# Enable site (Debian-style)
if [ ! -d /etc/nginx/sites-enabled ]; then
  sudo mkdir -p /etc/nginx/sites-enabled
fi
sudo ln -sf "$NGINX_CONF_PATH" "/etc/nginx/sites-enabled/${NGINX_CONF_NAME}"

# Test nginx config
sudo nginx -t

# Reload nginx
sudo systemctl reload nginx

echo "DEPLOY_DONE"
EOF
)

ssh -i "$SSH_KEY_PATH" -o BatchMode=yes "$REMOTE_USER@$REMOTE_HOST" "bash -s" -- "$REMOTE_PROJECT_DIR" "$REPO_NAME" "$APP_PORT" "$NGINX_SITE_NAME" "$REMOTE_USER" <<< "$REMOTE_DEPLOY_SCRIPT" || die "Remote deploy failed" 5
info "Remote deploy executed."

# ----------------------
# Validation: check container & nginx from local machine
# ----------------------
info "Validating deployment..."

# Check docker running remotely
ssh -i "$SSH_KEY_PATH" -o BatchMode=yes "$REMOTE_USER@$REMOTE_HOST" "sudo systemctl is-active --quiet docker && echo docker-active || echo docker-inactive" | grep -q docker-active || die "Docker not active on remote" 6
info "Docker service active on remote."

# List containers and check for REPO image/container presence
CONTAINERS="$(ssh -i "$SSH_KEY_PATH" -o BatchMode=yes "$REMOTE_USER@$REMOTE_HOST" "sudo docker ps --format '{{.Names}}|{{.Status}}|{{.Ports}}' || true")"
info "Remote containers:\n$CONTAINERS"

# Test HTTP endpoint remotely (from remote host)
REMOTE_CURL="$(ssh -i "$SSH_KEY_PATH" -o BatchMode=yes "$REMOTE_USER@$REMOTE_HOST" "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:${APP_PORT} || true")"
info "Remote internal HTTP status code: $REMOTE_CURL"
if [ -z "$REMOTE_CURL" ] || [ "$REMOTE_CURL" = "000" ]; then
  err "Remote app did not respond on port $APP_PORT (127.0.0.1)."
else
  info "App responded on remote internal interface with HTTP status $REMOTE_CURL"
fi

# Test external HTTP via nginx
EXTERNAL_CURL="$(curl -s -o /dev/null -w '%{http_code}' "http://${REMOTE_HOST}/" || true)"
info "External HTTP (via nginx) status: ${EXTERNAL_CURL:-none}"
if [ -z "$EXTERNAL_CURL" ] || [ "$EXTERNAL_CURL" = "000" ]; then
  err "External HTTP check failed (maybe firewall or nginx issue)."
else
  info "External HTTP OK: status ${EXTERNAL_CURL}"
fi

info "=== Deployment complete. See $LOG_FILE for details ==="
exit 0
