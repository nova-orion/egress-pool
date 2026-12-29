@AGENTS.md

## Access boundaries

Stay inside the code in this repo and public internet sites (docs, package registries, upstream projects).

- Never connect to internal or self-hosted systems: no ssh, scp, kubectl, helm, ansible runs, curl/dig/ping
  to private IPs or internal hostnames, and no web UIs or APIs of hosted services.
- Never read, search, collect or copy anything that can hold sensitive, personal or identifying information:
  secrets, keys, certificates, vaults, password stores, tokens, credentials, logs, backups, mail, chats,
  browser data, personal documents, or files outside this repo and its sibling repos. This applies to local
  files as much as remote systems.
- Don't gather information from or send data out of any system or file beyond what the task needs from repo
  code.
- When live state, logs or such data are needed, ask the user to run the command or to have their own agent
  fetch it.
