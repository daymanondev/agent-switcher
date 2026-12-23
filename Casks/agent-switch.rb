cask "agent-switch" do
  version "0.1.0"
  sha256 "aa3da7973f1665a6fa8db12df26152cecd3d02852a9728ead5ccc16c49cb6235"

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
