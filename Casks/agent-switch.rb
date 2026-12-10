cask "agent-switch" do
  version "0.1.0"
  sha256 :no_check # Replace with Agent-Switch.dmg.sha256 when publishing tagged releases

  url "https://github.com/daymanondev/agy-switcher/releases/download/v#{version}/Agent-Switch.dmg"
  name "Agent Switch"
  desc "macOS Menu Bar account switcher and quota tracker for Antigravity, Codex, Claude Code, and Gemini CLI"
  homepage "https://github.com/daymanondev/agy-switcher"

  depends_on macos: ">= :sonoma"

  app "Agent Switch.app"

  zap trash: [
    "~/.config/agy-switcher",
  ]
end
