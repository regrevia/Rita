# Security Policy

## Supported Versions

Only the latest release on the `main` branch is actively supported with security updates.

## Reporting a Vulnerability

Please **do not** report security vulnerabilities through public GitHub issues.

Use GitHub's private vulnerability reporting channel:
- https://github.com/regrevia/Rita/security/advisories/new

Include reproduction steps, affected component (`RitaApp`, `RitaRuntime`, `LocalServer`, `PluginHost`, or `web/`), and impact assessment.

## Security Boundaries & Guarantees

1. **Secret Brokering (Zero Agent Contact)**: API keys and tokens are stored in OS Keychain (`app.rita.desktop`) and injected only on the final outbound hop. Subprocesses (`CLIRunner`) run under a strict environment allowlist with `RITA_*` and provider secrets stripped.
2. **Loopback-Only Control Plane**: `LocalServer` binds strictly to owner-only Unix Domain Socket (`0600`) or `127.0.0.1`, enforces `Host` header DNS-rebinding checks, `1 MB` body limits, `5s` read timeouts, and constant-time `Authorization: Bearer` verification.
3. **Zero-Trust Plugins**: Local and project-scoped plugins default to `enabled: false`, enforce strict manifest ID and path-containment validation, and run out-of-process over stdio JSON-RPC 2.0.
