# gitea-woodpecker-stack

Ansible that turns a fresh Linux server into a self-hosted git + CI box:

**Docker → Traefik → Postgres → Gitea → Woodpecker CI**, plus ntfy for
notifications and a Homepage start page, with HTTPS from your own private CA.

> Status: work in progress. Not yet tested end to end.

- Supported servers: Ubuntu 24.04 / 26.04 LTS, Debian 12 / 13 (amd64)
- Everything is pinned to exact versions; a second run changes nothing
- Gitea's built-in container registry is used for images
- Server hardening (firewall, SSH, updates) is **not** done here: that's up to you

## How it fits together

| Name | Service |
|---|---|
| `git.<base_domain>` | Gitea (web, git over HTTPS, container registry) |
| `ci.<base_domain>` | Woodpecker CI, login through Gitea |
| `home.<base_domain>` | Homepage: start page with links, container status, CPU/memory/disk |
| `ntfy.<base_domain>` | ntfy: push notifications (browser, phone), login required |
| `traefik.<base_domain>/traefik/` | Traefik dashboard (password protected) |

All of them go through Traefik on ports 80/443 of the server. The playbook
creates the OAuth app in Gitea that Woodpecker logs in with, and a Gitea token
that every pipeline can use (see [Pipelines: the `gitea_token`
secret](#pipelines-the-gitea_token-secret)).

Gitea and Woodpecker keep their data in one Postgres server (a database and
user each). It has no port on the host: only containers on the internal `db`
Docker network reach it. Minor Postgres updates (18.x) are a version change
in `inventory/group_vars/all.yml` and a re-run; a major update (18 → 19)
needs a dump and restore, which the playbook does not do.

## HTTPS: your own CA

Instead of a public certificate, `scripts/make-ca.sh` creates a small private
certificate authority (CA). The playbook uses it to sign the server's
certificate and renews that automatically. You install the CA's certificate
(`<base_domain>-ca.crt`) once on each client machine; after that, browsers,
git and Docker accept the server without warnings.

The CA can only sign names under your `base_domain` (X.509 name constraints),
so installing it does not let it vouch for any other website.

### Choosing `base_domain`

Use `<name>.internal` (for example `myteam.internal`): `.internal` is reserved
for private networks and will never be a public domain. A domain you own works
too. A single word such as `myteam` does **not** work: browsers reject such
certificates.

## DNS: up to you

Clients must resolve `git.`, `ci.`, `home.`, `ntfy.` and `traefik.<base_domain>`
to the server's IP. Any of these works:

- **Hosts file** on each client (fine for testing):
  ```
  192.0.2.10  git.example.internal  ci.example.internal  home.example.internal  ntfy.example.internal  traefik.example.internal
  ```
  On Windows: `C:\Windows\System32\drivers\etc\hosts`, edited as administrator.
- **Your router's local DNS** (for example UniFi, OpenWrt, Pi-hole).
- Any other DNS server your clients use.

The server itself and its containers resolve these names on their own; you
don't need to set anything up for them.

## Setup

### Quick: the installer

```bash
git clone <this repo> && cd gitea-woodpecker-stack
./install.sh
```

It asks where to install, for the domain, the server's IP and the admin name,
then does everything below for you: generates all passwords into an encrypted
vault, creates the CA, installs Ansible (into `.venv/` in this folder) if you
don't have it, and runs the playbooks. At the end it prints the logins and what
to set up on client machines.

- `./install.sh --remote`: from your computer (Linux, macOS, or Windows with
  WSL) to the server over SSH. It helps set up SSH key login if needed.
- `./install.sh --local`: on the server itself (Ubuntu or Debian). The vault
  and the CA key then live on that server: back up `inventory/` somewhere else.

Running `./install.sh` again re-applies the playbooks with the saved settings
(for example after a `git pull`). Keep `inventory/` (settings, vault, CA): you
need it, and the vault password, for every later run.

### By hand

On your machine (Linux, macOS or WSL) with Ansible installed:

```bash
git clone <this repo> && cd gitea-woodpecker-stack
git config core.hooksPath .githooks        # refuses unencrypted secrets in commits
ansible-galaxy collection install -r requirements.yml

cp inventory/hosts.example.yml inventory/hosts.yml          # edit: server, base_domain, ...
mkdir -p inventory/host_vars/ci1
cp inventory/vault.example.yml inventory/host_vars/ci1/vault.yml   # fill in
ansible-vault encrypt inventory/host_vars/ci1/vault.yml

scripts/make-ca.sh ci1 example.internal     # once: creates the CA
ansible-playbook site.yml
```

The server needs `/srv` (created or mounted) before the first run.

## Trusting the CA on clients

Use the `<base_domain>-ca.crt` that `make-ca.sh` wrote into the repo folder.

### Windows

PowerShell **as administrator** (all users of the PC):

```powershell
Import-Certificate -FilePath .\example.internal-ca.crt -CertStoreLocation Cert:\LocalMachine\Root
```

Without administrator rights (only your user; Windows asks to confirm):

```powershell
Import-Certificate -FilePath .\example.internal-ca.crt -CertStoreLocation Cert:\CurrentUser\Root
```

Edge and Chrome use it right away. Also:

- **Firefox**: if it still warns, set `security.enterprise_roots.enabled` to
  `true` in `about:config`, or import the file under Settings → Certificates.
- **Git for Windows**: use the Windows certificate store:
  `git config --global http.sslBackend schannel`
- **Docker Desktop**: restart it after importing.

To remove it later: `certmgr.msc` → Trusted Root Certification Authorities →
Certificates → `<base_domain> private CA`.

### Linux (Debian/Ubuntu)

```bash
sudo cp example.internal-ca.crt /usr/local/share/ca-certificates/
sudo update-ca-certificates
```

### macOS

```bash
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain example.internal-ca.crt
```

## Pipelines: the `gitea_token` secret

`ci-token.yml` (part of `site.yml`) creates a Gitea access token and stores it
in Woodpecker as the **global secret** `gitea_token`: every repo's pipelines
can use it, for all events. It can push and pull git repos and container
images (scopes `write:repository`, `write:package`).

The token belongs to the bot user `ci-bot`, which the playbook creates. It can
only reach what you give it access to:

- its own namespace (`git.<base_domain>/ci-bot/<image>`)
- repos where you add it as a collaborator with write access
- organizations where it is in a team with write access (repos and packages)

To use your admin account instead, set `ci_token_user` to your
`gitea_admin_user`. Then every pipeline can write to every repo and image on
the server. All settings are in `inventory/group_vars/all.yml` (`ci_token_*`).

```yaml
steps:
  - name: publish
    image: woodpeckerci/plugin-docker-buildx:6.1.2
    settings:
      registry: git.example.internal
      repo: git.example.internal/myorg/myapp
      tags: latest
      username: ci-bot
      password:
        from_secret: gitea_token

  - name: push a tag
    image: alpine/git
    environment:
      GITEA_TOKEN:
        from_secret: gitea_token
    commands:
      - git tag v$CI_PIPELINE_NUMBER
      - git push "https://ci-bot:$GITEA_TOKEN@git.example.internal/myorg/myapp.git" v$CI_PIPELINE_NUMBER
```

The playbook keeps the token and the secret in step: if either is deleted or
the secret's events are changed in the UI, the next run puts them back. To
replace the token, delete it and run the playbook again:

```bash
curl -u <admin> -X DELETE https://git.example.internal/api/v1/users/ci-bot/tokens/woodpecker
```

To get there, the playbook logs in to Woodpecker as your admin through Gitea
the way a browser does, and on the first run it presses "Authorize" on Gitea's
consent page for you. Two-factor authentication on the admin account would
break this.

## Notifications: ntfy

[ntfy](https://ntfy.sh) runs at `https://ntfy.<base_domain>`. Messages are
sent to a *topic* (any name, e.g. `ci`) with a plain HTTP POST; whoever
subscribed to the topic gets them in the browser or the phone app.

Login is required; anonymous visitors can't read or send anything:

- **`admin`** (`ntfy_admin_user`), password `ntfy_admin_password` from the
  vault: for the web app and the phone app. May do everything.
- **`publisher`**: may only send, to any topic, with the token
  `ntfy_publish_token` from the vault. Woodpecker gets it as the global
  secret `ntfy_token`.

Users, rights and the token are written into ntfy's config file from the
inventory; changes made in ntfy's web app to these are overwritten. To change
the admin password, change it in the vault and run the playbook again.

ntfy has its own login screen, so it does not sit behind Traefik's basic auth
like the dashboard: the web and phone apps send their own login with every
request.

### In the browser

Open `https://ntfy.<base_domain>`, log in and subscribe to a topic (e.g.
`ci`). Then, once per browser: **Settings → Background notifications →
enabled**, and allow notifications when the browser asks. Without that,
notifications only show up while the ntfy tab is open.

That part (web push) is delivered through the browser maker's push service
(Google for Chrome/Edge, Mozilla for Firefox), so the **server needs outbound
internet access**. Only "something new for you" goes through them, encrypted;
without internet, notifications still appear while the ntfy tab is open.
Switch web push off with `ntfy_web_push: false`.

### On a phone (Android)

Not tested here yet. In the [ntfy app](https://docs.ntfy.sh/subscribe/phone/):

1. Settings → **Manage certificates** (or "Certificates"): add
   `<base_domain>-ca.crt`. Android apps don't trust CAs installed in the
   system settings unless the app opts in; the in-app import works.
2. Settings → **Manage users**: add `https://ntfy.<base_domain>` with the
   admin login.
3. Subscribe to the topic with "Use another server" → `https://ntfy.<base_domain>`.

The phone needs to reach the server (same network or VPN) and resolve its
names. Away from that network, no messages arrive. iPhones need ntfy.sh as a
relay for instant delivery (`upstream-base-url`), which this setup does not
configure.

### Failed pipelines

Woodpecker has no notification settings of its own: add a step that runs only
when the pipeline failed. Every repo can use the `ntfy_token` secret:

```yaml
steps:
  # ... your steps ...

  - name: notify
    image: curlimages/curl:8.24.0
    environment:
      NTFY_TOKEN:
        from_secret: ntfy_token
    commands:
      - >-
        curl -sS --fail-with-body
        -H "Authorization: Bearer $NTFY_TOKEN"
        -H "Title: $CI_REPO: pipeline #$CI_PIPELINE_NUMBER failed"
        -H "Tags: x"
        -H "Click: $CI_PIPELINE_URL"
        -d "$CI_COMMIT_BRANCH: $CI_COMMIT_MESSAGE"
        https://ntfy.example.internal/ci
    when:
      status: failure
```

Pipeline steps trust the private CA: the agent mounts the server's CA bundle
into each step, and Woodpecker sets `SSL_CERT_FILE`, `CURL_CA_BUNDLE`,
`NODE_EXTRA_CA_CERTS` and `REQUESTS_CA_BUNDLE` to it for tools that bring
their own list.

From anywhere else (scripts, cron jobs, other servers):

```bash
curl -H "Authorization: Bearer tk_..." -d "Disk almost full" https://ntfy.example.internal/server
```

## Start page: Homepage

[Homepage](https://gethomepage.dev) at `https://home.<base_domain>` shows a
link to every service ("Apps": Gitea, Woodpecker, ntfy; below them the
"Infrastructure" that runs them) with its container status (running,
healthy; click the dot for CPU/memory), plus the server's CPU, memory, uptime
and disk use (the system disk, and Docker's data disk if that is a separate
one).

Its config is generated from the inventory on every run; edits on the server
are overwritten. Add your own services with `homepage_extra_services` and
links with `homepage_bookmarks` (in Homepage's own format, see
`inventory/group_vars/all.yml`).

Homepage has no login. By default anyone who reaches the server sees the page
(links and status, no secrets). `homepage_auth: true` puts it behind the
Traefik dashboard's login. Homepage reads Docker through a read-only proxy
(container list and stats only), not the Docker socket itself.

Switch either off with `ntfy_enabled: false` or `homepage_enabled: false`
(the container stops, the data is kept).

## Backups (optional)

Off by default. Switch on with `backup_enabled: true` under your host in
`inventory/hosts.yml` (next to `ansible_host`; or answer yes in the installer) and a `backup_password` in the vault. Backups
use [restic](https://restic.net), which encrypts them, stores each piece of
data only once (thirty nightly backups take little more space than one) and
deletes old ones by a rule.

Every night (`backup_schedule`, default 02:30) the server:

1. dumps the `woodpecker` database,
2. stops Gitea and ntfy, dumps the `gitea` database and copies Gitea's data
   volume (repos, LFS, container registry, attachments, its `app.ini` with
   internal keys) plus Woodpecker's and ntfy's volumes, `/srv/stacks` and the
   certificates into the restic repository, then starts both again: a few
   seconds offline, so everything is saved in one consistent state,
3. deletes old backups: kept are the last 7 daily, 4 weekly and 6 monthly
   (`backup_keep_*`),
4. checks the repository and reads back 2% of it (`backup_check_read_data`).

Where the repository lives (`backup_type`):

| Type | Settings | Notes |
|---|---|---|
| `local` | `backup_local_path` | A folder on the server. Use a second disk or a mounted NAS share: on the system disk it dies with that disk. |
| `sftp` | `backup_sftp_host`, `_user`, `_path`, `_port` | Another machine over SSH. The playbook makes an SSH key for the server and, until the target accepts it, stops and prints the line to add to `~/.ssh/authorized_keys` there. |
| `s3` | `backup_s3_repository`, vault: `backup_s3_access_key_id`, `backup_s3_secret_access_key` | Any S3-compatible storage (Backblaze B2, Wasabi, MinIO, AWS, ...). Format: `s3:https://<endpoint>/<bucket>/<folder>`. |

On the server, as root:

```bash
systemctl start stack-backup          # back up now
journalctl -u stack-backup            # what the last runs did
cat /var/lib/stack-backup/last-success
stack-restic snapshots                # list backups (restic with this server's settings)
```

**Keep a copy of `backup_password` outside the server and outside this
inventory** (password manager). Without it the backups can't be read. The
same goes for `inventory/` itself (settings, vault, CA): it's on your
computer, not in the backup.

### Restoring

`restore.yml` replaces all Gitea and Woodpecker data on a server with a
backup. On a new server (after a lost disk, say):

1. Use the same `inventory/` as before (names, passwords, CA, backup settings).
2. `ansible-playbook site.yml`: a working, empty server. With SFTP it stops
   first and asks you to add the new server's SSH key on the target.
3. `ansible-playbook restore.yml -e restore_confirm=yes`
   (an older backup: `-e restore_snapshot=<id>` from `stack-restic snapshots`).

It loads the database dumps, replaces the volumes' contents, and runs
`site.yml` again at the end so the settings match the restored data. Try a
restore once on a spare VM: a backup you have never restored is a hope, not a
backup.

## Testing with Vagrant (optional)

The playbooks don't care whether the server is a VM or physical. For testing,
`test/vagrant/` creates fresh VMs in VirtualBox (Ubuntu 24.04/26.04,
Debian 12/13); Ansible then treats them like any other server.

On the machine with VirtualBox (for example Windows, with
[Vagrant](https://developer.hashicorp.com/vagrant/install) installed):

1. Copy `test/vagrant/` to a local folder, e.g. `C:\vagrant\gws`.
2. Put the SSH public key Ansible uses into `authorized_key.pub` in that folder
   (from WSL: `cat ~/.ssh/id_ed25519.pub`).
3. `vagrant up ubuntu24` (or `ubuntu26`, `debian12`, `debian13`).

Then, where Ansible runs:

```bash
cp test/vagrant/hosts.vagrant.yml inventory/hosts.yml
mkdir -p inventory/group_vars/ci
cp inventory/vault.example.yml inventory/group_vars/ci/vault.yml   # fill in
ansible-vault encrypt inventory/group_vars/ci/vault.yml
scripts/make-ca.sh ci test.internal
ansible-playbook site.yml --limit ubuntu24      # sudo password: just press Enter
```

Point `git.`, `ci.`, `home.`, `ntfy.` and `traefik.test.internal` at
the VM's IP in your hosts file (e.g. `192.168.56.24`). `vagrant destroy -f
ubuntu24` starts over.

## Planned

- Updating a running installation
- Client setup helpers

## License

MIT
