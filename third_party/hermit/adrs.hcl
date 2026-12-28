description = "Architectural Decision Record tool with an MCP server"
homepage = "https://github.com/joshrotenberg/adrs"
binaries = ["adrs"]
strip = 1

platform "darwin" "amd64" {
  source = "https://github.com/joshrotenberg/adrs/releases/download/v${version}/adrs-x86_64-apple-darwin.tar.xz"
}

platform "darwin" "arm64" {
  source = "https://github.com/joshrotenberg/adrs/releases/download/v${version}/adrs-aarch64-apple-darwin.tar.xz"
}

platform "linux" "amd64" {
  source = "https://github.com/joshrotenberg/adrs/releases/download/v${version}/adrs-x86_64-unknown-linux-gnu.tar.xz"
}

platform "linux" "arm64" {
  source = "https://github.com/joshrotenberg/adrs/releases/download/v${version}/adrs-aarch64-unknown-linux-gnu.tar.xz"
}

version "0.15.0" {
  auto-version {
    github-release = "joshrotenberg/adrs"
  }
}

sha256sums = {
  "https://github.com/joshrotenberg/adrs/releases/download/v0.15.0/adrs-aarch64-unknown-linux-gnu.tar.xz": "addaaa64b79fae6275920afe2a79795be93ced8fd29975cc4cd10dfa1fd25151",
  "https://github.com/joshrotenberg/adrs/releases/download/v0.15.0/adrs-x86_64-unknown-linux-gnu.tar.xz": "30bba3dbe8bc1c4de712d948f3f0f90cf16ec3506103714c0a53505133ae415c",
  "https://github.com/joshrotenberg/adrs/releases/download/v0.15.0/adrs-x86_64-apple-darwin.tar.xz": "be8ad141e7d7a8c588ed3de413fe5b428df80d8ba05120c973f158f95773b517",
  "https://github.com/joshrotenberg/adrs/releases/download/v0.15.0/adrs-aarch64-apple-darwin.tar.xz": "6e5fab5b3fac1eaa8e901b22c97dd4f0c5b33b59af4195fda33c7637cf147e00",
}
