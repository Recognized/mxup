# Homebrew formula template for mxup.
#
# Copy this file into your Homebrew tap repo (e.g. Recognized/homebrew-mxup)
# as Formula/mxup.rb. The release workflow's "homebrew" job will keep `url`
# and `sha256` in sync on every tag push once HOMEBREW_TAP / HOMEBREW_TAP_TOKEN
# are configured in the main repo's settings.
#
# Users then install with:
#   brew install Recognized/mxup/mxup
class Mxup < Formula
  desc "Declarative tmux session manager with reconciliation"
  homepage "https://github.com/Recognized/mxup"
  url "https://github.com/Recognized/mxup/archive/refs/tags/v1.0.1.tar.gz"
  # Stale by construction: this hash covers the release tarball, which contains
  # this file, so it cannot be correct in the commit being tagged. The release
  # workflow rewrites both it and `url` in the tap; here only the version in
  # `url` is meaningful (PackagingTest checks it tracks Mxup::VERSION).
  sha256 "aa5a7b7f1084c27f81636a02e0650cb7de29af2389f6165a37d5d08dd18ac2fb"
  license "MIT"
  head "https://github.com/Recognized/mxup.git", branch: "main"

  depends_on "tmux"
  depends_on "ruby"

  def install
    libexec.install "lib", "bin", "README.md", "LICENSE"
    (bin/"mxup").write <<~SH
      #!/bin/bash
      exec "#{Formula["ruby"].opt_bin}/ruby" -I "#{libexec}/lib" "#{libexec}/bin/mxup" "$@"
    SH
    (bin/"mxup").chmod 0755
  end

  test do
    assert_match "mxup #{version}", shell_output("#{bin}/mxup --version")
  end
end
