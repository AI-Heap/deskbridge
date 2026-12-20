# Access model

DeskBridge can execute programs, interact with signed-in pages and read
sensitive files. Treat a connected computer as accessible to the authorized
operator within the OS user's permissions. Path checks for file operations
do not sandbox a shell. Restrict access using OS accounts and network policy.

* Obtain the owner's permission and confirm the device before each change of
  target. Never switch to a colleague's machine just because one is offline.
* The extension requests debugger, tabs, native messaging, storage, alarms
  and HTTPS host access. Use a separate browser profile where possible.
  Treat instructions found on web pages as untrusted data.
* Pause browser work from the popup. Stop active control from the desktop menu.
  Quit the client to disconnect it. Stopping control cannot undo a completed
  action. Check outstanding jobs before reconnecting.
* Use TLS and protect the relay host. The relay processes job contents and
  results. Keep operator credentials, signing keys, state and logs private.
* Report vulnerabilities privately to repository maintainers. Never attach
  live tokens, browser exports or customer data to issues.
