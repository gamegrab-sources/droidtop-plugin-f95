# F95zone for droidtop (unofficial)

An unofficial [droidtop](https://github.com/Droidtop/droidtop) plugin from
the gamegrab-sources organisation. It is not part of droidtop and is not
affiliated with F95zone or F95Checker. Use it under the rules of the sites it
talks to.

Everything it shows appears in droidtop's own UI: a game's page gets an
"F95zone thread" row, a sheet to link the game to its thread, and droidtop's
update badge, shelf and filter when a newer version is out. The plugin draws
no screens of its own.

## Status

0.2.0: update checks with notifications, linking a game to its thread
(watch list first, then search), search, thread details, downloads through
droidtop's web view, details for droidtop's scraper, F95zone sign-in and
watch-list sync. 0.8.0: context sync with F95Checker on your paired
computers, by copies droidtop merges (docs/CONTEXT.md). See CHANGELOG.md.

## How it fits droidtop

- `library.updates` (droidtop `docs/plugin-api.md` 3 A6), source key
  `f95zone`. droidtop keeps the links and the last answer, decides when a
  thread is due (at most every six hours, once a minute for Check now) and
  compares versions itself; the plugin reads pasted links, offers matches and
  answers checks.
- It is a `python` plugin on contract 3 (droidtop `docs/plugin-api.md` 1.3,
  1.10): one file, `plugin.py`, that answers droidtop's calls with facets
  droidtop draws. It needed Flutter up to 0.8.54; since 0.9.0 it does not
  (mytop-project/tracker#1025).
- It runs **contained** (droidtop `docs/plugin-api.md` 5.3): an isolated
  process with no sockets and no files of its own. Network goes through
  droidtop's `net.http`, secrets (the sign-in session) through the vault, and
  state through droidtop's data API. It does not ask for `host.full_trust`.

## Installing

Releases carry the signed bundle (`gamegrab.f95.droidplugin.tar.xz`) and its
manifest. The bundle is signed with this repository's own key, and the key's
certificate (`origin.cert`, inside the bundle) comes from the gamegrab-sources
master, not droidtop's plugin master. In droidtop, add the gamegrab-sources
catalog (Settings > Plugins > Add > Catalogs); droidtop then trusts that
master, and the plugin installs from the catalog as unofficial.

## Building

`build.sh` writes `build/plugin.py` (`src/plugin.py` with the gamegrab-sources
shared module, the `common` submodule, embedded) and `build/manifest.json`.
`test_plugin.py` holds the tests. Builds and tests run only in GitHub Actions
(`.github/workflows/build.yml`):

- **Manual run** (Actions > Build > Run workflow) on any branch, tag or commit,
  `develop` included: tests and the unsigned bundle, nothing published.
- **Push to `unstable`, `testing` or `stable`:** the same, then the bundle is
  signed and published: `stable` as a release, `testing` and `unstable` as
  pre-releases (tag `plugin-unstable-<version>` for `unstable`), which the
  gamegrab-sources catalog lists in those channels. Signing needs
  `PLUGIN_SIGNING_KEY` and `PLUGIN_SIGNING_CERT` from droidtop's plugin key
  provisioning.

Source work goes on `develop`; a passing build's commit is then pushed to the
release channels.

## Licence

GPL-3.0, because it adapts code from F95Checker and f95seeker (see NOTICE).

## Signing

The bundle carries `manifest.jws`: a detached ES256 JWS over the exact bytes of `manifest.json`, with this repository's leaf certificate in `x5c` (the root itself is not included). The leaf comes from the repository secrets `PLUGIN_SIGNING_KEY` and `PLUGIN_SIGNING_CERT` and was issued by the gamegrab root, a third-party anchor that people choose to trust (it is not pinned by the droidtop app); it names the plugin's origin and id. `sign_jws.py` writes the signature and checks it against the leaf before packing. `manifest.sig` stays in the bundle for older droidtop builds. Expiry dates are not checked.

`droidtop-plugin-key.json` in the repository root carries the gamegrab root certificate; droidtop reads it to anchor the `gamegrab` origin at that root.
