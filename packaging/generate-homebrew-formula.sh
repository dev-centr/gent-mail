#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:?version required}"
SUMS_FILE="${2:?SHA256SUMS file required}"

sha_for() {
  local pat="$1"
  awk -v p="$pat" '$2 ~ p { print $1; exit }' "$SUMS_FILE"
}

MAC_ARM_ZIP="gent-mail-${VERSION}-macos-arm64.zip"
LIN_X64_ZIP="gent-mail-${VERSION}-linux-x64.zip"
MAC_ARM_SHA="$(sha_for "$MAC_ARM_ZIP")"
LIN_X64_SHA="$(sha_for "$LIN_X64_ZIP")"

cat <<RUBY
class GentMail < Formula
  desc "Local agent follow-up inbox, HTML report server, and per-harness email bridge"
  homepage "https://github.com/dev-centr/gent-mail"
  version "${VERSION}"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/dev-centr/gent-mail/releases/download/v${VERSION}/${MAC_ARM_ZIP}"
      sha256 "${MAC_ARM_SHA}"
    end
  end

  on_linux do
    on_intel do
      url "https://github.com/dev-centr/gent-mail/releases/download/v${VERSION}/${LIN_X64_ZIP}"
      sha256 "${LIN_X64_SHA}"
    end
  end

  def install
    bin.install "gent-mail"
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/gent-mail --version")
  end
end
RUBY
