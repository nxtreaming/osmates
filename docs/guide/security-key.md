# Use a security key in a machine

Give a Windows or Linux machine on OSMates' own engine a security key for passkeys and two-step sign-ins.

## Turn the key on

1. Shut the machine down.
2. Open **Machine Settings… > Devices**.
3. Turn on **Security Key**.

The key is in the machine from its next start.

In Terminal:

```sh
osmates vm set <machine> --security-key
```

## Confirm a sign-in

A site in the machine asks for the key, and the machine window shows a sheet with the site's name.

1. Check the site and the account.
2. Click **Create Passkey** or **Sign In**. With several accounts, choose one first.
3. Confirm with Touch ID or your Mac's password.

Click **Cancel** to refuse. The sheet closes by itself after 30 seconds.

Each sign-in asks you. Agents can't confirm it, and neither can the guest.

An SSH key made with `no-touch-required` signs without asking you. So does a login set up with pam_u2f's `userpresence=0`.

## Erase the key from the guest

A security key reset in Windows or Linux erases the key's passkeys. The sheet asks you first.

## Turn the key off

Turning the key off erases its passkeys. Sites can't sign in with them anymore.

1. Shut the machine down.
2. Open **Machine Settings… > Devices**.
3. Turn off **Security Key** and click **Turn Off and Erase**.

In Terminal:

```sh
osmates vm set <machine> --no-security-key
```

## Limits

- Only Windows machines and Linux machines on OSMates' own engine have the key.
- The key's passkeys stay with the machine on this Mac. A copy of the machine on another Mac can't use them.
- A clone starts without the key. Turn it on for the clone to give it a new one.
- Deleting the machine erases its passkeys.
- Snapshots don't hold the key. Reverting a snapshot keeps the passkeys as they are.
- The key holds up to 500 passkeys.
- The key has no PIN. Touch ID or your Mac's password protects it.
