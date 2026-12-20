# Build a branded edition

Copy `brands/default` outside this checkout. Edit `brand.json` and replace
the assets. Profiles contain **public build inputs only**. Keep private
signing keys in a separate directory. Treat profile files as trusted source.

| Field | Meaning |
| --- | --- |
| name | App display name. Use letters, numbers, spaces and hyphens. |
| stem | Stable ASCII identifier starting with an uppercase letter. Used for executable names, state, CLI configuration and protocol identifiers. |
| vendor, namespace | Stable vendor identifier and reverse DNS prefix. Changing these can break upgrades, permissions and Native Messaging. |
| language | `en` or `ru`. English uses [the translation table](locales/en.json) during rendering. |
| server, activation | HTTPS origins without trailing slashes. Activation defaults to server. Use distinct origins for the two listeners described in SETUP.md. |
| extension_key | Chromium public key in base64 DER. The builder derives its extension ID. Use your own stable key for production. |
| title, short, company | Optional localized UI title, short name and publisher. |
| gen, dat, acc | Optional Russian forms of the short name. |

Use `app.png` (1024 px), `app.icns`, transparent monochrome `tray.png` and
`tray@2x.png` (18 and 36 px), plus a multi-size `windows.ico` for the Windows
application and tray. Supply `update.pem`, the public X.509 certificate for
your RSA update signing key. The demo certificate has no distributed signing key.
Do not distribute builds signed against demo material.

Each output directory must be new. `./deskbridge prepare --brand ../my-brand
--out .build/example` creates a matched set of client, server, CLI and extension
sources. Deploy all components from the same profile. Generated trees are
disposable. Preserve private state outside them.

## Windows x64

On Linux install the .NET 10 SDK and allow NuGet to restore the .NET Framework
4.8 reference assemblies. Run the Windows build command in the README. Find
the executable and installer under `.build/windows-cross/{agent,setup}` inside
the output. On Windows use `python deskbridge build` with the same arguments,
OpenSSL on PATH and the Framework64 compiler installed. Look in `dist-windows`.
Build numbers come from `client-windows/Program.cs`. Test upgrades and launch
on Windows before releasing. The build command does not sign or publish an EXE.

## macOS 13+

Use a Mac with Xcode. The signing directory supplied to the build command
is linked into the output as `.signing`. Never archive that tree with links
dereferenced. For local signing use a matching `identity.key` and `update.pem`
with a code-signing certificate on Apple silicon. For distribution use
`distribution.json` in the signing directory with mode `developer-id`,
`team_id`, `application_identity` and `installer_identity` (certificate SHA-1
identifiers), plus a `notary_profile` for packaging. Keep the identities in the signing host's Keychain.
The build command produces an app in `dist`. Packaging and notarization are
separate release steps. Review [distribution.py](src/scripts/distribution.py)
before running the packaging scripts.

## Upgrades

Keep the stem, namespace, vendor, display names, extension key, signing
identity and update certificate stable. The macOS feed is `/updates/latest.json`
and Windows uses `/updates/windows/latest.json`. Increment the platform build
number for each release. Never replace a published package in place.
