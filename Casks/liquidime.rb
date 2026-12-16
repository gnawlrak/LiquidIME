cask "liquidime" do
  version "0.3.0"
  sha256 "66c2bb85962fb8f001f8fa40c341e56e7fa1edf562cd768efe5b3faa45250061"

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
