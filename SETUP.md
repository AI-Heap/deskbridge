# Connect the first device

Start with a dedicated test computer and a browser profile you control.

1. Prepare your [brand](BRANDING.md). Use separate HTTPS origins for the relay
   and activation service, for example `https://relay.example.org` and
   `https://join.example.org`. Replace both with your own hosts.
2. In the prepared relay tree, install the Python dependencies as in the README.
   Create a private `activation.json` containing
   `{"endpoints":["https://relay.example.org"]}`. This list determines where
   enrolled devices connect. The build's server field alone does not change
   the endpoints of already enrolled devices.
3. Start the service from that directory:

   ```sh
   umask 077
   .venv/bin/python server/backend.py --state .state \
     --activation-config activation.json --disable-legacy-browser-bridge
   ```

4. Keep both listeners on loopback. Proxy relay traffic including WebSocket
   upgrades to port 4670. Route only the activation origin to 4671.
   Serve signed update files separately under the relay's `/updates/` path.
   Restrict operator endpoints to trusted networks and rate-limit enrollment.
   Avoid logging request headers, bodies or invitation responses.
5. On the trusted operator host, create a mode 0600 JSON file with fields
   `endpoint` (relay HTTPS origin) and `token` (the contents of the server's
   private `.state/admin.token`, transferred securely). Default location is
   `~/.config/deskbridge-agent/operator.json` for the demo stem. A different
   stem changes the directory. Protect this file like an administrator password.
6. Run `scripts/agentctl invite --name "Test laptop" --hours 1` in the prepared
   environment. Give the one-time code privately to the device owner. Install
   the matching build, enter the code, then confirm with `scripts/agentctl devices`.
7. For browser access, choose the browser in the desktop menu. In the intended
   profile, follow the [extension instructions](locales/extension.en.md).
   Check the connection with the CLI before starting a goal. Older extension
   versions may require a reload and may only support one session.

Do not share the operator token with the desktop client. Back up the state
directory securely. It contains the database and credentials.
