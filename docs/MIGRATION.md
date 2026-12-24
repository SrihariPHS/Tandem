# Moving from the earlier Tandem

The new app is called **Tandem**, like the old one, so installing it in the same folder replaces the old app. To keep both for a while, rename the old one first. The new Tandem has its own settings folder (`Tandem 2`, or `~/.config/tandem-2` on Linux) and port (48800), so the two do not get in each other's way. It never reads or changes the old settings.

1. Install the new Tandem on one computer and add your phone.
2. Use it for a while. The old one stays available at port 48480.
3. When you're happy, turn off the old one yourself: quit its app, and run `tandem-node uninstall` if you installed the service.

**To go back**, quit the new Tandem. Nothing else is needed. The earlier source is on `main`.

## What changes

| Before | Now |
|---|---|
| One household key that opened everything | Each device allowed separately, and removable |
| Plain HTTP and unencrypted video on the local network | Tailscale only, with the picture encrypted twice |
| Separate Mac, node, companion and viewer programs | One app |
| Installer commands and addresses | Scan a code |

## Not carried over yet

- **Mirroring an Android phone by USB cable.** The new app shares a phone over Tailscale instead. For a cable, keep the earlier Tandem or use scrcpy.
- **The PocketDeck phone companion and `tandemctl` phone commands.** They are separate programs, and the new Tandem does not touch them.
