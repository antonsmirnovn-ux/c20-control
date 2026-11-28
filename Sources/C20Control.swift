import SwiftUI
import Foundation
import Security

final class LocalTrust: NSObject, URLSessionDelegate {
    let host: String
    init(host: String) { self.host = host }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.host == host,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else { completionHandler(.performDefaultHandling, nil) }
    }
}

@MainActor final class Speaker: ObservableObject {
    @Published var host = UserDefaults.standard.string(forKey: "host") ?? "192.168.0.110"
    @Published var volume = 20.0
    @Published var bands = Array(repeating: 50.0, count: 10)
    @Published var enabled = false
    @Published var status = "Не подключено"
    @Published var track = ""
    @Published var artist = ""
    @Published var presets = ["Flat", "Rock", "Bass Booster", "Loudness", "Jazz", "Classical", "Hip-Hop"]
    let frequencies = ["31","63","125","250","500","1k","2k","4k","8k","16k"]
    let keys = ["31hz","63hz","125hz","250hz","500hz","1khz","2khz","4khz","8khz","16khz"]
    func request(_ command: String) async throws -> Data {
        let ip = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }), parts[0] == 192 && parts[1] == 168 || parts[0] == 10 || parts[0] == 172 && (16...31).contains(parts[1]) else { throw URLError(.badURL) }
        var c = URLComponents()
        c.scheme = "https"; c.host = ip; c.path = "/httpapi.asp"
        c.queryItems = [URLQueryItem(name: "command", value: command)]
        guard let url = c.url else { throw URLError(.badURL) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: config, delegate: LocalTrust(host: ip), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return data
    }
    func json(_ command: String) async throws -> [String: Any] {
        let data = try await request(command)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
    func refresh() async {
        do {
            let p = try await json("getPlayerStatus")
            volume = Double(String(describing: p["vol"] ?? "20")) ?? volume
            let e = try await json("EQGetBand")
            enabled = (e["EQStat"] as? String) == "On"
            if let b = e["EQBand"] as? [[String: Any]] {
                for item in b {
                    if let i = item["index"] as? Int, bands.indices.contains(i), let v = item["value"] as? Double { bands[i] = v }
                }
            }
            if let m = try? await json("getMetaInfo") {
                track = m["title"] as? String ?? m["Title"] as? String ?? ""
                artist = m["artist"] as? String ?? m["Artist"] as? String ?? ""
            }
            status = "Подключено"
            UserDefaults.standard.set(host, forKey: "host")
        } catch { status = error.localizedDescription }
    }
    func send(_ command: String) async {
        do {
            let data = try await request(command)
            let reply = String(decoding: data, as: UTF8.self)
            if reply.lowercased().contains("failed") || reply.lowercased().contains("unknown command") { status = reply; return }
            await refresh()
        } catch { status = error.localizedDescription }
    }
    func setBand(_ i: Int) async {
        let payload: [String: Any] = ["EQBand": [["index": i, "param_name": "band" + keys[i], "value": Int(bands[i])]]]
        if let data = try? JSONSerialization.data(withJSONObject: payload), let str = String(data: data, encoding: .utf8) { await send("EQSetBand:" + str) }
    }
}

@main struct C20App: App {
    @StateObject private var speaker = Speaker()
    var body: some Scene { WindowGroup { ContentView(s: speaker).preferredColorScheme(.dark) } }
}

struct ContentView: View {
    @ObservedObject var s: Speaker
    @State private var stream = "https://stream.radioparadise.com/mp3-128"
    @AppStorage("savedEQ") private var savedEQ = ""
    let accent = Color(red: 0.80, green: 0.66, blue: 0.48)
    var body: some View {
        TabView {
            NavigationStack {
                Form {
                    Section("Audio Pro C20") {
                        Text(s.status)
                        Text(s.track.isEmpty ? "Нет данных о треке" : s.track).font(.headline)
                        Text(s.artist)
                        Slider(value: $s.volume, in: 0...100, step: 1, onEditingChanged: { editing in if !editing { Task { await s.send("setPlayerCmd:vol:" + String(Int(s.volume))) } } })
                        Text("Громкость: \(Int(s.volume))%")
                        Button("Обновить") { Task { await s.refresh() } }
                    }
                }.navigationTitle("C20 Control")
            }.tabItem { Label("Главная", systemImage: "speaker.wave.2") }
            NavigationStack {
                Form {
                    Toggle("Эквалайзер", isOn: Binding(get: { s.enabled }, set: { v in Task { await s.send(v ? "EQOn" : "EQOff") } }))
                    ForEach(0..<10, id: \.self) { i in
                        HStack {
                            Text(s.frequencies[i]).frame(width: 40)
                            Slider(value: $s.bands[i], in: 0...100, step: 1, onEditingChanged: { editing in if !editing { Task { await s.setBand(i) } } })
                            Text("\(Int(s.bands[i]))").monospacedDigit()
                        }
                    }
                    Menu("Заводские профили") {
                        ForEach(s.presets, id: \.self) { p in Button(p) { Task { await s.send("EQLoad:" + p) } } }
                    }
                    Button("Сохранить мой профиль") { savedEQ = s.bands.map { String(Int($0)) }.joined(separator: ",") }
                    Button("Загрузить мой профиль") {
                        let values = savedEQ.split(separator: ",").compactMap { Double($0) }
                        guard values.count == 10 else { return }
                        Task { for i in 0..<10 { s.bands[i] = values[i]; await s.setBand(i) } }
                    }.disabled(savedEQ.isEmpty)
                }.navigationTitle("Звук")
            }.tabItem { Label("Звук", systemImage: "slider.horizontal.3") }
            NavigationStack {
                Form {
                    Text("Экспериментальный запуск потока напрямую на колонке.")
                    TextField("URL потока", text: $stream).textInputAutocapitalization(.never).keyboardType(.URL)
                    Button("Включить радио") { Task { await s.send("setPlayerCmd:play:" + stream) } }
                    Button("Остановить") { Task { await s.send("setPlayerCmd:stop") } }
                    Text(s.status)
                }.navigationTitle("Радио")
            }.tabItem { Label("Радио", systemImage: "radio") }
            NavigationStack {
                Form {
                    TextField("IP колонки", text: $s.host).keyboardType(.decimalPad)
                    Button("Подключиться") { Task { await s.refresh() } }
                    Text(s.status)
                    Text("Подключение только к частному IPv4. Сертификат колонки пока не закреплён; используйте доверенную домашнюю сеть.").font(.footnote)
                }.navigationTitle("Настройки")
            }.tabItem { Label("Настройки", systemImage: "gear") }
        }.tint(accent).task { await s.refresh() }
    }
}
