# Private desktop updates

The optional distributor runs on a Mac signed into an existing SSH setup. It is separate from the public app. It checks GitHub for stable releases and requires local copies of the matching assets before installation. Never place signing keys, credentials, network addresses or enrollment files in this repository.

For a release tagged vX.Y.Z, stage the public ARM64 Mac ZIP and Linux tarball in `vX.Y.Z/assets/` beneath the configured builds directory. Place the matching privately signed Mac app in `vX.Y.Z/local.zip`. The installed Mac identity must match and Linux requires a previously verified version marker. A private rollout can pin the version and asset digests in the local configuration before publication. A newer published version takes precedence.

Run `python3 fleet.py --dry-run` from the private installation to check the packages. A user LaunchAgent invokes the distributor hourly. Disable the agent with `launchctl bootout gui/$(id -u)/com.srihari.tandem.fleet`. The installer skips busy or unreachable hosts and keeps the previous app beside the installation. Launch failures trigger rollback. Use `python3 -B -m unittest` in this directory for the isolated tests.

Android uses a one-time compatible installer and then checks releases itself when enabled. The optional bootstrap server is temporary, binds only to the configured Tailscale IP and accepts a single peer. Download completion does not establish installation.
