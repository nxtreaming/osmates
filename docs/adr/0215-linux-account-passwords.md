---
status: accepted
date: 2026-12-03
---

# ADR-0215: A Linux account takes a password at its creation, which a desktop needs, and the guest gets only its SHA-512-crypt hash

## Context

A beta tester asked why the automatic Linux setup never asks for the account's password. Every Linux account
OSMates makes has SSH keys, a locked password and sudo without one
([ADR-0015](0015-linux-machines-from-cloud-images.md), [ADR-0056](0056-ssh.md),
[ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md)). Its desktops sign in by themselves and keep their
lockers out ([ADR-0136](0136-debian-desktop-creation-with-xfce.md),
[ADR-0156](0156-omarchy-installs-from-its-signed-iso.md), [ADR-0204](0204-more-linux-isos-and-installs-by-hand.md)).
Past a Log Out, GNOME's Super+L, a polkit prompt, which asks root, or a text console, nobody gets back in.

### Where OSMates sets a Linux account up

| Path | Templates | The account comes from | Kind |
| --- | --- | --- | --- |
| Cloud image | `debian-13`, `ubuntu-26.04`, `fedora-44` | cloud-init's `users` from the NoCloud seed | server |
| Cloud image and a set-up boot | `debian-13-desktop` | the same seed, in the creation's boot | desktop |
| Template for agents | `agent-linux` | the same seed, then sealed; jobs make it ([ADR-0162](0162-template-for-agents.md)) | template |
| Disk image | `linux` | the same seed, when the image runs cloud-init | server |
| Omarchy's ISO | `omarchy` | archinstall's `user_credentials.json` on a CIDATA disc | desktop |
| Ubuntu Server's ISO | `ubuntu-26.04-server-iso` | autoinstall's `user-data`, which the installed system's cloud-init applies | server |
| Anaconda's ISOs | `fedora-44-server-iso`, `centos-stream-10-iso` | the kickstart's `user` | server |
| Anaconda's ISO | `fedora-44-workstation-iso` | the kickstart's `user` | desktop |
| Agama's ISO | `opensuse-leap-16.0-iso` | the profile's `user` | server |
| By hand | `linux-iso` | the distribution's installer, which asks | the person's |
| Import | `linux-import` | the account the disk has | not set up |
| Clone, template, pull | any | a new instance of the source's seed | the source's |

FreeBSD's account comes from nuageinit ([ADR-0207](0207-windows-server-and-freebsd-on-the-engine.md)); it is not Linux
and keeps its keys alone.

### What each installer takes

- cloud-init's `users` (`cloudinit/distros/__init__.py`, `create_user`, on its main branch): `hashed_passwd` is set on
  a new account and on one that exists, `passwd` on a new one only, and `lock_passwd`, true by default, locks the
  password last. With `lock_passwd: false` and no password given, an account that exists keeps the one it has,
  unlocked. Its schema documents `mkpasswd --method=SHA-512 --rounds=500000`. `chpasswd` expires what it sets unless
  `expire` is false.
- Subiquity: `identity.password` takes a crypt hash, but `identity` sets no user ID, so ADR-0173 gives the installed
  system the seed's account in `user-data`.
- Kickstart (pykickstart): `user --password=<hash> --iscrypted`, `--groups`, and `--lock` without a password.
- Agama: `user.password` with `hashedPassword: true`.
- Omarchy: `enc_password` in `user_credentials.json`, SHA-512-crypt, and `sudo: true`, which adds the account to
  `wheel`.
- Debian's installer is not used: Debian comes from its cloud image (ADR-0173 point 2).

### What SSH does once the account has a password

OpenSSH's sshd takes a password by default: `PasswordAuthentication` and `KbdInteractiveAuthentication` are both yes,
and keyboard-interactive asks PAM for the password where `UsePAM` is on. sshd keeps the first value it reads, and
each system below includes `/etc/ssh/sshd_config.d/*.conf` before its own settings.

- cloud-init leaves `PasswordAuthentication` as the image has it unless `ssh_pwauth` is set ("Default: leave the value
  unchanged", its schema). `ssh_pwauth: false` writes `PasswordAuthentication no` and nothing else
  (`cc_set_passwords`): `KbdInteractiveAuthentication` stays as the image has it.
- Debian 13's cloud image: its build turns `#PasswordAuthentication yes` into `PasswordAuthentication no` in
  `sshd_config` (debian-cloud-images, `config_space/13/scripts/DEBIAN/11-misc`, for every vendor), and Debian's
  `sshd_config` has `KbdInteractiveAuthentication no`.
- Ubuntu's cloud images: livecd-rootfs writes `PasswordAuthentication no` to
  `/etc/ssh/sshd_config.d/60-cloudimg-settings.conf`, after cloud-init's `50-cloud-init.conf` so that `ssh_pwauth`
  still wins.
- Fedora 44's cloud image: cloud-init 25.3's `/etc/cloud/cloud.cfg` has `ssh_pwauth: false`, which writes
  `PasswordAuthentication no`, and Fedora's `50-redhat.conf` has `KbdInteractiveAuthentication no`.
- Subiquity: `allow-pw` defaults to true when `ssh.authorized-keys` is empty, as ADR-0173's answers leave it with the
  keys in `user-data`, and becomes the installed system's `ssh_pwauth`.
- Anaconda: the kickstart's `user` has no SSH option, and `rootpw --allow-ssh` is root's alone. Fedora's and CentOS
  Stream's `50-redhat.conf` leaves `PasswordAuthentication` at its default.
- Agama: the profile's `user` has nothing for sshd. openSUSE Leap 16.0's `/usr/etc/ssh/sshd_config` has `UsePAM yes`
  and leaves both at their defaults.
- Omarchy: archinstall has no SSH option. Arch's `99-archlinux.conf` has `KbdInteractiveAuthentication no` and
  `UsePAM yes`, and leaves `PasswordAuthentication` at its default.

### Hashing on a Mac

- macOS's `crypt(3)` writes DES only, and its LibreSSL `openssl passwd` has no `-6`.
- OSMates already links musl 1.2.5's `crypt_sha512.c` unchanged as `CMuslCrypt` (ADR-0156), MIT. It hashes keys of up
  to 256 bytes at 1,000 to 9,999,999 rounds; at 500,000 it took 0.15 s on this Mac built with `-O2`.
- The OpenSSL in `ThirdParty` builds libcrypto for libtpms. libcrypto has no crypt function: `openssl passwd`'s
  SHA-crypt is code of its command-line tool.
- yescrypt is the default for new passwords on Debian 11, Ubuntu 22.04, Fedora 35 and Arch, through libxcrypt
  (LGPL-2.1). Openwall's reference code is BSD-licensed; nothing here carries it. Every libxcrypt and glibc system also
  verifies `$6$`.
- Hashing in the guest, from cloud-init's `chpasswd` with `type: text` or a kickstart's `--plaintext`, puts the plain
  text in the seed, in `/var/lib/cloud/instance/user-data.txt` and in `/root/original-ks.cfg`.

### What depends on the account

- The guest agent runs as root and uses no sudo. Programs in the guest call `sudo osmates-agent host` (ADR-0131), and
  coding agents in a machine run sudo unattended ([ADR-0163](0163-coding-agent-machines.md)). Cloud images give their
  own default user sudo without a password too.
- Desktop programs need the account's session at every start ([ADR-0041](0041-programs-on-the-users-desktop.md),
  ADR-0136 point 10). OSMates types a password only into macOS and Windows ([ADR-0034](0034-signing-in.md)).
- Xfce 4.20's Lock Screen calls libxfce4ui's `xfce_screensaver_lock`: the session's `LockCommand`, a screensaver's
  D-Bus service, then `xdg-screensaver`, `xscreensaver-command` and `light-locker-command`. Debian 13's
  `xfce4-session` recommends `light-locker | xfce4-screensaver | xscreensaver | mate-screensaver`. light-locker locks
  through LightDM's greeter, by command, and 5 seconds after the X screensaver starts.
- polkit takes an administrator from `sudo` on Debian and Ubuntu and from `wheel` on Fedora, CentOS and Arch.
  openSUSE's asks for root.

## Decision

1. **Which accounts take one.** `MachineTemplate.takesPassword` is true for every Linux template OSMates sets up from
   a catalog image, an installer's ISO or a disk image, and false for `agent-linux`, `linux-iso`, `linux-import` and
   FreeBSD. `needsPassword` is true for a Linux desktop: `debian-13-desktop`, `omarchy` and
   `fedora-44-workstation-iso`. A server's password is optional; an empty one is none.
2. **What the password is for.** The lock screen, polkit's prompts and a sign-in at the console; SSH takes keys alone
   (point 7). A desktop signs its account in by itself at every start, and sudo takes no password (`NOPASSWD:ALL`), as
   before: agents use the desktop from its start, programs in the guest and coding agents run sudo unattended, and
   OSMates keeps no Linux password to type.
3. **The request.** The password is the request's `password`, as for macOS and Windows: the creator's Password and
   Verify, `osmates vm create --password-stdin` and `vm_create`'s `password`. It is never an argument on a command
   line. OSMates types no Linux password, so any character goes but a control character
   (`passwordHasControlCharacter`), within the 256 bytes of UTF-8 the hash covers (`passwordTooLong`). A desktop
   without one is refused with `passwordRequired`.
4. **The hash.** osmatesd hashes the password as the creation begins, with musl's SHA-512-crypt at 500,000 rounds and
   16 characters of salt from the system's random generator: `$6$rounds=500000$<salt>$<hash>`. The plain text is
   in no Keychain item, record, file or log; the creation's record already drops the request's password.
5. **Where the hash goes, and when it leaves.** While the creation runs, `password-hash`, mode 0600, keeps it in the
   staging bundle for a Resume; the machine joins the library without it. The creation's first seed carries the hash,
   or an installer's answer disc in its place. A desktop's set-up boot and an installation give the guest its password
   before the machine joins the library, and its seed is then written again without the hash. A server's guest takes
   it at its first boot: the configuration's `seedHoldsPassword` keeps every start from writing that seed again until
   the guest agent's first answer, which writes it without the hash. No seed written again carries a hash, and a
   running machine keeps reading the seed it started with. The configuration keeps `account.hasPassword`.
6. **Each installer's own form.**
   - cloud-init: the first seed's account has `lock_passwd: false`, `hashed_passwd` and `groups` with the image's admin
     group. A seed written again, at a start or for a clone, has `lock_passwd: false` and no hash. An account without a
     password has the seed of ADR-0015, word for word.
   - Ubuntu Server: the installed system's `user-data` has that account, and there is no `identity`.
   - Anaconda: `user --name=<name> --uid=<id> --shell=/bin/bash --groups=wheel --iscrypted --password=<hash>`, and
     `--lock` without one.
   - Agama: the hash with `hashedPassword: true`, and `!` without one.
   - Omarchy: the person's hash is the account's `enc_password`, which the set-up keeps. Root has a random password
     for the console sign-in, which the set-up locks.
7. **SSH.** Keys alone, with a password or without: the person's keys and the machine's key (ADR-0056), as the
   official cloud images and Ubuntu's installer keep it when keys are given. Each path adds only what its default
   needs to stay there:
   - a cloud image: nothing; the seed sets no `ssh_pwauth`, and each catalog image keeps its own
     `PasswordAuthentication no`;
   - a disk image, whose sshd is unknown: with a password, the seed's `ssh_pwauth: false`. Without one the seed has no
     `ssh_pwauth`. The person's user-data may set it otherwise, as any key of theirs (ADR-0090);
   - Ubuntu Server: `allow-pw: false`, as ADR-0173 has it;
   - Anaconda, Agama and Omarchy: with a password, the set-up writes `/etc/ssh/sshd_config.d/10-osmates.conf` with
     `PasswordAuthentication no` and `KbdInteractiveAuthentication no`, relabeled where SELinux is on, since their sshd
     would take it. Without one it writes nothing, as before.
8. **An administrator to polkit.** With a password the account joins the image's admin group, `sudo` or `wheel`
   (`MachineTemplate.adminGroup`). A disk image, whose system is unknown, and openSUSE get none.
9. **The screen.** A desktop's screen locks when the person locks it, never when idle, and the machine never sleeps;
   the lock screen and the login screen take the password.
   - Debian 13 Desktop: the APT pin keeps out the lockers after light-locker, Debian's first choice, which installs. The
     session script keeps the X screensaver off, so light-locker locks on Lock Screen alone.
   - Omarchy: the lock plugin, Super+Ctrl+L and the menu's Lock row are as Omarchy ships them; stay-awake, an
     `idle.lock` of 0 and Omarchy's sleep switch keep the screen from locking or sleeping by itself.
   - Fedora Workstation: `lock-enabled=false` and `idle-delay=0` keep GNOME from locking by itself, and Super+L
     locks.
10. **Clones.** A clone keeps the password its source's guest has, and its seed carries no hash. A source whose guest
    never took its password gives its clone none: the hash stays in the source's seed, as the person's user-data stays
    behind.
11. **Existing machines.** Nothing changes: their accounts have no password. The guide shows `passwd` in the guest.
    A clone of such a machine locks it again at its first boot, as cloud-init's default does, and `sudo passwd -u`
    unlocks it.
12. **Sign-in.** `vm sign-in` and `vm password` refuse Linux, and say that OSMates keeps no Linux password.

## Consequences

- The creator shows Password and Verify for these Linux systems: Required for a desktop, Optional for a server.
- An agent that creates a desktop through `vm_create` chooses its password, which its transcript then holds, as for
  Windows.
- A desktop's creation begun before this change, which has no hash, fails at its set-up with `passwordRequired`.
- The plain text never reaches the guest. The hash stays where the guest's root alone reads it: `/etc/shadow`,
  cloud-init's cache of the instance (`obj.pkl`), Subiquity's `/var/log/installer` and Anaconda's `/root/*-ks.cfg`.
  cloud-init's `user-data.txt` loses it at the first boot that reads a seed written again.
- A server's first seed keeps the hash until its first agent answer, and an image without cloud-init or the agent keeps
  it until the machine is deleted. That first start takes the guest agent and name servers its creation wrote; the
  agent then updates itself (ADR-0040), and the guest's DNS goes through it.
- A revert to a snapshot taken before a server's first start sets the account up again without its password, since
  no seed carries the hash after that start; `passwd` sets one.
- Each password check in the guest costs about 0.15 s. SSH refuses passwords on every machine from the catalog, and
  a disk image's seed turns `PasswordAuthentication` off, so a machine on a bridged network takes no guesses over it.
  The one remainder is a disk image whose sshd takes keyboard-interactive through PAM, as openSUSE's does: cloud-init
  documents no key for it, so the image keeps taking the password that way.
- After an automatic sign-in, GNOME's login keyring stays locked until the password unlocks it.
- Debian 13 Desktop's set-up downloads light-locker with Xfce.

## Alternatives

- **The plain text to the guest**, through `chpasswd` with `type: text`, `plain_text_passwd` or `--plaintext`: it
  stays in the seed and in the guest's copies of its answers, and `chpasswd` expires it by default.
- **yescrypt**: a second implementation to carry, or libxcrypt under the LGPL, for a hash that only the guest's root
  reads once the guest has it. A later `passwd` in the guest uses the system's default.
- **OpenSSL**: libcrypto has no crypt function; its command-line tool's code is not a library.
- **SHA-512-crypt written on CryptoKit**: crypto code of OSMates' own, which ADR-0156 ruled out.
- **The scheme's default 5,000 rounds**: about 1.5 ms a guess on this Mac, where cloud-init documents 500,000.
- **The password in the Keychain**, for `vm sign-in` on Linux: OSMates keeps no Linux password.
- **No automatic sign-in on a desktop**: agents would meet the login screen at every start, and nothing could pass it.
- **sudo with the password**: `sudo osmates-agent host` and coding agents would stop at a prompt.
- **Subiquity's `identity`**: it sets no user ID (ADR-0173).
- **SSH with the password too**, through `ssh_pwauth: true`, `allow-pw: true` and `PasswordAuthentication yes`:
  a machine on a bridged network would take password guesses, which no official cloud image or Ubuntu's installer
  allows when keys are given, and the keys already reach every machine.
- **A password for the template for agents**: jobs make it, and its clones are agents' throwaway machines.
- **`KbdInteractiveAuthentication no` on a disk image too**, in a drop-in like the installers' set-ups write: a change
  to the person's image beyond cloud-init's documented `ssh_pwauth`.

## Amendments

- Point 9 is amended by [ADR-0234](0234-ubuntu-desktop-from-the-cloud-image.md) on 2026-12-06: Ubuntu 26.04 LTS Desktop
  takes Fedora Workstation's dconf defaults, so GNOME locks on Super+L alone and never when idle; GDM's greeter and the
  lock screen take the password, and the account is in `sudo`.
