cask "stat3" do
  version "0.1.0"
  sha256 :no_check # Replace with release SHA-256 via scripts/update-homebrew-cask.sh

  url "https://github.com/stn3-lab/stat3/releases/download/v#{version}/Stat3-#{version}.dmg",
      verified: "github.com/stn3-lab/stat3/"
  name "Stat3"
  desc "Native single-process macOS menu-bar monitor for Apple Silicon"
  homepage "https://github.com/stn3-lab/stat3"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"

  app "Stat3.app"

  caveats <<~EOS
    If this release is ad-hoc signed (not notarized with an Apple Developer ID),
    clear the quarantine attribute once before first launch:
      xattr -dr com.apple.quarantine /Applications/Stat3.app
  EOS

  zap trash: [
    "~/Library/Application Support/Stat3",
    "~/Library/Preferences/com.stn3.stat3.plist",
  ]
end
