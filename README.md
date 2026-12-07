# Linux_install

Ubuntu post-install configuration script for setting up a workstation with
development tools and command-line utilities, removing selected unwanted
packages, and applying optional housekeeping.

The script is [`1_post_install_5_3.sh`](./1_post_install_5_3.sh). It currently
reports version 6.0.0.

## What it does

By default, the script:

1. Refreshes APT package indexes and offers to configure required third-party
   repositories for selected software.
2. Simulates and offers a system upgrade.
3. Installs available packages from its manifest, including Python, PowerShell,
   Ghostty, ShellCheck, shfmt, and common command-line utilities.
4. Purges installed packages from its removal manifest, which includes selected
   editors, legacy network tools, desktop applications, and games.
5. Offers housekeeping: APT cache cleanup and a managed 100 MB journald storage
   limit.

Graphical applications are skipped when no graphical session is detected.
Packages unavailable from the active APT repositories are reported and skipped.
UFW and Fail2ban may be installed, but the script does not enable or configure
them. Review the package manifests in the script before running it.

Repository setup is optional and may add Microsoft's PowerShell repository, the
Deadsnakes PPA for Python 3.13 on supported Ubuntu releases, or the Ghostty PPA
on Ubuntu 24.04. The script asks before adding third-party repositories.

## Requirements

- Ubuntu with readable `/etc/os-release` metadata
- Bash and APT utilities (`apt-get`, `apt-cache`, `dpkg`, and `dpkg-query`)
- Root privileges for normal execution

The script requires Ubuntu with complete release metadata and checks for its
required commands before starting package operations. `--help` can be used
without root privileges.

## Usage

From the repository directory:

```bash
sudo ./1_post_install_5_3.sh
```

Confirmation is interactive by default. Review the proposed APT transactions
before accepting them. To preview actions without changing packages,
repositories, or services:

```bash
sudo ./1_post_install_5_3.sh --dry-run
```

Dry-run uses the existing local APT indexes and still writes logs and reports.
For unattended execution, explicitly pass `--yes`:

```bash
sudo ./1_post_install_5_3.sh --yes
```

## Options

| Option | Description |
| --- | --- |
| `--dry-run` | Simulate APT actions without updating indexes or changing packages, repositories, or services. |
| `--yes` | Automatically confirm reviewed operations; required for non-interactive runs. |
| `--interactive` | Use confirmation prompts (the default). |
| `--install-only` | Configure install repositories and install packages; skip upgrades, removals, and housekeeping. |
| `--remove-only` | Purge selected packages only; skip installation, upgrades, repositories, and housekeeping. |
| `--skip-upgrade` | Skip the system upgrade phase. |
| `--skip-repositories` | Do not configure third-party repositories. |
| `--skip-housekeeping` | Skip APT autoclean and journald tuning. |
| `--autoremove` | Offer a separately simulated APT autoremove transaction. Review it carefully; it may remove packages outside the explicit removal manifest. |
| `--rollback-info` | Write advisory recovery notes; this is not a complete rollback. |
| `--log-dir DIR` | Write logs and reports to `DIR` instead of `/var/log/ubuntu-post-install`. |
| `-h`, `--help` | Show usage information. |

For example, to install packages without running an upgrade or configuring
third-party repositories:

```bash
sudo ./1_post_install_5_3.sh --install-only --skip-upgrade --skip-repositories
```

## Safety and output

- APT transactions are simulated before execution. Install, purge, and upgrade
  transactions are blocked if APT proposes removing unapproved packages.
- Autoremove is opt-in and simulated separately.
- Dry-run does not run `apt-get update`; it relies on the local package indexes.
- Logs, a JSON-lines audit trail, and a text report are written to
  `/var/log/ubuntu-post-install` by default. The `latest.log` link points to the
  most recent text log.
- The optional recovery notes summarize recorded package and configuration
  changes but cannot restore the complete previous system state.
