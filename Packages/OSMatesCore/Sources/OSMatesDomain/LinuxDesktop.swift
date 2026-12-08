import Foundation

// A desktop OSMates installs on a cloud image in the machine's creation, signed in by itself, for computer use
// (ADR-0136, ADR-0234); its screen locks when the person locks it, never when idle (ADR-0215).
public struct LinuxDesktop: Codable, Hashable, Sendable, Identifiable {
    // The desktop, which names its display manager's sign-in and its settings.
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        // Xfce on X11 under LightDM, on Debian.
        case xfce
        // GNOME on Wayland under GDM, on Ubuntu.
        case gnome
    }

    public var id: Kind
    public var title: String
    // The display manager's session.
    public var session: String
    // Installed with the distribution's recommends.
    public var packages: [String]
    // Pinned out at priority -1: recommends the desktop must not take, such as a locker that locks when idle or a
    // first-login set-up that asks for what the seed set.
    public var withoutPackages: [String]
    // What the set-up downloaded when measured, packages and snaps; the distribution's point releases move it.
    public var packagesDownload: UInt64
    // From the set-up boot's start to its `installed` line when measured, its downloads included.
    public var setUpTime: Milliseconds

    public init(
        id: Kind, title: String, session: String, packages: [String], withoutPackages: [String],
        packagesDownload: UInt64, setUpTime: Milliseconds
    ) {
        self.id = id
        self.title = title
        self.session = session
        self.packages = packages
        self.withoutPackages = withoutPackages
        self.packagesDownload = packagesDownload
        self.setUpTime = setUpTime
    }

    // Xfce 4.20 on X11 under LightDM, with Firefox ESR for the web, and light-locker, the first locker xfce4-session
    // recommends, which locks through LightDM's greeter.
    public static let xfce = LinuxDesktop(
        id: .xfce, title: "Xfce", session: "xfce",
        packages: ["xfce4", "xfce4-terminal", "lightdm", "at-spi2-core", "dbus-user-session", "firefox-esr", "xclip"],
        withoutPackages: ["xfce4-screensaver", "xscreensaver", "mate-screensaver"],
        packagesDownload: 331_225_732, setUpTime: .milliseconds(537_000))

    // Ubuntu Desktop's default selection on Wayland under GDM, with Firefox from its snap as Ubuntu ships it, and
    // wl-clipboard for the agent's clipboard. GNOME's first-login set-up would ask for what the seed set. The download
    // is 611,882,730 bytes of packages and 1,123,799,040 of snaps (ADR-0234).
    public static let gnome = LinuxDesktop(
        id: .gnome, title: "GNOME", session: "ubuntu", packages: ["ubuntu-desktop-minimal", "wl-clipboard"],
        withoutPackages: ["gnome-initial-setup"], packagesDownload: 1_735_681_770, setUpTime: .milliseconds(1_283_000))

    public static let marker = "/var/lib/osmates/desktop-installed"
    public static let consolePrefix = "OSMATES-DESKTOP "

    static let aptPinPath = "/etc/apt/preferences.d/osmates-desktop"
    static let lightDMPath = "/etc/lightdm/lightdm.conf.d/50-osmates.conf"
    static let gdmPath = "/etc/gdm3/custom.conf"
    static let autostartPath = "/etc/xdg/autostart/osmates-desktop-session.desktop"
    static let sessionScriptPath = "/usr/local/lib/osmates/desktop-session"
    static let setUpScriptPath = "/usr/local/lib/osmates/desktop-setup"
    static let setUpUnitName = "osmates-desktop-setup.service"
    static let setUpUnitPath = "/etc/systemd/system/\(setUpUnitName)"
    static let enableScriptPath = "/var/lib/cloud/scripts/per-instance/osmates-desktop"

    // What OSMates' part of the seed writes, in order, with each file's mode. Account names are shell- and INI-safe
    // by the request's rule.
    func files(user: String) -> [(path: String, permissions: String, content: String)] {
        [(Self.aptPinPath, "0644", aptPin)] + signIn(user: user) + [
            (Self.autostartPath, "0644", Self.autostartEntry),
            (Self.sessionScriptPath, "0755", Self.sessionScript),
            (Self.setUpScriptPath, "0755", setUpScript),
            (Self.setUpUnitPath, "0644", Self.setUpUnit),
            (Self.enableScriptPath, "0755", Self.enableScript),
        ]
    }

    // GDM's file is gdm3's conffile, which dpkg's --force-confold keeps as the seed wrote it; dconf's profile and
    // database belong to no package.
    private func signIn(user: String) -> [(path: String, permissions: String, content: String)] {
        switch id {
        case .xfce:
            [(Self.lightDMPath, "0644", lightDMConfiguration(user: user))]
        case .gnome:
            [
                (Self.gdmPath, "0644", Self.gdmConfiguration(user: user)),
                (Self.dconfProfilePath, "0644", Self.dconfProfile),
                (Self.gnomeDefaultsPath, "0644", Self.gnomeDefaults),
                ("\(Self.extensionFolder)/metadata.json", "0644", Self.extensionMetadata),
                ("\(Self.extensionFolder)/extension.js", "0644", Self.extensionScript),
            ]
        }
    }

    var aptPin: String {
        """
        Package: \(withoutPackages.joined(separator: " "))
        Pin: version *
        Pin-Priority: -1

        """
    }

    func lightDMConfiguration(user: String) -> String {
        """
        [Seat:*]
        autologin-user=\(user)
        autologin-user-timeout=0
        autologin-session=\(session)

        """
    }

    static func gdmConfiguration(user: String) -> String {
        """
        [daemon]
        AutomaticLoginEnable=true
        AutomaticLogin=\(user)

        """
    }

    // GNOME's documented way to set defaults for every account: a system database the user profile reads under its own.
    static let dconfProfilePath = "/etc/dconf/profile/user"
    static let dconfProfile = """
        user-db:user
        system-db:local

        """

    static let gnomeDefaultsPath = "/etc/dconf/db/local.d/00-osmates"

    // GNOME locks only when the person locks it, never when idle, and never sleeps; toolkits turn their accessibility
    // on for the agent's element tree, as on the other desktops (ADR-0136, ADR-0215). Fedora Workstation's kickstart
    // writes the same.
    static let gnomeDefaults = """
        [org/gnome/desktop/screensaver]
        lock-enabled=false

        [org/gnome/desktop/session]
        idle-delay=uint32 0

        [org/gnome/settings-daemon/plugins/power]
        sleep-inactive-ac-type='nothing'
        sleep-inactive-battery-type='nothing'

        [org/gnome/desktop/interface]
        toolkit-accessibility=true

        """

    // OSMates' GNOME Shell extension (ADR-0146): GNOME tells no program where a window is, so the agent asks the
    // extension, which reads mutter's rectangles through the Meta API extensions are given. In every account's
    // extensions; the session script enables it at each login.
    static let extensionUUID = "window-places@osmates.com"
    static let extensionFolder = "/usr/share/gnome-shell/extensions/\(extensionUUID)"
    static let extensionMetadata = """
        {
          "uuid": "\(extensionUUID)",
          "name": "OSMates Window Places",
          "description": "Tells the OSMates agent where windows are, so the controls it lists come with their place.",
          "shell-version": ["50"]
        }

        """

    // Windows() answers each window's process, title, client and buffer rectangles in mutter's units, and whether it
    // shows on the active workspace, as JSON.
    static let extensionScript = """
        import Gio from 'gi://Gio';
        import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

        const INTERFACE = `<node>
          <interface name="com.osmates.WindowPlaces">
            <method name="Windows">
              <arg type="s" direction="out" name="windows"/>
            </method>
          </interface>
        </node>`;

        const area = (rect) => [rect.x, rect.y, rect.width, rect.height];

        export default class WindowPlaces extends Extension {
            enable() {
                this._object = Gio.DBusExportedObject.wrapJSObject(INTERFACE, this);
                this._object.export(Gio.DBus.session, '/com/osmates/WindowPlaces');
                this._name = Gio.bus_own_name_on_connection(Gio.DBus.session, 'com.osmates.WindowPlaces',
                    Gio.BusNameOwnerFlags.NONE, null, null);
            }

            disable() {
                Gio.bus_unown_name(this._name);
                this._object.unexport();
                this._object = null;
            }

            Windows() {
                const workspace = global.workspace_manager.get_active_workspace();
                return JSON.stringify(global.get_window_actors().map((actor) => {
                    const window = actor.get_meta_window();
                    return {
                        pid: window.get_pid(),
                        title: window.get_title() ?? '',
                        frame: area(window.frame_rect_to_client_rect(window.get_frame_rect())),
                        surface: area(window.get_buffer_rect()),
                        shown: !window.minimized && window.located_on_workspace(workspace),
                    };
                }));
            }
        }

        """

    static let autostartEntry = """
        [Desktop Entry]
        Type=Application
        Name=OSMates desktop session
        Exec=\(sessionScriptPath)
        NoDisplay=true

        """

    // At each login: toolkits read IsEnabled when an app starts, and D-Bus starts at-spi2-core's bus launcher by name.
    // GNOME Shell found OSMates' extension at its start and loads it once it is enabled.
    static let sessionScript = """
        #!/bin/sh
        # The X server blanks the screen after 10 minutes by default, and light-locker locks when it does.
        if [ "${XDG_SESSION_TYPE:-x11}" = x11 ] && [ -n "${DISPLAY:-}" ]; then
            xset s off -dpms
        fi
        busctl --user set-property org.a11y.Bus /org/a11y/bus org.a11y.Status IsEnabled b true
        if command -v gnome-extensions > /dev/null 2>&1; then
            gnome-extensions enable \(extensionUUID)
        fi

        """

    // Xfce's panel asks at its first start whether to take its defaults; dconf compiles GNOME's database once its
    // command is installed. From the next start NetworkManager, netplan's renderer through ubuntu-settings, has the
    // network, and systemd-networkd would take it too through the default network the cloud image's initramfs leaves.
    private var settingsStep: String {
        switch id {
        case .xfce:
            #"""
            panel=/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml
            if [ ! -e "$panel" ]; then
                { mkdir -p "${panel%/*}" && cp /etc/xdg/xfce4/panel/default.xml "$panel"; } || fail panel $?
            fi

            """#
        case .gnome:
            #"""
            dconf update > "$console" 2>&1 || fail settings $?
            systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service \
                > "$console" 2>&1 || fail network $?

            """#
        }
    }

    // Each step names itself in its failure line, and the guest stays up after one.
    var setUpScript: String {
        #"""
        #!/bin/sh
        set -u
        export DEBIAN_FRONTEND=noninteractive
        console=/dev/hvc0
        packages='\#(packages.joined(separator: " "))'
        marker=\#(Self.marker)
        status=/run/osmates-desktop-apt-status

        # The serial getty's prompt and systemd's terminal resets end without a newline.
        say() {
            printf '\n\#(Self.consolePrefix)%s\n' "$*" > "$console"
        }

        fail() {
            say "failed $1: exit $2"
            exit "$2"
        }

        # APT takes the lists lock once, without waiting.
        retry() {
            step=$1
            shift
            tries=1
            until "$@"; do
                code=$?
                [ "$tries" -lt 3 ] || fail "$step" "$code"
                tries=$((tries + 1))
                sleep 30
            done
        }

        # dlstatus counts 0 to 50 of the whole, pmstatus 50 to 100.
        progress() {
            last=-1
            while IFS=: read -r kind _ percent _; do
                case $kind in
                dlstatus) half=0 ;;
                pmstatus) half=50 ;;
                *) continue ;;
                esac
                whole=${percent%%.*}
                case $whole in '' | *[!0-9]*) continue ;; esac
                n=$((half + whole / 2))
                [ "$n" -le 100 ] || n=100
                if [ "$n" -gt "$last" ]; then
                    last=$n
                    say "progress $n"
                fi
            done
        }

        # Without --error-on=any, update exits 0 when a fetch fails for a network reason.
        update_lists() {
            apt-get -q -o Acquire::Retries=3 --error-on=any update > "$console" 2>&1
        }

        install_packages() {
            { apt-get -y -q -o DPkg::Lock::Timeout=600 -o Acquire::Retries=3 -o Dpkg::Options::=--force-confold \
                -o APT::Status-Fd=3 install $packages 3>&1 > "$console" 2>&1; echo $? > "$status"; } | progress
            return "$(cat "$status")"
        }

        # is-active counts active units only; a oneshot apt-daily run is activating until it ends.
        apt_daily_runs() {
            systemctl is-active --quiet apt-daily.service apt-daily-upgrade.service && return 0
            case $(systemctl show -P ActiveState apt-daily.service apt-daily-upgrade.service) in
            *activating* | *reloading*) return 0 ;;
            esac
            return 1
        }

        # For this boot only: the timers run again from the next, and a run already in dpkg finishes.
        systemctl stop apt-daily.timer apt-daily-upgrade.timer || fail apt-daily $?
        waited=0
        while apt_daily_runs && [ "$waited" -lt 900 ]; do
            sleep 5
            waited=$((waited + 5))
        done

        retry update update_lists
        retry install install_packages
        say "progress 100"

        systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target \
            > "$console" 2>&1 || fail sleep $?
        \#(settingsStep)systemctl set-default graphical.target > "$console" 2>&1 || fail target $?
        apt-get clean
        fstrim / > "$console" 2>&1
        { mkdir -p "${marker%/*}" && touch "$marker"; } || fail marker $?
        # osmatesd turns off a guest that has not stopped soon after the line.
        sync
        say installed
        systemctl --no-block poweroff

        """#
    }

    // After cloud-final, so after the person's runcmd. Debian's and Ubuntu's cloud-final are after multi-user.target,
    // which wants the unit and would order itself after it too: without its own After= on the target every later boot
    // has a cycle.
    static let setUpUnit = """
        [Unit]
        Description=OSMates desktop set-up
        After=multi-user.target cloud-final.service network-online.target
        Wants=network-online.target
        ConditionPathExists=!\(marker)

        [Service]
        Type=oneshot
        ExecStart=\(setUpScriptPath)
        TimeoutStartSec=55min

        [Install]
        WantedBy=multi-user.target

        """

    // The first boot's transaction was built before this runs, so the unit starts without waiting for itself.
    static let enableScript = """
        #!/bin/sh
        set -eu
        systemctl daemon-reload
        systemctl enable \(setUpUnitName)
        systemctl start --no-block \(setUpUnitName)

        """
}
