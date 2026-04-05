# bash-agent

An extremely small agent loop written in bash:

- Uses `curl` to call an OpenAI-compatible Chat Completions endpoint.
- Uses a system prompt to force the LLM to return **shell commands**.
- Executes those commands locally and feeds stdout/stderr/exit-code back into the next LLM turn.
- Stops when it sees a special exit token (default: `__AGENT_EXIT__`).

## Requirements

- `bash`
- `curl`
- `jq` (used for JSON handling)

## Environment variables

- `AGENT_API_BASE` (or `OPENAI_API_BASE` / `OPENAI_BASE_URL`)
  - Example: `https://api.openai.com`
- `AGENT_MODEL` (or `OPENAI_MODEL`)
  - Example: `gpt-4.1-mini`
- `OPENAI_API_KEY` (optional, if your server requires it)
- `AGENT_EXIT_TOKEN` (optional, default `__AGENT_EXIT__`)
- `AGENT_TEMPERATURE` (optional, default `0`)
- `AGENT_MAX_TOKENS` (optional, default `512`)

## Run

```bash
chmod +x ./bash-agent.sh

export AGENT_API_BASE="https://api.openai.com"
export OPENAI_API_KEY="..."
export AGENT_MODEL="gpt-4.1-mini"

./bash-agent.sh "List files, then show disk usage"
```

Interactive mode:

```bash
./bash-agent.sh
```

## Safety note

This executes whatever shell commands the model returns. Use it in a sandbox.
