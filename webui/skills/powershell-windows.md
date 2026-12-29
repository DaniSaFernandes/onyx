# Windows PowerShell 5.1 Execution Skill

- **Command chaining**: PowerShell 5.1 does NOT support `&&` or `||`. Use `;` and check `$LASTEXITCODE` (or `$?`).
- **No POSIX assumptions**: Avoid `head -n`, `tail -n`, `grep`, `rm -rf`, `cat <<EOF`. Use `Select-Object -First/-Last`, `Select-String`, `Remove-Item -Recurse -Force`, and PowerShell here-strings `@" ... "@`.
- **Encodings**: Always read/write UTF-8 explicitly (`-Encoding UTF8` or `[IO.File]::WriteAllText($p, $s, [Text.UTF8Encoding]::new($false))`). Keep a UTF-8 BOM on `.ps1` files containing non-ASCII characters (dashes, arrows, accents).
- **Quoting**: Prefer `-LiteralPath` when paths may contain `[` `]` or spaces.
- **Process cleanup**: If starting a temporary test server, stop it cleanly before finishing (`Stop-Process -Id $p.Id -Force`).
- **Verification**: Always verify script syntax via `[System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$t, [ref]$e)` (`$e.Count -eq 0`) and confirm `EXITCODE=0` on execution.
