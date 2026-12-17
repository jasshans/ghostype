<p align="center">
  <a href="https://jasshans.github.io/ghostype/">
    <img height="150" alt="Ghostype app icon" src=".github/assets/readme/ghostype-app-icon.png" />
  </a>
</p>

<h1 align="center">Ghostype</h1>

<p align="center"><em>Simple, inline autocomplete for your Mac.</em></p>

<p align="center">
  <a href="https://github.com/jasshans/ghostype/releases/tag/stable">Download the latest version</a>
  · <a href="https://jasshans.github.io/ghostype/">Visit the website</a>
  · <a href="https://jasshans.github.io/ghostype/get-started.html">Setup tutorial</a>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: AGPL v3" src="https://img.shields.io/badge/license-AGPL--3.0-blue.svg" /></a>
  <img alt="Swift" src="https://img.shields.io/badge/Swift-F05138?logo=swift&amp;logoColor=white" />
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey" />
</p>

---

## What Ghostype does

Ghostype shows a short continuation beside your cursor while you write. Keep typing to ignore it, press **Tab** to accept the next word, or use your full-accept shortcut. Suggestions work in many Mac text fields without moving your writing into a separate chat window.

The motto is **Keep it simple!** Choose the engine, apps, context, and shortcuts that suit you.

## Engines

- **Apple Intelligence** uses Apple's on-device model on supported Macs running macOS 26 or later.
- **Open Source** runs a downloaded GGUF model locally through llama.cpp. Ghostype includes compact and larger model choices; the model list in Settings shows the current options.
- **OpenAI-compatible** connects to an endpoint you configure. Requests, including any context you have enabled, go to that endpoint.

## Privacy and permissions

Ghostype does not use analytics or telemetry. Local model generation runs on your Mac. Screen text and clipboard context are optional and can be turned off in Settings. If you choose a remote endpoint, it receives the request context needed to produce the suggestion.

Ghostype needs macOS Accessibility and Input Monitoring access to follow the active field and detect your accept key. Screen Recording is optional and adds visual context and text appearance details. Ghostype avoids generating or inserting text in secure fields.

Suggestion memory is stored locally in an encrypted database. Its key is kept in Keychain. Settings lets you review or clear the saved memory.

## Install and update

Download `Ghostype.zip` from the [stable release](https://github.com/jasshans/ghostype/releases/tag/stable), move Ghostype to Applications, and open it. macOS may ask you to confirm the first launch. Follow the in-app permission guide to finish setup.

Ghostype checks for updates automatically. To check now, use **Check for Updates** in the Ghostype menu or Settings → About. The update replaces the installed app in place.

## Tutorials

- [How Ghostype works](https://jasshans.github.io/ghostype/how-it-works.html)
- [Setup, permissions, first suggestion, and updates](https://jasshans.github.io/ghostype/get-started.html)

## Build from source

Ghostype is a macOS app built with Swift and Xcode. For contributor setup and test commands, see [CONTRIBUTING.md](CONTRIBUTING.md). The native inference adapter and its notices are documented with the source so its dependencies remain traceable.

## License

Ghostype is distributed under the [GNU Affero General Public License v3.0](LICENSE). Third-party components and model weights may have separate terms; see [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) and each model's source for their notices and license terms.

## Support Ghostype

Ghostype is free and open source. If it saves you time, you can support development with a donation of any amount:

[![Donate via PayPal](https://img.shields.io/badge/Donate-PayPal-blue.svg)](https://www.paypal.me/jasshans1)
