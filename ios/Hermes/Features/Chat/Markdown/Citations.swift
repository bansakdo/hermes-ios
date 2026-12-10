// 구현 목적: 답변 속 출처 묶음(`([github.com](https://github.com/…))`)을 위첨자 번호로 바꾸고,
// 답변 맨 밑 `출처` 칩에 쓸 목록을 만든다(순수 함수, 파싱 전에 마크다운 원문을 고친다).
// 규칙(조정 결정 2026-11-20): 출처는 괄호 묶음뿐이다. 괄호 안에 링크 하나 이상과 구분자(공백·쉼표·세미콜론·`·`)만 있고,
//       모든 링크의 글이 그 URL의 호스트와 같아야 한다(대소문자 무시, 앞 `www.` 무시). 괄호 밖 링크는 출처가 아니다.
//       줄·블록의 맨 앞(목록·제목·인용·표 칸 기호 뒤 포함)에 오는 묶음은 보통 링크로 둔다(블록 구조를 지킨다).
//       닫히지 않은 묶음(스트리밍 중 끝)은 판단하지 않고 그대로 둔다. 닫힌 묶음의 판단은 앞 글과 묶음 자신만 보므로
//       스트리밍 화면과 끝난 화면이 같다.
// 설계: 번호는 처음 나온 순서, 같은 URL(전체 문자열)은 같은 번호. 코드 펜스·인라인 코드 안은 건드리지 않는다.
//       바꾼 자리는 `[1](hermes-cite:1)` 링크가 되고, MarkdownStyle이 이 스킴을 accent 위첨자로 그린다.
//       잇달아 오는 번호는 하나로 합쳐 `1,2`로 쓴다(`¹²`가 12로 읽히지 않게).
import Foundation

struct CitationSource: Equatable, Hashable {
    let number: Int
    let url: URL
    /// 칩 글: 호스트(www. 뺌), 도움이 될 때만 ` · 마지막 경로`.
    let label: String
}

enum Citations {
    /// 위첨자 번호 링크의 스킴. 열 수 있는 링크가 아니다(AnswerContent.isOpenable 밖).
    static let scheme = "hermes-cite"

    struct Result: Equatable {
        var markdown: String
        var sources: [CitationSource]
    }

    /// 경로 마지막 조각이 저장소·패키지 이름이라 늘 붙이는 호스트. 그 밖의 호스트는 같은 호스트가 둘 이상일 때만 붙인다.
    private static let pathHosts: Set<String> = ["github.com", "gitlab.com", "bitbucket.org", "huggingface.co"]

    static func rewrite(_ markdown: String) -> Result {
        guard markdown.contains("](") else { return Result(markdown: markdown, sources: []) }
        var scanner = Scanner(chars: Array(markdown))
        let out = scanner.run()
        guard !scanner.urls.isEmpty else { return Result(markdown: markdown, sources: []) }
        return Result(markdown: out, sources: sources(for: scanner.urls))
    }

    /// 링크 글이 URL의 호스트와 같다(대소문자·앞 `www.` 무시). http(s)만.
    static func isHostLink(text: String, destination: String) -> Bool {
        guard let url = URL(string: destination), let host = url.host, !host.isEmpty,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return false }
        func bare(_ value: String) -> String {
            let lower = value.lowercased()
            return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
        }
        return bare(text.trimmingCharacters(in: .whitespaces)) == bare(host)
    }

    static func sources(for urls: [URL]) -> [CitationSource] {
        let hosts = urls.map(host(of:))
        var counts: [String: Int] = [:]
        for host in hosts { counts[host, default: 0] += 1 }
        return urls.enumerated().map { index, url in
            let host = hosts[index]
            var label = host
            if pathHosts.contains(host) || counts[host, default: 0] > 1, let last = lastPathComponent(url) {
                label += " · " + last
            }
            return CitationSource(number: index + 1, url: url, label: label)
        }
    }

    private static func host(of url: URL) -> String {
        let host = (url.host ?? url.absoluteString).lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func lastPathComponent(_ url: URL) -> String? {
        let parts = url.path.split(separator: "/").map(String.init)
        guard let last = parts.last, !last.isEmpty else { return nil }
        return last.removingPercentEncoding ?? last
    }

    /// 코드 펜스 줄: 줄 앞 공백 뒤 ``` 또는 ~~~(3개 이상). bare: 기호 뒤에 글이 없다(닫는 줄 조건). SpeakableText도 쓴다.
    static func fenceMarker(_ line: ArraySlice<Character>) -> (mark: Character, count: Int, bare: Bool)? {
        guard let first = line.firstIndex(where: { $0 != " " && $0 != "\t" }) else { return nil }
        let mark = line[first]
        guard mark == "`" || mark == "~" else { return nil }
        var n = first
        while n < line.endIndex && line[n] == mark { n += 1 }
        let count = n - first
        guard count >= 3 else { return nil }
        let rest = line[n...]
        // 백틱 펜스의 정보 문자열에는 백틱이 올 수 없다(인라인 코드 ```a``` 와 구별).
        if mark == "`" && rest.contains("`") { return nil }
        return (mark, count, rest.allSatisfy { $0 == " " || $0 == "\t" })
    }

    // MARK: - 훑기

    private struct Link {
        let text: String
        let destination: String
        let end: Int
    }

    private struct Scanner {
        let chars: [Character]
        var urls: [URL] = []
        private var output = ""
        /// 마지막으로 넣은 번호 묶음(바로 이어 오는 묶음과 합칠 때 쓴다).
        private var lastMarker: [Int]?

        init(chars: [Character]) { self.chars = chars }

        mutating func run() -> String {
            var i = 0
            var fence: (mark: Character, count: Int)?
            var lineStart = true
            while i < chars.count {
                if lineStart {
                    lineStart = false
                    let end = chars[i...].firstIndex(of: "\n") ?? chars.count
                    let line = chars[i..<end]
                    let marker = Citations.fenceMarker(line)
                    if let open = fence {
                        // 펜스 안: 같은 기호로 같거나 긴 닫는 줄이 오면 닫는다. 그때까지 줄을 그대로 옮긴다.
                        if let marker, marker.mark == open.mark, marker.count >= open.count, marker.bare { fence = nil }
                        copyLine(from: i, to: end, lineStart: &lineStart)
                        i = min(end + 1, chars.count)
                        continue
                    }
                    if let marker {
                        fence = (marker.mark, marker.count)
                        copyLine(from: i, to: end, lineStart: &lineStart)
                        i = min(end + 1, chars.count)
                        continue
                    }
                }
                let c = chars[i]
                switch c {
                case "\n":
                    output.append(c)
                    lineStart = true
                    i += 1
                case "\\" where i + 1 < chars.count && chars[i + 1] != "\n":
                    output.append(c)
                    output.append(chars[i + 1])
                    i += 2
                case "`":
                    i = copyCodeSpan(from: i)
                case "!" where i + 1 < chars.count && chars[i + 1] == "[":
                    // 이미지(`![alt](src)`)는 링크로 보지 않는다.
                    output.append("![")
                    i += 2
                case "(":
                    if !atBlockStart(), let found = group(at: i) {
                        emit(found.links)
                        i = found.end
                    } else {
                        output.append(c)
                        i += 1
                    }
                default:
                    output.append(c)
                    i += 1
                }
            }
            return output
        }

        private mutating func copyLine(from start: Int, to end: Int, lineStart: inout Bool) {
            output.append(contentsOf: String(chars[start..<end]))
            if end < chars.count {
                output.append("\n")
                lineStart = true
            }
        }

        /// 같은 길이의 백틱 줄로 닫히는 코드 스팬은 그대로 옮긴다(빈 줄을 넘지 않는다). 닫히지 않으면 백틱만 옮긴다.
        private mutating func copyCodeSpan(from start: Int) -> Int {
            var n = start
            while n < chars.count && chars[n] == "`" { n += 1 }
            let width = n - start
            var j = n
            while j < chars.count {
                if chars[j] == "\n", j + 1 < chars.count, chars[j + 1] == "\n" { break }
                if chars[j] == "`" {
                    var k = j
                    while k < chars.count && chars[k] == "`" { k += 1 }
                    if k - j == width {
                        output.append(contentsOf: String(chars[start..<k]))
                        return k
                    }
                    j = k
                } else {
                    j += 1
                }
            }
            output.append(contentsOf: String(chars[start..<n]))
            return n
        }

        /// 괄호 안이 출처 링크(구분자: 공백·쉼표·세미콜론·`·`)뿐이면 그 링크들과 닫는 괄호 다음 자리. 닫히지 않으면 nil.
        private func group(at start: Int) -> (links: [Link], end: Int)? {
            var j = start + 1
            var links: [Link] = []
            func skipSeparators() { while j < chars.count, " \t,;·".contains(chars[j]) { j += 1 } }
            while true {
                skipSeparators()
                guard j < chars.count else { return nil }
                if chars[j] == ")" { return links.isEmpty ? nil : (links, j + 1) }
                guard chars[j] == "[", let link = Self.link(chars, at: j),
                      Citations.isHostLink(text: link.text, destination: link.destination) else { return nil }
                // 링크 사이에는 구분자가 하나 이상 있어야 한다(`[a](x)[b](y)`는 묶음이 아니다).
                if let last = links.last, last.end == j { return nil }
                links.append(link)
                j = link.end
            }
        }

        /// 지금 줄에서 앞서 쓴 글이 없거나 블록 기호(`-` `*` `+` `1.` `1)` `#` `>`)뿐이거나 표 칸 첫머리(`|` 뒤)다.
        private func atBlockStart() -> Bool {
            let lineStart = output.lastIndex(of: "\n").map { output.index(after: $0) } ?? output.startIndex
            let trimmed = output[lineStart...].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasSuffix("|") { return true }
            return trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).allSatisfy { token in
                if ["-", "*", "+"].contains(token) || token.allSatisfy({ $0 == ">" }) { return true }
                if token.allSatisfy({ $0 == "#" }) { return token.count <= 6 }
                guard let mark = token.last, mark == "." || mark == ")" else { return false }
                let digits = token.dropLast()
                return !digits.isEmpty && digits.count <= 9 && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
            }
        }

        /// 바로 앞 공백 하나를 지우고 `[1,2](hermes-cite:1,2)`를 넣는다. 바로 앞이 방금 넣은 번호면 하나로 합친다.
        private mutating func emit(_ links: [Link]) {
            var numbers: [Int] = []
            for link in links {
                guard let url = URL(string: link.destination) else { continue }
                let number: Int
                if let found = urls.firstIndex(of: url) {
                    number = found + 1
                } else {
                    urls.append(url)
                    number = urls.count
                }
                if !numbers.contains(number) { numbers.append(number) }
            }
            var removedSpace: Character?
            if let last = output.last, last == " " || last == "\t" { removedSpace = output.removeLast() }
            if let previous = lastMarker, output.hasSuffix(Self.marker(previous)) {
                output.removeLast(Self.marker(previous).count)
                numbers = previous + numbers.filter { !previous.contains($0) }
            } else if Self.endsWithEscape(output), let space = removedSpace {
                // 홀수 개의 `\`로 끝나면 `[`가 이스케이프되므로 공백을 그대로 둔다.
                output.append(space)
            } else if output.last == "!" {
                // 앞 글자가 `!`면 이미지 문법이 되지 않게 이스케이프한다(이미 이스케이프된 `\!`는 그대로).
                output.removeLast()
                output.append(Self.endsWithEscape(output) ? "!" : "\\!")
            }
            output.append(Self.marker(numbers))
            lastMarker = numbers
        }

        static func marker(_ numbers: [Int]) -> String {
            let list = numbers.map(String.init).joined(separator: ",")
            return "[\(list)](\(Citations.scheme):\(list))"
        }

        static func endsWithEscape(_ text: String) -> Bool {
            var count = 0
            for c in text.reversed() {
                guard c == "\\" else { break }
                count += 1
            }
            return count % 2 == 1
        }

        // MARK: 정적 도우미

        /// `[글](주소)` 또는 `[글](<주소> "제목")`. 글에 줄바꿈·대괄호가 있으면 nil.
        static func link(_ chars: [Character], at start: Int) -> Link? {
            var j = start + 1
            while j < chars.count, chars[j] != "]" {
                if chars[j] == "[" || chars[j] == "\n" || j - start > 256 { return nil }
                j += 1
            }
            guard j + 1 < chars.count, chars[j] == "]", chars[j + 1] == "(" else { return nil }
            let text = String(chars[(start + 1)..<j])
            j += 2
            while j < chars.count, chars[j] == " " { j += 1 }
            var destination = ""
            if j < chars.count, chars[j] == "<" {
                j += 1
                while j < chars.count, chars[j] != ">" {
                    if chars[j] == "\n" { return nil }
                    destination.append(chars[j])
                    j += 1
                }
                guard j < chars.count else { return nil }
                j += 1
            } else {
                var depth = 0
                while j < chars.count {
                    let c = chars[j]
                    if c == " " || c == "\t" || c == "\n" { break }
                    if c == "(" { depth += 1 }
                    if c == ")" {
                        if depth == 0 { break }
                        depth -= 1
                    }
                    destination.append(c)
                    j += 1
                }
            }
            while j < chars.count, chars[j] == " " { j += 1 }
            // 선택 제목: "…", '…'
            if j < chars.count, chars[j] == "\"" || chars[j] == "'" {
                let quote = chars[j]
                j += 1
                while j < chars.count, chars[j] != quote {
                    if chars[j] == "\n" { return nil }
                    j += 1
                }
                guard j < chars.count else { return nil }
                j += 1
                while j < chars.count, chars[j] == " " { j += 1 }
            }
            guard j < chars.count, chars[j] == ")", !destination.isEmpty else { return nil }
            return Link(text: text, destination: destination, end: j + 1)
        }
    }
}
