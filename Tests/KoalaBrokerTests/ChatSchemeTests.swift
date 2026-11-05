import Foundation
@testable import KoalaBroker
import Testing

// B01B2: a key in the URL path and `Authorization: TYPE`, `@` in literals,
// `,` in query values, the guard's encoded forms, and the chat-platform
// templates (C28F: as version 2 policies).

private func policy(keys: [String: String] = ["tg": "tg"], add: [[String: Any]] = [],
                    rules: [[String: Any]]) throws -> BrokerPolicy {
    try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
        "version": 2, "name": "chat", "upstream": ["origin": "https://api.example.com"], "keys": keys, "add": add,
        "rules": rules,
        "requestHeaders": ["content-type"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ] as [String: Any]))
}

private var telegramRules: [[String: Any]] {
    [["method": "POST", "path": "/bot{key:tg}/getMe"], ["method": "GET", "path": "/file/bot{key:tg}/{folder}/{file}"]]
}
private var bot: [[String: Any]] { [["header": "authorization", "value": "Bot {key:d}"]] }

private func error(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch let error as PolicyError { return error.description } catch let error as Refusal {
        return error.code
    } catch { return "\(error)" }
}

@Test func pathKeysParseStrictly() throws {
    let telegram = try policy(rules: telegramRules)
    #expect(telegram.credentialName == "tg" && telegram.additions.isEmpty)
    #expect(telegram.rules[0].segments == [.credential(prefix: "bot", key: "tg"), .literal("getMe")])
    #expect(telegram.rules[1].segments == [.literal("file"), .credential(prefix: "bot", key: "tg"), .parameter("folder"), .parameter("file")])
    #expect(try policy(rules: [["method": "POST", "path": "/api/webhooks/{id}/{key:tg}"]])
        .rules[0].segments.last == .credential(prefix: "", key: "tg"))
    let refused: [(rules: [[String: Any]], says: String)] = [
        ([["method": "POST", "path": "/bot{key:tg}/{key:tg}"]], "one PREFIX{key:NAME}"),
        ([["method": "POST", "path": "/bot{key:other}/getMe"]], "{key:other} in /bot{key:other}/getMe is not in keys"),
        ([["method": "POST", "path": "/bot{credential}/getMe"]], "name the key, PREFIX{key:NAME}"),
        ([["method": "POST", "path": "/bot{key:tg}/{x}", "params": ["credential": ["a"]]]], "the key's place"),
        ([["method": "POST", "path": "/{a}{key:tg}/x"]], "one PREFIX{key:NAME}"),
        ([["method": "POST", "path": "/b@t{key:tg}/x"]], "one PREFIX{key:NAME}"),
        ([["method": "POST", "path": "/bot{key:tg}x/y"]], "invalid segment"),
        ([["method": "POST", "path": "/{key:tg/x"]], "invalid segment"),
    ]
    for (rules, says) in refused {
        let message = error { _ = try policy(rules: rules) }
        #expect(message?.contains(says) == true, "\(rules) -> \(message ?? "parsed")")
    }
    // A key that nothing uses is refused.
    #expect(error { _ = try policy(rules: [["method": "GET", "path": "/v1/models"]]) }?.contains("keys.tg: not used") == true)
}

@Test func pathSchemeDiscardsThePlaceholderAndSendsTheKey() throws {
    let telegram = try policy(rules: telegramRules)
    let key = ["tg": Array("123456789:AAH-def_GHIjkl0123456789abcdefghijk".utf8)]
    let me = try telegram.match(method: "POST", target: "/bot0:koala-brokered/getMe", headers: [])
    #expect(me.upstreamPath(keys: key) == "/bot123456789:AAH-def_GHIjkl0123456789abcdefghijk/getMe")
    let marked = try telegram.match(method: "POST", target: "/botGUEST-MARK.1~x:y/getMe", headers: [])
    let upstream = try #require(marked.upstreamPath(keys: key))
    #expect(!upstream.contains("GUEST-MARK"), "the guest's placeholder is never sent")
    let file = try telegram.match(method: "GET", target: "/file/bot0:x/documents/file_1.txt", headers: [])
    #expect(file.upstreamPath(keys: key) == "/file/bot123456789:AAH-def_GHIjkl0123456789abcdefghijk/documents/file_1.txt")
    // python-telegram-bot quotes its file URLs: the placeholder arrives encoded, and is still discarded.
    let quoted = try telegram.match(method: "GET", target: "/file/bot0%3Akoala-brokered/documents/file_1.txt", headers: [])
    #expect(quoted.upstreamPath(keys: key) == "/file/bot123456789:AAH-def_GHIjkl0123456789abcdefghijk/documents/file_1.txt")
    // A key can't add a segment, a query or a fragment: those bytes are encoded.
    let odd = ["tg": Array("ab/c?d#e%f+g=h&i j".utf8)]
    let encoded = try #require(me.upstreamPath(keys: odd))
    #expect(encoded == "/botab%2Fc%3Fd%23e%25f%2Bg%3Dh%26i%20j/getMe")
    #expect(encoded.split(separator: "/").count == 2 && !encoded.contains("?") && !encoded.contains("#"))
    // No key, no request: never the guest's placeholder instead.
    #expect(me.upstreamPath(keys: [:]) == nil && me.upstreamPath(keys: ["tg": []]) == nil)
    // Policies without a slot send the path as it came.
    let plain = try policy(keys: ["c": "c"], add: [["header": "authorization", "value": "Bearer {key:c}"]],
                           rules: [["method": "GET", "path": "/v1/models"]])
    #expect(try plain.match(method: "GET", target: "/v1/models", headers: []).upstreamPath(keys: [:]) == "/v1/models")

    for (target, code) in [("/xbot0:a/getMe", "not_allowed"), ("/bot/getMe", "not_allowed"),
                           ("/bot0:a@b/getMe", "not_allowed"), ("/bot0:a!/getMe", "not_allowed"),
                           ("/bot" + String(repeating: "a", count: 257) + "/getMe", "not_allowed"),
                           ("/bot0:a/getMe/extra", "not_allowed"), ("/BOT0:a/getMe", "not_allowed"),
                           ("/bot0:a%2Fb/getMe", "bad_target"), ("/bot0:a%2eb/getMe", "bad_target"),
                           ("/bot0:a%5Cb/getMe", "bad_target"), ("/bot0:a/../getMe", "bad_target"),
                           ("/bot0:a b/getMe", "bad_target"), ("/bot0:a//getMe", "bad_target")] {
        #expect(error { _ = try telegram.match(method: "POST", target: target, headers: []) } == code, "\(target)")
    }
    #expect(try telegram.match(method: "POST", target: "/bot" + String(repeating: "a", count: 256) + "/getMe", headers: [])
        .rule.path == "/bot{key:tg}/getMe")
    #expect(error { _ = try telegram.match(method: "GET", target: "/bot0:a/getMe", headers: []) } == "not_allowed")
}

@Test func authorizationTakesAnyTypeTheFileWrites() throws {
    let rules: [[String: Any]] = [["method": "GET", "path": "/api/v10/users/@me"]]
    let discord = try policy(keys: ["d": "d"], add: bot, rules: rules)
    #expect(discord.credentialName == "d" && discord.additions[0].render(["d": Array("k".utf8)]) == Array("Bot k".utf8))
    // The guest's own Authorization header is never forwarded.
    let matched = try discord.match(method: "GET", target: "/api/v10/users/@me",
                                    headers: [("Authorization", "Bot guest-value"), ("Content-Type", "application/json")])
    #expect(matched.headers.map(\.0) == ["content-type"])
}

@Test func literalsMayUseAtAndQueryValuesMayUseCommas() throws {
    let discord = try policy(keys: ["d": "d"], add: bot, rules: [
        ["method": "GET", "path": "/api/v10/users/@me"], ["method": "GET", "path": "/api/v10/channels/{channel}"],
        ["method": "GET", "path": "/api/conversations.list", "query": ["types", "limit"]],
    ])
    #expect(try discord.match(method: "GET", target: "/api/v10/users/@me", headers: []).rule.path == "/api/v10/users/@me")
    #expect(error { _ = try discord.match(method: "GET", target: "/api/v10/users/@you", headers: []) } == "not_allowed")
    // A parameter's value keeps the old characters: no `@` where the guest chooses.
    #expect(error { _ = try discord.match(method: "GET", target: "/api/v10/channels/@me", headers: []) } == "not_allowed")
    let list = try discord.match(method: "GET", target: "/api/conversations.list?types=public_channel,private_channel&limit=5",
                                 headers: [])
    #expect(list.query.map(\.1) == ["public_channel,private_channel", "5"])
    for target in ["/api/conversations.list?types=a=b", "/api/conversations.list?types=a;b", "/api/conversations.list?types=a/b"] {
        #expect(error { _ = try discord.match(method: "GET", target: target, headers: []) } == "bad_query", "\(target)")
    }
    #expect(error { _ = try discord.match(method: "GET", target: "/api/conversations.list?types=a,b&x=1", headers: []) }
        == "query_not_allowed")
}

@Test func echoGuardRefusesTheKeyPercentEncoded() throws {
    let raw = Array("ab/c?d#e%f+g=h-123:x_y~z".utf8)
    let credential = try BrokerCredential(raw)
    let path = Array("ab%2Fc%3Fd%23e%25f%2Bg%3Dh-123:x_y~z".utf8)
    let query = Array("ab%2Fc%3Fd%23e%25f%2Bg%3Dh%2D123%3Ax%5Fy%7Ez".utf8)
    for form in [path, query] {
        #expect(credential.appears(in: Array("{\"url\": \"/bot".utf8) + form + Array("/getMe\"}".utf8)))
        let stream = Array("data: ".utf8) + form + Array(" end".utf8)
        for split in 1..<stream.count {
            var guardian = EchoGuard(credential)
            var released: [UInt8] = []
            var tripped = false
            for piece in [Array(stream[0..<split]), Array(stream[split...])] {
                guard let ready = guardian.feed(piece) else { tripped = true; break }
                released += ready
            }
            #expect(tripped && !contains(released, form), "split \(split)")
        }
    }
    // A Telegram token is its own path form; its query form still counts.
    let token = try BrokerCredential(Array("123456789:AAH-def_GHI".utf8))
    #expect(token.appears(in: Array("123456789%3AAAH%2Ddef%5FGHI".utf8)))
    #expect(!token.appears(in: Array("123456789:AAH-def_GH".utf8)))
    // The query scheme's wire encoding is unchanged by the shared encoder.
    let printable = Array(UInt8(0x21)...UInt8(0x7e))
    #expect(String(decoding: percentEncoded(printable, keeping: isAlnum), as: UTF8.self)
        == String(bytes: printable, encoding: .ascii)!.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
}

@Test func chatTemplatesRenderTheirSchemesAndGroups() throws {
    let telegram = try #require(PolicyTemplate.builtIn["telegram"])
    #expect(telegram.key == "URL path" && telegram.modelField == nil && telegram.defaultOrigin == "https://api.telegram.org")
    let bot = try BrokerPolicy.parse(try telegram.render(.init(name: "tg")))
    #expect(bot.keys == ["bot": "tg"] && bot.additions.isEmpty && bot.rules.count == 10)
    #expect(bot.guestEnvironment["TELEGRAM_BOT_TOKEN"] == "0:koala-brokered")
    #expect(try bot.match(method: "POST", target: "/bot0:koala-brokered/getUpdates", headers: []).upstreamPath(keys: ["bot": Array("1:k".utf8)])
        == "/bot1:k/getUpdates")
    #expect(error { _ = try bot.match(method: "GET", target: "/file/bot0:x/documents/file_1.txt", headers: []) } == "not_allowed")
    let everything = try BrokerPolicy.parse(try telegram.render(.init(name: "tg", groups: telegram.groups)))
    #expect(everything.rules.count == 20)
    #expect(try everything.match(method: "GET", target: "/file/bot0:x/documents/file_1.txt", headers: []).rule.path
        == "/file/bot{key:bot}/{folder}/{file}")
    #expect(error { _ = try telegram.render(.init(name: "tg", models: ["m"])) }?.contains("no model to pin") == true)

    let slack = try BrokerPolicy.parse(try #require(PolicyTemplate.builtIn["slack"]).render(.init(name: "slack")))
    #expect(slack.additions.map(\.template) == ["Bearer {key:bot}"] && slack.rules.count == 14)
    #expect(try slack.match(method: "GET", target: "/api/conversations.history?channel=C1&limit=5", headers: []).query.count == 2)
    #expect(error { _ = try slack.match(method: "POST", target: "/api/admin.users.list", headers: []) } == "not_allowed")

    let discord = try BrokerPolicy.parse(try #require(PolicyTemplate.builtIn["discord"]).render(.init(name: "dc")))
    #expect(discord.additions.map(\.template) == ["Bot {key:bot}"] && discord.rules.count == 6)
    #expect(try discord.match(method: "GET", target: "/api/v10/users/@me", headers: []).rule.path == "/api/v10/users/@me")
    #expect(error { _ = try discord.match(method: "DELETE", target: "/api/v10/guilds/1", headers: []) } == "not_allowed")

    func described(_ policy: BrokerPolicy) -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: policy.describe().map { ($0.label, $0.lines) })
    }
    #expect(described(bot)["key"] == ["bot: credential tg"] && described(bot)["adds"] == nil)
    #expect(described(discord)["key"] == ["bot: credential dc"])
    #expect(described(discord)["adds"] == ["header authorization: Bot <key bot>"])
}
