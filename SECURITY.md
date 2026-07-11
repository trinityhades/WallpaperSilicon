# Security

Please report vulnerabilities privately to the maintainer rather than opening a public issue. Do not include Steam credentials, Steam Guard codes, licensed wallpaper content, or local filesystem paths in a report.

The shader compiler boundary treats Workshop GLSL and SPIR-V as untrusted input. Public releases must run translation in the constrained XPC service, enforce request size and execution limits, and return only compiled MSL plus reflection. SteamCMD is invoked with direct argument arrays, logs are redacted, and downloaded archives are checked for path traversal before extraction.
