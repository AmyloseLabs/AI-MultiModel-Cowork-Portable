// FakeEngine - deterministic stand-in for agy / codex CLIs.
//
// Why a real .exe: the wrappers start the binary with ProcessStartInfo and
// UseShellExecute=false. A .cmd or .ps1 stand-in would re-parse the command
// line, so argv fidelity (the whole point of the quoting logic under test)
// could not be measured. A native console exe receives argv exactly as the
// wrapper serialized it.
//
// Contract with the test runner (all via environment variables):
//   FAKE_DUMP  directory to write argv.txt / stdin.txt / meta.txt into
//   FAKE_MODE  echo | tokenonly | empty | whitespace | fail | slow | noout
//   FAKE_SLEEP seconds to sleep when FAKE_MODE=slow
//   FAKE_EXIT  exit code to return when FAKE_MODE=fail (default 1)
//
// Engine shape is inferred from argv:
//   contains "-p"  -> agy shape   : reply goes to stdout
//   contains "-o"  -> codex shape : reply goes to the file named after -o
using System;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

static class FakeEngine
{
    static readonly UTF8Encoding Utf8NoBom = new UTF8Encoding(false);

    static string Env(string k, string dflt)
    {
        string v = Environment.GetEnvironmentVariable(k);
        return string.IsNullOrEmpty(v) ? dflt : v;
    }

    static int Main(string[] argv)
    {
        string dump = Env("FAKE_DUMP", null);
        string mode = Env("FAKE_MODE", "echo");

        // argv is captured verbatim, one line per argument, before any parsing.
        // Newlines inside an argument are escaped so the dump stays line-oriented.
        if (dump != null)
        {
            Directory.CreateDirectory(dump);
            var sb = new StringBuilder();
            foreach (string a in argv)
                sb.Append(a.Replace("\\", "\\\\").Replace("\r", "\\r").Replace("\n", "\\n")).Append('\n');
            File.WriteAllText(Path.Combine(dump, "argv.txt"), sb.ToString(), Utf8NoBom);
        }

        string stdin = "";
        if (Console.IsInputRedirected) stdin = Console.In.ReadToEnd();
        if (dump != null) File.WriteAllText(Path.Combine(dump, "stdin.txt"), stdin, Utf8NoBom);

        // The prompt arrives by argv for agy (-p) and by stdin for codex.
        string prompt = stdin;
        string outFile = null;
        for (int i = 0; i < argv.Length - 1; i++)
        {
            if (argv[i] == "-p") prompt = argv[i + 1];
            if (argv[i] == "-o") outFile = argv[i + 1];
        }

        if (dump != null)
        {
            var meta = new StringBuilder();
            meta.Append("argc=").Append(argv.Length).Append('\n');
            meta.Append("prompt_chars=").Append(prompt == null ? 0 : prompt.Length).Append('\n');
            meta.Append("out_file=").Append(outFile ?? "").Append('\n');
            meta.Append("mode=").Append(mode).Append('\n');
            File.WriteAllText(Path.Combine(dump, "meta.txt"), meta.ToString(), Utf8NoBom);
        }

        if (mode == "slow")
        {
            int secs;
            if (!int.TryParse(Env("FAKE_SLEEP", "30"), out secs)) secs = 30;
            Thread.Sleep(secs * 1000);
        }

        if (mode == "fail")
        {
            int code;
            if (!int.TryParse(Env("FAKE_EXIT", "1"), out code)) code = 1;
            Console.Error.Write("fake-engine: deliberate failure\n");
            return code;
        }

        // The wrappers may append a delivery-check token; echo it back on the
        // last line so token verification behaves like a compliant engine.
        string token = null;
        if (prompt != null)
        {
            Match m = Regex.Match(prompt, @"TASK-OK-[0-9a-fA-F]+");
            if (m.Success) token = m.Value;
        }

        string reply;
        switch (mode)
        {
            case "tokenonly":  reply = token == null ? "" : token + "\n"; break;
            case "empty":      reply = ""; break;
            case "whitespace": reply = "   \n\n  \n"; break;
            case "noout":      reply = null; break;  // exit 0 but produce nothing
            default:
                reply = "REPLY-OK\n";
                if (token != null) reply += token + "\n";
                break;
        }

        if (reply == null) return 0;

        if (outFile != null) File.WriteAllText(outFile, reply, Utf8NoBom);
        else { var so = Console.OpenStandardOutput(); byte[] b = Utf8NoBom.GetBytes(reply); so.Write(b, 0, b.Length); so.Flush(); }
        return 0;
    }
}
