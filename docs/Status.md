---
title: Status
release_status: in-development
tags:
  - zrust
  - status
---

> [!WARNING]
> **In development.** This project has no stable release yet.

# Installation

[Get the source on GitHub](https://github.com/pyrlyn/zrust). No verified binary release is published.
Source builds use the pinned `mise` toolchain on macOS arm64 and Linux x86-64;
Windows builds are limited to a subset of tests, not a native compiler executable.
`mise install` prepares build dependencies; it is not a ZRust package installer.

- [Build from source](Build.md) for the supported host setup.
- [Usage](Usage.md) for the installed local compiler and Cargo integration.
- [Future distribution workflow](release.md) for the conditions that must be met before Homebrew or binary installation is available.
