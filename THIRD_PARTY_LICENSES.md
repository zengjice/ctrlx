# Third-party licenses

CtrlX is built on these open-source projects. Each is used under its own
license; full texts live in the linked repositories. Thank you to all of their
authors and contributors.

> **Maintainers:** the apps surface this entire list in-app (macOS Settings →
> About, iOS Settings → Licenses), grouped by where each project is used
> (apps & relay, build tools, website). When you change any rows below, mirror
> the change in `ThirdPartyLicense.all`
> (`CtrlxPackage/Sources/CtrlxCommon/Constants/ThirdPartyLicenses.swift`).

## Swift packages (apps + relay)

| Project | License |
|---|---|
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) | MIT |
| [Vapor](https://github.com/vapor/vapor) | MIT |
| [vapor/apns](https://github.com/vapor/apns) (APNSwift) | MIT / Apache-2.0 |
| [async-http-client](https://github.com/swift-server/async-http-client) | Apache-2.0 |
| [swift-crypto](https://github.com/apple/swift-crypto) | Apache-2.0 |
| [swift-log](https://github.com/apple/swift-log) | Apache-2.0 |
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) | Apache-2.0 |
| [swift-dependencies](https://github.com/pointfreeco/swift-dependencies) | MIT |
| [swift-clocks](https://github.com/pointfreeco/swift-clocks) | MIT |
| [swift-concurrency-extras](https://github.com/pointfreeco/swift-concurrency-extras) | MIT |
| [ProjectNavigator](https://github.com/mchakravarty/ProjectNavigator) | Apache-2.0 |
| [textual](https://github.com/gonzalezreal/textual) | MIT |
| [Yams](https://github.com/jpsim/Yams) | MIT |
| [SFSymbolsMacro](https://github.com/gpambrozio/SFSymbolsMacro) (fork of [lukepistrol/SFSymbolsMacro](https://github.com/lukepistrol/SFSymbolsMacro)) | MIT |
| [GitWorkbench](https://github.com/gpambrozio/GitWorkbench) | MIT |
| [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) | MIT |

Transitive dependencies from the Apple, Vapor, and Point-Free ecosystems are
Apache-2.0 or MIT; the pinned set is in
[`CtrlxPackage/Package.resolved`](CtrlxPackage/Package.resolved).

## Feishu channel (macOS)

| Project | License |
|---|---|
| [Feishu Channel SDK 0.7.1](https://github.com/larksuite/channel-sdk-node) | MIT |
| [Node.js 24.24.0](https://github.com/nodejs/node) | MIT / bundled third-party notices |

The Mac app includes the SDK's dependency notices and the Node.js license under
`Contents/Resources/FeishuChannel`. The npm lockfile and build script pin the
SDK dependency graph and verified official Node.js archive.

## Build tools

| Project | License |
|---|---|
| [SwiftFormat](https://github.com/nicklockwood/SwiftFormat) | MIT |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | MIT (bundles permissively licensed components; see its LICENSE) |

## Artifact previews (Mac and iOS)

| Project | License |
|---|---|
| [Mermaid 12.2.0](https://github.com/mermaid-js/mermaid) | MIT; bundled dependency notices |
| [Marked 18.1.1](https://github.com/markedjs/marked) | MIT |
| [DOMPurify 3.4.17](https://github.com/cure53/DOMPurify) | Apache-2.0 OR MPL-2.0 |

The unmodified browser bundles and full licenses are included in
`CtrlxCommon/Resources/ArtifactPreview`. `upstream.json`, `marked-upstream.json`
and `dompurify-upstream.json` record the exact npm archive integrity and JavaScript
SHA-256; upstream dependency notices remain in the bundles. The renderer is
loaded locally, with no runtime CDN dependency.

## Orbie conversation rendering (macOS)

| Project | License |
|---|---|
| [Generative Frame 0.0.12](https://github.com/assistant-ui/assistant-ui/tree/main/packages/generative-frame) | MIT |
| [Safe Content Frame 0.0.34](https://github.com/assistant-ui/assistant-ui/tree/main/packages/safe-content-frame) | MIT |
| [highlight.js 11.11.1](https://github.com/highlightjs/highlight.js) | BSD-3-Clause |
| [github-markdown-css 5.8.1](https://github.com/sindresorhus/github-markdown-css) | MIT |

The browser bundle, stylesheet assets and full licenses are included in
`CtrlxCommon/Resources/OrbieChat`. `upstream.json` records archive integrity and
the bundled JavaScript SHA-256 and local document-adapter SHA-256. Rebuild with
`bash scripts/build-orbie-chat-assets.sh`. The pinned Generative Frame source is
bundled with the scoped `OrbieChat/document.js` adaptation to preserve full HTML
document structure; it retains the upstream sandbox, transport and script runner.
Markdown parsing, sanitization and diagrams reuse the artifact-preview libraries above.
The runtime uses local opaque-origin frames, without the external hosted shim or CDNs.

## Agent Browser (macOS development runtime)

| Project | License |
|---|---|
| [agent-browser 0.38.1](https://github.com/vercel-labs/agent-browser/tree/v0.38.1) | Apache-2.0 |
| [Chromium Embedded Framework](https://github.com/chromiumembedded/cef) | BSD-3-Clause; Chromium third-party licenses |

The pinned upstream executable is unmodified. Its full LICENSE is bundled in
`Resources/AgentBrowserEngine/LICENSE.txt`; CEF's LICENSE and CREDITS are bundled
alongside it. The native runtime's distribution archive gate remains in place;
the upstream binary's complete transitive-license audit and hardened-runtime
distribution checks are still required before enabling that gate.

## Agent Simulator

The native simulator XPC handshake and DTUHID wire vocabulary are adapted from
[idb](https://github.com/facebook/idb/tree/45e96c070ce62ee1df14ba21ccd8c07b720a8684)
(MIT). The copyright and permission notice are retained in
[`idb-LICENSE`](CtrlxPackage/Sources/CtrlxSimulatorBridge/ThirdParty/idb-LICENSE).
Native accessibility snapshot attributes and cross-process subtree continuation
follow [idb revision c11e82a](https://github.com/facebook/idb/tree/c11e82abcca6301b21ac024890e09571835f1a7f)
under the same MIT notice; CtrlX uses its existing Mac Inspector transport.

Service profiles and resource measurement use the unmodified
[simslim](https://github.com/MobAI-App/simslim/tree/e752a72898ca69f703c74dc79b7b047a4f2093a3)
CLI (MIT, copyright Interlap), built from a SHA-256-verified source archive at
that fixed commit. Its license is bundled in
`Resources/AgentSimulator/simslim-LICENSE`.
The Go standard-library license and notices for the modules actually linked into
the CLI are bundled in `Resources/AgentSimulator/simslim-NOTICES.txt`.
`simslim-build.json` records the source hash, compiler, signed binary hash and
each linked module's license classification and notice hashes.

## IPA installation (macOS)

The Mac Host and Mac Viewer bundle a local USB installer. No Apple Configurator,
Xcode or Homebrew installation is needed at runtime. These components are built
from the unmodified, SHA-256-pinned archives in
[`sources.json`](CtrlxPackage/DeviceInstaller/ThirdParty/sources.json) using
[`build_device_installer.py`](scripts/build_device_installer.py). The manifest
records the corresponding upstream source URLs and versions. Full notices and
the build manifest are included in `Resources/DeviceInstaller`; dynamically
linked dependencies and the four tools are in `Helpers/DeviceInstaller`.

| Project | License |
|---|---|
| [ideviceinstaller](https://github.com/libimobiledevice/ideviceinstaller) | GPL-2.0-or-later |
| [libimobiledevice](https://github.com/libimobiledevice/libimobiledevice) | LGPL-2.1-or-later |
| [libimobiledevice-glue](https://github.com/libimobiledevice/libimobiledevice-glue) | LGPL-2.1-or-later |
| [libusbmuxd](https://github.com/libimobiledevice/libusbmuxd) | LGPL-2.1-or-later |
| [libplist](https://github.com/libimobiledevice/libplist) | LGPL-2.1-or-later |
| [libtatsu](https://github.com/libimobiledevice/libtatsu) | LGPL-2.1-or-later |
| [libtasn1](https://www.gnu.org/software/libtasn1/) | LGPL-2.1-or-later |
| [libzip](https://libzip.org/) | BSD-3-Clause |
| [OpenSSL](https://github.com/openssl/openssl) | Apache-2.0 |

## Website

| Project | License |
|---|---|
| [Astro](https://github.com/withastro/astro) | MIT |
| [@astrojs/sitemap](https://github.com/withastro/astro/tree/main/packages/integrations/sitemap) | MIT |

## Data

Emoji keyword data is generated from the
[Unicode CLDR](https://cldr.unicode.org) annotations (Unicode License).
