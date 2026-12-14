## Codex storage

Sign in inside the devcontainer. The feature links `~/.codex` to the Docker volume
`devcontainer-ai-clis-codex-${devcontainerId}`. It persists across rebuilds of
the same devcontainer and starts empty for a new ID. No host files are copied.
