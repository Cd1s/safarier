cask "safarier" do
  version "1.7.0"

  on_arm do
    sha256 "3c12c07ae5e04d68a02a8918fefe0ad70e72ea07c39378e8f3d9c04855e87403"

    url "https://github.com/Cd1s/safarier/releases/download/v#{version}/Safarier-v#{version}-macOS-arm64.zip"
  end
  on_intel do
    sha256 "8abd79d0d133f25f4704f0f87cecd98cfd1b53c1625bb5d44c5a48d2615a6de1"

    url "https://github.com/Cd1s/safarier/releases/download/v#{version}/Safarier-v#{version}-macOS-x86_64.zip"
  end

  name "Safarier"
  desc "Native Safari multi-environment browser with isolated profiles"
  homepage "https://github.com/Cd1s/safarier"

  livecheck do
    url "https://github.com/Cd1s/safarier/releases/latest"
    strategy :github_latest
  end

  # The app downloads and replaces itself from About → Check for Updates…
  auto_updates true
  depends_on macos: :sonoma

  app "Safarier.app"

  uninstall quit: "sh.safarier.app"

  zap trash: [
    "~/.agents/skills/safarier-browser",
    "~/.claude-ifrr/skills/safarier-browser",
    "~/.claude/skills/safarier-browser",
    "~/Library/Application Support/Safarier",
    "~/Library/Caches/sh.safarier.app",
    "~/Library/Cookies/sh.safarier.app.binarycookies",
    "~/Library/HTTPStorages/sh.safarier.app",
    "~/Library/Preferences/sh.safarier.app.plist",
    "~/Library/Saved Application State/sh.safarier.app.savedState",
    "~/Library/WebKit/sh.safarier.app",
  ]

  caveats <<~EOS
    Safarier is ad-hoc signed and not notarized by Apple, so macOS asks for
    confirmation on first launch. If macOS only shows "Open Anyway" in
    System Settings → Privacy & Security, approve it there and open the app again.

    Update with the app's own About → Check for Updates…, or run:
      brew upgrade --cask safarier
  EOS
end
