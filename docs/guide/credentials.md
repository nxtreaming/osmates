# Keep tokens out of your machines

Give a machine an API token or a password without putting it in the machine. OSMates keeps the value in your Mac's Keychain, the machine gets a placeholder, and OSMates puts the value in its place on the way to the hosts you choose.

## How it works

A credential is a value, the hosts it goes to, and where it goes in a request to each host: a header, Basic authentication's password, or a query parameter.

When you grant a credential to a machine, the machine gets a placeholder such as `osm_k3x9...`. A program in the machine sends the placeholder like the real token. When the request goes to one of the credential's hosts over HTTPS, OSMates replaces the placeholder with the value from your Keychain. A request to any other host carries only the placeholder.

The value never enters the machine. It isn't in its files, its environment, a command's output, `vm info`, MCP results or logs. If the service echoes the value back, OSMates turns it back into the placeholder before the machine sees the response.

Only you manage credentials, from Terminal. Agents see placeholders and grants in `vm_info`, but no MCP tool adds, grants or reads a credential.

## Add a credential

It needs [OSMates Pro](editions.md#what-pro-adds).

Pipe the value in, or type it when asked. It isn't shown as you type.

```sh
printf %s "$GITHUB_TOKEN" | osmates credential add gh --header Authorization --prefix "Bearer " --host api.github.com --basic-host github.com --variable GH_TOKEN
```

This credential goes in the `Authorization` header after `Bearer ` on `api.github.com`, and as Basic authentication's password on `github.com`, which Git uses. Programs find its placeholder in `GH_TOKEN`.

Use `--query` instead of `--header` for a service that takes the token in a query parameter. A host is an exact name. Add `:<port>` for a port other than 443. Wildcards and IP addresses aren't accepted.

To list credentials and where they're granted, or change one:

```sh
osmates credential list
osmates credential change gh --value
osmates credential change gh --variable GITHUB_TOKEN
```

Changing a credential's hosts asks for the value again, so nobody without it can send it to another host. Running machines it's granted to use the new value and hosts from their next request.

## Grant it to a machine

It needs [OSMates Pro](editions.md#what-pro-adds). Revoking a grant doesn't.

```sh
osmates credential grant gh dev
osmates credential grant gh dev --for 8h
osmates credential grant gh dev --until-stop
```

A grant lasts 24 hours unless you say otherwise, from 1 minute (`1m`) to 30 days (`30d`), or `--always`. Granting again renews it and keeps the placeholder. An ended grant stays listed until you revoke it, so requests with its placeholder are refused with a reason.

The machine's [network access](network.md#limit-what-a-machine-reaches) must allow each of the credential's hosts, for example with `preset:github`. Granting never changes the network access:

- A Windows machine, or a Linux machine using OSMates' own engine, works with Open or Allowed Destinations Only.
- A Linux or macOS machine using Apple's Virtualization framework needs Allowed Destinations Only. If it started Open, [restart it](network.md#apply-a-network-change) after you switch.

Clones keep a grant only when you add `--with-clones`. A machine made with the `agent-sandbox` preset never gets one.

## Use it in the machine

Programs that OSMates starts get the placeholder in the credential's variable. This covers `osmates vm exec`, `osmates run`, `vm_exec` and `vm_run`:

```sh
osmates vm exec dev -- sh -c 'curl -s -H "Authorization: Bearer $GH_TOKEN" https://api.github.com/user'
osmates vm exec dev -- sh -c 'git clone https://x:$GH_TOKEN@github.com/you/private.git'
```

A request you write by hand in the machine works the same way. Copy the placeholder from `osmates vm info dev`.

`osmates code` grants a credential for Claude Code's or Codex CLI's API key by itself, and allows the API's host when the machine's allowlist lacks it. The agent's session gets the placeholder too. See [Keep your API key on your Mac](code.md#keep-your-api-key-on-your-mac).

The placeholder is replaced only where the credential puts it:

- In a header, the whole header must be the prefix followed by the placeholder.
- For Basic authentication, the placeholder must be the password. The user name is yours to choose.
- In a query, the parameter must be exactly the placeholder.

A placeholder anywhere else, such as the request body, goes as it is, and the response gets a `Proxy-Status` header that says where it was found.

Responses from a granted host arrive uncompressed. Programs that pin a certificate or need HTTP/2 or HTTP/3 fail on that host.

## Trust OSMates' authority

OSMates presents its own certificate for the granted hosts, so the machine has to trust OSMates' certificate authority. The authority stays on your Mac and its key never leaves the Keychain.

- **Windows** adds the authority to the local machine's Root store, named OSMates authority.
- **Linux** adds it to the system's trust with `update-ca-certificates` or `update-ca-trust`.
- **macOS** keeps it in a file until an administrator approves it. With someone at the machine's screen, run `osmates credential trust dev`. The machine shows an administrator prompt and OSMates waits up to 60 seconds.

The authority is also written to a file for programs with their own trust list:

| System | File |
|---|---|
| Linux | `/etc/osmates/authority.pem` |
| Windows | `C:\ProgramData\OSMates\authority.pem` |
| macOS | `/Library/Application Support/OSMates/authority.pem` |

Programs OSMates starts get `NODE_EXTRA_CA_CERTS` pointing at that file, so Node trusts it. Point other tools at it yourself: `curl --cacert` with macOS's own curl, `REQUESTS_CA_BUNDLE` for Python's requests, and `git config --global http.sslBackend schannel` for Git for Windows.

`osmates vm info dev` shows what the machine says about the authority. A program's start waits up to 30 seconds for the machine to trust it.

## Revoke and remove

```sh
osmates credential revoke gh dev
osmates credential revoke gh --all
osmates credential remove gh
```

A revoked or expired grant takes effect on the next request, which gets `403` with a `Proxy-Status` header. Removing a credential revokes it everywhere first.

The authority stays in a machine's trust after you revoke. To take it out once no credential is granted there:

```sh
osmates credential trust dev --remove
```

## Check what a machine holds

`osmates vm info dev` lists each grant with its placeholder, variable, hosts and end, and never the value. Each request that used a credential, carried a misplaced placeholder or was refused is in the machine's network activity:

```sh
osmates vm logs dev --source egress
```

See also: [Network access](network.md), [Agents](agents.md), [`credential grant` reference](https://osmates.com/docs/cli/credential/grant).
