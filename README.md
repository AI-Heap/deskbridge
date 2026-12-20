<p align="center"><img src="brands/default/app.png" alt="" width="88"></p>

# DeskBridge

**Give an AI agent a way to work on the computer where the work already lives.**

Imagine asking an agent to check a report in a web app you already signed into.
DeskBridge lets it open a separate tab in the selected browser profile, verify
the page, and close the tab it created. You can keep typing in your own window.
For native apps, the desktop client can inspect controls and interact with a
window when the operating system allows it.

[Try the relay](#try-the-relay) · [Connect a device](SETUP.md) · [Build your own edition](BRANDING.md) · [Security](SECURITY.md)

## Pick the right tool for the job

| Task | How DeskBridge handles it |
| --- | --- |
| Check two sites at once | The browser extension supports up to four concurrent sessions on compatible clients. Each session claims its tabs. Stopping one leaves the others running. |
| Work in a desktop app | Inspect accessibility controls, read a window or use screen interaction when necessary. Desktop control is exclusive and can affect focus. |
| Process files | Run commands and transfer files within the client's configured access. A terminal is available for interactive tasks. |
| Reach a service on the device | Forward a TCP connection to an allowed destination. No inbound listener is needed on the user's network. |
| Recover after a dropped connection | Inspect the original job by its request ID before deciding what to do. A timeout can leave the outcome unknown. |

## How it fits together

```mermaid
flowchart LR
  A[Your agent or script] --> B[Python CLI]
  B -->|HTTPS| C[Self-hosted relay]
  D[macOS or Windows app] -->|Outbound WSS or HTTPS| C
  D <-->|Native Messaging| E[Optional browser extension]
  D --> F[Desktop and local tools]
```

The CLI produces structured results. Bring your own model or run it by hand.
The relay queues work for an explicit device and stores results. The desktop
app executes the work. The browser companion uses the browser's debugger
interface. **Treat the relay, its operator and the selected browser profile as
trusted.** See the [access model](SECURITY.md) before connecting a real device.

## Try the relay

On Linux or macOS, use Python 3.11+, OpenSSL and a fresh checkout. This starts
a loopback-only service. You can try it without a model, a desktop app or an account.

```sh
./deskbridge prepare --out .build/demo
cd .build/demo
python3 -m venv .venv
.venv/bin/python -m pip install -r server/requirements.txt
.venv/bin/python server/backend.py --state .state --disable-legacy-browser-bridge
```

In another terminal, from the repository root:

```sh
curl -fsS http://127.0.0.1:4670/health
cd .build/demo
.venv/bin/python cli/agentctl.py --help
```

Expect a JSON health response and the available CLI commands. Stop the relay
with Ctrl+C. The example profile uses a reserved `.invalid` domain.
[Configure your own endpoints](SETUP.md) before pairing.

## A browser task in three steps

After pairing and loading the extension, choose the device and connection
from the first two commands. Run these in the prepared tree with your private
operator configuration. The last command opens a public IANA page, follows
the Domains link and checks the heading.

```sh
scripts/agentctl devices
scripts/own-browser status --device "$DEVICE"
scripts/own-browser goal --device "$DEVICE" --connection "$CONNECTION" \
  --request-id "$NEW_JOB_ID" --file docs/examples/iana-browser-plan.json
```

[Read the plan](src/docs/examples/iana-browser-plan.json) before running it.
Choose a fresh stable ID for each new goal. If the connection drops, use
`scripts/own-browser job --device "$DEVICE" --request-id "$NEW_JOB_ID"`.

## Ship it under your own name

One profile controls the app name, language, icons, native browser identity,
activation URL and update trust. Keep your profile and signing material outside
this repository. The default UI is English. Russian is also available.

```sh
./deskbridge build --brand ../my-brand --platform windows --out .build/my-windows
./deskbridge build --brand ../my-brand --platform macos --out .build/my-mac --signing ../my-signing
```

[Build guide](BRANDING.md) · [Example profile](brands/default/brand.json)

## Development

Edit the templates under [src](src), then prepare a fresh directory. Run
`python3 -m unittest discover -s tests` from the repository root. In a prepared
tree with the virtual environment above, run:

```sh
.venv/bin/python -m unittest discover -s tests
cd tests/own-extension
npm ci --ignore-scripts
npm test
```

Use Node.js 22+ for the extension tests. Native installation, permissions,
signing and update acceptance require the target OS. A cross-build only checks
compilation and packaging.

Third-party notices accompany the [driver ABI](src/client/CuaDriverABI/LICENSE),
[cursor](src/client/Resources/ThirdParty/CUA-CURSOR-LICENSE.txt) and
[OpenScreens adaptation](src/docs/third-party/OpenScreens-LICENSE.txt).

## License

DeskBridge is available under the [Apache License 2.0](LICENSE).
Third-party components retain their respective licenses listed above.
