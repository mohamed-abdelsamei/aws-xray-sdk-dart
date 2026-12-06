# Security Policy

## Supported versions

| Version | Supported |
|---|---|
| `0.6.x` (latest) | ✅ |
| `< 0.6.0` | ❌ — please upgrade |

Only the latest published version on [pub.dev](https://pub.dev/packages/aws_xray_sdk)
receives security fixes. The package is pre-1.0, so a fix may ship in a new
minor release rather than a patch; check the [CHANGELOG](CHANGELOG.md) before
upgrading. Older versions are not patched.

## Reporting a vulnerability

**Do not open a public GitHub issue for security vulnerabilities.**

Report vulnerabilities privately via GitHub's
[Security Advisories](https://github.com/mohamed-abdelsamei/aws-xray-sdk-dart/security/advisories/new)
(Repository → Security → Advisories → "Report a vulnerability").

If that form is not available, open a
[Security contact request](https://github.com/mohamed-abdelsamei/aws-xray-sdk-dart/issues/new?template=security_contact.yml)
issue to ask for a private channel. The issue is public, so leave out every
detail of the vulnerability.

Please include:

- A clear description of the vulnerability and its potential impact
- Steps to reproduce or a minimal proof-of-concept
- Affected version(s)
- Any suggested mitigations

### Response timeline

| Step | Target |
|---|---|
| Acknowledgement | ≤ 3 business days |
| Initial assessment | ≤ 7 business days |
| Fix / advisory publication | Depends on severity — critical issues are prioritised |

## Scope

This package is a tracing client. Relevant security areas include:

- **Sensitive data leakage** — trace segments capturing secrets, credentials,
  or PII. The SDK strips userinfo, query strings and fragments from every
  emitted URL, and redacts URLs inside exception messages (which are also
  capped at 1024 characters). Bypasses of that redaction, other than the
  documented gaps, are in scope. Values you add yourself through annotations
  or metadata are sent as given; see
  [`doc/tracing-behavior.md`](doc/tracing-behavior.md) for the redaction rules
  and its documented gaps
- **Denial of service** — malformed segment data causing excessive CPU/memory use
- **Untrusted trace headers** — a crafted incoming `X-Amzn-Trace-Id` that
  links to a bogus parent or injects content into emitted segments. A caller
  forcing `Sampled=1` or `Sampled=0` is expected: the SDK honors the upstream
  sampling decision by default. Public-facing services should build the tracer
  with `trustUpstreamSampling: false`
- **UDP injection** — crafted trace IDs or segment documents that corrupt daemon state
- **Dependency vulnerabilities** — the only runtime dependency is
  [`http`](https://pub.dev/packages/http); it and the dev-dependencies
  (`lints`, `test`) and the GitHub Actions workflows are kept current via
  Dependabot

Out of scope: issues in the AWS X-Ray service itself, the X-Ray daemon, or AWS SDKs.
Those should be reported through [AWS Security](https://aws.amazon.com/security/vulnerability-reporting/).
