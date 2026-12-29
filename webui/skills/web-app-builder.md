# Web App Builder Skill

- **Inspect first**: Before editing an existing app, run `glob_files` / `list_dir` and `read_file` on key files so you match the real structure.
- **Architecture**: For small-to-medium apps, keep files cleanly separated (`index.html`, `styles.css`, `app.js`) or use a single self-contained HTML file when requested. Avoid huge single `write_file` payloads (> 8 KB) — write a clean skeleton first, then add sections via `patch_file` / `multi_edit`.
- **Quality bar**: No placeholder buttons, no `// TODO`, no fake hardcoded data pretending to be live logic. Implement real state persistence (`localStorage` / backend) and responsive CSS (`max-width` media queries, zero horizontal overflow on mobile `390px`).
- **Offline safety**: Never depend on dead CDNs when vanilla JS/CSS works cleanly. Escape user-provided text before inserting into `innerHTML` (`textContent` or `escapeHtml`).
- **Verification**: Check JS syntax (`node --check app.js` if Node is available), open or smoke-test via headless Edge/Chrome if UI rendering matters, and confirm zero errors before finishing.
