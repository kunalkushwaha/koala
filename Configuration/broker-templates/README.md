# Broker policy templates

Reviewed templates for `koala-broker` policies ([B01B1](../../docs/tasks/B01B1.md)).
They are compiled into `koala`, by `scripts/embed-broker-templates.py`, and
used with `koala policy create`:

```sh
koala policy templates
koala policy create openai-main --template openai --model gpt-4.1-mini
koala policy create openai-main --template openai --print   # the policy, without storing it
```

- `openai.json`: the OpenAI API. With `--origin`, the same shape at
  Together, DeepSeek, Mistral and others. Providers with a base path (for
  example Groq's `/openai/v1` or OpenRouter's `/api/v1`) need the rule paths
  and `OPENAI_BASE_URL` changed: use `--print`, edit the file, then
  `koala policy add -f` ([D08](../../docs/tasks/D08.md)).
- `anthropic.json`: the Anthropic Messages API.
- `telegram.json`: the Telegram Bot API. The bot token goes in the URL path:
  its rules write `/bot{credential}/METHOD` ([B01B2](../../docs/tasks/B01B2.md)).
- `slack.json`: the Slack Web API, with a bot token. The `socket-mode` group
  is for a second policy, which holds the app-level token.
- `discord.json`: the Discord REST API, with `Authorization: Bot`. The
  Gateway (a WebSocket) is not brokered.
- `github.json`: the GitHub REST API, with tokens minted from a GitHub App's
  key ([B01C1](../../docs/tasks/B01C1.md)). It needs `--app-id` and
  `--installation-id`. `--repo OWNER/NAME` limits both the token and the
  rules' `{owner}` and `{repo}`. Format 2 ([C28B](../../docs/tasks/C28B.md)):
  its `options` say where those go.

## Format

```json
{"format": 1, "name": "NAME", "version": 1, "description": "…",
 "groups": {"GROUP": [RULE, …], …},
 "defaultGroups": ["GROUP", …],
 "modelField": "model",
 "policy": {…}}
```

- **`name`** matches the file name.
- **`version`** goes up by one with every change that alters the rendered
  policy. `koala policy upgrade` compares it with the policies made from
  earlier versions, and shows the difference before applying it.
- **`groups`** are named sets of policy rules: 1–16 groups of 1–32 rules
  each. `--allow` picks among them. The `defaultGroups` are the least most
  apps need.
- **`modelField`**, if present, is the request body field that `--model`
  pins (via `body.fieldAllow`).
- **`groupPermissions`**, only for `github-app` templates, gives each
  group's token permissions, such as `{"read": {"contents": "read"}}`. The
  chosen groups' permissions are merged, the higher level winning, into
  `auth.permissions`.
- **`policy`** is a policy without `name`, `rules` and `auth.credential`.
  Rendering fills those in, applies `--origin` and `--tls-pin`, and adds
  `"template": {"name", "version", "groups"}`.

### Format 2

`"format": 2` renders a [version 2 policy](../../docs/user-guide/broker.md#version-2-policies)
([C28B](../../docs/tasks/C28B.md)). Its `policy` is a v2 policy without
`name`, `rules` and `template`; its one key, if any, is written
`"keys": {"NAME": "{credential}"}` and filled from `--credential` (default:
the policy's name). **`options`** says where `--app-id`, `--installation-id`
and `--repo` go, by JSON pointer into the policy:

```json
"options": {"app-id": {"type": "string", "required": true, "set": ["/mint/github/appId"]},
            "installation-id": {"type": "integer", "required": true, "set": ["/mint/github/installationId"]},
            "repo": {"type": "owner/name", "set": ["/mint/github/repositories"],
                     "params": {"owner": "owner", "repo": "name"}}}
```

`set` lists where the value goes (for `--repo`, the names). `params` limits
every rule whose path has all the listed `{param}`s: each gets the owners or
the names. `groupPermissions` adds to the `permissions` of the template's
`github-app` minter. A format 1 `github-app` template means the same, with
`auth` in place of the minter.

A template is valid only if its rendering passes the policy parser.
`swift test` checks both, and that the compiled-in copies equal these files.
After editing a file, run `scripts/embed-broker-templates.py`.
