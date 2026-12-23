cask "agent-switch" do
  version "0.2.0"
  sha256 "163bdfd0fe147eb47d10b5a29612c73e0bbe3cc00b98b634039e7af2addc3560"

  url "https://github.com/daymanondev/agent-switcher/releases/download/v#{version}/Agent-Switch.dmg"
  name "Agent Switch"
  desc "macOS Menu Bar account switcher and quota tracker for Antigravity, Codex, Claude Code, and Gemini CLI"
  homepage "https://github.com/daymanondev/agent-switcher"

  depends_on macos: ">= :sonoma"

  app "Agent Switch.app"

  zap trash: [
    "~/.config/agy-switcher",
  ]
end
