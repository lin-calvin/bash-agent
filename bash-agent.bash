#!/usr/bin/env bash
set -euo pipefail

# A minimal bash-based agent loop for OpenAI-compatible APIs (HTTP only).
# Supports Agent Skills: scans ~/.agent/skills for SKILL.md files.
#
# Env vars:
#   AGENT_API_BASE / OPENAI_API_BASE / OPENAI_BASE_URL : HTTP endpoint, e.g. http://localhost:4000
#   AGENT_MODEL / OPENAI_MODEL                         : e.g. gpt-3.5-turbo
#   OPENAI_API_KEY                                     : optional (adds Authorization header)
#   AGENT_TEMPERATURE                                  : optional (default 0)
#   AGENT_MAX_TOKENS                                   : optional (default 512)
#   AGENT_EXIT_TOKEN                                   : optional (default __AGENT_EXIT__)
#   AGENT_SYSTEM_PROMPT                                : optional (override default system prompt)
#   AGENT_SKILLS_DIR                                   : optional (default ~/.agent/skills)
#
# Usage:
#   ./bash-agent.sh "your task"          # single prompt
#   ./bash-agent.sh                      # interactive (reads prompt from stdin)
#
# Note: This script uses /dev/tcp (no HTTPS). To call real OpenAI API,
#       run a local HTTP proxy like LiteLLM: litellm --model gpt-3.5-turbo --port 4000

api_base="${AGENT_API_BASE:-${OPENAI_API_BASE:-${OPENAI_BASE_URL:-}}}"
model="${AGENT_MODEL:-${OPENAI_MODEL:-}}"
temperature="${AGENT_TEMPERATURE:-0}"
max_tokens="${AGENT_MAX_TOKENS:-8192}"
exit_token="${AGENT_EXIT_TOKEN:-__AGENT_EXIT__}"
skills_dir="${AGENT_SKILLS_DIR:-$HOME/.agent/skills}"

if [[ -z "${api_base}" ]]; then
  echo "ERROR: missing AGENT_API_BASE (or OPENAI_API_BASE/OPENAI_BASE_URL)" >&2
  echo "       Must be an HTTP endpoint (e.g., http://localhost:4000)" >&2
  exit 2
fi
if [[ -z "${model}" ]]; then
  echo "ERROR: missing AGENT_MODEL (or OPENAI_MODEL)" >&2
  exit 2
fi

# Remove trailing slash
api_base="${api_base%/}"
endpoint="${api_base}/v1/chat/completions"

# State directory for history
tmp_dir="${TMPDIR:-/tmp}"
state_dir="${tmp_dir%/}/bash-agent-$UID"
mkdir -p "$state_dir"
history_file="$state_dir/history.txt"   # format: role\tcontent (tab-separated)

# ----------------------------------------------------------------------
# Skills scanning (same as original, uses find/awk)
# ----------------------------------------------------------------------
parse_skill_metadata() {
  local skill_md="$1"
  local name=""
  local description=""
  name=$(awk '/^name:[[:space:]]/ { sub(/^name:[[:space:]]*/, ""); print; exit }' "$skill_md")
  description=$(awk '/^description:[[:space:]]/ { sub(/^description:[[:space:]]*/, ""); print; exit }' "$skill_md")
  if [[ -n "$name" && -n "$description" ]]; then
    echo "$name"
    echo "$description"
    return 0
  fi
  local dir_name
  dir_name="$(basename "$(dirname "$skill_md")")"
  local first_line
  first_line="$(awk 'NF {print; exit}' "$skill_md")"
  echo "${dir_name}"
  echo "${first_line:-No description available}"
  return 0
}

scan_skills() {
  local skills_list=""
  if [[ ! -d "$skills_dir" ]]; then
    return 0
  fi
  while IFS= read -r skill_md; do
    local skill_name skill_desc
    {
      IFS= read -r skill_name
      IFS= read -r skill_desc
    } < <(parse_skill_metadata "$skill_md")
    if [[ -n "$skill_name" ]]; then
      skills_list+="- **${skill_name}**: ${skill_desc}"$'\n'
    fi
  done < <(find "$skills_dir" -maxdepth 2 -name "SKILL.md" -type f 2>/dev/null || true)

  if [[ -n "$skills_list" ]]; then
    cat <<EOF
## Available Agent Skills

You have access to the following skills. Each skill provides specialized instructions or tools.
When you need to use a skill, read its full content using \`cat\` from its SKILL.md file.

${skills_list}
**How to use a skill**:
- To see the full instructions of a skill, run: \`cat ${skills_dir}/<skill-name>/SKILL.md\`
- After reading, follow the skill's guidance to complete the task.

EOF
  fi
}

# ----------------------------------------------------------------------
# System prompt construction
# ----------------------------------------------------------------------
default_system_prompt() {
  cat <<EOF
You are a command-only bash agent.

Rules:
1) Respond with shell commands ONLY inside a single fenced code block: \`\`\`bash ... \`\`\`.
2) Do NOT include any prose outside the code block.
3) After executing commands, you will receive their output. You may execute multiple rounds.
4) When you believe the task is fully completed:
   - Write a concise final answer (can be multiple lines) describing what was done or the result.
   - On a new line by itself, output exactly: ${exit_token}
   - The final answer must appear BEFORE the exit token line.
5) Commands will be executed as-is via: bash -lc "<command>" on Linux.
6) Prefer safe, idempotent commands. Avoid destructive actions unless explicitly required by the user.
7) If you are asked to done a task, lookup avaliable skills first
EOF
}

build_system_prompt() {
  local base_prompt
  base_prompt="$(default_system_prompt)"
  local skills_section
  skills_section="$(scan_skills)"
  if [[ -n "$skills_section" ]]; then
    printf '%s\n\n%s' "$base_prompt" "$skills_section"
  else
    printf '%s' "$base_prompt"
  fi
}
system_prompt="${AGENT_SYSTEM_PROMPT:-}"
if [[ -z "$system_prompt" ]]; then
  system_prompt="$(build_system_prompt)"
fi

# ----------------------------------------------------------------------
# JSON escaping (for request body)
# ----------------------------------------------------------------------
json_escape() {
  local s="$1"
  # Escape backslash, double quote, and control characters (simplified: newline -> \n)
  s="${s//\\/\\\\}"   # \ -> \\
  s="${s//\"/\\\"}"   # " -> \"
  s="${s//$'\n'/\\n}" # newline -> \n
  printf '%s' "$s"
}

# ----------------------------------------------------------------------
# History management (tab-separated lines: role\tcontent)
# ----------------------------------------------------------------------
init_history() {
  >"$history_file"
  # Add system message
  printf "system\t%s\n" "$(json_escape "$system_prompt")" >>"$history_file"
}

append_msg() {
  local role="$1"
  local content="$2"
  printf "%s\t%s\n" "$role" "$(json_escape "$content")" >>"$history_file"
}

# Build JSON request body from history file
build_json_body() {
  local messages_json="["
  local first=1
  while IFS=$'\t' read -r role content; do
    if [[ $first -eq 1 ]]; then
      first=0
    else
      messages_json+=","
    fi
    messages_json+="{\"role\":\"$role\",\"content\":\"$content\"}"
  done < "$history_file"
  messages_json+="]"

  cat <<EOF
{
  "model": "$model",
  "messages": $messages_json,
  "temperature": $temperature,
  "max_tokens": $max_tokens
}
EOF
}

# ----------------------------------------------------------------------
# HTTP request via /dev/tcp (HTTP only, no TLS)
# ----------------------------------------------------------------------
http_post() {
  local host port path
  # Parse URL: http://host:port/path
  local url="$1"
  local proto="${url%%://*}"
  local rest="${url#*://}"
  host="${rest%%/*}"
  path="/${rest#*/}"
  if [[ "$host" == *:* ]]; then
    port="${host#*:}"
    host="${host%:*}"
  else
    port="80"
  fi
  [[ -z "$path" ]] && path="/"

  local body="$2"
  local content_length="${#body}"
  local request="POST $path HTTP/1.1\r\n"
  request+="Host: $host\r\n"
  request+="Content-Type: application/json\r\n"
  request+="Content-Length: $content_length\r\n"
  if [[ -n "${OPENAI_API_KEY:-}" ]]; then
    request+="Authorization: Bearer $OPENAI_API_KEY\r\n"
  fi
  request+="Connection: close\r\n"
  request+="\r\n"
  request+="$body"

  # Use /dev/tcp to send and receive
  exec 3<>/dev/tcp/"$host"/"$port" || {
    echo "ERROR: cannot connect to $host:$port" >&2
    return 1
  }
  printf "%b" "$request" >&3
  # Read response until EOF
  local response=""
  while IFS= read -r -u 3 line || [[ -n "$line" ]]; do
    response+="$line"$'\n'
  done
  exec 3<&-
  printf "%s" "$response"
}

# Extract JSON body from HTTP response (remove headers)
extract_json_body() {
  local http_response="$1"
  # Find first blank line (CRLF or LF) that separates headers from body
  # Use awk: print after the first empty line
  awk 'BEGIN{body=0} /^\r?$/ {body=1; next} body==1 {print}' <<<"$http_response"
}

# Extract content field from JSON (using awk/sed, no jq)
# Expects a JSON object with a "choices" array containing {"message":{"content":"..."}}
extract_content_from_json() {
  local json="$1"
  # Look for "content":"..." pattern. This handles simple cases without escapes.
  # Use sed to capture between first "content": " and next unescaped "
  local content
  content=$(printf "%s" "$json" | sed -n 's/.*"content":"\([^"]*\)".*/\1/p')
  if [[ -z "$content" ]]; then
    # Fallback: maybe content is on a new line or has spaces around colon
    content=$(printf "%s" "$json" | awk -F'"content":' '{if(NF>=2){split($2,a,"\""); print a[2]; exit}}')
  fi
  printf "%s" "$content"
}

llm_call() {
  local body
  body="$(build_json_body)"
  local http_response
  http_response="$(http_post "$endpoint" "$body")"
  local json_body
  json_body="$(extract_json_body "$http_response")"
  local content
  content="$(extract_content_from_json "$json_body")"
  if [[ -z "$content" ]]; then
    echo "__PARSE_ERROR__"
    echo "$json_body"  # output raw json for debugging
    return 1
  fi
  echo "$content"
}

# ----------------------------------------------------------------------
# Command extraction and execution (same as original)
# ----------------------------------------------------------------------
has_exit_token() {
  local text="$1"
  awk -v tok="$exit_token" 'BEGIN{found=0} {if($0==tok){found=1}} END{exit(found?0:1)}' <<<"$text"
}

extract_commands() {
  local text="$1"
  local cmds
  cmds="$(
    awk '
      BEGIN{inblk=0}
      /^```[[:space:]]*(bash|sh|shell|zsh)?[[:space:]]*$/ {
        if(inblk==0){inblk=1; next}
        else {exit}
      }
      inblk==1 {print}
    ' <<<"$text"
  )"
  if [[ -n "$cmds" ]]; then
    printf '%s\n' "$cmds"
    return 0
  fi
  cmds="$(
    awk '
      /^[[:space:]]*CMD:[[:space:]]*/ {
        sub(/^[[:space:]]*CMD:[[:space:]]*/, "");
        print
      }
    ' <<<"$text"
  )"
  if [[ -n "$cmds" ]]; then
    printf '%s\n' "$cmds"
    return 0
  fi
  return 1
}

truncate() {
  local s="$1"
  local max="${2:-8000}"
  if (( ${#s} <= max )); then
    printf '%s' "$s"
  else
    printf '%s\n...<truncated %d chars>...' "${s:0:max}" "$((${#s}-max))"
  fi
}

run_commands() {
  local cmds="$1"
  local out_all=""
  while IFS= read -r line; do
    [[ -z "${line//[[:space:]]/}" ]] && continue
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    local so se ec
    local so_f se_f
    so_f="$(mktemp "$state_dir/stdout.XXXXXX")"
    se_f="$(mktemp "$state_dir/stderr.XXXXXX")"
    set +e
    bash -lc "$line" >"$so_f" 2>"$se_f"
    ec=$?
    set -e
    so="$(cat "$so_f")"
    se="$(cat "$se_f")"
    rm -f "$so_f" "$se_f"
    out_all+=$'\n'
    out_all+="COMMAND: $line"$'\n'
    out_all+="EXIT_CODE: $ec"$'\n'
    out_all+="STDOUT:\n$(truncate "$so" 8000)"$'\n'
    out_all+="STDERR:\n$(truncate "$se" 8000)"$'\n'
  done <<<"$cmds"
  printf '%s' "$out_all"
}

# ----------------------------------------------------------------------
# Main loop
# ----------------------------------------------------------------------
main() {
  local prompt=""
  if (( $# > 0 )); then
    prompt="$*"
  else
    echo "Enter your task, then press Ctrl-D:" >&2
    prompt="$(cat)"
  fi

  init_history
  append_msg "user" "$prompt"

  while true; do
    local content=""
    content="$(llm_call)" || {
      echo "ERROR: LLM call failed. Check endpoint and network." >&2
      exit 1
    }
    # Print assistant response to stderr
    printf '%s\n' "$content" >&2
    append_msg "assistant" "$content"
    if has_exit_token "$content"; then
      final_answer="$(
        awk -v tok="$exit_token" '
          $0 == tok { exit }
          { print }
        ' <<<"$content"
      )"
      if [[ -n "$final_answer" ]]; then
        printf '%s\n' "$final_answer"
      fi
      break
    fi
    local cmds=""
    if ! cmds="$(extract_commands "$content")"; then
      append_msg "user" "ERROR: No commands found. Reply with a single fenced code block (\`\`\`bash ... \`\`\`) containing commands, or ${exit_token} to exit."
      continue
    fi
    local results
    results="$(run_commands "$cmds")"
    append_msg "user" "COMMAND_RESULTS:${results}"
  done
}

main "$@"
