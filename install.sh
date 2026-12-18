#!/usr/bin/env bash
# Guided setup: asks a few questions, writes the inventory and an encrypted
# vault with generated passwords, creates the CA, installs Ansible if needed
# and runs site.yml. Prints the logins at the end.
#
#   ./install.sh            asks where to install
#   ./install.sh --remote   from this computer (Linux, macOS, Windows via WSL)
#                           to a server over SSH
#   ./install.sh --local    on this machine: run it on the server itself
#
# Run it again later to re-apply the playbooks with the saved settings
# (inventory/hosts.yml and inventory/host_vars/<name>/).
# ask() sets its variable with printf -v, which shellcheck does not follow
# shellcheck disable=SC2154
set -euo pipefail

repo=$(cd "$(dirname "$0")" && pwd)
cd "$repo"
# Also when the repo sits in a world-writable folder (e.g. /mnt/c under WSL),
# where Ansible would ignore ./ansible.cfg
export ANSIBLE_CONFIG="$repo/ansible.cfg"
export ANSIBLE_ASK_VAULT_PASS=false   # the vault password goes in a temp file
host=ci1                              # inventory name of the server
hosts_file=inventory/hosts.yml

# ---- helpers ----------------------------------------------------------------
bold() { printf '\033[1m%s\033[0m\n' "$*"; }
step() { echo; bold "==> $*"; }
die()  { echo "Error: $*" >&2; exit 1; }
# ask VAR "question" [default]
ask() {
  local answer
  read -rp "$2${3:+ [$3]}: " answer || die "No answer (input ended)."
  printf -v "$1" '%s' "${answer:-${3:-}}"
}
# confirm "question" [Y|N]: default yes unless N
confirm() {
  local answer def=${2:-Y}
  read -rp "$1 [$([ "$def" = Y ] && echo Y/n || echo y/N)]: " answer || die "No answer (input ended)."
  answer=${answer:-$def}
  [[ $answer =~ ^[Yy] ]]
}
random_pw() {
  python3 -c 'import secrets, string
a = string.ascii_letters + string.digits
print("".join(secrets.choice(a) for _ in range(24)))'
}
# ntfy access token: "tk_" + 29 lowercase letters/digits
ntfy_token() {
  python3 -c 'import secrets, string
a = string.ascii_lowercase + string.digits
print("tk_" + "".join(secrets.choice(a) for _ in range(29)))'
}

# htpasswd line for the Traefik dashboard: bcrypt if any tool here can do it,
# else apr1 (MD5-based, also accepted by Traefik)
htpasswd_line() {   # user password
  local hash
  if command -v htpasswd >/dev/null; then
    htpasswd -niB "$1" <<<"$2"; return
  fi
  if hash=$(python3 -c 'import sys, bcrypt
print(bcrypt.hashpw(sys.stdin.readline().rstrip("\n").encode(), bcrypt.gensalt()).decode())' <<<"$2" 2>/dev/null); then
    echo "$1:$hash"; return
  fi
  echo "$1:$(openssl passwd -apr1 -stdin <<<"$2")"
}
need() { command -v "$1" >/dev/null || die "$1 is not installed. $2"; }
sudo_cmd() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; }

mode=
case "${1:-}" in
  --local) mode=local ;;
  --remote) mode=remote ;;
  -h|--help) usage; exit 0 ;;
  "") ;;
  *) usage; exit 1 ;;
esac

# Temp dir for the vault password (never written anywhere else)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"
vault_pw_file=$tmp/vault-pass
export ANSIBLE_VAULT_PASSWORD_FILE=$vault_pw_file

bold "gitea-woodpecker-stack installer"
echo "Docker, Traefik, Gitea and Woodpecker CI on one Linux server (Ubuntu 24.04/26.04, Debian 12/13)."

need python3 "Install it first (e.g. sudo apt install python3)."
need openssl "Install it first (e.g. sudo apt install openssl)."

# ---- Ansible ----------------------------------------------------------------
# A system Ansible is used if there is one; else it goes into .venv here.
if [ -x .venv/bin/ansible-playbook ]; then
  export PATH="$repo/.venv/bin:$PATH"
fi
if ! command -v ansible-playbook >/dev/null; then
  step "Ansible"
  echo "Ansible is not installed. It can be installed into $repo/.venv"
  echo "(only used by this installer and this folder)."
  confirm "Install Ansible there now?" || die "Install Ansible yourself (see README), then run this again."
  if ! python3 -c 'import venv, ensurepip' 2>/dev/null; then
    if command -v apt-get >/dev/null; then
      echo "Python's venv module is missing; installing python3-venv (needs sudo)."
      sudo_cmd apt-get update -qq </dev/null
      sudo_cmd apt-get install -y -qq python3-venv </dev/null
    else
      die "Python's venv module is missing. Install it (python3-venv) and run this again."
    fi
  fi
  python3 -m venv .venv
  .venv/bin/pip install -q --upgrade pip </dev/null
  # Range, not a pin: newer ansible-core needs a newer Python than some
  # supported systems have; pip picks the newest that fits.
  .venv/bin/pip install -q 'ansible-core>=2.17,<2.22' bcrypt </dev/null
  export PATH="$repo/.venv/bin:$PATH"
fi
ansible-galaxy collection install -r requirements.yml >/dev/null \
  || die "ansible-galaxy could not install the collections in requirements.yml"

# ---- Settings ---------------------------------------------------------------
if [ -f "$hosts_file" ]; then
  # Rerun: use what's there
  step "Existing settings found ($hosts_file)"
  read -rsp "Vault password: " vault_pw || die "No answer (input ended)."; echo
  printf '%s' "$vault_pw" >"$vault_pw_file"
  inv_json=$(ansible-inventory --list 2>/dev/null) \
    || die "Could not read the inventory. Wrong vault password?"
  read -r host base_domain server_ip conn ntfy homepage monitoring < <(python3 -c '
import json, sys
inv = json.load(sys.stdin)
hosts = inv.get("ci", {}).get("hosts", [])
if len(hosts) != 1:
    sys.exit("expected exactly one host in group ci, found %d" % len(hosts))
v = inv["_meta"]["hostvars"][hosts[0]]
on = lambda name, default: "true" if str(v.get(name, default)).lower() == "true" else "false"
print(hosts[0], v.get("base_domain", "-"), v.get("server_ip", "-"), v.get("ansible_connection", "ssh"),
      on("ntfy_enabled", True), on("homepage_enabled", True), on("monitoring_enabled", False))' <<<"$inv_json") \
    || die "Edit $hosts_file by hand for setups with several servers, and run ansible-playbook site.yml."
  mode=$([ "$conn" = local ] && echo local || echo remote)
  new_setup=false
else
  new_setup=true
  if [ -z "$mode" ]; then
    step "Where is the server?"
    echo "  1) Another machine, reached over SSH from here (this PC, laptop, WSL)"
    echo "  2) This machine: install here"
    ask choice "Choose 1 or 2" 1
    case "$choice" in 1) mode=remote ;; 2) mode=local ;; *) die "Choose 1 or 2." ;; esac
  fi

  if [ "$mode" = local ]; then
    # shellcheck source=/dev/null
    . /etc/os-release 2>/dev/null || true
    [[ "${ID:-}" =~ ^(ubuntu|debian)$ ]] || die "This machine is not Ubuntu or Debian; install from another computer with --remote."
    default_ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  else
    need ssh "Install an SSH client (e.g. sudo apt install openssh-client)."
    step "SSH connection"
    echo "Ansible logs in over SSH with a key, as a user that may use sudo."
    while :; do
      ask ssh_host "Server address (IP or name)"
      [[ $ssh_host =~ ^[A-Za-z0-9.:-]+$ ]] && break
      echo "Only letters, digits, dots, colons and dashes."
    done
    ask ssh_user "SSH user on the server" "$USER"
    ask ssh_port "SSH port" 22
    # accept-new: a fresh server's host key is saved on first contact (a
    # changed key is still refused)
    ssh_opts=(-p "$ssh_port" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
    until ssh_err=$(ssh -n "${ssh_opts[@]}" -o BatchMode=yes "$ssh_user@$ssh_host" true 2>&1); do
      echo
      echo "Can't log in to $ssh_user@$ssh_host with an SSH key. SSH said:"
      printf '  %s\n' "${ssh_err:-(nothing)}"
      if [[ $ssh_err =~ "IDENTIFICATION HAS CHANGED" ]]; then
        die "The server's host key changed (reinstalled server?). If that's expected: ssh-keygen -R '[$ssh_host]:$ssh_port' (or -R $ssh_host for port 22), then run this again."
      fi
      if [[ ! $ssh_err =~ (Permission denied|publickey) ]]; then
        die "Check the address, port and that the server is up, then run this again."
      fi
      if [ ! -f ~/.ssh/id_ed25519.pub ] && [ ! -f ~/.ssh/id_rsa.pub ] && [ ! -f ~/.ssh/id_ecdsa.pub ]; then
        confirm "You have no SSH key yet. Create one (~/.ssh/id_ed25519)?" \
          || die "Set up SSH key login to the server, then run this again."
        ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519
      fi
      confirm "Copy your key to the server now (asks for $ssh_user's password once)?" \
        || die "Set up SSH key login to the server, then run this again."
      ssh-copy-id "${ssh_opts[@]}" "$ssh_user@$ssh_host" || true
    done
    echo "SSH login works."
    remote_os=$(ssh -n "${ssh_opts[@]}" "$ssh_user@$ssh_host" '. /etc/os-release && echo "$ID $VERSION_ID"' 2>/dev/null || true)
    echo "Server system: ${remote_os:-unknown}"
    default_ip=$(ssh -n "${ssh_opts[@]}" "$ssh_user@$ssh_host" \
      "ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p'" 2>/dev/null || true)
  fi

  step "Names"
  echo "The services get the names git.<domain>, ci.<domain> and traefik.<domain>."
  echo "Use a domain you own, or <name>.internal (reserved for private networks),"
  echo "for example myteam.internal. A single word does not work."
  while :; do
    ask base_domain "Domain"
    base_domain=$(printf %s "$base_domain" | tr "[:upper:]" "[:lower:]")
    [[ $base_domain =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] && break
    echo "Needs at least two parts, like myteam.internal (letters, digits, dashes)."
  done
  echo
  echo "Clients must find the server under these names at its LAN address."
  while :; do
    ask server_ip "Server IP address on your network" "$default_ip"
    [[ $server_ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && break
    echo "An IPv4 address, like 192.168.1.20."
  done

  step "Gitea admin"
  while :; do
    ask admin_user "Admin username" gitadmin
    [[ $admin_user =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "Letters, digits, . _ - only."; continue; }
    [ "$admin_user" != admin ] || { echo "\"admin\" is reserved in Gitea."; continue; }
    break
  done
  while :; do
    ask admin_email "Admin e-mail" "$admin_user@$base_domain"
    [[ $admin_email =~ ^[^[:space:]\'\"]+@[^[:space:]\'\"]+$ ]] && break
    echo "That doesn't look like an e-mail address."
  done

  step "Notifications: ntfy (optional)"
  echo "ntfy at https://ntfy.$base_domain sends push notifications to browsers"
  echo "and phones: failed pipelines (a step in your .woodpecker.yml) and, with"
  echo "monitoring, alerts. Small (about 20 MB of memory)."
  ntfy=false
  confirm "Set up ntfy?" Y && ntfy=true

  step "Start page: Homepage (optional)"
  echo "Homepage at https://home.$base_domain: links to all services with their"
  echo "status, and the server's CPU, memory and disk use. No login of its own:"
  echo "anyone who reaches the server sees it (links and status, no secrets)."
  homepage=false
  confirm "Set up Homepage?" Y && homepage=true

  step "Backups (optional)"
  echo "Nightly encrypted backups with restic: databases, repos, registry and"
  echo "settings. Gitea is offline for a few seconds while it runs. Can also"
  echo "be switched on later in $hosts_file (see README, \"Backups\")."
  backup_type=
  if confirm "Set up nightly backups?" N; then
    echo "  1) A folder on the server (best: a second disk or a mounted NAS share)"
    echo "  2) Another machine over SFTP (SSH)"
    echo "  3) S3-compatible storage (Backblaze B2, Wasabi, MinIO, AWS, ...)"
    while :; do
      ask choice "Choose 1, 2 or 3" 1
      case $choice in 1) backup_type=local ;; 2) backup_type=sftp ;; 3) backup_type=s3 ;; *) continue ;; esac
      break
    done
    case $backup_type in
      local)
        echo "A folder on the system disk does not survive that disk failing."
        while :; do
          ask backup_local_path "Folder on the server" /srv/backup/restic
          [[ $backup_local_path =~ ^/[A-Za-z0-9._/-]+$ ]] && break
          echo "An absolute path (letters, digits, . _ - /)."
        done ;;
      sftp)
        while :; do
          ask backup_sftp_host "Backup machine (IP or name)"
          [[ $backup_sftp_host =~ ^[A-Za-z0-9.:-]+$ ]] && break
          echo "An IP address or host name."
        done
        while :; do
          ask backup_sftp_user "SSH user there"
          [[ $backup_sftp_user =~ ^[a-z_][a-z0-9_-]*$ ]] && break
          echo "A Linux user name (lowercase letters, digits, _ -)."
        done
        while :; do
          ask backup_sftp_port "SSH port there" 22
          [[ $backup_sftp_port =~ ^[0-9]+$ ]] && break
        done
        while :; do
          ask backup_sftp_path "Folder there (absolute)" "/home/$backup_sftp_user/backups/$host"
          [[ $backup_sftp_path =~ ^/[A-Za-z0-9._/-]+$ ]] && break
          echo "An absolute path (letters, digits, . _ - /)."
        done ;;
      s3)
        echo "Format: s3:https://<endpoint>/<bucket>/<folder>, for example"
        echo "  s3:https://s3.eu-central-003.backblazeb2.com/my-bucket/git-server"
        while :; do
          ask backup_s3_repository "Repository"
          [[ $backup_s3_repository =~ ^s3:https?://[^[:space:]\'\"]+$ ]] && break
          echo "Starts with s3:https:// (no spaces or quotes)."
        done
        while :; do
          ask backup_s3_key_id "Access key ID"
          [[ $backup_s3_key_id =~ ^[A-Za-z0-9/+=._-]+$ ]] && break
          echo "Letters, digits and / + = . _ - only."
        done
        while :; do
          read -rsp "Secret access key: " backup_s3_secret || die "No answer (input ended)."; echo
          [[ $backup_s3_secret =~ ^[A-Za-z0-9/+=._-]+$ ]] && break
          echo "Letters, digits and / + = . _ - only."
        done ;;
    esac
    backup_pw=$(random_pw)
    # Shown now: with SFTP the first run stops before the summary at the end
    echo
    bold "Backup password: $backup_pw"
    echo "Save it now (password manager), outside this computer: without it"
    echo "the backups can't be read, e.g. after this computer is lost too."
    read -rp "Press Enter when saved. " _ || die "No answer (input ended)."
  fi

  step "Monitoring (optional)"
  echo "Grafana at https://grafana.$base_domain: graphs of the server and"
  echo "containers, log search, and alerts (disk or memory full, a service down,"
  echo "failed backup, many errors in the logs). Needs about 0.5-1 GB more memory."
  if [ "$ntfy" = true ]; then
    echo "Alerts are sent to ntfy."
  else
    echo "Without ntfy the alerts are only shown in Grafana."
  fi
  if [ "$mode" = local ]; then
    mem_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo 2>/dev/null || true)
  else
    mem_mb=$(ssh -n "${ssh_opts[@]}" "$ssh_user@$ssh_host" "awk '/^MemTotal:/ {print int(\$2 / 1024)}' /proc/meminfo" 2>/dev/null || true)
  fi
  if [[ $mem_mb =~ ^[0-9]+$ ]]; then
    echo "The server has $mem_mb MB of memory$( [ "$mem_mb" -lt 3500 ] && echo ": tight, better leave it off" )."
    monitoring_default=$([ "$mem_mb" -ge 3500 ] && echo Y || echo N)
  else
    monitoring_default=N
  fi
  monitoring=false
  confirm "Set up monitoring?" "$monitoring_default" && monitoring=true

  step "Vault password"
  echo "All passwords and the CA key are stored encrypted with this password"
  echo "(ansible-vault). You need it for every later run: keep it safe."
  echo "Leave empty to have one generated."
  while :; do
    read -rsp "Vault password: " vault_pw || die "No answer (input ended)."; echo
    if [ -z "$vault_pw" ]; then
      vault_pw=$(random_pw); vault_pw_generated=true
      # Shown now, not only at the end: if a later step fails, the vault
      # is already written and can't be opened without it
      echo
      bold "Vault password: $vault_pw"
      echo "Save it now (password manager). Every later run asks for it."
      read -rp "Press Enter when saved. " _ || die "No answer (input ended)."
      break
    fi
    vault_pw_generated=false
    [ ${#vault_pw} -ge 8 ] || { echo "At least 8 characters."; continue; }
    read -rsp "Again: " vault_pw2 || die "No answer (input ended)."; echo
    [ "$vault_pw" = "$vault_pw2" ] && break
    echo "They don't match."
  done
  printf '%s' "$vault_pw" >"$vault_pw_file"

  step "Summary"
  if [ "$mode" = local ]; then
    echo "  Install on:    this machine"
  else
    echo "  Install on:    $ssh_user@$ssh_host (SSH port $ssh_port)"
  fi
  echo "  Server IP:     $server_ip"
  echo "  Gitea:         https://git.$base_domain"
  echo "  Woodpecker CI: https://ci.$base_domain"
  echo "  Admin:         $admin_user <$admin_email>"
  case $backup_type in
    local) echo "  Backups:       nightly to $backup_local_path on the server" ;;
    sftp)  echo "  Backups:       nightly to $backup_sftp_user@$backup_sftp_host:$backup_sftp_path" ;;
    s3)    echo "  Backups:       nightly to $backup_s3_repository" ;;
    *)     echo "  Backups:       off" ;;
  esac
  echo "  ntfy:          $([ "$ntfy" = true ] && echo "https://ntfy.$base_domain" || echo off)"
  echo "  Homepage:      $([ "$homepage" = true ] && echo "https://home.$base_domain" || echo off)"
  echo "  Monitoring:    $([ "$monitoring" = true ] && echo "Grafana at https://grafana.$base_domain" || echo off)"
  confirm "Write the settings and install?" || die "Nothing written."

  # ---- Write settings -------------------------------------------------------
  step "Writing settings"
  host_dir=inventory/host_vars/$host
  [ ! -e "$host_dir/vault.yml" ] || die "$host_dir/vault.yml already exists (but no $hosts_file). Move it away first."
  mkdir -p "$host_dir"

  {
    echo "# Written by install.sh on $(date -I). Edit freely; see hosts.example.yml"
    echo "# and inventory/group_vars/all.yml for more settings."
    echo "all:"
    echo "  children:"
    echo "    ci:"
    echo "      hosts:"
    echo "        $host:"
    if [ "$mode" = local ]; then
      echo "          ansible_connection: local"
      # Modules need the system Python (apt bindings etc.), not the one
      # Ansible itself runs in (maybe .venv)
      echo "          ansible_python_interpreter: /usr/bin/python3"
    else
      echo "          ansible_host: $ssh_host"
      echo "          ansible_user: $ssh_user"
      [ "$ssh_port" = 22 ] || echo "          ansible_port: $ssh_port"
    fi
    # Settings that override inventory/group_vars/all.yml go here, under the
    # host: Ansible ranks group_vars/all.yml above the group "vars:" below
    [ "$ntfy" = true ] || echo "          ntfy_enabled: false"
    [ "$homepage" = true ] || echo "          homepage_enabled: false"
    [ "$monitoring" = false ] || echo "          monitoring_enabled: true"
    if [ -n "$backup_type" ]; then
      echo "          backup_enabled: true"
      echo "          backup_type: $backup_type"
      case $backup_type in
        local) echo "          backup_local_path: '$backup_local_path'" ;;
        sftp)
          echo "          backup_sftp_host: '$backup_sftp_host'"
          echo "          backup_sftp_user: '$backup_sftp_user'"
          echo "          backup_sftp_port: $backup_sftp_port"
          echo "          backup_sftp_path: '$backup_sftp_path'" ;;
        s3) echo "          backup_s3_repository: '$backup_s3_repository'" ;;
      esac
    fi
    echo "      vars:"
    echo "        base_domain: $base_domain"
    echo "        server_ip: $server_ip"
    echo "        gitea_admin_user: $admin_user"
    echo "        gitea_admin_email: '$admin_email'"
  } >"$hosts_file"

  gitea_pw=$(random_pw)
  traefik_pw=$(random_pw)
  traefik_line=$(htpasswd_line admin "$traefik_pw")
  ntfy_pw=$(random_pw)
  grafana_pw=$(random_pw)
  {
    echo "# Written by install.sh on $(date -I). Open with:"
    echo "#   ansible-vault edit $host_dir/vault.yml"
    echo
    echo "gitea_admin_password: '$gitea_pw'"
    echo "woodpecker_agent_secret: '$(openssl rand -hex 32)'"
    echo
    echo "# Postgres: superuser, and the users Gitea and Woodpecker log in with"
    echo "postgres_password: '$(openssl rand -hex 24)'"
    echo "gitea_db_password: '$(openssl rand -hex 24)'"
    echo "woodpecker_db_password: '$(openssl rand -hex 24)'"
    echo
    echo "# Traefik dashboard login: admin / $traefik_pw"
    echo "traefik_dashboard_users: '$traefik_line'"
    if [ "$ntfy" = true ]; then
      echo
      echo "# ntfy: login of the web/phone app (admin / ntfy_admin_password) and the"
      echo "# token senders such as Woodpecker use"
      echo "ntfy_admin_password: '$ntfy_pw'"
      echo "ntfy_publish_token: '$(ntfy_token)'"
    fi
    if [ "$monitoring" = true ]; then
      echo
      echo "# Grafana's own admin (for when Gitea, the usual login, is down)"
      echo "grafana_admin_password: '$grafana_pw'"
    fi
    if [ -n "$backup_type" ]; then
      echo
      echo "# Backup repository password: without it the backups can't be read"
      echo "backup_password: '$backup_pw'"
      if [ "$backup_type" = s3 ]; then
        echo "backup_s3_access_key_id: '$backup_s3_key_id'"
        echo "backup_s3_secret_access_key: '$backup_s3_secret'"
      fi
    fi
  } | ansible-vault encrypt --output "$host_dir/vault.yml" - >/dev/null \
    || die "ansible-vault encrypt failed"
  echo "Written: $hosts_file, $host_dir/vault.yml (encrypted)"
fi

# ---- CA ---------------------------------------------------------------------
ca_dir=inventory/host_vars/$host
[ -d "$ca_dir" ] || ca_dir=inventory/group_vars/ci
if [ ! -f "$ca_dir/ca.yml" ]; then
  step "Private certificate authority"
  scripts/make-ca.sh "$(basename "$ca_dir")" "$base_domain"
fi

# ---- Run --------------------------------------------------------------------
step "Installing (ansible-playbook site.yml)"
# sudo password: only asked if sudo needs one
if [ "$mode" = local ]; then
  sudo_check=(sudo -n true)
  [ "$(id -u)" -ne 0 ] || sudo_check=(true)
else
  read -r ssh_target ssh_port_cfg < <(ansible-inventory --host "$host" 2>/dev/null | python3 -c '
import json, sys
v = json.load(sys.stdin)
print("%s@%s" % (v.get("ansible_user", ""), v.get("ansible_host", "")), v.get("ansible_port", 22))')
  sudo_check=(ssh -n -p "$ssh_port_cfg" -o BatchMode=yes -o ConnectTimeout=10 "$ssh_target" sudo -n true)
fi
if "${sudo_check[@]}" 2>/dev/null; then
  export ANSIBLE_BECOME_ASK_PASS=false
else
  echo "\"BECOME password\" below is the sudo password of the user on the server."
  export ANSIBLE_BECOME_ASK_PASS=true
fi
echo "This takes a few minutes the first time."
if [ "${backup_type:-}" = sftp ]; then
  echo "SFTP backups: the first run stops at the end and prints a line (this"
  echo "server's SSH key) to add to ~/.ssh/authorized_keys on the backup machine."
  echo "Add it, then run ./install.sh again."
fi
ansible-playbook site.yml

# ---- Done -------------------------------------------------------------------
ca_crt=$repo/$base_domain-ca.crt
echo
bold "Done."
echo
echo "Open:  https://git.$base_domain   (Gitea)"
echo "       https://ci.$base_domain    (Woodpecker CI, log in with Gitea)"
[ "$homepage" = false ] || echo "       https://home.$base_domain  (start page with links and status)"
[ "$ntfy" = false ] || echo "       https://ntfy.$base_domain  (notifications)"
[ "$monitoring" = false ] || echo "       https://grafana.$base_domain  (monitoring, log in with Gitea)"
echo "       https://traefik.$base_domain/traefik/dashboard/   (Traefik dashboard)"
echo
echo "Before that, on each computer that uses the server:"
echo "  1. DNS: point the names at $server_ip, e.g. this line in the hosts file"
printf '%s\n' '     (Windows: C:\Windows\System32\drivers\etc\hosts, as administrator):'
names="git.$base_domain  ci.$base_domain"
[ "$homepage" = false ] || names+="  home.$base_domain"
[ "$ntfy" = false ] || names+="  ntfy.$base_domain"
[ "$monitoring" = false ] || names+="  grafana.$base_domain"
echo "       $server_ip  $names  traefik.$base_domain"
echo "  2. Trust the CA certificate $ca_crt"
echo "     (see \"Trusting the CA on clients\" in README.md)."
if [ "$mode" = local ]; then
  echo "     Copy it to your computer first, e.g.:"
  echo "       scp $USER@$server_ip:$ca_crt ."
fi
if [ "$new_setup" = true ]; then
  echo
  bold "Save these now (in a password manager):"
  echo "  Gitea admin:        $admin_user / $gitea_pw"
  echo "  Traefik dashboard:  admin / $traefik_pw"
  [ "$ntfy" = false ] || echo "  ntfy:               admin / $ntfy_pw"
  [ "$monitoring" = false ] || echo "  Grafana admin:      admin / $grafana_pw   (Gitea logins work too)"
  [ -z "$backup_type" ] || echo "  Backup password:    $backup_pw   (keep a copy outside this computer too)"
  if [ "$vault_pw_generated" = true ]; then
    echo "  Vault password:     $vault_pw"
  else
    echo "  Vault password:     the one you typed"
  fi
fi
echo
echo "Logins (everything except the vault password) are in the encrypted vault:"
echo "  ansible-vault view $ca_dir/vault.yml"
echo "Back up inventory/ (settings, vault, CA): without it you can't renew the"
echo "certificate or rerun the setup with the same CA."
