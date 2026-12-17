# Ubuntu Red Team Workstation

A repeatable provisioning script that transforms a fresh Ubuntu Desktop installation into a customized red team workstation. It installs and configures a collection of offensive-security tools, development environments, services, Docker-based platforms, and desktop utilities.

The configuration is based on an Ubuntu 24.04 Desktop reference VM and is intended for **authorized security testing, lab environments, adversary emulation, and security research**.

> [!WARNING]
> **This script makes security-sensitive changes to the operating system.** It enables passwordless `sudo` for the invoking user, enables SSH password authentication, configures automatic desktop login, adds the user to privileged groups (including `docker`), and installs network-facing services. These settings may be unsuitable for shared, exposed, or production systems.
>
> Run it only on a disposable or dedicated VM that you control. Review the script before execution, restrict network access, use strong account passwords, and adjust the resulting configuration to your security requirements. Do not expose the workstation or its services directly to untrusted networks.

## Features

The script provisions the workstation in isolated steps. A failure in one step is reported without preventing later steps from running, and most completed work is safe to re-run.

| Category | What is configured |
|---|---|
| Base system | Ubuntu package updates, build dependencies, common CLI utilities, networking tools, debugging tools, and UTC time zone |
| Offensive security | Metasploit Framework, Empire, Impacket, Responder, CeWL, Evil-WinRM, ffuf, Burp Suite Community, BloodHound CE, Nmap, Hashcat, John the Ripper, ProxyChains, and supporting utilities |
| Adversary emulation platforms | BloodHound CE, VECTR, and LibreChat using Docker Compose |
| Development environments | pyenv with Python 3.13, goenv with Go 1.23.1, PowerShell 7, Ruby, Java, Mono, uv, Poetry, and Ansible |
| Desktop applications | Google Chrome, Firefox, Thunderbird, VS Code with Cline, Windsurf, Antigravity, KeePass2, Flameshot, and Wireshark |
| Services | OpenSSH, Apache, MySQL, Docker Engine, and containerd |
| VMware integration | Open VM Tools, shared-folder configuration, and Xorg configuration for host/guest clipboard compatibility |
| Workstation customization | GNOME settings, terminal profile, desktop launchers, shell aliases, and a curated `~/tools` directory |

The script also installs helper commands for managing the Docker platforms:

- `bloodhound-start`, `bloodhound-stop`, `bloodhound-status`
- `vectr-start`, `vectr-stop`, `vectr-status`
- `librechat-start`, `librechat-stop`, `librechat-logs`

See [Platform access](#platform-access) for service details.

## Repository layout

```text
.
├── README.md
├── setup-red-team-workstation.sh
└── assets/
    └── tools.tar.gz
```

`assets/tools.tar.gz` contains the curated tools directory restored to `~/tools`. Keep this directory alongside the script when provisioning if you want the bundled collection. If the archive is absent, the script attempts to retrieve public upstream equivalents for supported tools.

## Requirements

- A fresh Ubuntu Desktop installation.
- **Ubuntu 24.04 LTS is the reference environment.** The script includes compatibility handling for newer Ubuntu releases, but package availability and third-party installer compatibility can change.
- A normal user account with `sudo` privileges. Do **not** run the script as `root`.
- Internet access for package repositories, source repositories, and tool downloads.
- Docker-compatible system resources for the containerized platforms.
- Recommended VM allocation based on the reference environment: **4 vCPUs, 16 GB RAM, and 95 GB disk**. More disk and memory may be needed depending on which platforms and images are installed.

For the closest match to the reference workstation, use Ubuntu 24.04 Desktop. Newer releases may work, but are not guaranteed to produce an identical environment.

## Installation

1. Install Ubuntu Desktop and create your regular user account.
2. Download or clone this repository into the VM.
3. Open a terminal in the repository directory.
4. Make the script executable and run it as your normal user:

```bash
chmod +x setup-red-team-workstation.sh
./setup-red-team-workstation.sh
```

The script prompts for your `sudo` password near the beginning, then proceeds through the provisioning steps. It is designed to run unattended after sudo authentication.

Provisioning can take **45–90 minutes or longer**, depending on network speed, package availability, and compilation time. Output is also written to:

```text
~/build-vm.log
```

When provisioning finishes, review the output for failed steps and reboot:

```bash
sudo reboot
```

A reboot is required for changes such as group membership, networking, and display-manager configuration to take effect.

## Selective execution and recovery

Each provisioning step runs independently. If one fails, the script records the failure and continues with the remaining steps. Resolve the underlying issue and run the script again, or select only the failed steps.

Run only specific steps:

```bash
ONLY="step_impacket step_burp" ./setup-red-team-workstation.sh
```

Skip selected steps:

```bash
SKIP="step_empire step_librechat" ./setup-red-team-workstation.sh
```

The step names are defined in the `main` function near the end of the script. Use those exact function names with `ONLY` and `SKIP`.

### Failure handling

The script includes several recovery measures:

- Package installation falls back to installing packages individually if a grouped `apt` operation fails.
- Downloads are retried and failures are reported.
- Third-party repositories are configured independently.
- Services are enabled individually.
- Desktop configuration attempts do not stop the entire build when a GNOME schema or active desktop session is unavailable.
- Interrupted source checkouts are detected and recovered where possible.
- Re-running the script is supported; completed configuration is generally detected or safely reapplied.

A successful overall run does not guarantee that every optional package or third-party service is fully operational. Check the log and the final status summary.

## Platform access

The script prepares the following platforms:

| Platform | Local access | Management |
|---|---|---|
| BloodHound CE | URL and generated admin credentials are recorded in `/opt/bloodhound/install-output.txt` | `bloodhound-start`, `bloodhound-stop`, `bloodhound-status` |
| VECTR | `https://localhost:8081` | `vectr-start`, `vectr-stop`, `vectr-status` |
| LibreChat | `http://localhost:3080` | `librechat-start`, `librechat-stop`, `librechat-logs` |

The BloodHound and LibreChat credentials/secrets are generated during setup. VECTR's bundled configuration retains upstream placeholder values; **change them before using VECTR beyond an isolated lab**.

Some Docker images may be pulled during initial setup, while others are pulled when their platform is first started. Initial startup may take several minutes.

## Important configuration notes

This project intentionally reproduces several convenience-oriented settings from its reference VM. Understand these before running it:

- **Passwordless sudo:** creates a sudoers rule granting the invoking user unrestricted passwordless sudo.
- **SSH:** enables the SSH service and password-based authentication. Root SSH login is disabled.
- **Automatic login:** configures the GNOME display manager to log in automatically as the invoking user.
- **Docker access:** adds the user to the `docker` group. Membership in this group effectively grants root-level control of the host.
- **Network services:** enables services including SSH, Apache, MySQL, and Docker-related components. Review listening interfaces and firewall policy.
- **Time zone:** sets the system time zone to UTC.
- **VMware display session:** disables Wayland in GDM and configures Xorg to support VMware host/guest clipboard integration. The change takes effect after reboot.
- **Third-party software:** installs software and adds package repositories from external vendors and upstream projects. Review those sources and their licensing/security practices.

These defaults are intended to make a dedicated lab workstation convenient to use. They are not a hardened baseline. If you need a hardened workstation, edit the relevant steps before execution and remove or change any settings that do not fit your threat model.

## Scope and exclusions

The build focuses on the workstation environment and tooling. It does not reproduce the original lab/course environment.

Intentionally excluded:

- Lab containers and images.
- Course workbook services, update jobs, and related desktop links.
- Lab-specific `/etc/hosts` entries.
- Lab SSH hosts and private keys.
- Branded wallpaper and custom LibreChat branding.
- Claude Code.

Other differences from the reference VM:

- LibreChat receives newly generated secrets.
- Package repositories generally install current available versions; selected tools are pinned to versions or source revisions in the script.
- The Ubuntu installer’s configured package mirror is retained.
- The hostname is not changed.
- Ansible is installed as part of this build.

## Version pins

A number of components are pinned to match the reference environment. Examples include:

- Empire: `v6.3.0`
- Burp Suite Community: `2024.11.2`
- ffuf: `2.1.0`
- uv: `0.10.2`
- Evil-WinRM: `3.9`
- BloodHound CLI: `v0.2.0`
- VECTR: `9.12.1`
- Go: `1.23.1`
- Python: latest available `3.13.x` resolved by pyenv

Additional source commit references and version constants are maintained near the top of `setup-red-team-workstation.sh`. Unpinned packages and third-party repositories may change over time.

## Responsible use

This workstation includes dual-use security tools. Use them only on systems, networks, and applications for which you have explicit authorization. You are responsible for complying with applicable laws, rules of engagement, and the licenses and terms of the included software.

## License and bundled tools

No project-wide license is specified in this repository. The tools bundled in `assets/tools.tar.gz` are third-party projects and binaries and may have their own licenses and redistribution restrictions. Review the relevant upstream licenses and permissions before publishing or redistributing the archive. Do not assume that the presence of a tool in this repository grants permission to redistribute it.

If you intend to make this repository public, consider whether you have permission to publish every bundled executable and whether a `.gitignore`/release process should exclude binaries that are not yours to redistribute.
