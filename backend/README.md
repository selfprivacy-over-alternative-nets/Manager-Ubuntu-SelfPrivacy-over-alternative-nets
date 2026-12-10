# SelfPrivacy NixOS Backend over Tor

This folder contains the NixOS configuration to deploy a full SelfPrivacy backend accessible via a
Tor hidden service (`.onion` address).

It supports the **two backend deployment methods** from the [main README's scenario
map](../README.md#which-setup-are-you-doing):

- **Method 1 — Ubuntu + VirtualBox** (scenarios **S.A**): scripted, runs the backend inside a
  VirtualBox VM. This is the default, fully-automated path.
- **Method 2 — Native NixOS** (scenarios **S.B / S.C**): import the exported NixOS module directly
  onto a NixOS host — no VM.

The client side (Linux/Android app, browser) is covered in the [main README](../README.md); this
file is only about deploying the backend.

## What This Does

- Deploys the **real** SelfPrivacy GraphQL API (fetched from upstream)
- Configures a Tor hidden service to expose all services via a `.onion` address
- Sets up Redis, Nginx, and all required services
- Runs either in VirtualBox (Method 1) or natively on NixOS (Method 2)

## Integrated Services

The following services are pre-configured and accessible via path-based routing on your .onion address:

| Service | Path | Description |
|---------|------|-------------|
| **SelfPrivacy API** | `/graphql`, `/api` | Core GraphQL and REST API |
| **Prometheus** | `/prometheus` | Monitoring with node-exporter and cAdvisor |
| **Nextcloud** | `/nextcloud` | Personal cloud storage (files, calendar, contacts) |
| **Forgejo** | `/git` | Git server (Gitea fork) |
| **Matrix Synapse** | `/_matrix` | Decentralized chat server |
| **Jitsi Meet** | `/jitsi` | Video conferencing |

### Service Access

After deployment, access services at:
- `https://YOUR_ONION.onion/graphql` - SelfPrivacy GraphQL API
- `https://YOUR_ONION.onion/prometheus` - Prometheus metrics UI
- `https://YOUR_ONION.onion/nextcloud` - Nextcloud (user: admin, pass: see `/var/lib/nextcloud/admin-pass`)
- `https://YOUR_ONION.onion/git` - Forgejo Git server (self-registration enabled)
- `https://YOUR_ONION.onion/_matrix` - Matrix Synapse API (registration enabled)
- `https://YOUR_ONION.onion/jitsi` - Jitsi Meet video conferences

### Note on Email

Email server is **not** included for Tor operation because:
1. .onion addresses cannot have MX DNS records
2. Email federation requires clearnet DNS
3. Most email providers block Tor exit nodes

For private messaging over Tor, use Matrix instead.

## Prerequisites

- Ubuntu/Linux host with VirtualBox installed
- Nix package manager with flakes enabled
- Tor installed on host (for SOCKS5 proxy)

Install Nix if needed:
```bash
curl -L https://nixos.org/nix/install | sh -s -- --daemon
```

Enable flakes in `~/.config/nix/nix.conf`:
```
experimental-features = nix-command flakes
```

## Method 1 — Ubuntu + VirtualBox

### Automatic (one command)

```bash
./build-and-run.sh 2>&1 | tee /tmp/backend-build.log
```

This script:
1. Builds the NixOS system image
2. Creates a VirtualBox VM
3. Installs NixOS with SelfPrivacy backend
4. Starts Tor hidden service
5. Outputs the .onion address

### Manual VirtualBox steps

Do these only if you want to run the VirtualBox install by hand instead of via `build-and-run.sh`.

#### Step 1: Build the NixOS ISO

```bash
nix build .#default
```

This creates `result/iso/nixos-*.iso`.

#### Step 2: Create VirtualBox VM

```bash
VM_NAME="SelfPrivacy-Tor-Test"
VBoxManage createvm --name "$VM_NAME" --ostype Linux_64 --register
VBoxManage modifyvm "$VM_NAME" --memory 2048 --cpus 2 --nic1 nat
VBoxManage modifyvm "$VM_NAME" --natpf1 "ssh,tcp,,2222,,22"
VBoxManage createmedium disk --filename "$HOME/VirtualBox VMs/$VM_NAME/$VM_NAME.vdi" --size 20000
VBoxManage storagectl "$VM_NAME" --name "SATA Controller" --add sata --controller IntelAHCI
VBoxManage storageattach "$VM_NAME" --storagectl "SATA Controller" --port 0 --device 0 --type hdd --medium "$HOME/VirtualBox VMs/$VM_NAME/$VM_NAME.vdi"
VBoxManage storagectl "$VM_NAME" --name "IDE Controller" --add ide
VBoxManage storageattach "$VM_NAME" --storagectl "IDE Controller" --port 0 --device 0 --type dvddrive --medium result/iso/nixos-*.iso
```

#### Step 3: Start VM and Install

```bash
VBoxManage startvm "$VM_NAME" --type headless
```

Wait for boot, then SSH in:
```bash
sshpass -p '' ssh -o StrictHostKeyChecking=no -p 2222 root@localhost
```

Inside VM, install NixOS:
```bash
# Partition disk
parted /dev/sda -- mklabel msdos
parted /dev/sda -- mkpart primary ext4 1MiB 100%
mkfs.ext4 -L nixos /dev/sda1
mount /dev/sda1 /mnt

# Copy config from ISO
mkdir -p /mnt/etc/nixos
cp -r /selfprivacy-config/* /mnt/etc/nixos/

# Install
nixos-install --flake /mnt/etc/nixos#selfprivacy-tor-vm --no-root-passwd

# Reboot
reboot
```

#### Step 4: Remove ISO and Restart

```bash
VBoxManage storageattach "$VM_NAME" --storagectl "IDE Controller" --port 0 --device 0 --type dvddrive --medium emptydrive
VBoxManage startvm "$VM_NAME" --type headless
```

#### Step 5: Get .onion Address

```bash
sshpass -p '' ssh -o StrictHostKeyChecking=no -p 2222 root@localhost cat /var/lib/tor/hidden_service/hostname
```

## Method 2 — Native NixOS (advanced)

Run the backend **directly on a NixOS host**, with no VirtualBox VM (scenarios **S.B / S.C**). Import
the exported module into your own system configuration:

```nix
# flake input:
#   manager.url = "github:selfprivacy-over-alternative-nets/Manager-Ubuntu-SelfPrivacy-over-alternative-nets?dir=backend";
{
  imports = [ manager.nixosModules.default ];   # Tor HS + selfprivacy-api + worker + redis + nginx
  # Required module arg — the SelfPrivacy API package derivation:
  _module.args.selfprivacy-api-package =
    manager.packages.x86_64-linux.selfprivacy-graphql-api;
}
```

Then `sudo nixos-rebuild switch`. Read the `.onion` afterwards with
`sudo cat /var/lib/tor/hidden_service/hostname`.

Notes:
- The module (`nixos/selfprivacy-tor-core.nix`) provides only the core stack. It does **not** bundle
  the full Nextcloud/Forgejo/Matrix/Jitsi service set — those are defined in `flake.nix` for the VM
  and must be added to your own config if you want them.
- There is also `nixosModules.https` (`nixos/selfprivacy-https-core.nix`) for domain-based HTTPS
  instead of Tor.
- The module does not seed an API token; provision one in your own config. The VM's demo token in
  `flake.nix` (`/etc/selfprivacy/secrets.json`) is for testing only.
- This path is exercised mainly by the automated NixOS VM tests — see
  [`selfprivacy-tor-tests`](../../selfprivacy-tor-tests/README.md).

For a native host, run the log/status/`curl` commands below **directly on the host** (drop the
`sshpass -p '' ssh -p 2222 root@localhost` prefix).

## Method 3 — a real computer, from a USB stick that installs by itself (HTTPS, your domain)

The installer image (`packages.x86_64-linux.default`) can install SelfPrivacy on the computer it starts, for **your domain**,
without anything being typed on that computer. The image itself is the same for everybody; what makes it *your* stick is written
onto it afterwards by [dev-dashboard](https://github.com/selfprivacy-over-alternative-nets/dev-dashboard)'s one install line
(`./dash run install --to-usb <USB_STICK_PATH> --domain <YOUR_DOMAIN>`, its `tools/e2e_install_usb.sh`):

| on the stick | what it is for |
|---|---|
| `/sp/domain` | the server's public name. With it there, the live installer starts `sp-install run` at boot (`nixos/sp-autoinstall.nix`) |
| `/sp/authorized_keys` | this install's public key: SSH into the installer and into the installed server by that key only (`nixos/sp-install-key.nix`) |
| `/sp/disk` | `only`: the computer's ONE internal disk is erased without a question, after being shown on its screen for 30 seconds (switching the computer off stops it); a disk's serial number: that disk, the same way (never a name like `sda` — Linux names the disks anew at every start); `ask`, or whenever the stick cannot tell by itself (several disks, no disk with that number): it waits for the disk's name or serial number — from dev-dashboard over SSH, or typed on the screen |
| `/sp/never-erase` | the serial numbers of the disks of the computer that wrote the stick: never offered, never erased |
| `/sp/secrets` | the names of the credentials the stick carries (`CF_TUNNEL_TOKEN`, `WIFI_SSID`, `WIFI_PSK`) |
| one block of 1 MiB after the image | the credentials themselves. The installer writes them onto the server's disk for root only, then overwrites the block with a "used" mark |

`installer/sp-install.sh` does the install: it never offers the stick itself, a USB or removable drive, a memory card, a disk of
the computer that wrote the stick or one under 16 GB; it looks at the disks until two looks agree, again after the 30 seconds, and
once more right before the erase — the chosen disk must still be there under its name, with the size and serial number it had
when it was chosen, or nothing is erased; partitions the chosen disk (UEFI: GPT with an EFI partition, systemd-boot; BIOS: MBR,
GRUB); lays out `/etc/nixos` as on every upstream SelfPrivacy server — `server/` of this repo (upstream's `flake.nix` template,
its `flake.lock`, `deployment.nix`), `nixos/` as `altnet/`, and, never in git, `userdata.json` (the domain, the boot loader,
Nextcloud on), `authorized_keys`, `domain` and `hardware-configuration.nix`; runs `nixos-install --flake /etc/nixos#default`
(upstream's configuration + `nixos/sp-server.nix`: the sources it names are on the stick, the packages come from
cache.nixos.org, so the computer needs its network cable, or the stick's wifi); puts the wifi connection and the tunnel token in
place; marks the stick as used; restarts into the server.
A stick that has done its install holds no credential any more and **never erases a disk again** (to install again, write it
again). A stick that starts the computer it has installed (its firmware prefers the stick) says so and restarts from the disk as
soon as the stick is pulled out.

The installed server: SSH by the install's key only (no password works, on the network or on the screen); NetworkManager
(cable, or the wifi from the stick); its own API token, made on the server at its first start (`/etc/selfprivacy/secrets.json`);
upstream's services as the app turns them on (Nextcloud from the start; Kanidm for the logins; the app's switches rebuild the
system); the ACME module's self-signed certificates (no certificate is ordered: no DNS provider's token is given); with a tunnel
token on the stick, the Cloudflare tunnel as a service (`selfprivacy-cloudflared`, its token in `/etc/selfprivacy/cloudflared.env`,
root only); and the second way in, Tor, unless the install line said `--no-tor` (dev-dashboard req 209, req 214): upstream's
configuration's own setting in our fork of it (`selfprivacy-over-alternative-nets/selfprivacy-nixos-config`, `tor/tor.nix`,
`selfprivacy.tor.enable` = userdata.json `"tor": {"enable"}`, written by the installer from the stick's `/sp/tor`; the app's Server ▸
Settings switches it later). While on: the API at an onion address of its own, its key made on the server when Tor first starts
(`/var/lib/tor/onion/selfprivacy-api`; the same address after every restart and after Tor was off, a new one with a new install),
port 443 handed to a copy of the API's nginx block on `127.0.0.1:7443` only (not 8443, which upstream's OpenConnect VPN takes);
Nextcloud at one of its own (its `onion` setting, on from the stick with Tor) on `127.0.0.1:7444`; each with its own self-signed
certificate for its address (made again when damaged or within 30 days of its end), answering for that address only; no SOCKS port
— Tor never stands in the way of the first way in: without it nginx starts all the same; dev-dashboard's install line proves the
onion through Tor at its end and names it with the app's commands.

**A new house** (`nixos/sp-wifi-prompt.nix`, dev-dashboard req 213): the server tries the cable and every wifi it has saved by
itself; when it has had no internet for 2 minutes (no route, or cache.nixos.org's port 443 not answering), its screen shows the
wifis in range by number (`0`: one not in the list, by its name, such as a hidden one). Pick one and type **its** password (the one
on the router): it is saved for root only, joined by itself after every later start, and an older saved connection of that wifi
goes. Behind the prompt the server keeps looking every minute: when a cable or a known wifi works, the prompt closes by itself and
the screen shows its normal text again. This is the only thing ever typed on the server, and only when it cannot get online by
itself; it needs a screen and a keyboard (read as a US layout). dev-dashboard's `tools/test_wifi_prompt_vm.sh --flake <backend dir>`
tests it in a VM with simulated wifi.

`nix build .#checks.x86_64-linux.server` starts that configuration in a VM for a made-up example.org (Nextcloud
installed, a user made through the API in Kanidm, the login button leading to Kanidm); `bash tests/server_layout.sh` lays
`/etc/nixos` out as the installer does and evaluates it.

What dev-dashboard reads over SSH while the stick installs: `sp-install status` (state, detail, domain, firmware, choice),
`sp-install disks`, `sp-install answer <the disk's name or serial number>`, `sp-install follow [line]` (its last line says how the
install ended and whether the stick could be wiped: `stick=used` or `stick=kept`).

## Viewing Backend Logs

> The commands below assume the **Method 1 (VirtualBox)** VM and reach it over SSH. For a **Method 2
> (native NixOS)** backend, run the same `journalctl` / `systemctl` / `curl` commands directly on the
> host without the `sshpass … ssh` prefix.

### Live API Request Logs

```bash
sshpass -p '' ssh -p 2222 root@localhost journalctl -u selfprivacy-api -f
```

### Nginx Access Logs (see incoming requests)

```bash
sshpass -p '' ssh -p 2222 root@localhost journalctl -u nginx -f
```

### Combined Logs

```bash
sshpass -p '' ssh -p 2222 root@localhost journalctl -u nginx -u selfprivacy-api -f
```

### Check Service Status

```bash
sshpass -p '' ssh -p 2222 root@localhost systemctl status selfprivacy-api
sshpass -p '' ssh -p 2222 root@localhost systemctl status tor
sshpass -p '' ssh -p 2222 root@localhost systemctl status nginx
```

## Recovery Key

The backend stores recovery tokens in Redis. To view/create tokens:

```bash
# SSH into VM
sshpass -p '' ssh -p 2222 root@localhost

# Check Redis for tokens
redis-cli -s /run/redis-sp-api/redis.sock KEYS '*'
```

## VM Management Commands

```bash
# Start VM
VBoxManage startvm "SelfPrivacy-Tor-Test" --type headless

# Stop VM
VBoxManage controlvm "SelfPrivacy-Tor-Test" poweroff

# Check if running
VBoxManage list runningvms

# Delete VM completely
VBoxManage unregistervm "SelfPrivacy-Tor-Test" --delete
```

## Troubleshooting

### Tor not starting
```bash
sshpass -p '' ssh -p 2222 root@localhost journalctl -u tor -n 50
```

### API not responding
```bash
sshpass -p '' ssh -p 2222 root@localhost curl http://127.0.0.1:5050/api/version
```

### Check .onion is accessible
From host (requires Tor SOCKS proxy on port 9050):
```bash
curl --socks5-hostname 127.0.0.1:9050 -k https://YOUR_ONION_ADDRESS.onion/api/version
```

## Adding More Services

The current setup includes the core services listed above. Additional services from [selfprivacy-nixos-config](https://git.selfprivacy.org/SelfPrivacy/selfprivacy-nixos-config) that can be added:

| Service | Notes |
|---------|-------|
| **bitwarden** | Password manager (Vaultwarden) - requires SSO bypass |
| **pleroma** | Fediverse social network - requires SSO bypass |
| **mumble** | Voice chat server - simple to add |
| **hedgedoc** | Collaborative markdown notes |
| **vikunja** | Task/project management |
| **writefreely** | Minimalist blog platform |
| **roundcube** | Webmail client (needs mail server) |
| **ocserv** | VPN server (OpenConnect) |
| **actual** | Budgeting app |

### How to Add Services

1. Edit `flake.nix` in the `selfprivacyTorModule` section
2. Add the service configuration (see existing services as examples)
3. Add Nginx location for path-based routing
4. Add service metadata in `/etc/sp-modules/{service-id}`
5. Rebuild the VM:
   ```bash
   VBoxManage controlvm SelfPrivacy-Tor-Test poweroff
   ./build-and-run.sh
   ```

### Service Configuration Notes

**For Tor operation:**
- All services use HTTPS with a self-signed certificate (install the CA cert to avoid warnings — see main README)
- Path-based routing instead of subdomains (e.g., `/nextcloud` instead of `cloud.example.com`)
- SSO/Kanidm is disabled - services use local authentication
- Registration is enabled for testing purposes

**Service metadata:**
The SelfPrivacy API discovers services from `/etc/sp-modules/{service-id}`. Each file contains JSON with:
- `meta.id`, `meta.name`, `meta.description`
- `meta.svgIcon` - SVG icon for the UI
- `meta.systemdServices` - systemd services to monitor
- `meta.folders` - directories used by the service

See the SelfPrivacy documentation: https://selfprivacy.org/docs/
