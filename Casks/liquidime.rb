cask "liquidime" do
  version "0.3.1"
  sha256 "d8fbfe259072202473d4c1a67128ce7a947e7453863346d769f3565de5999b6a"

  url "https://github.com/gnawlrak/LiquidIME/releases/download/v#{version}/LiquidIME-#{version}.dmg"
  name "LiquidIME"
  desc "Native macOS Chinese input method built on librime and Liquid Glass UI"
  homepage "https://github.com/gnawlrak/LiquidIME"

  depends_on macos: ">= :tahoe"

  input_method "LiquidIME.app"

  caveats <<~EOS
    安装后若需立即启用，请在「系统设置 → 键盘 → 输入法」中添加 LiquidIME，
    或执行：
      "/Library/Input Methods/LiquidIME.app/Contents/MacOS/LiquidInput" --register-input-source
  EOS
end
