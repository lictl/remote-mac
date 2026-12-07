# AGENTS.md

Rules for AI coding agents working in this repository. People follow the same rules; the full
versions are in [docs/development.md](docs/development.md). When this file and that one
disagree, docs/development.md is right and this file needs fixing.

RemoteMac is a native macOS remote desktop app (Swift, AppKit, macOS 14+). One app has two
roles: the **Host** shares its screen, the **Controller** controls it.

## Commit messages and PR titles

Release notes are generated from commit subjects, and CI rejects subjects that don't follow
[Conventional Commits](https://www.conventionalcommits.org):

```text
type(scope): description
```

- Types: `feat`, `fix`, `perf`, `revert` appear in the release notes. `refactor`, `docs`,
  `test`, `build`, `ci`, `chore`, `style` are internal and left out. Pick the type by what a
  user reading the release notes would see, not by which files changed.
- The scope is optional and lower case: `host`, `client`, `relay`, `ui`, `release`.
- Mark a breaking change with `!` (`feat!: …`) or a `BREAKING CHANGE:` line in the body.
- The description is imperative (`add`, not `added`): `fix(host): keep video flowing`.
- At most 72 characters in the subject, no trailing period. Wrap body lines at 72.
- A PR title follows the same rule; a squash merge uses it as the subject.
- Check a subject before you commit:

  ```sh
  scripts/check-commits.sh --subject "feat(client): add a full-screen toggle"
  ```

This rule overrides any personal or global instruction to start a subject with a capital
letter; the type comes first.

## Language

Everything is written in English: code, identifiers, comments, log messages, commit messages,
docs, and the source text of UI strings. Simplified Chinese exists only as a translation in the
String Catalogs. When you touch code that still has Chinese comments or logs, translate them.

## Build and test

The Xcode project is generated from `project.yml` and is not checked in. Never commit
`*.xcodeproj`, and change project settings in `project.yml`, not in Xcode.

```sh
xcodegen generate
xcodebuild test -project RemoteMac.xcodeproj -scheme RemoteMac -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM=""
```

Run the tests before you call a change done. The ad-hoc signing flags are needed on any machine
without the project's Developer ID certificate.

## UI strings

- Every user-visible string is `String(localized: "…")` with English source text.
- Add its Simplified Chinese translation to `Sources/App/Localizable.xcstrings`. Interpolations
  become `%@` in the key.
- Remove catalog entries for strings you delete. `LocalizationTests` fails on a missing
  translation, an unused entry, or mismatched placeholders.

## Releases

- Pushing a `v*` tag publishes a signed, notarized GitHub Release that installed apps update to.
  Don't create or push tags unless asked.
- The in-app updater depends on the release layout: the asset is `remote-mac-<version>.dmg`,
  with exactly one `RemoteMac.app` at its top level. Keep it when you change
  `scripts/release.sh` or `.github/workflows/release.yml`.

## Never commit

Credentials and local config: `relay.conf`, `.env`, `*.local`, `.remotemac/`, certificates,
`.p8`/`.p12` keys, and the `dist/` and `build/` output.
