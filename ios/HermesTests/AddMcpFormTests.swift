// 구현 목적: MCP 추가 입력 검증과 요청 본문·확인용 명령 줄.
import XCTest
@testable import Hermes

final class AddMcpFormTests: XCTestCase {
    private func httpForm(name: String = "github", url: String = "https://api.example.com/mcp") -> AddMcpForm {
        var f = AddMcpForm()
        f.transport = .http
        f.name = name
        f.url = url
        return f
    }

    private func stdioForm(command: String = "npx", args: String = "") -> AddMcpForm {
        var f = AddMcpForm()
        f.transport = .stdio
        f.name = "files"
        f.command = command
        f.argsText = args
        return f
    }

    func testValidHttpHasNoError() {
        XCTAssertNil(httpForm().validationError)
    }

    func testNameWithSpaceIsInvalid() {
        XCTAssertNotNil(httpForm(name: "a b").validationError)
        XCTAssertNotNil(httpForm(name: "").validationError)
        XCTAssertNotNil(httpForm(name: String(repeating: "a", count: 65)).validationError)
    }

    func testUrlMustBeHttp() {
        XCTAssertNotNil(httpForm(url: "ftp://x").validationError)
        XCTAssertNotNil(httpForm(url: "").validationError)
        XCTAssertNil(httpForm(url: "http://localhost:8080/mcp").validationError)
    }

    func testStdioCommandRequired() {
        XCTAssertNotNil(stdioForm(command: "  ").validationError)
        XCTAssertNil(stdioForm().validationError)
    }

    func testArgsTrimAndSkipBlankLines() {
        XCTAssertEqual(stdioForm(args: "-y\n\n pkg \n").args, ["-y", "pkg"])
    }

    func testCommandLine() {
        let f = stdioForm(args: "-y\n@mcp/server-filesystem\n~/Documents")
        XCTAssertEqual(f.commandLine, "npx -y @mcp/server-filesystem ~/Documents")
    }

    func testCommandLineQuotesArgsWithSpaces() {
        let f = stdioForm(args: "--dir\n~/My Documents")
        XCTAssertEqual(f.commandLine, "npx --dir \"~/My Documents\"")
    }

    func testHttpRequestDropsEmptyToken() {
        var f = httpForm()
        f.token = ""
        let r = f.request()
        XCTAssertNil(r.bearerToken)
        XCTAssertEqual(r.transport, .http)
        XCTAssertEqual(r.url, "https://api.example.com/mcp")
        XCTAssertNil(r.command)
        f.token = "secret"
        XCTAssertEqual(f.request().bearerToken, "secret")
    }

    func testStdioRequestCarriesArgsAndEnv() {
        var f = stdioForm(args: "-y\npkg")
        f.envRows = [AddMcpForm.EnvRow(key: "API_KEY", value: "v1")]
        let r = f.request()
        XCTAssertEqual(r.command, "npx")
        XCTAssertEqual(r.args, ["-y", "pkg"])
        XCTAssertEqual(r.env, ["API_KEY": "v1"])
        XCTAssertNil(r.url)
        XCTAssertNil(r.bearerToken)
        XCTAssertEqual(f.envKeys, ["API_KEY"])
    }

    func testEnvDuplicateKeyIsInvalid() {
        var f = stdioForm()
        f.envRows = [AddMcpForm.EnvRow(key: "API_KEY", value: "a"), AddMcpForm.EnvRow(key: "API_KEY", value: "b")]
        XCTAssertNotNil(f.validationError)
    }

    func testEnvKeyRule() {
        var f = stdioForm()
        f.envRows = [AddMcpForm.EnvRow(key: "1BAD", value: "a")]
        XCTAssertNotNil(f.validationError)
        f.envRows = [AddMcpForm.EnvRow(key: "GOOD_1", value: "a")]
        XCTAssertNil(f.validationError)
    }

    func testBlankEnvRowsIgnored() {
        var f = stdioForm()
        f.envRows = [AddMcpForm.EnvRow(key: "", value: "")]
        XCTAssertNil(f.validationError)
        XCTAssertEqual(f.envKeys, [])
        XCTAssertEqual(f.request().env, [:])
    }

    func testRequestBodyHasNoEnabled() {
        XCTAssertFalse(httpForm().request().body.keys.contains("enabled"))
        XCTAssertFalse(stdioForm().request().body.keys.contains("enabled"))
    }
}
