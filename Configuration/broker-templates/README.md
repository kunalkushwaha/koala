# Broker policy templates

Reviewed starting points for `koala-broker` policies ([B01](../../docs/tasks/B01.md)).
Copy one, set `name` (it must match the file name), `upstream.origin` and
`auth.credential`, and narrow `rules`, `body.fieldAllow` and `perVM` to what the
VM needs. Policy files are mode 0600.

- `openai-compatible.json`: the OpenAI API shape. Change the origin for
  OpenRouter, Groq, Together, DeepSeek, Mistral and others. Providers with a
  base path (for example OpenRouter's `/api/v1`) need the rule paths and
  `OPENAI_BASE_URL` changed to match.
- `anthropic.json`: the Anthropic Messages API.
