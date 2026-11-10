# Keep tokens out of your machines

Give a machine an API token or password without storing it there. Your Mac keeps the value in the Keychain. The machine holds a placeholder, such as `osm_k3x9...`, which is swapped for the value on HTTPS requests to the hosts you choose. Other hosts get only the placeholder.

The value never enters the machine. If a service echoes it back, the machine gets the placeholder instead.

Agents see placeholders and grants in `vm_info`, but no MCP tool adds, grants or reads a credential.

## Add a credential

This needs [OSMates Pro](editions.md#what-pro-adds).

1. In the library sidebar, select **Credentials**.
2. Click **Add Credential…** in the toolbar.
3. Enter a **Name**, such as `gh`.
4. Enter the **Host**, such as `api.github.com`, and choose how it's **Sent As**.
5. To send it to another host, click **Add Host**.
6. Enter a **Variable**, such as `GH_TOKEN`.
7. Type the token in **Value** and click **Add**.

The app never shows the value again.

In Terminal, pipe the value in:

```sh
printf %s "$GITHUB_TOKEN" | osmates credential add gh --header Authorization --prefix "Bearer " --host api.github.com --basic-host github.com --variable GH_TOKEN
```

This sends the token in the `Authorization` header on `api.github.com`, and as the Basic password on `github.com`, which Git uses.

Use `--query` instead of `--header` for a service that takes the token in a query parameter. The [`credential add` reference](https://osmates.com/docs/cli/credential/add) lists every option.

A host is an exact name. Add `:<port>` for a port other than 443. Wildcards and IP addresses aren't accepted.

## Change a credential

This needs [OSMates Pro](editions.md#what-pro-adds).

1. In **Credentials**, double-click the credential.
2. Change the **Variable**, or turn on **Replace the Value** and type the new one.
3. Click **Save**.

Changing a host asks for the value again. Running machines use the change from their next request.

In Terminal:

```sh
osmates credential change gh --value
osmates credential change gh --variable GITHUB_TOKEN
```

## Grant it to a machine

This needs [OSMates Pro](editions.md#what-pro-adds). Revoking a grant doesn't.

1. In **Credentials**, select the credential and click **Grant…**.
2. Choose the **Machine** and how long it **Lasts**.
3. Click **Grant**.

A grant lasts 24 hours by default. Granting again renews it and keeps the placeholder. **Machine Settings… > Agents** has **Grant a Credential…** too.

In Terminal:

```sh
osmates credential grant gh dev
osmates credential grant gh dev --for 8h
osmates credential grant gh dev --until-stop
```

`--for` takes 1 minute (`1m`) to 30 days (`30d`). `--always` lasts until you revoke it.

The machine's [network access](egress.md#limit-what-a-machine-reaches) must allow each of the credential's hosts, for example with `preset:github`. Granting doesn't change it.

A Linux or macOS machine on Apple's Virtualization framework also needs **Allowed Destinations Only**. If it started Open, [restart it](egress.md#apply-a-network-change) after you switch. A Windows machine, or a Linux machine on OSMates' own engine, works with **Open** too.

With **Open** access, a program using HTTP/3 (QUIC) or its own DNS over HTTPS can bypass OSMates, and the service refuses the placeholder. See [Credential is refused on a machine with Open access](known-issues.md#credential-is-refused-on-a-machine-with-open-access).

Clones keep a grant only with **Clones Keep It** or `--with-clones`. A machine made with the `agent-sandbox` preset never gets one.

## Use it in the machine

Programs started with `osmates vm exec`, `osmates run`, `vm_exec` or `vm_run` get the placeholder in the credential's variable. `osmates code` grants one for Claude Code's or Codex CLI's API key. See [Keep your API key on your Mac](code.md#keep-your-api-key-on-your-mac).

```sh
osmates vm exec dev -- sh -c 'curl -s -H "Authorization: Bearer $GH_TOKEN" https://api.github.com/user'
osmates vm exec dev -- sh -c 'git clone https://x:$GH_TOKEN@github.com/you/private.git'
```

For a program you start yourself, Control-click the machine under the credential and choose **Copy Placeholder**.

OSMates replaces the placeholder only where the credential puts it:

- **Header:** the prefix, then the placeholder, and nothing else.
- **Basic authentication:** the password. You pick the user name.
- **Query:** the parameter's whole value.

A placeholder anywhere else, such as a request body, goes through as it is. The response's `Proxy-Status` header says where it was.

Responses from a granted host arrive uncompressed. Programs that pin a certificate or need HTTP/2 or HTTP/3 fail on that host.

## Trust the OSMates authority

On granted hosts the machine sees an OSMates certificate, so it must trust the OSMates authority. Its key never leaves your Keychain.

- **Windows:** it goes into the local machine's Root store as OSMates authority.
- **Linux:** it goes into the system trust store.
- **macOS:** it waits until an administrator approves it. With someone at the machine's screen, click **Ask an Administrator to Trust It…** in **Machine Settings… > Agents**. The machine shows an administrator prompt, and OSMates waits up to 60 seconds.

In Terminal, `osmates credential trust dev` asks for the same approval.

The authority is also saved as a file for programs with their own trust list:

| System | File |
|---|---|
| Linux | `/etc/osmates/authority.pem` |
| Windows | `C:\ProgramData\OSMates\authority.pem` |
| macOS | `/Library/Application Support/OSMates/authority.pem` |

Programs started with `vm exec` or `run` get `NODE_EXTRA_CA_CERTS` set to that file. Point other tools at it yourself:

- `curl --cacert` with macOS's own curl.
- `REQUESTS_CA_BUNDLE` for Python requests.
- `git config --global http.sslBackend schannel` for Git for Windows.

**Machine Settings… > Agents** shows the machine's trust as **Credential Authority**. A program's start waits up to 30 seconds for it.

## Revoke and remove

Removing a credential deletes its value from your Keychain, and you can't undo it. It's revoked on every machine first.

1. In **Credentials**, select the machine under the credential and click **Revoke**.
2. To remove the credential, select it, click the **Credential** menu in the toolbar and choose **Remove…**.

In Terminal:

```sh
osmates credential revoke gh dev
osmates credential revoke gh --all
osmates credential remove gh
```

A revoke or an expiry applies to the next request, which gets `403` with a `Proxy-Status` header.

The authority stays trusted in the machine after you revoke. Once no credential is granted there, click **Remove the Authority** in **Machine Settings… > Agents**, or run:

```sh
osmates credential trust dev --remove
```

## See what a machine holds

**Machine Settings… > Agents** lists each grant and when it ends. `osmates vm info dev` adds the placeholder, variable and hosts, never the value. The network log shows every request that used a credential, carried a misplaced placeholder or was refused:

```sh
osmates vm logs dev --source egress
```

The [`credential grant` reference](https://osmates.com/docs/cli/credential/grant) lists every option.
