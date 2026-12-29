# Systematic Debugging Workflow Skill

1. **Reproduce**: Run the exact failing command/script via `run_powershell` and capture the real error output and exit code.
2. **Locate**: Use `grep_search` and `read_file` (with `start_line` / `end_line`) to read the exact code and stack trace line. Never guess line contents.
3. **Hypothesize root cause**: Identify the single smallest cause before changing code. Avoid shotgun rewrites.
4. **Apply minimal fix**: Use `patch_file` or `multi_edit` (check automatic syntax validation in the tool response).
5. **Re-verify**: Re-run the exact reproduction command and confirm `EXITCODE=0` with expected output before claiming success.
6. **Pivot on repeat**: If the same fix or approach fails twice, step back, re-read surrounding context, and try a different strategy instead of repeating the same call.
