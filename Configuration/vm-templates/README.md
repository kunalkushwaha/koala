# Agent VM templates

Reviewed templates for `koala create NAME --template T` ([W14](../../docs/tasks/W14.md)).
They are compiled into `koala`, by `scripts/embed-vm-templates.py`:

```sh
koala template list
koala template inspect hermes
koala create hermes --template hermes --set model=gpt-4.1-mini
```

- `hermes.json`: the Hermes agent's gateway ([the guide](../../docs/user-guide/example-hermes.md)),
  with its model key on the Mac (an `openai` broker policy), internet off,
  its data on a volume, and its four `hermes config set` lines as setup.

A built-in template is added only for an agent that has run on a real VM
from it. Others are documented as template files in their guide pages.

## Format

The user guide's [VM templates](../../docs/user-guide/templates.md#your-own-templates)
page describes the format for users. In short:

```json
{"format": 1, "name": "NAME", "version": 1, "description": "…",
 "parameters": {"P": {"description": "…", "type": "string|integer", "default": …}},
 "policies": [{"name": "…", "template": "openai", "credential": "…", "origin": "…", "tlsPin": "…",
               "groups": ["…"], "models": ["…"]}],
 "volumes": [{"name": "…", "size": "2GiB"}],
 "vm": {VM spec without "name"},
 "setup": {"ready": {"command": [ARG, …], "user": "…", "timeoutSeconds": 300},
           "commands": [{"command": [ARG, …], "user": "…"}], "restart": true},
 "notes": ["…"]}
```

- **`name`** matches the file name. **`version`** goes up by one with every
  change to what the template makes.
- **Parsing is strict:**
  - unknown or duplicate keys, wrong types and values out of range fail,
    with a JSON pointer;
  - a template is at most 64 KiB;
  - parameters are at most 16, policies and volumes at most 8 each, setup
    commands and notes at most 16 each.
- **`{{P}}`** in a string value is replaced by parameter P's value, and
  `{{vm}}` by the VM's name. Only values are replaced, never keys, and the
  replaced text is not scanned again. A string that is exactly one integer
  parameter's reference becomes that integer. A `{{` that doesn't start a
  reference is an error.
- **Koala adds three labels** to the spec: `koala.dev/template`,
  `koala.dev/template-version` and `koala.dev/template-source`
  (`built-in` or `file`). A template may not set them.
- **The rendered spec passes the same parser** as `koala create -f`. Its
  mode is `service` or `environment`. Each policy passes the broker's
  policy parser, and must be used by a broker grant in the spec. Each
  volume must be one of the spec's volumes.

`swift test` checks that every built-in parses and renders, and that the
compiled-in copies equal these files. After editing a file, run
`scripts/embed-vm-templates.py`.
