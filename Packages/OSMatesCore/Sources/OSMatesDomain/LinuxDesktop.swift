import Foundation

// A desktop OSMates installs on a cloud image in the machine's creation, signed in by itself, for computer use
// (ADR-0136); its screen locks when the person locks it, never when idle (ADR-0215).
public struct LinuxDesktop: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    // The display manager's session.
    public var session: String
    // Installed with the distribution's recommends.
    public var packages: [String]
    // Pinned out at priority -1: the lockers the session recommends after the one it takes.
    public var withoutPackages: [String]
    // What the packages downloaded when measured; the distribution's point releases move it.
    public var packagesDownload: UInt64

    public init(
        id: String, title: String, session: String, packages: [String], withoutPackages: [String],
        packagesDownload: UInt64
    ) {
        self.id = id
        self.title = title
        self.session = session
        self.packages = packages
        self.withoutPackages = withoutPackages
        self.packagesDownload = packagesDownload
    }

    // Xfce 4.20 on X11 under LightDM, with Firefox ESR for the web, and light-locker, the first locker xfce4-session
    // recommends, which locks through LightDM's greeter.
    public static let xfce = LinuxDesktop(
        id: "xfce", title: "Xfce", session: "xfce",
        packages: ["xfce4", "xfce4-terminal", "lightdm", "at-spi2-core", "dbus-user-session", "firefox-esr", "xclip"],
        withoutPackages: ["xfce4-screensaver", "xscreensaver", "mate-screensaver"],
        packagesDownload: 331_225_732)

    public static let marker = "/var/lib/osmates/desktop-installed"
    public static let consolePrefix = "OSMATES-DESKTOP "

    static let aptPinPath = "/etc/apt/preferences.d/osmates-desktop"
    static let lightDMPath = "/etc/lightdm/lightdm.conf.d/50-osmates.conf"
    static let autostartPath = "/etc/xdg/autostart/osmates-desktop-session.desktop"
    static let sessionScriptPath = "/usr/local/lib/osmates/desktop-session"
    static let setUpScriptPath = "/usr/local/lib/osmates/desktop-setup"
    static let setUpUnitName = "osmates-desktop-setup.service"
    static let setUpUnitPath = "/etc/systemd/system/\(setUpUnitName)"
    static let enableScriptPath = "/var/lib/cloud/scripts/per-instance/osmates-desktop"

    // What OSMates' part of the seed writes, in order, with each file's mode. Account names are shell- and INI-safe
    // by the request's rule.
    func files(user: String) -> [(path: String, permissions: String, content: String)] {
        [
            (Self.aptPinPath, "0644", aptPin),
            (Self.lightDMPath, "0644", lightDMConfiguration(user: user)),
            (Self.autostartPath, "0644", Self.autostartEntry),
            (Self.sessionScriptPath, "0755", Self.sessionScript),
            (Self.setUpScriptPath, "0755", setUpScript),
            (Self.setUpUnitPath, "0644", Self.setUpUnit),
            (Self.enableScriptPath, "0755", Self.enableScript),
        ]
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

    static let autostartEntry = """
        [Desktop Entry]
        Type=Application
        Name=OSMates desktop session
        Exec=\(sessionScriptPath)
        NoDisplay=true

        """

    // At each login: toolkits read IsEnabled when an app starts, and D-Bus starts at-spi2-core's bus launcher by name.
    static let sessionScript = """
        #!/bin/sh
        # The X server blanks the screen after 10 minutes by default, and light-locker locks when it does.
        if [ "${XDG_SESSION_TYPE:-x11}" = x11 ] && [ -n "${DISPLAY:-}" ]; then
            xset s off -dpms
        fi
        busctl --user set-property org.a11y.Bus /org/a11y/bus org.a11y.Status IsEnabled b true

        """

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
        panel=/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml
        if [ ! -e "$panel" ]; then
            { mkdir -p "${panel%/*}" && cp /etc/xdg/xfce4/panel/default.xml "$panel"; } || fail panel $?
        fi
        systemctl set-default graphical.target > "$console" 2>&1 || fail target $?
        apt-get clean
        fstrim / > "$console" 2>&1
        { mkdir -p "${marker%/*}" && touch "$marker"; } || fail marker $?
        # osmatesd turns off a guest that has not stopped soon after the line.
        sync
        say installed
        systemctl --no-block poweroff

        """#
    }

    // After cloud-final, so after the person's runcmd. Debian's cloud-final is after multi-user.target, which wants the
    // unit and would order itself after it too: without its own After= on the target every later boot has a cycle.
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
