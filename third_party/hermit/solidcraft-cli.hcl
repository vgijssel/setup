description = "Headless CAD runner for SolidCraft command scripts and design files"
homepage = "https://solidcraft.io"
binaries = ["solidcraft-cli"]
test = "solidcraft-cli --version"
strip = 1

# Upstream names the archives macos/linux with ${xarch} (x86_64, aarch64), and ships
# the CLI on its own as well as inside the desktop packages. Take the standalone one:
# the desktop bundle is a GUI app and carries no Linux CI value. Each archive holds a
# single top-level directory, hence strip = 1.
linux {
  source = "https://github.com/tangency-labs/solidcraft/releases/download/v${version}/solidcraft-cli-${version}-linux-${xarch}.tar.gz"
}

darwin {
  source = "https://github.com/tangency-labs/solidcraft/releases/download/v${version}/solidcraft-cli-${version}-macos-${xarch}.zip"
}

# Nightlies are published as GitHub prereleases, so auto-version skips them already.
version "0.70.0" {
  auto-version {
    github-release = "tangency-labs/solidcraft"
  }
}

sha256sums = {
  "https://github.com/tangency-labs/solidcraft/releases/download/v0.70.0/solidcraft-cli-0.70.0-linux-x86_64.tar.gz": "673912e367351a49bf4f58559508be53e22372fbb785bbdb9a438c5c567003ff",
  "https://github.com/tangency-labs/solidcraft/releases/download/v0.70.0/solidcraft-cli-0.70.0-linux-aarch64.tar.gz": "88be6365f720b97118a545456805373cf9fb6390f538cf6041dc90c267381fda",
  "https://github.com/tangency-labs/solidcraft/releases/download/v0.70.0/solidcraft-cli-0.70.0-macos-x86_64.zip": "96006d2e61e2fd974342e363df5917ad669af407e7e0d7b9b412fd4ce4e3356f",
  "https://github.com/tangency-labs/solidcraft/releases/download/v0.70.0/solidcraft-cli-0.70.0-macos-aarch64.zip": "f496d8a68e906b581e2da4fa026b81874cddfd602911191f10bdca5c20e1b202",
}
