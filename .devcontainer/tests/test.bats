#!/usr/bin/env bats

# Setup function runs before each test
setup() {
  # Get the directory where this test file is located
  TEST_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)"
  DEVCONTAINER_DIR="$(dirname "${TEST_DIR}")"
}

@test "devcontainer .docker-version file exists" {
  [ -f "${DEVCONTAINER_DIR}/.docker-version" ]
}

@test "devcontainer .docker-version file is not empty" {
  [ -f "${DEVCONTAINER_DIR}/.docker-version" ]
  IMAGE=$(cat "${DEVCONTAINER_DIR}/.docker-version")
  [ -n "${IMAGE}" ]
}

@test "devcontainer image passes goss validation" {
  IMAGE=$(cat "${DEVCONTAINER_DIR}/.docker-version")
  # --retry-timeout, because two of these assertions race the container's own startup:
  # `process dockerd: running` and the `Docker Root Dir` exec both need the docker-in-docker
  # feature to have finished starting dockerd, and the entrypoint logs "Failed to start docker,
  # retrying..." for several seconds first. Without it goss samples too early and reports
  # 2 of 117 failed, identically on every attempt, so the task-level retryCount cannot help --
  # each retry is a fresh container that loses the same race. Measured on Docker 29.4.2.
  run docker run --privileged --rm \
    -v "${SETUP_DIR}:/workspaces/setup" \
    "${IMAGE}" \
    bin/exec goss --gossfile ./libs/devenv/goss.yaml validate --retry-timeout 120s --sleep 3s

  echo "Output: ${output}"
  [ "$status" -eq 0 ]
}
