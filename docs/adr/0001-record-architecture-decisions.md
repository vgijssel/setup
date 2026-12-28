# 1. Record architecture decisions

Date: 2026-12-28

## Status

Accepted

## Context

This repository makes durable infrastructure and tooling decisions, and the reasoning behind
them is otherwise scattered across pull requests, commit messages, and `CLAUDE.md`.

ADR Kit (rvdbreemen/adr-kit) was adopted first and removed again. It installs per machine
outside the repository, cannot install its commit gate next to Trunk's `core.hooksPath`, and
asks about its LLM layers again in every new worktree because it stores that answer per checkout.

## Decision

Record architecture decisions as Architecture Decision Records in `docs/adr/`, in Michael
Nygard's format, as described in
[Documenting Architecture Decisions](https://www.cognitect.com/blog/2011/11/15/documenting-architecture-decisions).

Manage them with [adrs](https://github.com/joshrotenberg/adrs), pinned through Hermit as
`bin/adrs`. Claude Code reaches it through the `adrs` MCP server in `.mcp.json`.

## Consequences

- A single pinned binary in the repository provides both the command-line tool and the MCP
  server; nothing installs per machine beyond Hermit.
- The repository stays compatible with adr-tools, so other ADR tooling can read it.
- Nothing enforces decisions at commit time. `bin/adrs doctor` checks the records themselves,
  not the code against them.
