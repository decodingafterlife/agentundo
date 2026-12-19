import Foundation
import Testing
import UndoIPC
import UndoTestSupport

/// Token-shaped strings are put together at run time so the source holds nothing a secret scanner
/// would take for a real credential.
private func fake(_ prefix: String, _ body: String = "Abc123Def456Ghi789Jkl012") -> String { prefix + body }

private func label(_ command: String) -> String {
    HookRequest(event: .preToolUse, sessionID: "s", toolName: "Bash", command: command, time: Date()).label()
}

@Suite("Checkpoint label redaction", .timeLimit(.minutes(5)))
struct LabelRedactionTests {
    @Test("variables named like secrets: export, inline before a command, several on a line, quoted values",
          .safety("M89"))
    func variables() {
        #expect(LabelRedaction.redact("export OPENAI_API_KEY=abc123") == "export OPENAI_API_KEY=****")
        #expect(LabelRedaction.redact("GITHUB_TOKEN=xyz npm publish") == "GITHUB_TOKEN=**** npm publish")
        #expect(LabelRedaction.redact("DB_PASSWORD='p@ss word' AWS_SECRET_ACCESS_KEY=\"a/b+c==\" ./deploy.sh")
                == "DB_PASSWORD=**** AWS_SECRET_ACCESS_KEY=**** ./deploy.sh")
        #expect(LabelRedaction.redact("env AUTH_HEADER=x make test") == "env AUTH_HEADER=**** make test")
        #expect(LabelRedaction.redact("export my_secret=hunter2; echo done") == "export my_secret=****; echo done")
    }

    @Test("flags named like secrets, with = or a space; another option after the flag is not taken for its value",
          .safety("M89"))
    func flags() {
        #expect(LabelRedaction.redact("stripe login --api-key=rk_123 --verbose") == "stripe login --api-key=**** --verbose")
        #expect(LabelRedaction.redact("vault login --token s.abcdef") == "vault login --token ****")
        #expect(LabelRedaction.redact("mysql --password=\"p w\" -u root") == "mysql --password=**** -u root")
        #expect(LabelRedaction.redact("tool --auth-token abc --dry-run") == "tool --auth-token **** --dry-run")
        #expect(LabelRedaction.redact("tool --no-auth --verbose") == "tool --no-auth --verbose")
    }

    @Test("Authorization and secret-named headers, Bearer and Basic credentials, a password in a URL", .safety("M89"))
    func headers() {
        #expect(LabelRedaction.redact(#"curl -H "Authorization: Bearer abc.def.ghi" https://api.example.com/v1"#)
                == #"curl -H "Authorization: ****" https://api.example.com/v1"#)
        #expect(LabelRedaction.redact(#"curl -H 'X-Api-Key: 12345' -H 'Accept: application/json' https://x"#)
                == #"curl -H 'X-Api-Key: ****' -H 'Accept: application/json' https://x"#)
        #expect(LabelRedaction.redact("http GET example.com Authorization:'Basic dXNlcjpwYXNz'")
                == "http GET example.com Authorization:'Basic ****'")
        #expect(LabelRedaction.redact("wget --header=x Bearer eyJhbGci.eyJzdWIi.sig") == "wget --header=x Bearer ****")
        #expect(LabelRedaction.redact("git clone https://me:s3cr3t@github.com/me/repo.git")
                == "git clone https://me:****@github.com/me/repo.git")
    }

    @Test("tokens with a known prefix keep the prefix; long runs mixing letters and digits are masked", .safety("M89"))
    func tokens() {
        for prefix in ["sk-", "sk-proj-", "sk-ant-", "gh" + "p_", "gh" + "s_", "github" + "_pat_", "xo" + "xb-", "gl" + "pat-",
                       "AK" + "IA", "AI" + "za", "np" + "m_", "hf" + "_", "sk" + "_live_"] {
            let token = fake(prefix)
            #expect(LabelRedaction.redact("echo \(token) | pbcopy") == "echo \(prefix)**** | pbcopy", "\(prefix)")
        }
        let long = "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7"
        #expect(LabelRedaction.redact("deploy --project x \(long)") == "deploy --project x ****")
        let uuid = "123e4567-e89b-12d3-a456-426614174000"
        #expect(LabelRedaction.redact("docker rm \(uuid)") == "docker rm ****")  // over-masked: a UUID looks like a key
    }

    @Test("ordinary commands are left alone: paths, short git hashes, long words, dates, AUTHOR, URLs, flags without values")
    func falsePositives() {
        for command in [
            "git checkout 3f2a9c1", "git show 3f2a9c1d8e7b", "git log --author=\"Jo\" --since=2.weeks",
            "rm -rf node_modules/.cache/babel-loader", "swift test --filter KeychainTests/tokenParsing",
            "cd /Users/me/code/my-really-long-project-name-without-digits", "ls ~/Library/Application\\ Support/AgentUndo",
            "npm install --save-dev @types/node typescript-eslint", "make PREFIX=/usr/local install",
            "python manage.py migrate --settings=config.settings.local", "curl https://example.com/api/v1/items?page=2",
            "export PATH=$HOME/bin:$PATH", "kubectl get pods -o wide", "echo 2026-12-17T10:00:00Z",
            "grep -rn 'monkey patch' src", "ssh-keygen -t ed25519 -C laptop", "openssl genrsa -out key.pem 2048",
        ] {
            #expect(LabelRedaction.redact(command) == command, "\(command)")
        }
    }

    @Test("the label masks before it shortens: a secret past the shown part or cut at its end is never shown in part",
          .safety("M89"))
    func labelMasksFirst() {
        let token = fake("gh" + "p_", String(repeating: "Ab1", count: 20))
        #expect(label("GITHUB_TOKEN=\(token) gh release create v1") == "before: GITHUB_TOKEN=**** gh release create v1")
        let padded = String(repeating: "x ", count: 95) + "--token " + token
        let shown = label(padded)
        #expect(!shown.contains("Ab1Ab1") && !shown.contains(String(token.prefix(8))), "\(shown)")
        #expect(label("export API_KEY=abc\nnpm test") == "before: export API_KEY=**** …")
        // The command itself is never changed: only its label.
        let request = HookRequest(event: .preToolUse, sessionID: "s", toolName: "Bash", command: "export API_KEY=abc", time: Date())
        #expect(request.command == "export API_KEY=abc")
    }

    /// The hook reads up to 64 MB: a label's cost must not grow with the command (CI measured 1 s
    /// for a 2 MB line when the whole command was split and counted).
    @Test("a label takes the same small time for a 64 MB one-line command as for a short one",
          .exclusiveTestWork)
    func fast() async throws {
        let sizes = [2_000_000, 64_000_000]
        let limits = Dictionary(uniqueKeysWithValues: sizes.map { ("label of a \($0 / 1_000_000) MB command", TimingBudget.Limit(cpu: .milliseconds(100))) })
        try await TimingBudget.check(limits) { meter in
            for size in sizes {
                // Built off the concurrency pool: 64 MB takes seconds on a CI runner, and a pool thread
                // held that long made XPC replies in other tests miss their deadlines.
                let shown = try await offPool {
                    let command = String(repeating: "echo hello world && ", count: size / 20) + "TOKEN=x"
                    return try meter.measureOnThread("label of a \(size / 1_000_000) MB command") { label(command) }
                }
                #expect(shown.hasPrefix("before: echo hello world && echo") && shown.hasSuffix("…"), "\(shown)")
            }
        }
        // A newline past the window: the line is cut there; content before it in the window is the label.
        let (blankStart, spaces) = try await offPool {
            (label(String(repeating: "\n", count: 100) + "ls -la\n" + String(repeating: "y", count: 200_000)),
             label(String(repeating: " ", count: 100_000) + "\nls"))
        }
        #expect(blankStart == "before: ls -la …")
        #expect(spaces == "before: …")
        #expect(label("  \n\t\n") == "before: (empty command)")
    }
}
