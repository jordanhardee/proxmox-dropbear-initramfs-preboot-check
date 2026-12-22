# proxmox-dropbear-initramfs-preboot-check

Checks whether a Proxmox VE host is safe to reboot into its newest kernel, with remote LUKS unlock over SSH (dropbear-initramfs) still working.

It only reads. It installs, removes and rebuilds nothing.

## Usage

Run it as root on the Proxmox host, after updating and before rebooting:

```sh
bash preboot-check.sh                    # checks the newest installed Proxmox kernel
bash preboot-check.sh <kernel-version>   # checks a specific one
```

It ends with SAFE, PROBABLY SAFE or NOT SAFE TO REBOOT. The exit code is 0 for the first two, 1 for not safe and 2 if it wasn't run as root.

## What it checks

- Half-installed packages, and DKMS modules missing for the new kernel
- Kernel and initramfs files, and free space on `/boot`
- GRUB entries for the new kernel and the current one as a fallback
- Dropbear, your SSH key, cryptsetup, crypttab and the network driver inside the new initramfs
- The early-boot IP settings

## Good to know

- It's written for Proxmox hosts that boot with GRUB and use dropbear-initramfs. Without dropbear it reports failures.
- The output can include your host's IP settings, so check it before posting it publicly.
- It can't guarantee a clean boot. Keep another way to reach the machine if you can.

## License

[GPL-3.0](LICENSE). No warranty. Not affiliated with Proxmox.
