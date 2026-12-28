#!/usr/bin/env bats

setup_file() {
    REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd -P)"
    export REPO_ROOT
    export LINT_TOOLS_ROOT="${REPO_ROOT}"
}

# A scratch repository with bin/lint's sources and the tool configuration; the pinned tools
# still come from this checkout, through LINT_TOOLS_ROOT.
setup() {
    unset LINT_BASE LINT_ALL MOON_PROJECT_SOURCE MOON_TARGET
    cd "${BATS_TEST_TMPDIR}"
    git init --initial-branch=main --quiet
    mkdir -p libs/lint
    cp "${REPO_ROOT}/libs/lint/lint.py" "${REPO_ROOT}/libs/lint/config.toml" libs/lint/
    cp "${REPO_ROOT}/.shellcheckrc" "${REPO_ROOT}/.yamllint.yaml" "${REPO_ROOT}/.isort.cfg" .
}

lint() {
    run "${REPO_ROOT}/bin/python3" libs/lint/lint.py "$@"
    printf '%s\n' "$output"
    [[ "$output" != *"Traceback"* ]]
}

commit() {
    git add -A
    GIT_AUTHOR_NAME="Lint tests" GIT_AUTHOR_EMAIL="lint@example.invalid" \
        GIT_COMMITTER_NAME="Lint tests" GIT_COMMITTER_EMAIL="lint@example.invalid" \
        git -c core.hooksPath=/dev/null -c commit.gpgsign=false commit --quiet -m "$1"
}

@test "lists every tool" {
    lint tools
    [ "$status" -eq 0 ]
    for tool in actionlint black buildifier isort prettier renovate ruff shellcheck taplo vale yamllint; do
        [[ "$output" == *"${tool}"* ]]
    done
}

@test "a project without matching files passes without running the tool" {
    mkdir -p apps/empty
    printf 'nothing to lint\n' > apps/empty/notes.txt
    cd apps/empty
    run "${REPO_ROOT}/bin/python3" ../../libs/lint/lint.py check yamllint
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "yamllint findings fail the check" {
    mkdir -p apps/sample
    printf 'key: one\nkey: two\n' > apps/sample/config.yaml
    lint check yamllint apps/sample
    [ "$status" -ne 0 ]
    [[ "$output" == *"apps/sample/config.yaml:2:1"* ]]
    [[ "$output" == *"key-duplicates"* ]]
}

@test "global and per-tool exclusions apply to explicitly passed files" {
    mkdir -p tmp apps/secret/src/openbao/templates
    printf 'key: one\nkey: two\n' > tmp/config.yaml
    printf 'key: one\nkey: two\n' > apps/secret/src/openbao/templates/config.yaml
    lint check yamllint tmp apps/secret
    [ "$status" -eq 0 ]
}

@test "files ignored by git are never linted" {
    mkdir -p apps/sample
    printf 'generated/\n' > .gitignore
    mkdir -p generated
    printf 'key: one\nkey: two\n' > generated/config.yaml
    lint check yamllint
    [ "$status" -eq 0 ]
}

@test "shellcheck finds extensionless shell scripts by shebang and skips zsh" {
    mkdir -p bin
    printf '#!/usr/bin/env bash\necho $1\n' > bin/tool
    printf '#!/usr/bin/env zsh\necho $1\n' > bin/zsh-tool
    lint check shellcheck bin
    [ "$status" -ne 0 ]
    [[ "$output" == *"In bin/tool line 2"* ]]
    [[ "$output" != *"zsh-tool"* ]]
}

@test "inside a moon task a project skips the files of projects nested in it" {
    mkdir -p third_party/javascript/tools/sample .moon/cache/states
    printf 'key: one\nkey: two\n' > third_party/javascript/tools/sample/config.yaml
    printf '{"project_graph":{"nodes":[{"source":"."},{"source":"third_party"},{"source":"third_party/javascript/tools/sample"}]}}' \
        > .moon/cache/states/workspaceGraph.json
    printf '.moon/cache/\n' > .gitignore
    cd third_party
    MOON_PROJECT_SOURCE=third_party run "${REPO_ROOT}/bin/python3" ../libs/lint/lint.py check yamllint
    [ "$status" -eq 0 ]
    cd javascript/tools/sample
    MOON_PROJECT_SOURCE=third_party/javascript/tools/sample run "${REPO_ROOT}/bin/python3" ../../../../libs/lint/lint.py check yamllint
    [ "$status" -ne 0 ]
}

@test "fix --staged formats and restages fully staged files" {
    mkdir -p apps/sample
    printf 'print("committed")\n' > apps/sample/tool.py
    commit "test: base"
    printf "x  =  {'a':1}\n" > apps/sample/tool.py
    git add apps/sample/tool.py
    lint fix --staged
    [ "$status" -eq 0 ]
    [ "$(git show :apps/sample/tool.py)" = 'x = {"a": 1}' ]
}

@test "fix --staged refuses to restage a file with unstaged changes" {
    mkdir -p apps/sample
    printf 'print("committed")\n' > apps/sample/tool.py
    commit "test: base"
    printf "x  =  1\n" > apps/sample/tool.py
    git add apps/sample/tool.py
    printf "x  =  1\ny  =  2\n" > apps/sample/tool.py
    lint fix --staged
    [ "$status" -ne 0 ]
    [[ "$output" == *"apps/sample/tool.py: formatted, but also has unstaged changes"* ]]
    [ "$(git show :apps/sample/tool.py)" = 'x  =  1' ]
}
