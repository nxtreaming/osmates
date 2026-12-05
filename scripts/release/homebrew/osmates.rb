cask "osmates" do
  version "@VERSION@"
  sha256 "@SHA256@"

  url "https://github.com/osmates/osmates/releases/download/v#{version}/OSMates-#{version}.dmg"
  name "OSMates"
  desc "Linux, Windows and macOS virtual machines that AI agents can drive"
  homepage "https://osmates.com/"

  livecheck do
    url "https://downloads.osmates.com/appcast.xml"
    strategy :sparkle do |items|
      items.find { |item| item.channel.nil? }&.short_version
    end
  end

  auto_updates true
  depends_on arch: :arm64
  # macOS 26 or later; the app's own floor, 26.4, LaunchServices enforces, as the DSL names no minor version.
  depends_on macos: :tahoe

  app "OSMates.app"
  binary "#{appdir}/OSMates.app/Contents/Helpers/osmates"

  # Machines, keys, grants and the audit trail in ~/Library/Application Support/OSMates are never zapped.
  zap trash: [
    "~/Library/Caches/com.osmates.OSMates",
    "~/Library/Caches/com.osmates.OSMates.CLI",
    "~/Library/Caches/com.osmates.OSMates.Worker",
    "~/Library/Caches/OSMates",
    "~/Library/HTTPStorages/com.osmates.OSMates",
    "~/Library/HTTPStorages/com.osmates.OSMates.Daemon",
    "~/Library/Preferences/com.osmates.OSMates.Daemon.plist",
    "~/Library/Preferences/com.osmates.OSMates.plist",
    "~/Library/Preferences/com.osmates.OSMates.Worker.plist",
    "~/Library/Saved Application State/com.osmates.OSMates.savedState",
    "~/Library/Saved Application State/com.osmates.OSMates.Worker.savedState",
  ]
end
