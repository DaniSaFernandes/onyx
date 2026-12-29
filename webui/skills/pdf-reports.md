# Styled PDF Reports Skill

- **Workflow**: Gather real data first (`web_search` / `fetch_webpage` / local files) -> write styled print-ready HTML5 -> compile with `export_pdf` -> verify output path & non-zero size.
- **Pagination & Print CSS**: Use `@page { size: A4; margin: 16mm; }`, `break-inside: avoid;` on cards/tables/charts, clean typography (`Segoe UI`, `system-ui`), strong contrast, and explicit header/footer layout.
- **Large reports**: Write the HTML shell with `<!-- NEXT_SECTION -->` right before `</body></html>`, then expand each section cleanly with `patch_file` instead of risking a truncated single `write_file`.
- **Charts / Visuals**: Use clean inline `<svg>` charts or crisp HTML progress bars so PDFs render reliably offline via headless Edge/Chrome with zero external script failures.
- **Never fabricate stats**: Clearly label estimates or mark missing values instead of inventing numbers.
