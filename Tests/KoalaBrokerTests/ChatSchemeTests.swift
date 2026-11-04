import Foundation
@testable import KoalaBroker
import Testing

// B01B2: the `path` and `authorization` schemes, `@` in literals, `,` in
// query values, the guard's encoded forms, and the chat-platform templates.

private func policy(auth: [String: Any], rules: [[String: Any]]) throws -> BrokerPolicy {
    try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
        "version": 1, "name": "chat", "upstream": ["origin": "https://api.example.com"], "auth": auth, "rules": rules,
        "requestHeaders": ["content-type"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ] as [String: Any]))
}

private var pathAuth: [String: Any] { ["scheme": "path", "credential": "tg"] }
private var telegramRules: [[String: Any]] {
    [["method": "POST", "path": "/bot{credential}/getMe"], ["method": "GET", "path": "/file/bot{credential}/{folder}/{file}"]]
}

private func error(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch let error as PolicyError { return error.description } catch let error as Refusal {
        return error.code
    } catch { return "\(error)" }
}

@Test func pathSchemeParsesStrictly() throws {
    let telegram = try policy(auth: pathAuth, rules: telegramRules)
    #expect(telegram.scheme == .path && telegram.credentialName == "tg")
    #expect(telegram.rules[0].segments == [.credential(prefix: "bot", key: "main"), .literal("getMe")])
    #expect(telegram.rules[1].segments == [.literal("file"), .credential(prefix: "bot", key: "main"), .parameter("folder"), .parameter("file")])
    #expect(try policy(auth: pathAuth, rules: [["method": "POST", "path": "/api/webhooks/{id}/{credential}"]])
        .rules[0].segments.last == .credential(prefix: "", key: "main"))
    let refused: [(auth: [String: Any], rules: [[String: Any]], says: String)] = [
        (pathAuth, [["method": "POST", "path": "/bot{credential}/getMe"], ["method": "GET", "path": "/v1/models"]],
         "needs one {credential} segment"),
        (pathAuth, [["method": "POST", "path": "/bot{credential}/{credential}"]], "one PREFIX{credential}"),
        (["scheme": "bearer", "credential": "tg"], telegramRules, "needs the path auth scheme"),
        (["scheme": "none"], [["method": "GET", "path": "/{credential}"]], "needs the path auth scheme"),
        (pathAuth, [["method": "POST", "path": "/bot{credential}/{x}", "params": ["credential": ["a"]]]], "the key's place"),
        (pathAuth, [["method": "POST", "path": "/{a}{credential}/x"]], "one PREFIX{credential}"),
        (pathAuth, [["method": "POST", "path": "/b@t{credential}/x"]], "one PREFIX{credential}"),
        (pathAuth, [["method": "POST", "path": "/bot{credential}x/y"]], "invalid segment"),
        (pathAuth, [["method": "POST", "path": "/{credential/x"]], "invalid segment"),
        (["scheme": "path", "credential": "tg", "prefix": "bot"], telegramRules, "unknown field prefix"),
        (["scheme": "path"], telegramRules, "missing field credential"),
    ]
    for (auth, rules, says) in refused {
        let message = error { _ = try policy(auth: auth, rules: rules) }
        #expect(message?.contains(says) == true, "\(rules) -> \(message ?? "parsed")")
    }
    // Credentials need https, as for every scheme.
    #expect(error {
        _ = try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
            "version": 1, "name": "chat", "upstream": ["origin": "http://127.0.0.1:8080"], "auth": pathAuth,
            "rules": telegramRules, "requestHeaders": [], "responseHeaders": [],
            "body": ["maxKiB": 1, "contentTypes": []],
            "perVM": ["requestsPerMinute": 1, "concurrency": 1, "responseMiB": 1, "timeoutSeconds": 1, "idleSeconds": 1],
        ] as [String: Any]))
    }?.contains("require an https origin") == true)
}

@Test func pathSchemeDiscardsThePlaceholderAndSendsTheKey() throws {
    let telegram = try policy(auth: pathAuth, rules: telegramRules)
    let key = Array("123456789:AAH-def_GHIjkl0123456789abcdefghijk".utf8)
    let me = try telegram.match(method: "POST", target: "/bot0:koala-brokered/getMe", headers: [])
    #expect(me.upstreamPath(key: key) == "/bot123456789:AAH-def_GHIjkl0123456789abcdefghijk/getMe")
    let marked = try telegram.match(method: "POST", target: "/botGUEST-MARK.1~x:y/getMe", headers: [])
    let upstream = try #require(marked.upstreamPath(key: key))
    #expect(!upstream.contains("GUEST-MARK"), "the guest's placeholder is never sent")
    let file = try telegram.match(method: "GET", target: "/file/bot0:x/documents/file_1.txt", headers: [])
    #expect(file.upstreamPath(key: key) == "/file/bot123456789:AAH-def_GHIjkl0123456789abcdefghijk/documents/file_1.txt")
    // python-telegram-bot quotes its file URLs: the placeholder arrives encoded, and is still discarded.
    let quoted = try telegram.match(method: "GET", target: "/file/bot0%3Akoala-brokered/documents/file_1.txt", headers: [])
    #expect(quoted.upstreamPath(key: key) == "/file/bot123456789:AAH-def_GHIjkl0123456789abcdefghijk/documents/file_1.txt")
    // A key can't add a segment, a query or a fragment: those bytes are encoded.
    let odd = Array("ab/c?d#e%f+g=h&i j".utf8)
    let encoded = try #require(me.upstreamPath(key: odd))
    #expect(encoded == "/botab%2Fc%3Fd%23e%25f%2Bg%3Dh%26i%20j/getMe")
    #expect(encoded.split(separator: "/").count == 2 && !encoded.contains("?") && !encoded.contains("#"))
    // No key, no request: never the guest's placeholder instead.
    #expect(me.upstreamPath(key: nil) == nil && me.upstreamPath(key: []) == nil)
    // Policies without a slot send the path as it came.
    let plain = try policy(auth: ["scheme": "bearer", "credential": "c"], rules: [["method": "GET", "path": "/v1/models"]])
    #expect(try plain.match(method: "GET", target: "/v1/models", headers: []).upstreamPath(key: nil) == "/v1/models")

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
        .rule.path == "/bot{credential}/getMe")
    #expect(error { _ = try telegram.match(method: "GET", target: "/bot0:a/getMe", headers: []) } == "not_allowed")
}

@Test func authorizationSchemeTakesATypeOtherThanBearerAndBasic() throws {
    let rules: [[String: Any]] = [["method": "GET", "path": "/api/v10/users/@me"]]
    let discord = try policy(auth: ["scheme": "authorization", "type": "Bot", "credential": "d"], rules: rules)
    #expect(discord.scheme == .authorization("Bot") && discord.credentialName == "d")
    #expect(try policy(auth: ["scheme": "authorization", "type": "Token-2", "credential": "d"], rules: rules).scheme
        == .authorization("Token-2"))
    for type in ["", "1Bot", "Bot X", "Bot:", "-Bot", String(repeating: "a", count: 33)] {
        #expect(error { _ = try policy(auth: ["scheme": "authorization", "type": type, "credential": "d"], rules: rules) }?
            .contains("auth.type: 1-32") == true, "\(type)")
    }
    for type in ["Bearer", "bearer", "BASIC", "Basic"] {
        #expect(error { _ = try policy(auth: ["scheme": "authorization", "type": type, "credential": "d"], rules: rules) }?
            .contains("use the \(type.lowercased()) scheme") == true, "\(type)")
    }
    #expect(error { _ = try policy(auth: ["scheme": "authorization", "credential": "d"], rules: rules) }?
        .contains("missing field type") == true)
    #expect(error { _ = try policy(auth: ["scheme": "authorization", "type": 7, "credential": "d"], rules: rules) } != nil)
    // The guest's own Authorization header is never forwarded.
    let matched = try discord.match(method: "GET", target: "/api/v10/users/@me",
                                    headers: [("Authorization", "Bot guest-value"), ("Content-Type", "application/json")])
    #expect(matched.headers.map(\.0) == ["content-type"])
}

@Test func literalsMayUseAtAndQueryValuesMayUseCommas() throws {
    let discord = try policy(auth: ["scheme": "authorization", "type": "Bot", "credential": "d"], rules: [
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
    #expect(telegram.scheme == "path" && telegram.modelField == nil && telegram.defaultOrigin == "https://api.telegram.org")
    let bot = try BrokerPolicy.parse(try telegram.render(.init(name: "tg")))
    #expect(bot.scheme == .path && bot.credentialName == "tg" && bot.rules.count == 10)
    #expect(bot.guestEnvironment["TELEGRAM_BOT_TOKEN"] == "0:koala-brokered")
    #expect(try bot.match(method: "POST", target: "/bot0:koala-brokered/getUpdates", headers: []).upstreamPath(key: Array("1:k".utf8))
        == "/bot1:k/getUpdates")
    #expect(error { _ = try bot.match(method: "GET", target: "/file/bot0:x/documents/file_1.txt", headers: []) } == "not_allowed")
    let everything = try BrokerPolicy.parse(try telegram.render(.init(name: "tg", groups: telegram.groups)))
    #expect(everything.rules.count == 20)
    #expect(try everything.match(method: "GET", target: "/file/bot0:x/documents/file_1.txt", headers: []).rule.path
        == "/file/bot{credential}/{folder}/{file}")
    #expect(error { _ = try telegram.render(.init(name: "tg", models: ["m"])) }?.contains("no model to pin") == true)

    let slack = try BrokerPolicy.parse(try #require(PolicyTemplate.builtIn["slack"]).render(.init(name: "slack")))
    #expect(slack.scheme == .bearer && slack.rules.count == 14)
    #expect(try slack.match(method: "GET", target: "/api/conversations.history?channel=C1&limit=5", headers: []).query.count == 2)
    #expect(error { _ = try slack.match(method: "POST", target: "/api/admin.users.list", headers: []) } == "not_allowed")

    let discord = try BrokerPolicy.parse(try #require(PolicyTemplate.builtIn["discord"]).render(.init(name: "dc")))
    #expect(discord.scheme == .authorization("Bot") && discord.rules.count == 6)
    #expect(try discord.match(method: "GET", target: "/api/v10/users/@me", headers: []).rule.path == "/api/v10/users/@me")
    #expect(error { _ = try discord.match(method: "DELETE", target: "/api/v10/guilds/1", headers: []) } == "not_allowed")

    func key(_ policy: BrokerPolicy) -> [String]? {
        Dictionary(uniqueKeysWithValues: policy.describe().map { ($0.label, $0.lines) })["key"]
    }
    #expect(key(bot) == ["credential tg, sent in the URL path, at {credential}"])
    #expect(key(discord) == ["credential dc, sent as Authorization: Bot …"])
}
