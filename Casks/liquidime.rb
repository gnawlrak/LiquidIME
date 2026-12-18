cask "liquidime" do
  version "0.3.2"
  sha256 "a3b7d4ccc991ac53d87244044f76ecc7e492dabd9222fc5c30ff63b48d8ddad3"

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
