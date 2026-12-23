# Security

Please report vulnerabilities privately through **Security › Report a vulnerability** on this repository, not in a public issue. Do not include Steam credentials, Steam Guard codes, licensed wallpaper content, or local filesystem paths in a report.

The shader compiler boundary treats Workshop GLSL and SPIR-V as untrusted input. Translation runs in a separate XPC service with time and resource limits. That service is not sandboxed yet; [docs/STATUS.md](docs/STATUS.md) tracks this. SteamCMD is invoked with direct argument arrays, logs are redacted, and downloaded archives are checked for path traversal before extraction.
