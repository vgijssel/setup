---
description: Run the linter and fix all reported issues
---

It's IMPORTANT that lint and formatting configuration stays global: tool configuration in each tool's own file at the repository root, path exclusions in `libs/lint/config.toml`, and the tasks in `.moon/tasks/tasks.yml` and the root `moon.yml`. Never add per-project lint configuration.
Run `moon run :format`, then the `lint_*` tasks (for example `moon run :lint_shellcheck :lint_yamllint`, or every tool with `for t in $(bin/lint tools); do echo ":lint_$t"; done | xargs moon run`) to collect a list of linting issues in the codebase. 
Review the output and fix all the reported issues. 
Create a task for each category of issues and fix each category one by one. 
After you have fixed a category, run the failing `lint_*` tasks again to ensure that the issues have been resolved before moving on to the next category.