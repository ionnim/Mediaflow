# Security Policy

## Reporting a Vulnerability

If you find a security issue in Mediaflow, please **do not** open a public GitHub issue.

Use [GitHub private vulnerability reporting](https://github.com/ionnim/Mediaflow/security/advisories/new) if enabled. If unavailable, request a private contact channel without posting sensitive details.

Helpful things to include:

- A short description of the issue and its impact
- Reproduction steps if you have them
- The version (Settings → bottom of the screen) and OS version

## Scope

In scope:

- The Mediaflow app code in this repository
- Anything that could leak credentials, tokens, or local files
- Crashes or undefined behaviour reachable from a malicious server response
- The accompanying [AetherEngine](https://github.com/superuser404notfound/AetherEngine) media engine

Out of scope:

- Vulnerabilities in **Jellyfin** itself: report to the [Jellyfin project](https://github.com/jellyfin/jellyfin/security)
- Vulnerabilities in **Seerr** / Jellyseerr: report to that project
- Issues in **FFmpeg** or upstream codec libraries: report to those projects
- Configuration mistakes on your own server (e.g. exposing Jellyfin without TLS)
