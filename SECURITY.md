# Security policy

## Supported versions

Until 1.0, only the latest published version of each package gets
security fixes.

## Reporting a vulnerability

Please do not open a public issue. Report it privately through GitHub:
[**Report a vulnerability**](https://github.com/dariowskii/flutter_video_encoder_plus/security/advisories/new)
on the repository's Security tab.

Include what is affected (package, version, platform), how to reproduce
it, and what an attacker could do with it. You should get an answer
within a week. Once a fix is published, the advisory is made public and
you are credited, unless you prefer otherwise.

## Scope

Examples of what counts: memory safety bugs in the native code
(`packages/video_encoder_plus/native`), a crafted input file or frame
that crashes or takes over the process, paths written outside where the
caller asked, and command injection through the ffmpeg backend or the
command-line tool.
