# Keep tokens out of your machines

Give a machine an API token or password without storing it there. Your Mac keeps the value in the Keychain. The machine holds a placeholder, which is swapped for the real value on requests to the hosts you choose.

You manage credentials in Terminal. Agents see placeholders and grants in `vm_info`, but no MCP tool adds, grants or reads a credential.

## How a placeholder works

A credential is a value, the hosts it goes to, and where it goes in a request: a header, the password of Basic authentication, or a query parameter.

A program in the machine sends the placeholder, which looks like `osm_k3x9...`, as if it were the token. On an HTTPS request to one of the credential's hosts, OSMates swaps in the real value. A request to any other host carries only the placeholder.

The value never enters the machine. If a service echoes it back, it's turned into the placeholder again.

## Add a credential

Pipe the value in, or type it when asked. This needs [OSMates Pro](editions.md#what-pro-adds).

```sh
printf %s "$GITHUB_TOKEN" | osmates credential add gh --header Authorization --prefix "Bearer " --host api.github.com --basic-host github.com --variable GH_TOKEN
```

This sends the token in the `Authorization` header on `api.github.com`, and as the Basic password on `github.com`, which Git uses. Programs find the placeholder in `GH_TOKEN`.

- Use `--query` instead of `--header` for a service that takes the token in a query parameter.
- A host is an exact name. Add `:<port>` for a port other than 443. Wildcards and IP addresses aren't accepted.

List or change credentials:

```sh
osmates credential list
osmates credential change gh --value
osmates credential change gh --variable GITHUB_TOKEN
```

Changing the hosts asks for the value again. Running machines use the change from their next request.

## Grant it to a machine

This needs [OSMates Pro](editions.md#what-pro-adds). Revoking a grant doesn't.

```sh
osmates credential grant gh dev
osmates credential grant gh dev --for 8h
osmates credential grant gh dev --until-stop
```

A grant lasts 24 hours by default. Use `--for` with 1 minute (`1m`) to 30 days (`30d`), or `--always`. Granting again renews it and keeps the placeholder.

The machine's [network access](egress.md#limit-what-a-machine-reaches) must allow each of the credential's hosts, for example with `preset:github`. Granting doesn't change it.

- A Windows machine, or a Linux machine on OSMates' own engine, works with **Open** or **Allowed Destinations Only**.
- A Linux or macOS machine on Apple's Virtualization framework needs **Allowed Destinations Only**. If it started Open, [restart it](egress.md#apply-a-network-change) after you switch.

With **Open** access, a program that uses HTTP/3 (QUIC) or its own DNS over HTTPS can reach the host without OSMates. The service then refuses the placeholder. See [Credential is refused on a machine with Open access](known-issues.md#credential-is-refused-on-a-machine-with-open-access).

Clones keep a grant only with `--with-clones`. A machine made with the `agent-sandbox` preset never gets one.

## Use it in the machine

Programs started with `osmates vm exec`, `osmates run`, `vm_exec` or `vm_run` get the placeholder in the credential's variable. `osmates code` grants a credential for Claude Code's or Codex CLI's API key by itself. See [Keep your API key on your Mac](code.md#keep-your-api-key-on-your-mac).

```sh
osmates vm exec dev -- sh -c 'curl -s -H "Authorization: Bearer $GH_TOKEN" https://api.github.com/user'
osmates vm exec dev -- sh -c 'git clone https://x:$GH_TOKEN@github.com/you/private.git'
```

For a program you start yourself, copy the placeholder from `osmates vm info dev`.

OSMates replaces the placeholder only where the credential puts it:

- **Header:** the whole header is the prefix followed by the placeholder.
- **Basic authentication:** the placeholder is the password. You pick the user name.
- **Query:** the parameter is exactly the placeholder.

A placeholder anywhere else, such as a request body, goes through as it is. The response gets a `Proxy-Status` header that says where it was found.

Responses from a granted host arrive uncompressed. Programs that pin a certificate or need HTTP/2 or HTTP/3 fail on that host.

## Trust the OSMates authority

For granted hosts, the machine sees an OSMates certificate, so it has to trust the OSMates certificate authority. The authority's key never leaves your Keychain.

- **Windows:** the authority goes into the local machine's Root store as OSMates authority.
- **Linux:** it goes into the system trust store.
- **macOS:** it waits until an administrator approves it. With someone at the machine's screen, run `osmates credential trust dev`. The machine shows an administrator prompt, and OSMates waits up to 60 seconds.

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

`osmates vm info dev` shows whether the machine trusts the authority. A program's start waits up to 30 seconds for that.

## Revoke and remove

```sh
osmates credential revoke gh dev
osmates credential revoke gh --all
osmates credential remove gh
```

A revoked or expired grant takes effect on the next request. That request gets `403` with a `Proxy-Status` header. Removing a credential revokes it everywhere first.

The authority stays trusted in the machine after you revoke. Once no credential is granted there, remove it:

```sh
osmates credential trust dev --remove
```

## See what a machine holds

`osmates vm info dev` lists each grant with its placeholder, variable, hosts and end time, never the value. The network log shows every request that used a credential, carried a misplaced placeholder or was refused:

```sh
osmates vm logs dev --source egress
```

The [`credential grant` reference](https://osmates.com/docs/cli/credential/grant) lists every option.
