<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# Installing CLIO

The installation guide is [docs/INSTALLATION.md](docs/INSTALLATION.md): install
paths (Homebrew, standard, user install, Docker), first-time provider
configuration, verification, uninstallation, troubleshooting, and
platform-specific notes all live there.

The short version:

```bash
git clone https://github.com/SyntheticAutonomicMind/CLIO.git
cd CLIO && sudo ./install.sh
clio --new
```

CLIO requires Perl 5.32+ and standard Unix tools. `./check-deps` checks what
your machine has; [docs/DEPENDENCIES.md](docs/DEPENDENCIES.md) lists the
requirements.