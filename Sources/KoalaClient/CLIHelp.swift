import Foundation

/// C13: `koala` help, laid out like Docker's and kubectl's: an overview of
/// grouped commands, and a page per command with usage, options and
/// examples. Every page is plain text within 80 columns.
public enum CLIHelp {
    public struct Option: Sendable {
        public let flag: String
        public let text: String
        init(_ flag: String, _ text: String) { self.flag = flag; self.text = text }
    }

    public struct Command: Sendable {
        /// "run", or "volume create" for a group's subcommand.
        public let name: String
        public let summary: String
        public let usage: [String]
        public let about: String?
        public let options: [Option]
        public let examples: [String]
    }

    public struct Group: Sendable {
        public let name: String
        public let summary: String
        public let subcommands: [String]
    }

    public enum Request: Equatable, Sendable {
        case overview
        case page(String)
        case unknownTopic(String)
    }

    public static let width = 80

    // MARK: - The table

    static let json = Option("--json", "Print JSON")
    static let wait = Option("--wait", "Return only when the change has finished")
    static let timeout = Option("--timeout S", "With --wait: give up after S seconds (default 600)")
    static let managerTimeout = Option("--timeout S", "Wait at most S seconds (default 600)")
    static let resources = [
        Option("--cpus N", "Virtual CPUs (default 1)"),
        Option("--memory MiB", "Memory in MiB (default 512)"),
        Option("--disk MiB", "Disk size in MiB (default 1024)"),
    ]
    /// C32: `create`'s defaults are the profile's (ConfigurationParser).
    static let createResources = [
        Option("--cpus N", "Virtual CPUs (default 1; 2 with the full profile)"),
        Option("--memory MiB", "Memory in MiB (default 256; 1024 with the full profile)"),
        Option("--disk MiB", "Disk size in MiB (default 1024; 8192 with the full profile)"),
    ]

    public static let globalOptions = [
        Option("--json", "Print JSON, for scripts"),
        Option("--wait", "Return only when a change has finished"),
        Option("--timeout S", "Wait at most S seconds (default 600)"),
        Option("--socket PATH", "Use the manager at this socket"),
        Option("-h, --help", "Show help"),
        Option("--version", "Print the version"),
    ]

    public static let sections: [(title: String, names: [String])] = [
        ("Common commands", ["run", "create", "start", "stop", "exec", "list", "logs", "cp"]),
        ("More VM commands", ["inspect", "rm", "edit", "update", "attach", "console", "stats", "events"]),
        ("Management commands", ["template", "volume", "image", "registry", "secret", "credential", "policy", "execution",
                                 "operation", "system", "config", "runtime"]),
    ]

    public static let groups: [Group] = [
        Group(name: "template", summary: "See the VM templates for agents, and update them",
              subcommands: ["list", "inspect", "update"]),
        Group(name: "volume", summary: "Manage volumes", subcommands: ["create", "list", "rm"]),
        Group(name: "image", summary: "Manage images", subcommands: ["pull", "list", "prune"]),
        Group(name: "registry", summary: "Log in to registries", subcommands: ["login", "logout"]),
        Group(name: "secret", summary: "Manage secrets for VMs", subcommands: ["set", "inspect", "rm"]),
        Group(name: "credential", summary: "Manage keys the broker uses on \(thisHost)", subcommands: ["set", "inspect", "rm"]),
        Group(name: "policy", summary: "Manage what VMs may ask the broker to do",
              subcommands: ["templates", "create", "upgrade", "add", "validate", "list", "inspect", "rm", "disable",
                            "enable", "status", "check", "test", "suggest"]),
        Group(name: "execution", summary: "Inspect or cancel commands", subcommands: ["inspect", "cancel"]),
        Group(name: "operation", summary: "Follow a change koala accepted", subcommands: ["inspect"]),
        Group(name: "system", summary: "Install and run Koala",
              subcommands: ["install", "uninstall", "check", "info", "start", "stop"]),
        Group(name: "config", summary: "Check VM definition files", subcommands: ["validate"]),
        Group(name: "runtime", summary: "Manage VM runtimes", subcommands: ["update"]),
    ]

    public static let commands: [Command] = [
        Command(
            name: "run", summary: "Run a command in a new job VM",
            usage: ["run [OPTIONS] --image REF -- COMMAND [ARG...]"],
            about: "Creates a job VM from the image, runs COMMAND in it and streams its output. "
                + "The VM is removed when the command ends, and koala exits with the command's "
                + "exit status.",
            options: [
                Option("--image REF", "The OCI image to run (required)"),
                Option("-i", "Send your stdin to the command"),
                Option("-t", "Give the command a terminal"),
                Option("--profile P", "The runtime profile"),
            ] + resources + [
                Option("--timeout S", "Kill the command after S seconds (exit status 124)"),
                Option("--detach", "Start the command, print its ID and return"),
                Option("--result-file PATH", "Write the result as JSON"),
                Option("--json", "With --detach or --result-file: print JSON"),
                Option("--rm", "Accepted for familiarity: job VMs are always removed"),
            ],
            examples: [
                "koala run --image docker.io/library/alpine:3 -- uname -a",
                "koala run -it --image docker.io/library/alpine:3 -- /bin/sh",
            ]),
        Command(
            name: "create", summary: "Create a VM",
            usage: ["create NAME (--image REF | --catalog NAME) [OPTIONS] [-- ARG...]", "create -f FILE [--wait]",
                    "create NAME --template T [--set NAME=VALUE]... [--yes]"],
            about: "Creates a VM from an image or catalog entry, or from a VM definition file. It prints "
                + "the access the VM is given (internet, grants, ports, volumes, mounts, secrets) first. "
                + "Arguments after -- replace the image's command. With --template, it also creates the "
                + "template's broker policies and volumes, asks for any missing key, then starts the VM "
                + "and sets it up; it shows all of that and asks before changing anything.",
            options: [
                Option("-f, --file FILE", "Create from a VM definition file"),
                Option("--template T", "Create from a VM template: a name (koala template list) or a file"),
                Option("--set NAME=VALUE", "With --template: set a template parameter. Repeatable."),
                Option("--value-stdin", "With --template: read the one missing key from stdin"),
                Option("--yes", "With --template: don't ask before creating"),
                Option("--internet", "With --template: give the VM internet access, whatever the template says"),
                Option("--image REF", "An OCI image (lean profile)"),
                Option("--catalog NAME", "A Koala catalog entry (full profile)"),
                Option("--profile P", "The runtime profile: lean or full"),
                Option("--mode M", "job, service or environment (default environment)"),
            ] + createResources + [
                Option("--publish SPEC", "Publish a guest port on \(yourHost): "
                       + "[ADDR:]HOST:GUEST[/tcp|/udp]. Repeatable."),
                Option("--volume SPEC", "Attach a volume: NAME:/path[:ro]. Repeatable."),
                Option("--mount SPEC", "Share a \(hostWord) directory, read-only unless :rw: "
                       + "/host:/guest[:rw]. Repeatable."),
                Option("--env KEY=VALUE", "Set a variable for the VM's process. Repeatable."),
                Option("--user U", "Run the process as this guest user"),
                Option("--workdir DIR", "Start the process in this guest directory"),
                Option("--entrypoint PATH", "Replace the image's entrypoint"),
                Option("--no-internet", "No internet access; grants still apply. Also with --template."),
                Option("--broker GRANT=POLICY", "Reach a broker policy at GRANT.broker.koala.internal. "
                       + "Repeatable."),
                Option("--host-service SPEC", "Reach a service on \(yourHost): ADDR:PORT[,PORT][/udp]. "
                       + "Repeatable."),
                Option("--domain NAME[:PORTS]", "With --no-internet: reach this host (pypi.org, *.example.com) "
                       + "over TLS, port 443 unless given. Repeatable."),
                Option("--secret-env NAME=VAR", "Give a secret as a variable. Repeatable."),
                Option("--secret-file NAME=/PATH", "Give a secret as a file. Repeatable."),
                wait, timeout,
            ],
            examples: [
                "koala create dev --image docker.io/library/alpine:3 --wait",
                "koala create dev --image docker.io/library/alpine:3 --volume data:/data --wait",
                "koala create bot --image alpine --no-internet --broker ai=openai-main",
                "koala create dev --image alpine --no-internet --domain pypi.org",
                "koala create svc --image alpine --mode service --wait -- sleep 3600",
                "koala create -f web.json --wait",
                "koala create hermes --template hermes --set model=gpt-4.1-mini",
                "koala create hermes --template hermes --internet",
            ]),
        Command(name: "start", summary: "Start a VM", usage: ["start VM [--wait]"], about: nil,
                options: [wait, timeout], examples: ["koala start dev --wait"]),
        Command(name: "stop", summary: "Stop a VM", usage: ["stop VM [--wait]"], about: nil,
                options: [wait, timeout], examples: ["koala stop dev --wait"]),
        Command(
            name: "exec", summary: "Run a command in a running VM",
            usage: ["exec [OPTIONS] VM -- COMMAND [ARG...]"],
            about: "Streams the command's output, and exits with its exit status. With -t, "
                + "Ctrl-] then d detaches and leaves the command running; reattach with koala attach.",
            options: [
                Option("-i", "Send your stdin to the command"),
                Option("-t", "Give the command a terminal"),
                Option("--user U", "Run as this guest user"),
                Option("--workdir DIR", "Start in this guest directory"),
                Option("--env KEY=VALUE", "Set a variable. Repeatable."),
                Option("--timeout S", "Kill the command after S seconds (exit status 124)"),
                Option("--result-file PATH", "Write the result as JSON"),
                Option("--json", "With --result-file: print JSON"),
            ],
            examples: ["koala exec dev -- ls /", "koala exec -it dev -- /bin/sh"]),
        Command(name: "list", summary: "List VMs", usage: ["list [--json]"], about: nil,
                options: [json], examples: ["koala list"]),
        Command(
            name: "logs", summary: "Show a VM's or a command's output",
            usage: ["logs VM [--execution ID | --serial] [--run ID] [--follow]"],
            about: "Without --execution or --serial, shows the output of the VM's main command.",
            options: [
                Option("--execution ID", "The output of this command"),
                Option("--serial", "The VM's serial console"),
                Option("--run ID", "From this run of the VM, with --execution or --serial"),
                Option("--follow", "Keep printing new output"),
                json,
            ],
            examples: ["koala logs web --follow", "koala logs dev --serial"]),
        Command(
            name: "cp", summary: "Copy files between \(yourHost) and a VM",
            usage: ["cp [OPTIONS] SRC DST"],
            about: "One side is VM:/absolute/path. DST names the new file or directory, and must "
                + "not exist unless --replace is given.",
            options: [
                Option("--replace", "Replace DST if it exists"),
                Option("--transfer-helper PATH", "Use this koala-transfer helper"),
                json,
            ],
            examples: ["koala cp ./src dev:/work/src", "koala cp dev:/work/out.txt ./out.txt"]),
        Command(name: "inspect", summary: "Show a VM's details", usage: ["inspect VM [--json | --export]"],
                about: nil,
                options: [json, Option("--export", "Print the VM's definition, for create -f")],
                examples: ["koala inspect dev", "koala inspect --export web > web.json"]),
        Command(name: "rm", summary: "Delete a VM", usage: ["rm VM [--wait]"],
                about: "Volumes attached to the VM are kept.",
                options: [wait, timeout], examples: ["koala rm dev --wait"]),
        Command(name: "update", summary: "Change a stopped VM's definition", usage: ["update VM -f FILE [--wait]"],
                about: nil,
                options: [Option("-f, --file FILE", "The new VM definition"), wait, timeout],
                examples: ["koala update web -f web.json --wait"]),
        Command(name: "edit", summary: "Change a stopped VM's definition in your editor", usage: ["edit VM [--wait]"],
                about: "Opens the VM's definition in $VISUAL or $EDITOR (default vi), then checks and applies it. "
                    + "If it cannot be applied, the file is kept for koala update.",
                options: [wait, timeout],
                examples: ["koala edit web --wait"]),
        Command(
            name: "attach", summary: "Reattach to a running command", usage: ["attach [OPTIONS] EXECUTION"],
            about: nil,
            options: [
                Option("--no-stdin", "Show the output only; don't send stdin"),
                Option("--cursor N", "Resume the output after sequence number N"),
                Option("--result-file PATH", "Write the result as JSON"),
            ],
            examples: ["koala attach EXECUTION_ID"]),
        Command(name: "console", summary: "Show a VM's serial console", usage: ["console VM [--follow]"],
                about: nil, options: [Option("--follow", "Keep printing new output"), json],
                examples: ["koala console dev"]),
        Command(name: "stats", summary: "Show what running VMs use", usage: ["stats [VM] [--follow]"],
                about: "Without a VM, a table of every running VM. CPU, memory and processes are reported by "
                    + "each guest and not verified; disk and network are measured by the host.",
                options: [Option("--follow", "Refresh every 2 seconds until Ctrl-C"), json],
                examples: ["koala stats", "koala stats dev"]),
        Command(name: "events", summary: "Show VM events", usage: ["events [--vm VM] [--follow]"], about: nil,
                options: [Option("--vm VM", "Only this VM's events"), Option("--follow", "Keep printing new events"),
                          json],
                examples: ["koala events --vm dev --follow"]),
        Command(name: "volume create", summary: "Create a volume", usage: ["volume create NAME --size SIZE"],
                about: nil,
                options: [Option("--size SIZE", "Like 512MiB or 10GiB, from 128 MiB to 1 TiB (required)"), json],
                examples: ["koala volume create data --size 10GiB"]),
        Command(name: "template list", summary: "List the VM and policy templates", usage: ["template list"],
                about: "A VM template describes everything an agent needs: its VM, broker policies, volumes and "
                    + "setup; use one with koala create NAME --template T. A policy template is one service's "
                    + "policy; use one with koala policy create NAME --template T. Templates from koala template "
                    + "update are marked (downloaded).",
                options: [json], examples: ["koala template list"]),
        Command(
            name: "template inspect", summary: "Show what a VM template creates",
            usage: ["template inspect T|FILE [--set NAME=VALUE]... [--json]"],
            about: "Shows the template's parameters, and what koala create would make from it: the VM and what "
                + "it can reach, the policies, volumes and setup. --json prints the template itself, to copy "
                + "and change.",
            options: [Option("--set NAME=VALUE", "Set a parameter, as koala create would. Repeatable."), json],
            examples: ["koala template inspect hermes", "koala template inspect hermes --json"]),
        Command(
            name: "template update", summary: "Download the latest VM and policy templates",
            usage: ["template update [--source URL]"],
            about: "Fetches the templates published with Koala's releases, only when you run it. They are kept "
                + "only if their index is signed with the release key of this koala, and is not older than the "
                + "one you have. A downloaded template is used when its version is higher than the built-in "
                + "one. Nothing changes if any check fails. Needs a released koala (Homebrew or a release "
                + "archive).",
            options: [Option("--source URL", "Fetch from here: https://…, http:// on \(thisHost), or file:///… "
                             + "(default: the homebrew-koala repository)"), json],
            examples: ["koala template update"]),
        Command(name: "volume list", summary: "List volumes", usage: ["volume list"], about: nil,
                options: [json], examples: ["koala volume list"]),
        Command(name: "volume rm", summary: "Delete a volume", usage: ["volume rm NAME"], about: nil,
                options: [], examples: ["koala volume rm data"]),
        Command(name: "image pull", summary: "Download an image", usage: ["image pull REF [--registry-login ID]"],
                about: nil,
                options: [Option("--registry-login ID", "Use this login, from koala registry login"), wait, timeout],
                examples: ["koala image pull docker.io/library/alpine:3 --wait"]),
        Command(name: "image list", summary: "List images", usage: ["image list"], about: nil,
                options: [json], examples: ["koala image list"]),
        Command(name: "image prune", summary: "Remove images no VM uses", usage: ["image prune [--wait]"],
                about: nil, options: [wait, timeout], examples: ["koala image prune --wait"]),
        Command(
            name: "registry login", summary: "Store a registry login",
            usage: ["registry login REGISTRY --username USER [--password-stdin]"],
            about: "Prints the login ID that image pull --registry-login takes. The password is "
                + "read from a prompt, or from stdin with --password-stdin; it is never accepted "
                + "as an argument.",
            options: [Option("--username USER", "The registry user (required)"),
                      Option("--password-stdin", "Read the password from stdin"), json],
            examples: ["koala registry login ghcr.io --username me",
                       "koala registry login ghcr.io --username me --password-stdin < password.txt"]),
        Command(name: "registry logout", summary: "Delete a registry login", usage: ["registry logout LOGIN_ID"],
                about: nil, options: [], examples: ["koala registry logout LOGIN_ID"]),
        Command(
            name: "secret set", summary: "Store a secret for VMs", usage: ["secret set NAME [--value-stdin]"],
            about: "The value is read from a prompt, or from stdin with --value-stdin; it is never "
                + "accepted as an argument.",
            options: [Option("--value-stdin", "Read the value from stdin, byte for byte"), json],
            examples: ["koala secret set agent-token",
                       "koala secret set agent-token --value-stdin < token.txt"]),
        Command(name: "secret inspect", summary: "Show a secret's details, never its value",
                usage: ["secret inspect NAME"], about: nil, options: [json],
                examples: ["koala secret inspect agent-token"]),
        Command(name: "secret rm", summary: "Delete a secret", usage: ["secret rm NAME"], about: nil,
                options: [], examples: ["koala secret rm agent-token"]),
        Command(
            name: "credential set", summary: "Store a key for the broker (it never enters a VM)",
            usage: ["credential set NAME [--value-stdin]"],
            about: "The broker adds it to requests on \(thisHost); a VM gets a broker grant, never the key. "
                + "The value is read from a prompt, or from stdin with --value-stdin.",
            options: [Option("--value-stdin", "Read the value from stdin, byte for byte"), json],
            examples: ["koala credential set openai-main",
                       "koala credential set openai-main --value-stdin < key.txt"]),
        Command(name: "credential inspect", summary: "Show whether a broker key exists, never its value",
                usage: ["credential inspect NAME"], about: nil, options: [json],
                examples: ["koala credential inspect openai-main"]),
        Command(name: "credential rm", summary: "Delete a broker key", usage: ["credential rm NAME"], about: nil,
                options: [], examples: ["koala credential rm openai-main"]),
        Command(
            name: "policy templates", summary: "List the policy templates, or show one",
            usage: ["policy templates [NAME]"],
            about: "Each template is a reviewed policy for one service, with named groups of requests. Without "
                + "NAME, a table; with NAME, its description, key, groups and how to use it. Templates from "
                + "koala template update are marked (downloaded).",
            options: [json], examples: ["koala policy templates", "koala policy templates openai"]),
        Command(
            name: "policy create", summary: "Create a broker policy from a template",
            usage: ["policy create NAME --template T [--model M]... [OPTIONS]"],
            about: "Asks for the key unless the credential (default: NAME) exists. The stored policy records "
                + "its template, for koala policy upgrade. --print shows the policy and stores nothing.",
            options: [
                Option("--template T", "The template (see koala policy templates)"),
                Option("--model M", "Allow only this model; repeat for more"),
                Option("--allow G,G", "The groups of requests to allow (default: the template's)"),
                Option("--credential C", "The broker key to use (default: NAME)"),
                Option("--origin URL", "Another service with the same API under /v1, such as https://api.mistral.ai"),
                Option("--tls-pin SHA256", "Trust only this certificate (SHA-256 of its DER)"),
                Option("--app-id ID", "A GitHub App's ID or client ID (template github)"),
                Option("--installation-id N", "The App's installation (template github)"),
                Option("--repo OWNER/NAME", "Only this repository; repeat for more (template github)"),
                Option("--value-stdin", "Read the key from stdin instead of a prompt"),
                Option("--replace", "Replace an existing policy"),
                Option("--print", "Print the policy instead of storing it"),
                json,
            ],
            examples: ["koala policy create openai-main --template openai --model gpt-4.1-mini",
                       "koala policy create mistral --template openai --origin https://api.mistral.ai",
                       "koala policy create gh --template github --app-id 12 --installation-id 34"]),
        Command(
            name: "policy upgrade", summary: "Update a policy to its template's current version",
            usage: ["policy upgrade NAME [--yes]"],
            about: "Keeps the policy's name, key, service, groups and models, and shows what changes. "
                + "Nothing changes without --yes.",
            options: [Option("--yes", "Apply the change"), json],
            examples: ["koala policy upgrade openai-main"]),
        Command(
            name: "policy add", summary: "Add or replace a broker policy", usage: ["policy add -f FILE"],
            about: "A JSON policy names one upstream, its key and the allowed requests. To start one, "
                + "use koala policy create --print. A replaced policy cancels its in-flight requests.",
            options: [Option("-f, --file FILE", "The policy file"), json],
            examples: ["koala policy add -f openai-main.json"]),
        Command(name: "policy validate", summary: "Check a policy file without adding it",
                usage: ["policy validate -f FILE"], about: nil,
                options: [Option("-f, --file FILE", "The policy file"), json],
                examples: ["koala policy validate -f openai-main.json"]),
        Command(name: "policy list", summary: "List broker policies", usage: ["policy list"], about: nil,
                options: [json], examples: ["koala policy list"]),
        Command(name: "policy inspect", summary: "Show what a broker policy allows", usage: ["policy inspect NAME"],
                about: "With --json, prints the stored policy document instead.",
                options: [json], examples: ["koala policy inspect openai-main",
                                            "koala policy inspect openai-main --json > openai-main.json"]),
        Command(name: "policy rm", summary: "Remove a broker policy", usage: ["policy rm NAME"],
                about: "VMs using it lose access at once; a VM that names it no longer starts.",
                options: [], examples: ["koala policy rm openai-main"]),
        Command(name: "policy disable", summary: "Stop a policy at once, cancelling its requests",
                usage: ["policy disable NAME"], about: "The policy stays disabled until enabled, "
                    + "also across manager and broker restarts.",
                options: [json], examples: ["koala policy disable openai-main"]),
        Command(name: "policy enable", summary: "Re-enable a disabled policy", usage: ["policy enable NAME"],
                about: nil, options: [json], examples: ["koala policy enable openai-main"]),
        Command(name: "policy status", summary: "Show broker use per VM (counters only)",
                usage: ["policy status"], about: nil, options: [json], examples: ["koala policy status"]),
        Command(name: "policy check", summary: "Read the policies' credentials again and say which didn't load",
                usage: ["policy check"],
                about: "After a Koala upgrade, macOS asks whether the new koala-broker may use each "
                    + "credential: choose Always Allow. This asks again for any not yet allowed.",
                options: [json], examples: ["koala policy check"]),
        Command(name: "policy test", summary: "Say whether a policy lets a request through, and why (nothing is sent)",
                usage: ["policy test NAME METHOD TARGET [--model M] [--field K=V]...",
                        "policy test -f FILE METHOD TARGET [--model M] [--field K=V]..."],
                about: "Checks the request as the broker would: the rules, the query and the pinned body fields. "
                    + "Limits, the key and the service's answer aren't tested. Exits 0 if allowed, 1 if refused.",
                options: [Option("-f FILE", "Test a policy file not yet added, instead of a stored policy"),
                          Option("--model M", "Send a JSON body with model M"),
                          Option("--field K=V", "Send a JSON body with field K set to V (repeatable)"), json],
                examples: ["koala policy test openai-main POST /v1/chat/completions --model gpt-4o-mini",
                           "koala policy test -f my-api.json GET /v1/models"]),
        Command(name: "policy suggest", summary: "List what the broker refused under a policy, and offer to allow it",
                usage: ["policy suggest NAME"],
                about: "The broker keeps the requests it refused in memory while it runs (method, path, query "
                    + "names, a pinned field's value). In a terminal this asks, for each, whether to add the "
                    + "smallest change that would allow it; otherwise it only lists them.",
                options: [json], examples: ["koala policy suggest openai-main"]),
        Command(name: "execution inspect", summary: "Show a command's status and result",
                usage: ["execution inspect EXECUTION"], about: nil, options: [json],
                examples: ["koala execution inspect EXECUTION_ID"]),
        Command(name: "operation inspect", summary: "Show a change's status and result, or wait for it",
                usage: ["operation inspect [--wait] OPERATION"],
                about: "Without --wait, a command that changes a VM (create, start, stop, rm, update) "
                    + "returns once koala accepts the change, and prints its operation ID. This shows "
                    + "whether it is still running, or how it ended and why.",
                options: [wait, timeout, json],
                examples: ["koala operation inspect OPERATION_ID", "koala operation inspect OPERATION_ID --wait"]),
        Command(name: "execution cancel", summary: "Cancel a running command",
                usage: ["execution cancel EXECUTION"], about: nil, options: [wait, timeout],
                examples: ["koala execution cancel EXECUTION_ID"]),
        Command(
            name: "system install", summary: "Install Koala for your user and start it",
            usage: ["system install [--stop-vms]"],
            about: "Run it again from a newer release to upgrade. Needs no sudo.",
            options: [
                Option("--stop-vms", "Stop running VMs first (needed to upgrade)"),
                Option("--root DIR", "Install into DIR instead of ~/.koala (for testing)"),
                Option("--registry-leaf-sha256 HEX", "Pin the runtime registry's TLS certificate "
                       + "(for testing)"),
                json,
            ],
            examples: ["koala system install"]),
        Command(
            name: "system uninstall", summary: "Remove Koala for your user",
            usage: ["system uninstall [--stop-vms] [--purge --yes]"],
            about: "Keeps VMs, volumes, images and runtimes unless --purge is given.",
            options: [
                Option("--stop-vms", "Stop running VMs first"),
                Option("--purge", "Also delete all Koala data and its keychain items"),
                Option("--yes", "Confirm --purge"),
                Option("--root DIR", "The DIR given to system install (for testing)"),
                json,
            ],
            examples: ["koala system uninstall", "koala system uninstall --purge --yes"]),
        Command(name: "system info", summary: "Show the manager's status", usage: ["system info"], about: nil,
                options: [json], examples: ["koala system info"]),
        Command(name: "system check", summary: "Check that this host can run Koala", usage: ["system check"],
                about: "Each failed check says how to fix it. Koala never runs a privileged step itself.",
                options: [json], examples: ["koala system check"]),
        Command(name: "system start", summary: "Start the manager", usage: ["system start"], about: nil,
                options: [managerTimeout], examples: ["koala system start"]),
        Command(name: "system stop", summary: "Stop the manager", usage: ["system stop [--stop-vms]"], about: nil,
                options: [Option("--stop-vms", "Stop running VMs first"), managerTimeout],
                examples: ["koala system stop --stop-vms"]),
        Command(name: "config validate", summary: "Check a VM definition file without creating anything",
                usage: ["config validate -f FILE"], about: nil,
                options: [Option("-f, --file FILE", "The VM definition to check (required)")],
                examples: ["koala config validate -f web.json"]),
        Command(name: "runtime update", summary: "Switch a stopped VM to another runtime bundle",
                usage: ["runtime update VM --bundle DIGEST [--rollback]"], about: nil,
                options: [Option("--bundle DIGEST", "The runtime bundle to use (required)"),
                          Option("--rollback", "Go back to the previous bundle"), wait, timeout],
                examples: ["koala runtime update dev --bundle sha256:DIGEST --wait"]),
    ]

    // MARK: - Pages

    public static func command(_ name: String) -> Command? { commands.first { $0.name == name } }
    public static func group(_ name: String) -> Group? { groups.first { $0.name == name } }

    /// C13A: every way to type `name`, besides `name` itself.
    public static func aliases(of name: String) -> [String] {
        let top = CLIArguments.aliases.filter { $0.value.joined(separator: " ") == name }.keys.sorted { a, b in
            (a.count, a) < (b.count, b)
        }
        let parts = name.split(separator: " ").map(String.init)
        let nested = parts.count == 2
            ? CLIArguments.subcommandAliases.filter { $0.value == parts[1] }.keys.sorted().map { "\(parts[0]) \($0)" }
            : []
        return nested + top
    }

    /// `name`, followed by its one-word aliases in parentheses: `list (ps, ls)`.
    static func label(_ name: String, within group: String? = nil) -> String {
        let short = aliases(of: group.map { "\($0) \(name)" } ?? name).compactMap { alias -> String? in
            let words = alias.split(separator: " ")
            if let group { return words.count == 2 && words[0] == group ? String(words[1]) : nil }
            return words.count == 1 ? alias : nil
        }
        return short.isEmpty ? name : "\(name) (\(short.joined(separator: ", ")))"
    }

    static func summary(_ name: String) -> String {
        command(name)?.summary ?? group(name)?.summary ?? ""
    }

    /// C13B: Koala's own mascot, shown above the overview on a terminal.
    /// Braille dots, drawn from simple shapes by scripts/koala-mascot.py.
    public static let mascot = #"""
        ⠀⢀⣤⠶⠞⠲⢦⣄⠀⠀⠀⠀⠀⠀⠀⠀⣠⡴⠖⠳⠶⣤⡀
        ⢀⡞⠁⠀⠀⠀⠀⠙⣧⣠⡤⠴⠦⢤⣄⣼⠋⠀⠀⠀⠀⠈⢳⡀
        ⢸⠁⠀⠠⠡⠡⢠⡾⠋⠀⠀⠀⠀⠀⠀⠙⢷⡤⠡⠡⠡⠀⠈⡇
        ⢸⡄⠀⠡⠡⢱⠏⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠹⡧⠡⠡⠁⢠⡇
        ⠀⢳⣄⠀⠁⣿⠀⠀⠀⠿⢀⣴⣦⡀⠿⠀⠀⠀⣷⠁⠁⣠⡞
        ⠀⠀⠉⠛⠶⢿⡀⠀⠀⠀⣾⣴⣿⣷⠀⠀⠀⢀⡿⠶⠛⠉
        ⠀⠀⠀⠀⠀⠈⢷⡀⠀⠀⠘⢿⡿⠃⠀⠀⢀⡾⠁
        ⠀⠀⠀⠀⠀⠀⣠⡿⠶⣤⣀⣀⣀⣀⣤⠶⢿⣄
        ⠀⠀⠀⠀⠀⣼⠏⠀⠈⡇⠉⡩⢉⠉⢸⠁⠀⠹⣧
        ⠀⠀⠀⠀⠀⢿⡄⠀⣠⠇⢊⠔⡡⢊⠸⣄⠀⢠⡿
        ⠀⠀⠀⠀⠀⣨⣿⢿⣁⡀⠁⠊⠔⠁⢀⣈⡿⣿⣅
        ⠀⠀⠀⠀⠈⠻⠷⠤⠬⠿⠛⠛⠛⠛⠿⠥⠤⠾⠟⠁
        """#

    /// The overview; with `mascot`, the mascot and a blank line first.
    public static func overview(mascot: Bool) -> String {
        mascot ? Self.mascot + "\n\n" + overview() : overview()
    }

    public static func overview() -> String {
        var lines = ["Usage:  koala [OPTIONS] COMMAND", "",
                     "Run AI agents and other Linux workloads, each in its own VM on \(yourHost).", ""]
        let column = sections.flatMap(\.names).map { label($0).count }.max()! + 4
        for section in sections {
            lines.append("\(section.title):")
            for name in section.names {
                lines += wrap(summary(name), first: "  " + pad(label(name), column), indent: column + 2)
            }
            lines.append("")
        }
        lines.append("Global options:")
        lines += table(globalOptions)
        lines += ["", "Run 'koala COMMAND --help' for more information on a command."]
        return lines.joined(separator: "\n")
    }

    /// The page for a command ("run", "volume create") or a group ("volume").
    public static func page(_ name: String) -> String? {
        if let group = group(name) {
            var lines = ["Usage:  koala \(group.name) COMMAND", "", "\(group.summary).", "", "Commands:"]
            let column = group.subcommands.map { label($0, within: group.name).count }.max()! + 4
            for sub in group.subcommands {
                lines += wrap(summary("\(group.name) \(sub)"), first: "  " + pad(label(sub, within: group.name), column),
                              indent: column + 2)
            }
            lines += ["", "Run 'koala \(group.name) COMMAND --help' for more information on a command."]
            return lines.joined(separator: "\n")
        }
        guard let command = command(name) else { return nil }
        var lines = command.usage.enumerated().map { index, usage in
            (index == 0 ? "Usage:  koala " : "        koala ") + usage
        }
        lines += ["", "\(command.summary)."]
        let aliases = aliases(of: command.name)
        if !aliases.isEmpty { lines += ["", "Aliases:"] + wrap(aliases.map { "koala " + $0 }.joined(separator: ", "), first: "  ", indent: 2) }
        if let about = command.about { lines += [""] + wrap(about, first: "", indent: 0) }
        if !command.options.isEmpty { lines += ["", "Options:"] + table(command.options) }
        if !command.examples.isEmpty {
            lines += ["", "Examples:"] + command.examples.flatMap { wrap($0, first: "  ", indent: 4) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Usage errors

    /// The lines for a usage error from the parser, for `arguments`. A
    /// message that is a bare synopsis ("volume create NAME --size …") is
    /// replaced by the command's usage lines.
    public static func usageError(_ message: String, arguments: [String]) -> [String] {
        let topic = topicName(arguments.prefix { $0 != "--" }.filter { !$0.hasPrefix("-") })
        let hint = "Run 'koala \(topic.map { $0 + " " } ?? "")--help' for more information."
        guard let name = topic, let command = command(name), isSynopsis(message, of: name) else {
            return ["koala: \(message)", hint]
        }
        return ["koala \(name): missing or unexpected arguments."]
            + command.usage.enumerated().map { ($0.offset == 0 ? "Usage:  koala " : "        koala ") + $0.element }
            + [hint]
    }

    /// Whether `message` restates the syntax of `name`: it starts with the
    /// command and holds an option list or an upper-case placeholder.
    static func isSynopsis(_ message: String, of name: String) -> Bool {
        guard message.hasPrefix(name + " ") else { return false }
        return message.contains("[") || message.split(separator: " ").contains { word in
            word.count >= 2 && word.allSatisfy { $0.isUppercase || $0 == "_" }
        }
    }

    // MARK: - Requests

    /// The help asked for by `arguments`, or nil when they ask for none:
    /// `help [TOPIC...]`, or `-h`/`--help` anywhere before `--`.
    public static func request(_ arguments: [String]) -> Request? {
        let own = Array(arguments.prefix { $0 != "--" })
        let words = own.filter { !$0.hasPrefix("-") }
        if words.first == "help" {
            let topic = Array(words.dropFirst())
            if topic.isEmpty { return .overview }
            guard let name = topicName(topic), name == CLIArguments.expandingAliases(topic).joined(separator: " ") else {
                return .unknownTopic(topic.joined(separator: " "))
            }
            return .page(name)
        }
        guard own.contains("--help") || own.contains("-h") else { return nil }
        return topicName(words).map(Request.page) ?? .overview
    }

    /// The command or group named by the first known word in `words`, and
    /// the following subcommand when there is one.
    public static func topicName(_ words: [String]) -> String? {
        guard let start = words.firstIndex(where: {
            command($0) != nil || group($0) != nil || CLIArguments.aliases[$0] != nil
        }) else { return nil }
        let words = CLIArguments.expandingAliases(Array(words[start...]))
        let first = words[0]
        if let group = group(first), words.count > 1, group.subcommands.contains(words[1]) {
            return "\(first) \(words[1])"
        }
        return first
    }

    // MARK: - Layout

    static func pad(_ text: String, _ count: Int) -> String {
        text.count >= count ? text + " " : text + String(repeating: " ", count: count - text.count)
    }

    /// Options as an aligned two-column table. A long flag puts its text on
    /// the next line.
    /// L06F1, L09B: the host in help text: "your Mac", "this Mac" and "Mac"
    /// on macOS; "this computer" for both phrases and "host" on Linux (L01C4).
    #if canImport(Darwin)
    public static let hostWord = "Mac", yourHost = "your Mac", thisHost = "this Mac"
    #else
    public static let hostWord = "host", yourHost = "this computer", thisHost = "this computer"
    #endif

    static func table(_ options: [Option]) -> [String] {
        let flags = options.map { $0.flag.hasPrefix("--") ? "    " + $0.flag : $0.flag }
        let column = min(flags.map(\.count).max()! + 4, 30)
        var lines: [String] = []
        for (flag, option) in zip(flags, options) {
            if flag.count + 4 > column {
                lines.append("  " + flag)
                lines += wrap(option.text, first: String(repeating: " ", count: column + 2), indent: column + 2)
            } else {
                lines += wrap(option.text, first: "  " + pad(flag, column), indent: column + 2)
            }
        }
        return lines
    }

    /// C32: one line (already escaped) wrapped at 100 columns between words, its
    /// continuation lines `indent` columns in. A word longer than the room
    /// (a URL) stays whole.
    /// The spacing inside a line (a padded column) is kept. C32A: with
    /// `between`, it breaks only after that separator (", " keeps `6144 MiB`
    /// whole); a piece longer than the room stays whole.
    public static func wrapLine(_ line: String, indent: Int, between separator: String,
                                width: Int = OperationText.width) -> [String] {
        guard line.count > width else { return [line] }
        var lines: [String] = [], current = ""
        for piece in line.components(separatedBy: separator) {
            let next = current.isEmpty ? piece : current + separator + piece
            if !current.isEmpty, next.count > width {
                lines.append(current + separator.trimmingCharacters(in: .whitespaces))
                current = String(repeating: " ", count: indent) + piece
            } else {
                current = next
            }
        }
        return lines + [current]
    }

    /// The spacing inside a line (a padded column) is kept.
    public static func wrapLine(_ line: String, indent: Int, width: Int = OperationText.width) -> [String] {
        var lines: [String] = []
        var rest = Array(line), lead = rest.prefix { $0 == " " }.count
        let pad = Array(repeating: Character(" "), count: indent)
        while rest.count > width {
            // The last space that fits, past the line's own indent; else the
            // first after it (a long word stays whole).
            let fits = rest[lead...width].lastIndex(of: " ")
            guard let cut = fits ?? rest[(width + 1)...].firstIndex(of: " ") else { break }
            var end = cut
            while end > lead, rest[end - 1] == " " { end -= 1 }
            lines.append(String(rest[..<end]))
            rest = pad + rest[(cut + 1)...].drop { $0 == " " }
            lead = indent
        }
        return lines + [String(rest)]
    }

    /// `text` after `first`, wrapped at `width`, continuing at `indent`.
    static func wrap(_ text: String, first: String, indent: Int, width: Int = width) -> [String] {
        var lines: [String] = []
        var line = first
        var empty = true
        for word in text.split(separator: " ") {
            if !empty && line.count + 1 + word.count > width {
                lines.append(line)
                line = String(repeating: " ", count: indent)
                empty = true
            }
            line += (empty ? "" : " ") + word
            empty = false
        }
        lines.append(line)
        return lines
    }
}
