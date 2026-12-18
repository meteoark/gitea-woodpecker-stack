# gitea-woodpecker-stack

Ansible that turns a fresh Linux server into a self-hosted git + CI box:

**Docker → Traefik → Postgres → Gitea → Woodpecker CI**, with HTTPS from your own private CA.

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
| `traefik.<base_domain>/traefik/` | Traefik dashboard (password protected) |

All three go through Traefik on ports 80/443 of the server. The playbook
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

Clients must resolve `git.`, `ci.` and `traefik.<base_domain>` to the server's
IP. Any of these works:

- **Hosts file** on each client (fine for testing):
  ```
  192.0.2.10  git.example.internal  ci.example.internal  traefik.example.internal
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

Point `git.test.internal`, `ci.test.internal` and `traefik.test.internal` at
the VM's IP in your hosts file (e.g. `192.168.56.24`). `vagrant destroy -f
ubuntu24` starts over.

## Planned

- Backups of Gitea data
- Updating a running installation
- Client setup helpers

## License

MIT
