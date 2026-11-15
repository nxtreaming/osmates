import Foundation

// The CIDATA drive of an Omarchy installation: the files its loader copies, and OSMates' set-up (ADR-0156).
public struct OmarchyAnswers: Hashable, Sendable {
    public var hostname: String
    public var user: String
    // The Mac user's ID, which the set-up gives the account when free (ADR-0082).
    public var uid: UInt32?
    public var authorizedKeys: [String]
    public var diskSize: UInt64
    // SHA-512-crypt; root's is the console sign-in's, which the set-up locks.
    public var rootPasswordHash: String
    public var userPasswordHash: String

    public init(
        hostname: String, user: String, uid: UInt32? = nil, authorizedKeys: [String] = [], diskSize: UInt64,
        rootPasswordHash: String, userPasswordHash: String
    ) {
        self.hostname = hostname
        self.user = user
        self.uid = uid
        self.authorizedKeys = authorizedKeys
        self.diskSize = diskSize
        self.rootPasswordHash = rootPasswordHash
        self.userPasswordHash = userPasswordHash
    }

    public static let configurationName = "user_configuration.json"
    public static let credentialsName = "user_credentials.json"
    public static let encryptionName = "user_encrypt_installation.txt"
    public static let authorizedKeysName = "authorized_keys"

    public static func newPassword() -> String {
        let characters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<32).map { _ in characters.randomElement(using: &generator) ?? "a" })
    }

    // The live system's getty names another host, so only the installed system's prompt is answered.
    public static func signIn(hostname: String, rootPassword: String) -> ConsoleSignIn {
        ConsoleSignIn(
            prompt: "\(hostname) login:", user: "root", password: rootPassword, command: InstallerAnswers.setUpCommand)
    }

    public var files: [String: String] {
        var files = [
            Self.configurationName: configuration,
            Self.credentialsName: credentials,
            Self.encryptionName: "false\n",
            InstallerAnswers.setUpScriptName: setUpScript,
            CloudInitSeed.installScriptName: CloudInitSeed.installScript(user: user),
        ]
        if !authorizedKeys.isEmpty {
            files[Self.authorizedKeysName] = authorizedKeys.map { $0 + "\n" }.joined()
        }
        return files
    }

    // MARK: - The configurator's files

    static let mebibyte: UInt64 = 1 << 20
    static let espSize: UInt64 = 2 << 30

    // The configurator's layout: a 1 MiB gap, a 2 GiB ESP, then Btrfs up to the backup GPT's last MiB.
    var configuration: String {
        let rootStart = Self.mebibyte + Self.espSize
        let rootSize = diskSize - rootStart - Self.mebibyte
        let partitions: [InstallerJSON] = [
            .object([
                "btrfs": .list([]), "dev_path": .null, "flags": .list([.string("boot"), .string("esp")]),
                "fs_type": .string("fat32"), "mount_options": .list([]), "mountpoint": .string("/boot"),
                "obj_id": .string("ea21d3f2-82bb-49cc-ab5d-6f81ae94e18d"), "size": Self.bytes(Self.espSize),
                "start": Self.bytes(Self.mebibyte), "status": .string("create"), "type": .string("primary"),
            ]),
            .object([
                "btrfs": .list(
                    [("/", "@"), ("/home", "@home"), ("/var/log", "@log"), ("/var/cache/pacman/pkg", "@pkg")].map {
                        .object(["mountpoint": .string($0.0), "name": .string($0.1)])
                    }),
                "dev_path": .null, "flags": .list([]), "fs_type": .string("btrfs"),
                "mount_options": .list([.string("compress=zstd")]), "mountpoint": .null,
                "obj_id": .string("8c2c2b92-1070-455d-b76a-56263bab24aa"), "size": Self.bytes(rootSize),
                "start": Self.bytes(rootStart), "status": .string("create"), "type": .string("primary"),
            ]),
        ]
        let root: InstallerJSON = .object([
            "app_config": .null,
            "archinstall-language": .string("English"),
            "auth_config": .object([:]),
            "audio_config": .object(["audio": .string("pipewire")]),
            "bootloader_config": .object([
                "bootloader": .string("Limine"), "uki": .bool(false), "removable": .bool(false),
            ]),
            "custom_commands": .list([]),
            "omarchy_install": .object([
                "mode": .string("full_disk"),
                "defer_provisioning": .bool(false),
                "target_mount": .string("/mnt"),
                "boot": .object([
                    "esp_mount": .string("/boot"), "esp_path": .string("/EFI/limine"),
                    "efi_binary": .string("limine_aa64.efi"), "enable_fallback": .bool(true),
                ]),
                "storage": .object(["kernel": .string("linux-omarchy")]),
            ]),
            "disk_config": .object([
                "config_type": .string("default_layout"),
                "device_modifications": .list([
                    .object(["device": .string("/dev/vda"), "partitions": .list(partitions), "wipe": .bool(true)])
                ]),
            ]),
            "hostname": .string(hostname),
            "kernels": .list([.string("linux-omarchy")]),
            "network_config": .object(["type": .string("iso")]),
            "ntp": .bool(true),
            "parallel_downloads": .number(8),
            "script": .null,
            "services": .list([.string("sshd")]),
            "swap": .bool(true),
            "timezone": .string("UTC"),
            "locale_config": .object([
                "kb_layout": .string("us"), "sys_enc": .string("UTF-8"), "sys_lang": .string("en_US.UTF-8"),
            ]),
            "mirror_config": .object([
                "custom_repositories": .list([]),
                "custom_servers": .list([.object(["url": .string("https://arm-mirror.omarchy.org/$arch/$repo")])]),
                "mirror_regions": .object([:]),
                "optional_repositories": .list([]),
            ]),
            "packages": .list(
                ["base-devel", "git", "omarchy-keyring", "omarchy-settings", "omarchy", "openssh"].map(
                    InstallerJSON.string)),
            "profile_config": .object(["gfx_driver": .null, "greeter": .null, "profile": .object([:])]),
            "version": .string("3.0.9"),
        ])
        return root.rendered
    }

    var credentials: String {
        InstallerJSON.object([
            "root_enc_password": .string(rootPasswordHash),
            "users": .list([
                .object([
                    "username": .string(user), "enc_password": .string(userPasswordHash), "sudo": .bool(true),
                    "groups": .list([]),
                ])
            ]),
        ]).rendered
    }

    private static func bytes(_ value: UInt64) -> InstallerJSON {
        let sector: InstallerJSON = .object(["unit": .string("B"), "value": .number(512)])
        return .object(["sector_size": sector, "unit": .string("B"), "value": .number(value)])
    }

    // MARK: - OSMates' set-up

    public static let autologinPath = "/etc/sddm.conf.d/autologin.conf"
    // SDDM's Wayland session command, which runs the session's Exec through SDDM's own script.
    public static let sessionCommandPath = "/usr/local/lib/osmates/wayland-session"
    static let sddmSessionScript = "/usr/share/sddm/scripts/wayland-session"
    // logind ends a session with SIGTERM then SIGHUP; sddm-helper handles SIGTERM only, and SDDM reads its death by
    // SIGHUP (1) as HELPER_AUTH_ERROR, which stops Relogin. A SIGHUP ignored at SDDM's start stays so in its children.
    public static let sddmHangUpPath = "/etc/systemd/system/sddm.service.d/osmates-hangup.conf"
    static let sddmHangUp = """
        [Service]
        ExecStart=
        ExecStart=/usr/bin/nohup /usr/bin/sddm

        """

    // uwsm start exits 1 while the last session's units still stop, and SDDM takes 1 for a failed sign-in: no Relogin.
    static func sessionCommand(running script: String = OmarchyAnswers.sddmSessionScript) -> String {
        #"""
        #!/bin/sh
        : "${XDG_RUNTIME_DIR:=/run/user/$(id -u)}"
        export XDG_RUNTIME_DIR
        logger -t osmates-session "session ${XDG_SESSION_ID:-unknown} starts on VT ${XDG_VTNR:-unknown}"
        last_session() {
            systemctl --user list-units --plain --no-legend --state=active,activating,deactivating,reloading \
                graphical-session-pre.target graphical-session.target 'wayland-session@*' 'wayland-session-pre@*' \
                'wayland-session-envelope@*' 'wayland-session-bindpid@*' 'wayland-wm@*' 'wayland-wm-env@*' 2> /dev/null
        }
        waited=0
        while [ "$waited" -lt 30 ] && [ -n "$(last_session)" ]; do
            sleep 1
            waited=$((waited + 1))
        done
        if [ "$waited" -gt 0 ]; then
            left=$(last_session | cut -d ' ' -f 1 | tr '\n' ' ')
            logger -t osmates-session "waited $waited s for the last session's units; left: $left"
        fi
        \#(script) "$@"
        status=$?
        logger -t osmates-session "the session ended with status $status"
        [ "$status" -eq 0 ] || sleep 2
        [ "$status" -ne 1 ] || exit 2
        exit "$status"

        """#
    }

    public static let sudoersPath = "/etc/sudoers.d/90-osmates"
    // Omarchy's switch for its idle lock and screensaver, which `omarchy-toggle-idle` writes.
    public static let stayAwakePath = ".local/state/omarchy/indicators/stay-awake"
    // `omarchy.lock` in `disabledPlugins` turns the shell's lock screen off, so that no command locks, and an
    // `idle.lock` of 0 keeps the idle lock off once stay-awake is toggled off. The file's other settings stay.
    public static let shellSettingsPath = ".config/omarchy/shell.json"
    static let lockPlugin = "omarchy.lock"
    static let shellSettingsProgram =
        #".idle.lock = 0 | .disabledPlugins = ((.disabledPlugins // []) - ["\#(lockPlugin)"]) + ["\#(lockPlugin)"]"#
    // The account's bindings load after Omarchy's, and `hl.unbind` drops one of them.
    public static let bindingsPath = ".config/hypr/bindings.lua"
    public static let lockKeyOff = #"hl.unbind("SUPER + CTRL + L")"#
    // The account's entries replace Omarchy's of the same id; a `when` that fails hides the row.
    public static let menuExtensionPath = ".config/omarchy/extensions/omarchy-menu.jsonc"
    public static let lockRowOff = #"  "system.lock": {"when": "false"},"#
    // The entry goes after the opening brace; the menu's parser drops a comma before a closing one.
    static let menuEntryProgram = "!done && /^[[:space:]]*[{]/ { print; print entry; done = 1; next } { print }"
    // Omarchy's own switch for sleep, which also takes Suspend and Hibernate out of its menu.
    public static let sleepOffPath = "/etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf"
    static let sleepOff = """
        [Sleep]
        AllowSuspend=no
        AllowHibernation=no
        AllowSuspendThenHibernate=no
        AllowHybridSleep=no

        """

    // Each step names itself in its failure line, and the guest stays up after one.
    var setUpScript: String {
        #"""
        #!/bin/sh
        set -u
        console=/dev/hvc0
        here=$(dirname "$0")
        user=\#(CloudInitSeed.shellWord(user))
        uid=\#(uid.map(String.init) ?? "")
        autologin=\#(Self.autologinPath)
        session_command=\#(Self.sessionCommandPath)
        sudoers=\#(Self.sudoersPath)
        marker=\#(LinuxDesktop.marker)

        say() {
            printf '\n\#(LinuxDesktop.consolePrefix)%s\n' "$*" > "$console"
        }

        fail() {
            say "failed $1: exit $2"
            exit "$2"
        }

        as_user() {
            runuser -u "$user" -- "$@"
        }

        # The live system runs from its medium at /run/archiso.
        [ ! -d /run/archiso ] || fail live 1
        say "progress 50"
        sh "$here/\#(CloudInitSeed.installScriptName)" > "$console" 2>&1 || fail agent $?
        say "progress 70"
        if [ -n "$uid" ] && [ "$(id -u "$user")" != "$uid" ] && ! getent passwd "$uid" > /dev/null; then
            usermod -u "$uid" "$user" > "$console" 2>&1 || fail uid $?
        fi
        usermod -a -G render "$user" > "$console" 2>&1 || fail render $?
        session=
        for file in /usr/local/share/wayland-sessions/omarchy.desktop /usr/share/wayland-sessions/omarchy.desktop \
            /usr/share/wayland-sessions/hyprland-uwsm.desktop; do
            if [ -f "$file" ]; then
                session=${file##*/}
                break
            fi
        done
        [ -n "$session" ] || fail session 1
        mkdir -p "${session_command%/*}" || fail session $?
        cat > "$session_command" << 'EOF' || fail session $?
        \#(Self.sessionCommand())EOF
        chmod 0755 "$session_command" || fail session $?
        # Relogin, or a sign-out would leave the account, which has no password, at a login screen it cannot pass.
        { mkdir -p "${autologin%/*}" \
            && printf '[Autologin]\nUser=%s\nSession=%s\nRelogin=true\n\n[Wayland]\nSessionCommand=%s\n' \
                "$user" "$session" "$session_command" > "$autologin"; } \
            || fail autologin $?
        hang_up=\#(Self.sddmHangUpPath)
        { [ -x /usr/bin/sddm ] && [ -x /usr/bin/nohup ] && mkdir -p "${hang_up%/*}" \
            && printf '%s' '\#(Self.sddmHangUp)' > "$hang_up"; } || fail hangup 1
        say "progress 80"
        home=$(getent passwd "$user" | cut -d: -f6)
        # The account has no password to unlock with: no lock screen, idle lock, lock key or menu row, and no sleep.
        stay="$home/\#(Self.stayAwakePath)"
        { as_user mkdir -p "${stay%/*}" && as_user touch "$stay"; } || fail idle $?
        as_user sh -c 'jq "$2" "$1" > "$1.new" && mv "$1.new" "$1"' sh "$home/\#(Self.shellSettingsPath)" \
            '\#(Self.shellSettingsProgram)' > "$console" 2>&1 || fail lock $?
        bindings="$home/\#(Self.bindingsPath)"
        as_user sh -c 'printf "\n%s\n" "$2" >> "$1"' sh "$bindings" '\#(Self.lockKeyOff)' || fail key $?
        menu="$home/\#(Self.menuExtensionPath)"
        as_user sh -c '[ -f "$1" ] || { mkdir -p "${1%/*}" && printf "{\n}\n" > "$1"; }' sh "$menu" || fail menu $?
        as_user sh -c 'awk -v entry="$2" "$3" "$1" > "$1.new" && mv "$1.new" "$1"' sh "$menu" '\#(Self.lockRowOff)' \
            '\#(Self.menuEntryProgram)' > "$console" 2>&1 || fail menu $?
        grep -q '"system.lock"' "$menu" || fail menu 1
        sleep_off=\#(Self.sleepOffPath)
        { mkdir -p "${sleep_off%/*}" && printf '%s' '\#(Self.sleepOff)' > "$sleep_off"; } || fail sleep $?
        systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target \
            > "$console" 2>&1 || fail sleep $?
        systemctl enable sshd.service > "$console" 2>&1 || fail sshd $?
        { printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$user" > "$sudoers" && chmod 0440 "$sudoers"; } || fail sudo $?
        say "progress 90"
        usermod -p '*' "$user" > "$console" 2>&1 || fail password $?
        passwd -l root > "$console" 2>&1 || fail root $?
        { mkdir -p "${marker%/*}" && touch "$marker"; } || fail marker $?
        sync
        say "progress 100"
        say installed
        systemctl --no-block poweroff

        """#
    }
}

// Every string goes through JSONEncoder, so no value can change the document's structure.
enum InstallerJSON: Encodable, Hashable, Sendable {
    case string(String)
    case number(UInt64)
    case bool(Bool)
    case null
    case list([InstallerJSON])
    case object([String: InstallerJSON])

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let text): try container.encode(text)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        case .list(let items): try container.encode(items)
        case .object(let members): try container.encode(members)
        }
    }

    var rendered: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { preconditionFailure("a JSON value always encodes") }
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}
